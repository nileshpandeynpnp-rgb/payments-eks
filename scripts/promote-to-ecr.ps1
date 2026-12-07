<#
.SYNOPSIS
  OPTIONAL. Only used when the repository variable REGISTRY is set to "ecr".
  Copies the tested images from GitHub's registry into your Amazon ECR repository,
  so the cluster pulls from ECR. Runs on your laptop runner, using your AWS login.
  Writes api_image and web_image to the GitHub step outputs.
#>
param(
    [Parameter(Mandatory = $true)][string]$ApiSource,
    [Parameter(Mandatory = $true)][string]$WebSource,
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][string]$EcrRepository,   # e.g. 123456789012.dkr.ecr.ap-south-1.amazonaws.com/nilesh-p/payments
    [string]$Region = 'ap-south-1'
)
$ErrorActionPreference = 'Stop'
$registry = $EcrRepository.Split('/')[0]

function Invoke-Native([string]$What, [scriptblock]$Block) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $Block 2>&1 | ForEach-Object { Write-Host "    $_" } } finally { $ErrorActionPreference = $old }
    if ($LASTEXITCODE -ne 0) { Write-Host "::error::$What failed"; exit 1 }
}

Write-Host "==> Log in to $registry"
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
$password = aws ecr get-login-password --region $Region
$ErrorActionPreference = $old
if ($LASTEXITCODE -ne 0 -or -not $password) { Write-Host '::error::aws ecr get-login-password failed (no ECR permission?)'; exit 1 }
Invoke-Native 'docker login' { $password | docker login --username AWS --password-stdin $registry }

$apiTarget = "${EcrRepository}:api-$Version"
$webTarget = "${EcrRepository}:web-$Version"
foreach ($pair in @(@($ApiSource, $apiTarget), @($WebSource, $webTarget))) {
    Write-Host "==> $($pair[0])  ->  $($pair[1])"
    Invoke-Native 'docker pull' { docker pull $pair[0] }
    Invoke-Native 'docker tag' { docker tag $pair[0] $pair[1] }
    Invoke-Native 'docker push' { docker push $pair[1] }
}
if ($env:GITHUB_OUTPUT) {
    Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "api_image=$apiTarget"
    Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "web_image=$webTarget"
}
Write-Host "Promoted to ECR: $apiTarget and $webTarget"
