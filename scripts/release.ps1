<#
.SYNOPSIS
  Safe release into one namespace:
    - web gets a normal rolling update (never fewer than 2 ready Pods)
    - payments-api gets a blue-green release with four gates.
  Customers only reach the new payments-api after it passes gates 1-3.
  If gate 4 fails after the switch, traffic goes straight back to the old colour.

.EXAMPLE
  .\scripts\release.ps1 -ApiImage ghcr.io/me/payments-api:1.0.0-a1b2c3d -WebImage ghcr.io/me/payments-web:1.0.0-a1b2c3d -Version 1.0.0-a1b2c3d
#>
param(
    [Parameter(Mandatory = $true)][string]$ApiImage,
    [Parameter(Mandatory = $true)][string]$WebImage,
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Namespace = 'nilesh-p',
    [int]$Replicas = 2,
    [int]$TestPayments = 5,
    [int]$RolloutTimeoutSeconds = 150
)

. "$PSScriptRoot\lib.ps1"
$script:Namespace = $Namespace
$started = Get-Date
Test-KubectlPresent

Write-Host "Release $Version into namespace $Namespace" -ForegroundColor White
Write-Info "payments-api image: $ApiImage"
Write-Info "web image:          $WebImage"

# ---------------------------------------------------------------- 1. base
Write-Step '1/6  Base resources: config, Redis, customer traffic, disruption budgets'
$baseDir = Join-Path (Join-Path $script:KitRoot 'k8s') 'base'
Invoke-KubeOrDie -KubeArgs @('apply', '-f', $baseDir) -What 'apply k8s/base' | ForEach-Object { $_.Text -split "`n" } | ForEach-Object { Write-Info $_ }
foreach ($d in @('redis', 'customer-traffic')) {
    if (-not (Wait-Rollout -Deployment $d -TimeoutSeconds $RolloutTimeoutSeconds)) {
        Write-Fail "$d is not ready"
        Show-Diagnostics -Selector "app=$d"
        exit 1
    }
}
Write-Ok 'Base resources ready'

# ---------------------------------------------------------------- 2. web
Write-Step "2/6  web: rolling update to $Version"
$hadWeb = $null -ne (Get-DeploymentInfo -Name 'web')
Set-Yaml -Yaml (Get-Rendered -Template 'web.yaml' -Values @{ WEB_IMAGE = $WebImage }) -What 'web'
if (-not (Wait-Rollout -Deployment 'web' -TimeoutSeconds $RolloutTimeoutSeconds)) {
    Write-Fail 'web did not become ready'
    Show-Diagnostics -Selector 'app=web'
    if ($hadWeb) {
        Write-Warn2 'Undoing web to its previous version (kubectl rollout undo)'
        Invoke-Kube -KubeArgs @('rollout', 'undo', 'deployment/web') | Out-Null
        Wait-Rollout -Deployment 'web' -TimeoutSeconds $RolloutTimeoutSeconds | Out-Null
    }
    exit 1
}
Write-Ok 'web is running the new version with zero downtime'

# ---------------------------------------------------------------- 3. idle colour
$live = Get-LiveColor
if ($live) { $idle = Get-OtherColor $live } else { $idle = 'blue' }
$liveInfo = $null
if ($live) { $liveInfo = Get-DeploymentInfo -Name "payments-api-$live" }
$liveVersion = ''
if ($liveInfo) { $liveVersion = $liveInfo.Version }

Write-Step "3/6  payments-api: put $Version on the IDLE colour ($idle)"
if ($live) {
    Write-Info "Live colour now: $live (version $liveVersion). Customers stay there during the tests."
} else {
    Write-Info 'First release: nothing is live yet, starting with blue.'
}
$deployYaml = Get-Rendered -Template 'payments-api-deployment.yaml' -Values @{
    COLOR = $idle; API_IMAGE = $ApiImage; VERSION = $Version; REPLICAS = $Replicas
    DEPLOYED_AT = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
Set-Yaml -Yaml $deployYaml -What "payments-api-$idle"

Write-Info "Gate 1: all $Replicas Pods of payments-api-$idle start and pass their readiness probe"
if (-not (Wait-Rollout -Deployment "payments-api-$idle" -TimeoutSeconds $RolloutTimeoutSeconds)) {
    Write-Fail "Gate 1 failed: payments-api-$idle never became ready. Customers were NOT affected (still on '$live')."
    Set-ColorStatus -Color $idle -Status 'failed'
    Show-Diagnostics -Selector "app=payments-api,color=$idle"
    exit 1
}
Write-Ok 'Gate 1 passed: Pods ready'

# ---------------------------------------------------------------- 4. test idle colour privately
Write-Step "4/6  Test the new version privately through payments-api-preview"
Set-ApiService -Name 'payments-api-preview' -Color $idle -Version $Version -PreviousColor $live -PreviousVersion $liveVersion
Start-Sleep -Seconds 2

Write-Info 'Gate 2: health check through the preview Service'
$h = Invoke-InCluster -Url 'http://payments-api-preview:8080/health/ready'
if (-not ($h.Ok -and $h.Json.status -eq 'ready' -and $h.Json.version -eq $Version)) {
    Write-Fail "Gate 2 failed: preview health check said: $($h.Text)"
    Write-Fail "Customers were NOT affected (still on '$live')."
    Set-ColorStatus -Color $idle -Status 'failed'
    Show-Diagnostics -Selector "app=payments-api,color=$idle"
    exit 1
}
Write-Ok "Gate 2 passed: $($h.Json.version) is ready"

Write-Info "Gate 3: $TestPayments test payments, each must be approved by $Version in under 2 seconds"
if (-not (Test-Payments -Url 'http://payments-api-preview:8080/pay' -ExpectedVersion $Version -Count $TestPayments -TimeoutSeconds 2 -Label 'preview')) {
    Write-Fail "Gate 3 failed: the new version cannot take payments. Release stopped before any customer saw it."
    Write-Fail "Customers stay on '$live'. The failed version is left on '$idle' so you can investigate."
    Set-ColorStatus -Color $idle -Status 'failed'
    Show-Diagnostics -Selector "app=payments-api,color=$idle"
    exit 1
}
Write-Ok 'Gate 3 passed: test payments approved'

# ---------------------------------------------------------------- 5. switch
Write-Step "5/6  Switch customers from '$live' to '$idle' (one label change on Service payments-api)"
Set-ApiService -Name 'payments-api' -Color $idle -Version $Version -PreviousColor $live -PreviousVersion $liveVersion
$switchedAt = Get-Date
Write-Ok "Service payments-api now selects color=$idle"
if ($live) {
    Set-ApiService -Name 'payments-api-preview' -Color $live -Version $liveVersion -PreviousColor $idle -PreviousVersion $Version
}
Start-Sleep -Seconds 3

# ---------------------------------------------------------------- 6. check real customer path
Write-Step '6/6  Gate 4: check the real customer path (customer -> web -> payments-api -> Redis)'
if (-not (Test-Payments -Url 'http://web/api/pay' -ExpectedVersion $Version -Count $TestPayments -TimeoutSeconds 3 -Label 'customer path')) {
    if ($live) {
        Write-Fail "Gate 4 failed after the switch. AUTOMATIC ROLLBACK to '$live'."
        Set-ApiService -Name 'payments-api' -Color $live -Version $liveVersion -PreviousColor $idle -PreviousVersion $Version
        Set-ApiService -Name 'payments-api-preview' -Color $idle -Version $Version -PreviousColor $live -PreviousVersion $liveVersion
        Set-ColorStatus -Color $idle -Status 'failed'
        Set-ColorStatus -Color $live -Status 'live'
        $secs = [int]((Get-Date) - $switchedAt).TotalSeconds
        Write-Fail "Customers are back on '$live' ($liveVersion). Bad version was live for about $secs seconds."
    } else {
        Write-Fail 'Gate 4 failed on the first release; there is no older version to go back to.'
    }
    Show-Diagnostics -Selector 'app in (web,payments-api)'
    exit 1
}
Write-Ok 'Gate 4 passed: customers are being served by the new version'
Set-ColorStatus -Color $idle -Status 'live'
if ($live) { Set-ColorStatus -Color $live -Status 'standby' }

$took = [int]((Get-Date) - $started).TotalSeconds
Write-Host ''
Write-Host "RELEASE OK: $Version is live on '$idle' (took $took s)." -ForegroundColor Green
if ($live) {
    Write-Host "The old version $liveVersion keeps running on '$live' for instant rollback:" -ForegroundColor Green
    Write-Host '    .\scripts\rollback.ps1      (or run the "rollback" workflow in GitHub Actions)' -ForegroundColor Green
}
if ($script:InGitHub -and $env:GITHUB_STEP_SUMMARY) {
    $summary = @(
        "### Release $Version: OK",
        '',
        '| Item | Value |',
        '| --- | --- |',
        "| Live colour | $idle |",
        "| Previous colour (kept for rollback) | $live |",
        "| payments-api image | ``$ApiImage`` |",
        "| web image | ``$WebImage`` |",
        "| Time taken | $took s |"
    ) -join "`n"
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $summary
}
exit 0
