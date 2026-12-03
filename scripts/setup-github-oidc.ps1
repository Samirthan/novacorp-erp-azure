<#
.SYNOPSIS
  Lets GitHub Actions deploy to Azure with OIDC (no client secret stored anywhere).

.DESCRIPTION
  Creates an app registration + service principal, federated credentials for this repo,
  assigns Contributor + User Access Administrator on the resource group, and
  (if the gh CLI is signed in) stores the IDs as repository VARIABLES.
  With -SetSecrets it also pushes the platform secrets from the local secrets file to GitHub secrets.

.EXAMPLE
  .\scripts\setup-github-oidc.ps1 -ResourceGroup rg-novacorp-dev -Repo Gaginth/cloudspace-v2-final-challenge -SetSecrets
#>
param(
  [Parameter(Mandatory = $true)][string]$ResourceGroup,
  [Parameter(Mandatory = $true)][string]$Repo,
  [string]$AppName = 'novacorp-github-deploy',
  [string]$Branch = 'main',
  [switch]$SetSecrets
)
$ErrorActionPreference = 'Stop'
function Check($what) { if ($LASTEXITCODE -ne 0) { throw "$what failed" } }

$sub = az account show --query id -o tsv; Check 'az account show'
$tenant = az account show --query tenantId -o tsv
$rgId = az group show -n $ResourceGroup --query id -o tsv; Check 'resource group lookup (deploy once first)'

$appId = az ad app list --display-name $AppName --query "[0].appId" -o tsv
if (-not $appId) {
  $appId = az ad app create --display-name $AppName --query appId -o tsv; Check 'app create'
  az ad sp create --id $appId -o none; Check 'sp create'
}
Write-Host "Client ID: $appId"

function Add-Fed([string]$name, [string]$subject) {
  $existing = az ad app federated-credential list --id $appId --query "[?name=='$name'].name" -o tsv
  if ($existing) { return }
  $tmp = Join-Path $env:TEMP "fed-$name.json"
  @{ name = $name; issuer = 'https://token.actions.githubusercontent.com'; subject = $subject; audiences = @('api://AzureADTokenExchange') } |
    ConvertTo-Json | Set-Content -Path $tmp -Encoding UTF8
  az ad app federated-credential create --id $appId --parameters "@$tmp" -o none; Check "federated credential $name"
  Remove-Item $tmp -Force
}
Add-Fed 'github-main' ("repo:{0}:ref:refs/heads/{1}" -f $Repo, $Branch)
Add-Fed 'github-pr' ("repo:{0}:pull_request" -f $Repo)

foreach ($role in 'Contributor', 'User Access Administrator') {
  az role assignment create --assignee $appId --role $role --scope $rgId --only-show-errors -o none
}
Write-Host 'Roles assigned on the resource group.'

$gh = Get-Command gh -ErrorAction SilentlyContinue
if ($gh) {
  gh variable set AZURE_CLIENT_ID --body $appId --repo $Repo
  gh variable set AZURE_TENANT_ID --body $tenant --repo $Repo
  gh variable set AZURE_SUBSCRIPTION_ID --body $sub --repo $Repo
  gh variable set AZURE_RESOURCE_GROUP --body $ResourceGroup --repo $Repo
  $acr = az acr list -g $ResourceGroup --query "[0].name" -o tsv
  if ($acr) { gh variable set ACR_NAME --body $acr --repo $Repo }
  if ($SetSecrets) {
    $f = Join-Path (Join-Path $HOME '.novacorp') ("{0}.secrets.json" -f $ResourceGroup)
    if (-not (Test-Path $f)) { throw "Secrets file not found: $f (run deploy-azure.ps1 first)" }
    $s = Get-Content $f -Raw | ConvertFrom-Json
    $s.pgAdminPassword | gh secret set PG_ADMIN_PASSWORD --repo $Repo
    $s.jwtSecret | gh secret set JWT_SECRET --repo $Repo
    ($s.servicePasswords | ConvertTo-Json -Compress) | gh secret set SERVICE_PASSWORDS_JSON --repo $Repo
    Write-Host 'GitHub secrets set.'
  }
} else {
  Write-Host ''
  Write-Host 'gh CLI not found. Add these as repository VARIABLES (Settings > Secrets and variables > Actions > Variables):'
  Write-Host "  AZURE_CLIENT_ID       = $appId"
  Write-Host "  AZURE_TENANT_ID       = $tenant"
  Write-Host "  AZURE_SUBSCRIPTION_ID = $sub"
  Write-Host "  AZURE_RESOURCE_GROUP  = $ResourceGroup"
  Write-Host '  ACR_NAME              = (output of: az acr list -g <rg> --query [0].name -o tsv)'
}
