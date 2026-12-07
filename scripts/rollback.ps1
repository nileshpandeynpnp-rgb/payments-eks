<#
.SYNOPSIS
  Instant rollback of payments-api: point Service payments-api back at the other colour.
  No rebuild, no new Pods: the old version is already running, so this takes seconds.
  Refuses to switch if the other colour no longer holds the last good version
  (for example, a failed release replaced it). Use -Force to switch anyway.
#>
param(
    [string]$Namespace = 'nilesh-p',
    [switch]$Force
)

. "$PSScriptRoot\lib.ps1"
$script:Namespace = $Namespace
Test-KubectlPresent
$started = Get-Date

$svc = Get-LiveServiceInfo
if ($null -eq $svc -or -not $svc.Color) {
    Write-Fail 'Nothing is live yet (Service payments-api not found). Run a release first.'
    exit 1
}
$from = $svc.Color
$to = Get-OtherColor $from
$fromInfo = Get-DeploymentInfo -Name "payments-api-$from"
$toInfo = Get-DeploymentInfo -Name "payments-api-$to"

Write-Step "Rollback: move customers from '$from' to '$to'"
Write-Info "Live now:        $from  version $($svc.Version)"
if ($null -eq $toInfo) {
    Write-Fail "payments-api-$to does not exist, so there is nothing to roll back to."
    Write-Fail 'Fix forward instead: re-run the release pipeline for the last good commit.'
    exit 1
}
Write-Info "Rolling back to: $to  version $($toInfo.Version)  ($($toInfo.Ready)/$($toInfo.Desired) Pods ready, status '$($toInfo.Status)')"

if ($toInfo.Ready -lt 1) {
    Write-Fail "payments-api-$to has no ready Pods. Check: kubectl get pods -l color=$to -n $Namespace"
    exit 1
}
if (-not $Force) {
    if ($toInfo.Status -eq 'failed') {
        Write-Fail "payments-api-$to holds a FAILED release ($($toInfo.Version)), not a good version. Refusing."
        Write-Fail 'Fix forward instead: re-run the release pipeline for the last good commit. (Or use -Force.)'
        exit 1
    }
    if ($svc.PreviousVersion -and $toInfo.Version -ne $svc.PreviousVersion) {
        Write-Fail "payments-api-$to runs $($toInfo.Version), but the last good version was $($svc.PreviousVersion). Refusing."
        exit 1
    }
}

Set-ApiService -Name 'payments-api' -Color $to -Version $toInfo.Version -PreviousColor $from -PreviousVersion $svc.Version
Set-ApiService -Name 'payments-api-preview' -Color $from -Version $svc.Version -PreviousColor $to -PreviousVersion $toInfo.Version
Set-ColorStatus -Color $to -Status 'live'
Set-ColorStatus -Color $from -Status 'standby'
$switchSecs = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
Write-Ok "Service payments-api now selects color=$to ($switchSecs s after start)"

Start-Sleep -Seconds 2
Write-Step 'Check the customer path after rollback'
if (Test-Payments -Url 'http://web/api/pay' -ExpectedVersion $toInfo.Version -Count 3 -TimeoutSeconds 3 -Label 'customer path') {
    Write-Host ''
    Write-Host "ROLLBACK OK: customers are on $($toInfo.Version) ('$to'). The rolled-back version stays on '$from' for investigation." -ForegroundColor Green
    exit 0
}
Write-Fail 'Customers are switched, but test payments still fail. The problem is probably not the payments-api version (check web and redis).'
Show-Diagnostics -Selector 'app in (web,payments-api,redis)'
exit 1
