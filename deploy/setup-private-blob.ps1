<#
.SYNOPSIS
  Closes an environment's image storage (dev stedsimages1008, test stedsimagestest1013) to the
  public internet, as net's. The names below are dev's; -Environment test uses config.test.ps1.

.DESCRIPTION
  Safe to re-run. From config.dev.ps1:
    1. snet-pe in vnet-eds-dev; the private DNS zone privatelink.blob.core.windows.net linked
       to vnet-eds-dev (the zone is shared with net).
    2. Upload and read path: private endpoint pe-stedsimages1008-blob, so func-eds-dev (VNet
       integration) reaches the account at a private IP.
    3. Download path: network security perimeter nsp-eds-dev with stedsimages1008 in Learning
       (transition) mode, an inbound rule for APIM's public IPs, access logs to log-eds-dev.
  -EnforcePerimeter (after testing) switches the association to Enforced and sets the
  account's public network access to SecuredByPerimeter: only APIM and the private endpoint
  reach it. Requests from anywhere else get 403, even with valid credentials, including the
  portal's blob browser and your own az commands.

.EXAMPLE
  .\deploy\setup-private-blob.ps1 -Environment test
.EXAMPLE
  .\deploy\setup-private-blob.ps1 -Environment test -EnforcePerimeter
#>
param([ValidateSet('dev', 'test')][string]$Environment = 'dev', [switch]$EnforcePerimeter, [switch]$Yes)
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$cfg = & (Join-Path $PSScriptRoot "config.$Environment.ps1")
$rg = $cfg.ResourceGroup
$loc = $cfg.Location
$net = $cfg.Network
$nsp = $cfg.Perimeter
$img = $cfg.FunctionApp.ImageStorage
$NspApi = '2024-10-01'
$nspPath = "$(Get-ResourceGroupPath $cfg)/providers/Microsoft.Network/networkSecurityPerimeters/$($nsp.Name)"
$storagePath = "$(Get-ResourceGroupPath $cfg)/providers/Microsoft.Storage/storageAccounts/$img"

Assert-AzureLogin $cfg

function Set-PerimeterAssociation([string]$Mode) {
    Invoke-Arm PUT "$nspPath/resourceAssociations/$($nsp.Association)?api-version=$NspApi" @{ properties = @{
        privateLinkResource = @{ id = $storagePath }
        profile             = @{ id = "$nspPath/profiles/$($nsp.Profile)" }
        accessMode          = $Mode } } | Out-Null
    for ($i = 0; $i -lt 30; $i++) {
        $state = (Invoke-Arm GET "$nspPath/resourceAssociations/$($nsp.Association)?api-version=$NspApi").properties.provisioningState
        if ($state -eq 'Succeeded') { Write-Note "$img is in $($nsp.Name) ($Mode)"; return }
        if ($state -eq 'Failed') { throw 'Perimeter association failed' }
        Start-Sleep -Seconds 5
    }
    throw 'Perimeter association did not finish'
}

if ($EnforcePerimeter) {
    $pe = @(Invoke-Az network private-endpoint list -g $rg --query '[].name' -o tsv)
    if ($pe -notcontains $net.PrivateEndpoint) { throw "No private endpoint $($net.PrivateEndpoint); run this script without -EnforcePerimeter first" }
    Confirm-Run "Switch $($nsp.Name) / $img to Enforced: only APIM ($($nsp.InboundRule)) and the private endpoint can reach it." -Yes:$Yes
    Write-Step "Enforce the perimeter on $img"
    Set-PerimeterAssociation 'Enforced'
    Invoke-Az storage account update -g $rg -n $img --public-network-access SecuredByPerimeter -o none
    Write-Note "$img public network access: SecuredByPerimeter"
    return
}

Confirm-Run @"
Close $($Environment.ToUpper())'s image storage $img (as net's):
  Network       $($net.VNet): $($net.PeSubnet.Name) $($net.PeSubnet.Prefix); DNS $($net.DnsZone) linked
  Upload path   private endpoint $($net.PrivateEndpoint)
  Download path perimeter $($nsp.Name) (Learning), inbound rule $($nsp.InboundRule) for APIM; logs $($nsp.LogWorkspace)
"@ -Yes:$Yes

# 1. Network -------------------------------------------------------------------
Write-Step "Network $($net.VNet)"
if (@(Invoke-Az network vnet subnet list -g $rg --vnet-name $net.VNet --query '[].name' -o tsv) -contains $net.PeSubnet.Name) {
    Write-Note "$($net.PeSubnet.Name) exists"
} else {
    Invoke-Az network vnet subnet create -g $rg --vnet-name $net.VNet -n $net.PeSubnet.Name `
        --address-prefixes $net.PeSubnet.Prefix -o none
    Write-Note "Created $($net.PeSubnet.Name)"
}
if (@(Invoke-Az network private-dns zone list -g $rg --query '[].name' -o tsv) -contains $net.DnsZone) {
    Write-Note "$($net.DnsZone) exists"
} else {
    Invoke-Az network private-dns zone create -g $rg -n $net.DnsZone -o none
    Write-Note "Created private DNS zone $($net.DnsZone)"
}
$link = "link-$($net.VNet)"
if (@(Invoke-Az network private-dns link vnet list -g $rg -z $net.DnsZone --query '[].name' -o tsv) -contains $link) {
    Write-Note "DNS link $link exists"
} else {
    Invoke-Az network private-dns link vnet create -g $rg -z $net.DnsZone -n $link -v $net.VNet -e false -o none
    Write-Note "Linked $($net.DnsZone) to $($net.VNet)"
}

# 2. Upload path: private endpoint ---------------------------------------------
Write-Step "Private endpoint $($net.PrivateEndpoint)"
if (@(Invoke-Az network private-endpoint list -g $rg --query '[].name' -o tsv) -contains $net.PrivateEndpoint) {
    Write-Note "$($net.PrivateEndpoint) exists"
} else {
    Invoke-Az network private-endpoint create -g $rg -n $net.PrivateEndpoint -l $loc --vnet-name $net.VNet `
        --subnet $net.PeSubnet.Name --private-connection-resource-id $storagePath --group-id blob `
        --connection-name "$($net.PrivateEndpoint)-conn" -o none
    Write-Note "Created $($net.PrivateEndpoint) ($img, blob)"
}
if (@(Invoke-Az network private-endpoint dns-zone-group list -g $rg --endpoint-name $net.PrivateEndpoint --query '[].name' -o tsv) -contains 'default') {
    Write-Note 'DNS zone group exists'
} else {
    Invoke-Az network private-endpoint dns-zone-group create -g $rg --endpoint-name $net.PrivateEndpoint -n default `
        --private-dns-zone $net.DnsZone --zone-name blob -o none
    Write-Note "$img.blob.core.windows.net resolves to the private endpoint inside $($net.VNet)"
}

# 3. Download path: network security perimeter ---------------------------------
Write-Step "Network security perimeter $($nsp.Name)"
Invoke-Arm PUT "${nspPath}?api-version=$NspApi" @{ location = $loc; properties = @{} } | Out-Null
Invoke-Arm PUT "$nspPath/profiles/$($nsp.Profile)?api-version=$NspApi" @{ location = $loc; properties = @{} } | Out-Null
$apimIps = @(Invoke-Az apim show -g $rg -n $cfg.Apim.Name --query 'publicIpAddresses' -o tsv | ForEach-Object { "$_/32" })
Invoke-Arm PUT "$nspPath/profiles/$($nsp.Profile)/accessRules/$($nsp.InboundRule)?api-version=$NspApi" @{ properties = @{
    direction = 'Inbound'; addressPrefixes = $apimIps } } | Out-Null
Write-Note "Inbound rule $($nsp.InboundRule): $($apimIps -join ', ') (APIM)"
$current = $null
try { $current = (Invoke-Arm GET "$nspPath/resourceAssociations/$($nsp.Association)?api-version=$NspApi").properties.accessMode } catch { }
if ($current) { Write-Note "$img already in the perimeter ($current)" } else { Set-PerimeterAssociation 'Learning' }

if (@(Invoke-Az monitor log-analytics workspace list -g $rg --query '[].name' -o tsv) -contains $nsp.LogWorkspace) {
    Write-Note "$($nsp.LogWorkspace) exists"
} else {
    Invoke-Az monitor log-analytics workspace create -g $rg -n $nsp.LogWorkspace -l $loc --retention-time 30 -o none
    Write-Note "Created $($nsp.LogWorkspace)"
}
$wsId = Get-AzValue monitor log-analytics workspace show -g $rg -n $nsp.LogWorkspace --query id -o tsv
Invoke-Arm PUT "$nspPath/providers/Microsoft.Insights/diagnosticSettings/nsp-logs?api-version=2021-05-01-preview" @{ properties = @{
    workspaceId = $wsId; logs = @(@{ categoryGroup = 'allLogs'; enabled = $true }) } } | Out-Null
Write-Note "Perimeter access logs -> $($nsp.LogWorkspace)"

Write-Step "$img has its private endpoint and perimeter (Learning). Test, then: .\deploy\setup-private-blob.ps1 -Environment $Environment -EnforcePerimeter"
