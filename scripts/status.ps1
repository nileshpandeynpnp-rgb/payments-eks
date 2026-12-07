<#
.SYNOPSIS  One screen that shows what is live: colours, versions, Pods, Services, the last release gate and the last customer payments.
#>
param([string]$Namespace = 'nilesh-p')

. "$PSScriptRoot\lib.ps1"
$script:Namespace = $Namespace
Test-KubectlPresent

$svc = Get-LiveServiceInfo
Write-Step "payments-api colours in $Namespace"
if ($svc) {
    Write-Info "LIVE colour: $($svc.Color)  version $($svc.Version)   (previous live version: $($svc.PreviousVersion))"
} else {
    Write-Info 'Service payments-api not found yet: has Argo CD synced the app?'
}
foreach ($c in @('blue', 'green')) {
    $i = Get-DeploymentInfo -Name "payments-api-$c"
    if ($i) {
        $mark = '  (idle: new versions land here)'
        if ($svc -and $svc.Color -eq $c) { $mark = '  <-- customers' }
        Write-Info ("{0,-6} ready {1}/{2}  {3}{4}" -f $c, $i.Ready, $i.Desired, $i.Image, $mark)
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
Write-Step 'Last release gate (kubectl logs job/release-smoke-test)'
Write-Host (Invoke-Kube -KubeArgs @('logs', 'job/release-smoke-test', '--tail=12')).Text
Write-Step 'Last 8 customer payments (kubectl logs deploy/customer-traffic)'
Write-Host (Invoke-Kube -KubeArgs @('logs', 'deploy/customer-traffic', '--tail=8')).Text
