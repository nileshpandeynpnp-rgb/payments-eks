<#
.SYNOPSIS  Delete everything the kit created in the namespace (all objects labelled kit=checkride or kit=checkride-drill).
#>
param([string]$Namespace = 'nilesh-p')

. "$PSScriptRoot\lib.ps1"
$script:Namespace = $Namespace
Test-KubectlPresent
Write-Step "Deleting kit objects in $Namespace"
foreach ($label in @('kit=checkride', 'kit=checkride-drill')) {
    $r = Invoke-Kube -KubeArgs @('delete', 'deployments,services,configmaps,poddisruptionbudgets', '-l', $label, '--ignore-not-found')
    Write-Host $r.Text
}
Write-Ok 'Done. kubectl get all should now show nothing from the kit.'
