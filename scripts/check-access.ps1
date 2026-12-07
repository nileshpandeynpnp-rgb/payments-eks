<#
.SYNOPSIS  Run this FIRST. Checks kubectl can reach the cluster and that your role may do everything the kit needs.
#>
param([string]$Namespace = 'nilesh-p')

. "$PSScriptRoot\lib.ps1"
$script:Namespace = $Namespace
Test-KubectlPresent

Write-Step 'Who am I, and can I reach the cluster?'
$ctx = (Invoke-Kube -KubeArgs @('config', 'current-context')).Text
Write-Info "kubectl context: $ctx"
if ($env:KUBECONFIG) { Write-Info "KUBECONFIG: $env:KUBECONFIG" }
$v = Invoke-Kube -KubeArgs @('get', 'pods')
if (-not $v.Ok) {
    Write-Fail 'Cannot talk to the cluster in this namespace:'
    Write-Host $v.Text
    Write-Info 'Typical causes: wrong KUBECONFIG, expired AWS login, or your network IP is not on the cluster allow-list.'
    exit 1
}
Write-Ok "Cluster reachable, namespace $Namespace readable"

Write-Step 'Permissions the kit needs (kubectl auth can-i)'
$checks = @(
    @('create', 'deployments.apps'), @('patch', 'deployments.apps'), @('create', 'services'), @('patch', 'services'),
    @('create', 'configmaps'), @('create', 'poddisruptionbudgets.policy'), @('create', 'pods/exec'),
    @('get', 'pods/log'), @('list', 'events'), @('delete', 'deployments.apps')
)
$bad = 0
foreach ($c in $checks) {
    $r = Invoke-Kube -KubeArgs @('auth', 'can-i', $c[0], $c[1])
    $answer = ($r.Text -split "`n" | Select-Object -Last 1).Trim()
    if ($answer -eq 'yes') { Write-Ok ("{0} {1}" -f $c[0], $c[1]) }
    else { Write-Fail ("{0} {1}: {2}" -f $c[0], $c[1], $answer); $bad++ }
}
Write-Step 'Optional'
$sec = Invoke-Kube -KubeArgs @('auth', 'can-i', 'create', 'secrets')
Write-Info "create secrets (only needed if your images stay private): $(($sec.Text -split "`n" | Select-Object -Last 1).Trim())"
$nodes = Invoke-Kube -KubeArgs @('auth', 'can-i', 'list', 'nodes')
Write-Info "list nodes (cluster-wide, not needed): $(($nodes.Text -split "`n" | Select-Object -Last 1).Trim())"

if ($bad -gt 0) {
    Write-Fail "$bad permission(s) missing. Ask the Infra team for them before the checkride."
    exit 1
}
Write-Host ''
Write-Host 'ALL GOOD: you can run the release.' -ForegroundColor Green
