<#
.SYNOPSIS  Delete the troubleshooting drill objects (label kit=checkride-drill).
  The app itself is managed by Argo CD: to remove it, delete the Argo CD Application
  (kubectl delete -f argocd/application.yaml). Deleting app objects by hand only makes
  Argo CD recreate them (self-heal).
#>
param([string]$Namespace = 'nilesh-p')

. "$PSScriptRoot\lib.ps1"
$script:Namespace = $Namespace
Test-KubectlPresent
Write-Step "Deleting drill objects in $Namespace"
$r = Invoke-Kube -KubeArgs @('delete', 'deployments,services', '-l', 'kit=checkride-drill', '--ignore-not-found')
Write-Host $r.Text
Write-Ok 'Done.'
