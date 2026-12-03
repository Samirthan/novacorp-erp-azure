<#
.SYNOPSIS  Deletes the whole resource group (stops all cost). Asks for confirmation.
.NOTE      A Key Vault with purge protection stays reserved for 90 days; use kvPurgeProtection=false in dev.
#>
param([Parameter(Mandatory = $true)][string]$ResourceGroup)
$ans = Read-Host "Delete resource group '$ResourceGroup' and EVERYTHING in it? Type the group name to confirm"
if ($ans -ne $ResourceGroup) { Write-Host 'Cancelled.'; return }
az group delete --name $ResourceGroup --yes --no-wait
Write-Host 'Deletion started (runs in the background). Check: az group exists -n' $ResourceGroup
