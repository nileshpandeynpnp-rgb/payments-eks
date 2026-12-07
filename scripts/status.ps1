<#
.SYNOPSIS  One screen that shows what is live: colours, versions, Pods, Services and the last customer payments.
#>
param([string]$Namespace = 'nilesh-p')

. "$PSScriptRoot\lib.ps1"
$script:Namespace = $Namespace
Test-KubectlPresent

$svc = Get-LiveServiceInfo
Write-Step "payments-api colours in $Namespace"
if ($svc) {
    Write-Info "LIVE colour: $($svc.Color)  version $($svc.Version)  (switched at $($svc.SwitchedAt) UTC)"
    Write-Info "Previous:    $($svc.PreviousColor)  version $($svc.PreviousVersion)"
} else {
    Write-Info 'Nothing released yet.'
}
foreach ($c in @('blue', 'green')) {
    $i = Get-DeploymentInfo -Name "payments-api-$c"
    if ($i) {
        $mark = ''
        if ($svc -and $svc.Color -eq $c) { $mark = '  <-- customers' }
        Write-Info ("{0,-6} {1,-22} ready {2}/{3}  status {4,-8} {5}{6}" -f $c, $i.Version, $i.Ready, $i.Desired, $i.Status, $i.Image, $mark)
    } else {
        Write-Info ("{0,-6} (not created)" -f $c)
    }
}

Write-Step 'Deployments'
Write-Host (Invoke-Kube -KubeArgs @('get', 'deployments', '-l', 'kit=checkride', '-o', 'wide')).Text
Write-Step 'Pods'
Write-Host (Invoke-Kube -KubeArgs @('get', 'pods', '-l', 'kit=checkride', '-L', 'color', '-o', 'wide')).Text
Write-Step 'Services and the Pod IPs behind them (endpoints)'
Write-Host (Invoke-Kube -KubeArgs @('get', 'services', '-l', 'kit=checkride', '-o', 'wide')).Text
Write-Host (Invoke-Kube -KubeArgs @('get', 'endpoints', 'web', 'payments-api', 'payments-api-preview', 'redis', '--ignore-not-found')).Text
Write-Step 'Last 8 customer payments (kubectl logs deploy/customer-traffic)'
Write-Host (Invoke-Kube -KubeArgs @('logs', 'deploy/customer-traffic', '--tail=8')).Text
