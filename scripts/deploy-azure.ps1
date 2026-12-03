<#
.SYNOPSIS
  Deploys the NovaCorp ERP platform to Azure in phases (PowerShell 5.1 compatible).

.DESCRIPTION
  1. Resource group
  2. Secrets generated once, stored OUTSIDE the repo ($HOME\.novacorp\<rg>.secrets.json)
  3. Bicep phase 1: network, Key Vault, ACR, Postgres, Container Apps env, Redis, Kafka, db-init job
  4. Run db-init job (creates the 7 roles and databases)
  5. az acr build for the 9 images
  6. Bicep phase 2: the 9 container apps
  7. Smoke test

  Run from the ROOT of the cloned challenge repo, with this kit copied in (infra/, scripts/).
  The signed-in user needs Owner (or Contributor + User Access Administrator) on the subscription/RG,
  because the template creates role assignments.

.EXAMPLE
  .\scripts\deploy-azure.ps1 -ResourceGroup rg-novacorp-dev -Location southeastasia
  .\scripts\deploy-azure.ps1 -ResourceGroup rg-novacorp-prod -Location southeastasia -Environment prod -EnableFrontDoor
#>
param(
  [Parameter(Mandatory = $true)][string]$ResourceGroup,
  [Parameter(Mandatory = $true)][string]$Location,
  [ValidateSet('dev', 'prod')][string]$Environment = 'dev',
  [string]$RepoRoot = (Get-Location).Path,
  [string]$ImageTag = '',
  [switch]$EnableFrontDoor,
  [switch]$SkipBuild,
  [switch]$PlatformOnly
)

$ErrorActionPreference = 'Stop'

function Step($msg) { Write-Host ""; Write-Host "==> $msg" -ForegroundColor Cyan }
function Check($what) { if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" } }

function New-Secret([int]$len = 32) {
  $chars = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'.ToCharArray()
  $bytes = New-Object byte[] $len
  $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
  $rng.GetBytes($bytes)
  $out = New-Object System.Text.StringBuilder
  foreach ($b in $bytes) { [void]$out.Append($chars[$b % $chars.Length]) }
  $out.ToString()
}

$bicep = Join-Path $RepoRoot 'infra\azure\main.bicep'
$paramFile = Join-Path $RepoRoot ("infra\azure\main.{0}.parameters.json" -f $Environment)
if (-not (Test-Path $bicep)) { throw "Not found: $bicep. Run from the repo root after copying the kit in." }
if ($ImageTag -eq '') { $ImageTag = (Get-Date -Format 'yyyyMMddHHmmss') }

Step 'Checking Azure login'
$acct = az account show --query "{name:name,id:id}" -o json | ConvertFrom-Json
Check 'az account show'
Write-Host ("Subscription: {0} ({1})" -f $acct.name, $acct.id)

Step 'Registering resource providers (safe to repeat)'
foreach ($p in 'Microsoft.App', 'Microsoft.ContainerRegistry', 'Microsoft.KeyVault', 'Microsoft.DBforPostgreSQL',
  'Microsoft.OperationalInsights', 'Microsoft.Insights', 'Microsoft.Network', 'Microsoft.Storage', 'Microsoft.Cdn', 'Microsoft.ManagedIdentity') {
  az provider register --namespace $p --only-show-errors | Out-Null
}

Step "Resource group $ResourceGroup"
az group create --name $ResourceGroup --location $Location --tags project=novacorp -o none
Check 'az group create'

Step 'Loading or generating secrets (outside the repo)'
$secretDir = Join-Path $HOME '.novacorp'
if (-not (Test-Path $secretDir)) { New-Item -ItemType Directory -Path $secretDir | Out-Null }
$secretFile = Join-Path $secretDir ("{0}.secrets.json" -f $ResourceGroup)
if (Test-Path $secretFile) {
  $sec = Get-Content $secretFile -Raw | ConvertFrom-Json
  Write-Host "Reusing $secretFile"
} else {
  $sp = [ordered]@{}
  foreach ($k in 'identity', 'inventory', 'sales', 'master_data', 'reporting', 'procurement', 'finance') { $sp[$k] = New-Secret 28 }
  $sec = [pscustomobject]@{
    pgAdminPassword  = New-Secret 32
    jwtSecret        = New-Secret 64
    servicePasswords = [pscustomobject]$sp
  }
  $sec | ConvertTo-Json -Depth 5 | Set-Content -Path $secretFile -Encoding UTF8
  Write-Host "Generated and saved to $secretFile (keep it private, never commit it)"
}

function Invoke-Phase([bool]$deployApps) {
  $tmp = Join-Path $env:TEMP ("novacorp-secure-{0}.json" -f ([guid]::NewGuid().ToString('N')))
  $doc = @{
    '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
    contentVersion = '1.0.0.0'
    parameters     = @{
      pgAdminPassword  = @{ value = $sec.pgAdminPassword }
      jwtSecret        = @{ value = $sec.jwtSecret }
      servicePasswords = @{ value = $sec.servicePasswords }
      deployApps       = @{ value = $deployApps }
      imageTag         = @{ value = $ImageTag }
      enableFrontDoor  = @{ value = [bool]$EnableFrontDoor }
    }
  }
  if ($deployApps -and $script:PublicUrl) { $doc.parameters['publicBaseUrlOverride'] = @{ value = $script:PublicUrl } }
  try {
    $doc | ConvertTo-Json -Depth 8 | Set-Content -Path $tmp -Encoding UTF8
    $name = if ($deployApps) { 'novacorp-apps' } else { 'novacorp-platform' }
    az deployment group create --resource-group $ResourceGroup --name $name `
      --template-file $bicep --parameters "@$paramFile" "@$tmp" -o none
    Check "Bicep deployment ($name)"
  } finally {
    if (Test-Path $tmp) { Remove-Item $tmp -Force }
  }
}

$script:PublicUrl = ''

Step 'Phase 1: platform (this takes 10-20 minutes, Postgres is the slow part)'
Invoke-Phase $false
$out = az deployment group show -g $ResourceGroup -n novacorp-platform --query properties.outputs -o json | ConvertFrom-Json
Check 'read outputs'
$acrName = $out.acrName.value
$acrServer = $out.acrLoginServer.value
Write-Host "ACR: $acrServer"

Step 'Creating the 7 databases and roles (db-init job)'
$exec = az containerapp job start -g $ResourceGroup -n job-db-init --query name -o tsv
Check 'job start'
Write-Host "Execution: $exec"
$status = ''
for ($i = 0; $i -lt 60; $i++) {
  Start-Sleep -Seconds 10
  $status = az containerapp job execution show -g $ResourceGroup -n job-db-init --job-execution-name $exec --query properties.status -o tsv
  Write-Host "  status: $status"
  if ($status -in 'Succeeded', 'Failed', 'Stopped') { break }
}
if ($status -ne 'Succeeded') {
  throw "db-init job ended as '$status'. See: az containerapp job logs show -g $ResourceGroup -n job-db-init --execution $exec --container db-init"
}

if (-not $SkipBuild) {
  Step "Building images in ACR with tag $ImageTag"
  $builds = @(
    @{ n = 'api-gateway'; c = 'services\api-gateway' },
    @{ n = 'identity-service'; c = 'services\identity-service' },
    @{ n = 'inventory-service'; c = 'services\inventory-service' },
    @{ n = 'sales-service'; c = 'services\sales-service' },
    @{ n = 'master-data-service'; c = 'services\master-data-service' },
    @{ n = 'reporting-service'; c = 'services\reporting-service' },
    @{ n = 'procurement-service'; c = 'services\procurement-service' },
    @{ n = 'finance-service'; c = 'services\finance-service' },
    @{ n = 'frontend'; c = 'frontend' }
  )
  foreach ($b in $builds) {
    Write-Host "  building $($b.n)"
    az acr build --registry $acrName --image ("{0}:{1}" -f $b.n, $ImageTag) (Join-Path $RepoRoot $b.c) --no-logs -o none
    Check "acr build $($b.n)"
  }
}

if ($PlatformOnly) { Write-Host 'PlatformOnly set, stopping before apps.'; return }

if ($EnableFrontDoor) {
  Step 'Front Door needs the apps first; deploying apps, then Front Door'
}
Step 'Phase 2: container apps'
Invoke-Phase $true
$out = az deployment group show -g $ResourceGroup -n novacorp-apps --query properties.outputs -o json | ConvertFrom-Json

if ($EnableFrontDoor -and $out.frontDoorHost.value) {
  $script:PublicUrl = 'https://' + $out.frontDoorHost.value
  Step "Re-deploying apps with the Front Door URL for CORS and API_BASE_URL: $script:PublicUrl"
  Invoke-Phase $true
  $out = az deployment group show -g $ResourceGroup -n novacorp-apps --query properties.outputs -o json | ConvertFrom-Json
}

Step 'Smoke test'
$gw = $out.gatewayUrl.value
$fe = $out.frontendUrl.value
if ($EnableFrontDoor -and $out.frontDoorHost.value) { $fe = 'https://' + $out.frontDoorHost.value }
$ok = $false
for ($i = 0; $i -lt 20; $i++) {
  try {
    $r = Invoke-WebRequest -Uri "$gw/actuator/health" -UseBasicParsing -TimeoutSec 15
    Write-Host ("  gateway /actuator/health -> {0}" -f $r.StatusCode)
    if ($r.StatusCode -eq 200) { $ok = $true; break }
  } catch { Write-Host "  waiting for gateway..." }
  Start-Sleep -Seconds 15
}
try { $r = Invoke-WebRequest -Uri $fe -UseBasicParsing -TimeoutSec 15; Write-Host ("  frontend -> {0}" -f $r.StatusCode) } catch { Write-Host "  frontend not reachable yet" }

Write-Host ""
Write-Host "Gateway : $gw"
Write-Host "Frontend: $fe"
Write-Host "Key Vault: $($out.keyVaultName.value)  ACR: $acrName"
if (-not $ok) { Write-Warning 'Gateway did not return 200 yet. Check: az containerapp logs show -g <rg> -n api-gateway --follow' }
