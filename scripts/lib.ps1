# Shared helpers for the release scripts. Works in Windows PowerShell 5.1 and PowerShell 7.
# Dot-source it:  . "$PSScriptRoot\lib.ps1"

$ErrorActionPreference = 'Stop'
$OutputEncoding = New-Object System.Text.UTF8Encoding $false
$script:KitRoot = Split-Path -Parent $PSScriptRoot
$script:InGitHub = [bool]$env:GITHUB_ACTIONS

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "==> $Text" -ForegroundColor Cyan
}
function Write-Ok([string]$Text)   { Write-Host "    [OK]   $Text" -ForegroundColor Green }
function Write-Info([string]$Text) { Write-Host "    $Text" }
function Write-Warn2([string]$Text) {
    Write-Host "    [WARN] $Text" -ForegroundColor Yellow
    if ($script:InGitHub) { Write-Host "::warning::$Text" }
}
function Write-Fail([string]$Text) {
    Write-Host "    [FAIL] $Text" -ForegroundColor Red
    if ($script:InGitHub) { Write-Host "::error::$Text" }
}

# Run kubectl in the namespace and capture everything it prints.
# Returns an object with .Code (exit code), .Text (all output as one string), .Ok (true if exit code 0).
# stderr is captured too, and never stops the script by itself (kubectl prints warnings there).
function Invoke-Kube {
    param(
        [Parameter(Mandatory)][string[]]$KubeArgs,
        [string]$InputText
    )
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $allArgs = @('-n', $script:Namespace) + $KubeArgs
        if ($PSBoundParameters.ContainsKey('InputText')) {
            $lines = $InputText | & kubectl @allArgs 2>&1
        } else {
            $lines = & kubectl @allArgs 2>&1
        }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }
    $text = (@($lines) | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{ Code = $code; Ok = ($code -eq 0); Text = $text.Trim() }
}

# Same as Invoke-Kube but stops the script with a clear message if kubectl fails.
function Invoke-KubeOrDie {
    param([Parameter(Mandatory)][string[]]$KubeArgs, [string]$InputText, [string]$What = 'kubectl')
    if ($PSBoundParameters.ContainsKey('InputText')) { $r = Invoke-Kube -KubeArgs $KubeArgs -InputText $InputText }
    else { $r = Invoke-Kube -KubeArgs $KubeArgs }
    if (-not $r.Ok) {
        Write-Fail "$What failed (exit $($r.Code))"
        Write-Host $r.Text
        exit 1
    }
    return $r
}

# (Old runner-based release helper, kept for reference; Argo CD now applies deploy/.)
function Get-Rendered {
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][hashtable]$Values)
    $path = Join-Path (Join-Path (Join-Path $script:KitRoot 'k8s') 'templates') $Template
    $text = Get-Content -LiteralPath $path -Raw
    foreach ($key in $Values.Keys) {
        $text = $text.Replace("__${key}__", [string]$Values[$key])
    }
    if ($text -match '__[A-Z_]+__') { throw "Template $Template still has an unfilled placeholder: $($Matches[0])" }
    return $text
}

function Set-Yaml([string]$Yaml, [string]$What) {
    $r = Invoke-KubeOrDie -KubeArgs @('apply', '-f', '-') -InputText $Yaml -What "apply $What"
    foreach ($line in ($r.Text -split "`n")) { if ($line.Trim()) { Write-Info $line.Trim() } }
}

function Get-OtherColor([string]$Color) {
    if ($Color -eq 'blue') { return 'green' }
    return 'blue'
}

# Which colour is live? Empty string if nothing has been released yet.
function Get-LiveColor {
    $r = Invoke-Kube -KubeArgs @('get', 'service', 'payments-api', '--ignore-not-found', '-o', 'jsonpath={.spec.selector.color}')
    if (-not $r.Ok) { Write-Fail "Could not read Service payments-api"; Write-Host $r.Text; exit 1 }
    # Keep only a real colour word, in case kubectl also printed a warning line.
    $color = $r.Text -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -in @('blue', 'green') } | Select-Object -Last 1
    if ($color) { return [string]$color }
    return ''
}

# kubectl can print warning lines before JSON; keep the JSON part only.
function ConvertFrom-KubeJson([string]$Text) {
    if (-not $Text) { return $null }
    $start = $Text.IndexOf('{')
    $end = $Text.LastIndexOf('}')
    if ($start -lt 0 -or $end -le $start) { return $null }
    try { return ($Text.Substring($start, $end - $start + 1) | ConvertFrom-Json) } catch { return $null }
}

function Get-DeploymentInfo([string]$Name) {
    $r = Invoke-Kube -KubeArgs @('get', 'deployment', $Name, '--ignore-not-found', '-o', 'json')
    if (-not $r.Ok -or -not $r.Text) { return $null }
    $d = ConvertFrom-KubeJson $r.Text
    if ($null -eq $d) { return $null }
    $ready = 0
    if ($d.status.readyReplicas) { $ready = [int]$d.status.readyReplicas }
    $version = ''
    $status = ''
    if ($d.metadata.annotations) {
        if ($d.metadata.annotations.'release/version') { $version = $d.metadata.annotations.'release/version' }
        if ($d.metadata.annotations.'release/status') { $status = $d.metadata.annotations.'release/status' }
    }
    return [pscustomobject]@{
        Name     = $Name
        Image    = $d.spec.template.spec.containers[0].image
        Desired  = [int]$d.spec.replicas
        Ready    = $ready
        Version  = $version
        Status   = $status
    }
}

# Point one of the two payments-api Services at a colour.
function Set-ApiService {
    param([string]$Name, [string]$Color, [string]$Version, [string]$PreviousColor, [string]$PreviousVersion)
    $yaml = Get-Rendered -Template 'payments-api-service.yaml' -Values @{
        NAME = $Name; COLOR = $Color; VERSION = $Version
        PREVIOUS_COLOR = $PreviousColor; PREVIOUS_VERSION = $PreviousVersion
        SWITCHED_AT = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    Set-Yaml -Yaml $yaml -What "Service $Name"
}

# Run an HTTP call from INSIDE the cluster, from the customer-traffic Pod (busybox wget).
# Returns .Ok, .Json (parsed body or $null), .Text, .Ms (time taken).
function Invoke-InCluster {
    param([Parameter(Mandatory)][string]$Url, [string]$PostData, [int]$TimeoutSeconds = 3)
    $wget = @('exec', 'deploy/customer-traffic', '-c', 'traffic', '--', 'wget', '-q', '-O', '-', '-T', "$TimeoutSeconds")
    if ($PostData) { $wget += @('--post-data', $PostData) }
    $wget += $Url
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Kube -KubeArgs $wget
    $sw.Stop()
    $json = $null
    if ($r.Ok) { $json = ConvertFrom-KubeJson $r.Text }
    return [pscustomobject]@{ Ok = ($r.Ok -and $null -ne $json); Json = $json; Text = $r.Text; Ms = [int]$sw.ElapsedMilliseconds }
}

# Send N test payments to a URL. Every one must be approved by the expected version within the time limit.
function Test-Payments {
    param([string]$Url, [string]$ExpectedVersion, [int]$Count = 5, [int]$TimeoutSeconds = 2, [string]$Label)
    $passed = 0
    for ($i = 1; $i -le $Count; $i++) {
        $amount = 100 + $i
        $res = Invoke-InCluster -Url $Url -PostData "amount=$amount" -TimeoutSeconds $TimeoutSeconds
        if ($res.Ok -and $res.Json.status -eq 'approved' -and $res.Json.version -eq $ExpectedVersion) {
            $passed++
            Write-Ok ("{0} payment {1}/{2}: approved by {3} on {4} ({5} ms)" -f $Label, $i, $Count, $res.Json.version, $res.Json.pod, $res.Ms)
        } elseif ($res.Ok) {
            Write-Fail ("{0} payment {1}/{2}: status={3} version={4} (expected approved by {5})" -f $Label, $i, $Count, $res.Json.status, $res.Json.version, $ExpectedVersion)
        } else {
            $msg = ($res.Text -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | '
            Write-Fail ("{0} payment {1}/{2}: no good answer after {3} ms: {4}" -f $Label, $i, $Count, $res.Ms, $msg)
        }
    }
    return ($passed -eq $Count)
}

function Wait-Rollout([string]$Deployment, [int]$TimeoutSeconds = 150) {
    $r = Invoke-Kube -KubeArgs @('rollout', 'status', "deployment/$Deployment", "--timeout=${TimeoutSeconds}s")
    foreach ($line in ($r.Text -split "`n")) { if ($line.Trim()) { Write-Info $line.Trim() } }
    return $r.Ok
}

# Print what an engineer would look at first when something fails.
function Show-Diagnostics([string]$Selector) {
    Write-Host ''
    Write-Host '    --- Pods ---' -ForegroundColor Yellow
    Write-Host (Invoke-Kube -KubeArgs @('get', 'pods', '-l', $Selector, '-o', 'wide')).Text
    Write-Host '    --- Recent events (newest last) ---' -ForegroundColor Yellow
    $ev = Invoke-Kube -KubeArgs @('get', 'events', '--sort-by=.lastTimestamp')
    Write-Host ((($ev.Text -split "`n") | Select-Object -Last 12) -join "`n")
    Write-Host '    --- Last log lines ---' -ForegroundColor Yellow
    Write-Host (Invoke-Kube -KubeArgs @('logs', '-l', $Selector, '--tail=15', '--all-containers=true', '--prefix=true')).Text
}

function Test-KubectlPresent {
    if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
        Write-Fail 'kubectl is not on PATH for this shell.'
        exit 1
    }
}

# Mark a colour as live, standby or failed (shown by status.ps1, checked by rollback.ps1).
function Set-ColorStatus([string]$Color, [string]$Status) {
    Invoke-Kube -KubeArgs @('annotate', "deployment/payments-api-$Color", "release/status=$Status", '--overwrite') | Out-Null
}

# Read the annotations on Service payments-api (live colour, its version, the previous good one).
function Get-LiveServiceInfo {
    $r = Invoke-Kube -KubeArgs @('get', 'service', 'payments-api', '--ignore-not-found', '-o', 'json')
    $svc = ConvertFrom-KubeJson $r.Text
    if ($null -eq $svc) { return $null }
    $a = $svc.metadata.annotations
    return [pscustomobject]@{
        Color           = $svc.spec.selector.color
        Version         = $a.'release/version'
        PreviousColor   = $a.'release/previous-color'
        PreviousVersion = $a.'release/previous-version'
        SwitchedAt      = $a.'release/switched-at'
    }
}
