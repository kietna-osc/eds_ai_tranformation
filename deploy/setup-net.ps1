<#
.SYNOPSIS
  Creates the network-isolated copy of dev ("net") and fills it with dev's data.

.DESCRIPTION
  Safe to re-run: a step whose resource already exists is skipped. From config.net.ps1:
    1. Network: vnet-eds-net with snet-func (Flex Consumption integration, Microsoft.Sql
       service endpoint, default outbound access) and snet-pe (private endpoints); private
       DNS zone privatelink.blob.core.windows.net linked to the VNet.
    2. Storage: stedsnet1125 (Functions host, public) and stedsimagesnet1125 (images;
       history-images and history-exports; shared-key access off).
    3. Images: dev's history-images blobs are copied while the account is still open.
    4. Upload path: private endpoint for stedsimagesnet1125 (blob) in snet-pe.
    5. Download path: network security perimeter nsp-eds-net with stedsimagesnet1125 in
       Learning (transition) mode, an inbound rule for APIM's public IPs, access logs to
       log-eds-net. APIM's identity gets Storage Blob Data Reader. -EnforcePerimeter switches
       the association to Enforced and turns the account's public access off.
    6. Function App func-eds-net: Flex Consumption, Node 22, VNet integration into snet-func,
       system-assigned identity with Storage Blob Data Contributor, app settings, inbound
       only from APIM, and the key that signs file links (also an APIM named value).
    7. SQL server sql-eds-net2: Entra-only, NO "Allow Azure services", a VNet rule for
       snet-func. Your machine gets an IP rule (deploy-<user>) when it is blocked.
    8. Database eds-db-net: serverless like dev's eds-db, filled with its schema and data.
  Then run deploy-net.ps1 (code, SQL, APIM API) and setup-net-flows.ps1 (flow copies).

.EXAMPLE
  .\deploy\setup-net.ps1
.EXAMPLE
  .\deploy\setup-net.ps1 -EnforcePerimeter -Yes   # after testing in Learning mode
#>
param(
    [switch]$RecopyDatabase,     # delete eds-db-net, recreate it and copy dev's data again
    [switch]$SkipImages,         # do not copy the image blobs
    [switch]$EnforcePerimeter,   # only this: switch the perimeter association to Enforced
    [switch]$RotateLinkKey,      # only this: new key for the signed file links (function + APIM)
    [switch]$Yes
)
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$cfg = & (Join-Path $PSScriptRoot 'config.net.ps1')
$rg = $cfg.ResourceGroup
$loc = $cfg.Location
$fa = $cfg.FunctionApp
$src = $cfg.Source
$net = $cfg.Network
$nsp = $cfg.Perimeter
$img = $cfg.ImageStorage.Name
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
        if ($state -eq 'Failed') { throw "Perimeter association failed" }
        Start-Sleep -Seconds 5
    }
    throw 'Perimeter association did not finish'
}

# The key that signs file links: func-eds-net's BLOB_LINK_KEY and APIM's named value hold the
# same value. Made once (32 random bytes); -RotateLinkKey replaces it, which invalidates every
# link handed out so far. Through ARM, so the key never appears on a command line.
function Set-LinkKey([switch]$Rotate) {
    Write-Step 'File link signing key'
    $site = "$(Get-ResourceGroupPath $cfg)/providers/Microsoft.Web/sites/$($fa.Name)"
    $settings = (Invoke-Arm POST "$site/config/appsettings/list?api-version=2023-12-01").properties
    $key = $settings.BLOB_LINK_KEY
    if (-not $key -or $Rotate) {
        $bytes = New-Object byte[] 32
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $key = [Convert]::ToBase64String($bytes)
        $settings | Add-Member -NotePropertyName BLOB_LINK_KEY -NotePropertyValue $key -Force
        Invoke-Arm PUT "$site/config/appsettings?api-version=2023-12-01" @{ properties = $settings } | Out-Null
        Write-Note "$(if ($Rotate) { 'New' } else { 'Created' }) BLOB_LINK_KEY on $($fa.Name)"
    } else { Write-Note "BLOB_LINK_KEY exists on $($fa.Name)" }
    Set-ApimNamedValue $cfg $cfg.Apim.LinkKeyNamedValue $key $true
}

if ($RotateLinkKey) {
    Confirm-Run "Replace the file link signing key of $($fa.Name) and APIM ($($cfg.Apim.LinkKeyNamedValue)). Links handed out so far stop working." -Yes:$Yes
    Set-LinkKey -Rotate
    return
}

if ($EnforcePerimeter) {
    Confirm-Run "Switch $($nsp.Name) / $img to Enforced: only APIM ($($nsp.InboundRule)) and the private endpoint can reach it." -Yes:$Yes
    Write-Step "Enforce the perimeter on $img"
    Set-PerimeterAssociation 'Enforced'
    Invoke-Az storage account update -g $rg -n $img --public-network-access SecuredByPerimeter -o none
    Write-Note "$img public network access: SecuredByPerimeter"
    return
}

Confirm-Run @"
Set up NET (network-isolated copy of dev) in $rg ($loc):
  Network       $($net.VNet) $($net.AddressSpace): $($net.FuncSubnet.Name), $($net.PeSubnet.Name); DNS $($net.DnsZone)
  Storage       $($fa.RuntimeStorage) (public), $img (private endpoint + perimeter $($nsp.Name), Learning)
  Function App  $($fa.Name) (Flex Consumption, Node $($fa.NodeVersion), VNet integration)
  SQL           $($cfg.Sql.ServerName)/$($cfg.Sql.Database), VNet rule only  <- schema and data of $($src.SqlServer)/$($src.Database)$(if ($RecopyDatabase) { '  (EXISTING DATABASE WILL BE DELETED)' })
  Images        $($src.ImageStorage)/$($src.ImageContainer) -> $img$(if ($SkipImages) { ' (skipped)' })
  APIM          $($cfg.Apim.Name): its identity gets read access to $img
"@ -Yes:$Yes
$me = Get-CurrentUser

# 1. Network -------------------------------------------------------------------
Write-Step "Network $($net.VNet)"
if (@(Invoke-Az network vnet list -g $rg --query '[].name' -o tsv) -contains $net.VNet) {
    Write-Note "$($net.VNet) exists"
} else {
    Invoke-Az network vnet create -g $rg -n $net.VNet -l $loc --address-prefixes $net.AddressSpace -o none
    Write-Note "Created $($net.VNet)"
}
$subnets = @(Invoke-Az network vnet subnet list -g $rg --vnet-name $net.VNet --query '[].name' -o tsv)
if ($subnets -contains $net.FuncSubnet.Name) { Write-Note "$($net.FuncSubnet.Name) exists" } else {
    Invoke-Az network vnet subnet create -g $rg --vnet-name $net.VNet -n $net.FuncSubnet.Name `
        --address-prefixes $net.FuncSubnet.Prefix --delegations Microsoft.App/environments `
        --service-endpoints Microsoft.Sql --default-outbound-access true -o none
    Write-Note "Created $($net.FuncSubnet.Name) (delegated to Microsoft.App/environments, Microsoft.Sql endpoint, default outbound)"
}
if ($subnets -contains $net.PeSubnet.Name) { Write-Note "$($net.PeSubnet.Name) exists" } else {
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

# 2. Storage -------------------------------------------------------------------
Write-Step 'Storage accounts'
$accounts = @(Invoke-Az storage account list -g $rg --query '[].name' -o tsv)
foreach ($sa in @(@{ Name = $fa.RuntimeStorage; SharedKey = 'true' }, @{ Name = $img; SharedKey = 'false' })) {
    if ($accounts -contains $sa.Name) { Write-Note "$($sa.Name) exists"; continue }
    Invoke-Az storage account create -g $rg -n $sa.Name -l $loc --sku Standard_LRS --kind StorageV2 `
        --min-tls-version TLS1_2 --allow-blob-public-access false --allow-shared-key-access $sa.SharedKey -o none
    Write-Note "Created $($sa.Name)"
}
$existing = @(Invoke-Az storage container-rm list -g $rg --storage-account $img --query '[].name' -o tsv)
foreach ($c in $cfg.ImageStorage.Containers) {
    if ($existing -contains $c) { Write-Note "Container $c exists"; continue }
    Invoke-Az storage container-rm create -g $rg --storage-account $img -n $c --public-access off -o none
    Write-Note "Created container $c"
}
$imageScope = Get-AzValue storage account show -g $rg -n $img --query id -o tsv

# 3. Images (before the account is closed) -------------------------------------
if (-not $SkipImages) {
    Write-Step "Copy images $($src.ImageStorage)/$($src.ImageContainer) -> $img"
    Grant-Role $me.id 'User' 'Storage Blob Data Contributor' $imageScope
    $dir = New-CleanDir (Join-Path $OutRoot 'images-net')   # parcel labels: personal data, deleted below
    try {
        Invoke-Az storage blob download-batch --account-name $src.ImageStorage -s $src.ImageContainer -d $dir `
            --auth-mode login -o none
        Invoke-WithRetry {
            Invoke-Az storage blob upload-batch --account-name $img -d $fa.Settings.BLOB_CONTAINER `
                -s $dir --auth-mode login --overwrite true -o none
        } 'Image upload'
        Write-Note "Copied $((Get-ChildItem $dir -Recurse -File).Count) blobs"
    } finally { Remove-Item $dir -Recurse -Force }
}

# 4. Upload path: private endpoint ---------------------------------------------
Write-Step "Private endpoint $($net.PrivateEndpoint)"
if (@(Invoke-Az network private-endpoint list -g $rg --query '[].name' -o tsv) -contains $net.PrivateEndpoint) {
    Write-Note "$($net.PrivateEndpoint) exists"
} else {
    Invoke-Az network private-endpoint create -g $rg -n $net.PrivateEndpoint -l $loc --vnet-name $net.VNet `
        --subnet $net.PeSubnet.Name --private-connection-resource-id $imageScope --group-id blob `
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

# 5. Download path: network security perimeter ---------------------------------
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

$apimPrincipal = Get-AzValue apim show -g $rg -n $cfg.Apim.Name --query identity.principalId -o tsv
if (-not $apimPrincipal) { throw "$($cfg.Apim.Name) has no system-assigned identity" }
Grant-Role $apimPrincipal 'ServicePrincipal' 'Storage Blob Data Reader' $imageScope

# 6. Function App --------------------------------------------------------------
Write-Step "Function App $($fa.Name)"
if (@(Invoke-Az functionapp list -g $rg --query '[].name' -o tsv) -contains $fa.Name) {
    Write-Note "$($fa.Name) exists"
} else {
    Invoke-Az functionapp create -g $rg -n $fa.Name --storage-account $fa.RuntimeStorage `
        --flexconsumption-location $loc --runtime node --runtime-version $fa.NodeVersion `
        --vnet $net.VNet --subnet $net.FuncSubnet.Name -o none
    Write-Note "Created $($fa.Name) (Flex Consumption, VNet $($net.VNet)/$($net.FuncSubnet.Name))"
}
# `functionapp show` leaves virtualNetworkSubnetId empty for Flex apps; the list has it.
$vnetId = Get-AzValue functionapp vnet-integration list -g $rg -n $fa.Name --query '[0].vnetResourceId' -o tsv
if (-not $vnetId) {
    Invoke-Az functionapp vnet-integration add -g $rg -n $fa.Name --vnet $net.VNet --subnet $net.FuncSubnet.Name -o none
    Write-Note "VNet integration -> $($net.FuncSubnet.Name)"
} else { Write-Note "VNet integration: $($vnetId.Split('/')[-1])" }

$principal = Get-AzValue functionapp identity assign -g $rg -n $fa.Name --query principalId -o tsv
Write-Note "Managed identity $principal"
$settings = @($fa.Settings.Keys | ForEach-Object { "$_=$($fa.Settings[$_])" })
Invoke-Az functionapp config appsettings set -g $rg -n $fa.Name --settings @settings -o none
Write-Note "App settings: $(($fa.Settings.Keys) -join ', ')"
Grant-Role $principal 'ServicePrincipal' 'Storage Blob Data Contributor' $imageScope

$rules = @(Invoke-Az functionapp config access-restriction show -g $rg -n $fa.Name --query 'ipSecurityRestrictions[].name' -o tsv)
$ips = @(Invoke-Az apim show -g $rg -n $cfg.Apim.Name --query 'publicIpAddresses' -o tsv)
for ($i = 0; $i -lt $ips.Count; $i++) {
    $name = if ($i -eq 0) { 'AllowAPIM' } else { "AllowAPIM$($i + 1)" }
    if ($rules -contains $name) { Write-Note "Access rule $name exists"; continue }
    Invoke-Az functionapp config access-restriction add -g $rg -n $fa.Name --rule-name $name --action Allow `
        --ip-address "$($ips[$i])/32" --priority (100 + $i) -o none
    Write-Note "Inbound allowed only from APIM $($ips[$i])"
}
Set-LinkKey

# 7. SQL server ----------------------------------------------------------------
Write-Step "SQL server $($cfg.Sql.ServerName)"
if (@(Invoke-Az sql server list -g $rg --query '[].name' -o tsv) -contains $cfg.Sql.ServerName) {
    Write-Note "$($cfg.Sql.ServerName) exists"
} else {
    Invoke-Az sql server create -g $rg -n $cfg.Sql.ServerName -l $loc --enable-ad-only-auth `
        --external-admin-principal-type User --external-admin-name $me.upn --external-admin-sid $me.id -o none
    Write-Note "Created $($cfg.Sql.ServerName) (Entra-only, admin $($me.upn)); Azure services NOT allowed"
}
$fw = @(Invoke-Az sql server firewall-rule list -g $rg -s $cfg.Sql.ServerName --query '[].name' -o tsv)
if ($fw -contains 'AllowAllWindowsAzureIps' -or $fw -contains 'AllowAzureServices') {
    throw "$($cfg.Sql.ServerName) allows Azure services; remove that rule first"
}
$vnetRule = "allow-$($net.FuncSubnet.Name)"
if (@(Invoke-Az sql server vnet-rule list -g $rg -s $cfg.Sql.ServerName --query '[].name' -o tsv) -contains $vnetRule) {
    Write-Note "VNet rule $vnetRule exists"
} else {
    Invoke-Az sql server vnet-rule create -g $rg -s $cfg.Sql.ServerName -n $vnetRule --vnet-name $net.VNet `
        --subnet $net.FuncSubnet.Name -o none
    Write-Note "VNet rule $vnetRule ($($net.VNet)/$($net.FuncSubnet.Name))"
}

# 8. Database ------------------------------------------------------------------
$db = $cfg.Sql
Write-Step "Database $($db.Database)"
$dbs = @(Invoke-Az sql db list -g $rg -s $db.ServerName --query '[].name' -o tsv)
if ($RecopyDatabase -and $dbs -contains $db.Database) {
    Invoke-Az sql db delete -g $rg -s $db.ServerName -n $db.Database --yes -o none
    Write-Note "Deleted $($db.Database)"
    $dbs = @()
}
if ($dbs -contains $db.Database) {
    Write-Note "$($db.Database) exists"
} else {
    $common = @('-g', $rg, '-s', $db.ServerName, '-n', $db.Database, '--edition', $db.Edition, '--compute-model', 'Serverless',
        '--family', $db.Family, '--capacity', $db.MaxVcores, '--min-capacity', $db.MinVcores, '--auto-pause-delay', $db.AutoPauseMinutes,
        '--max-size', $db.MaxSize, '--backup-storage-redundancy', $db.BackupRedundancy, '--collation', $db.Collation, '-o', 'none')
    $free = $false
    if ($db.FreeOffer) {
        try {
            Invoke-Az sql db create @common --use-free-limit --free-limit-exhaustion-behavior AutoPause
            $free = $true
        } catch { Write-Warn "Free offer not available ($($_.Exception.Message)); creating a normal serverless database" }
    }
    if (-not $free) { Invoke-Az sql db create @common }
    Write-Note "Created $($db.Database) ($($db.Edition) serverless $($db.Family), $($db.MinVcores)-$($db.MaxVcores) vCores, $($db.MaxSize)$(if ($free) { ', free offer' }))"
}
if ((Get-SqlTableCount $cfg) -eq 0) {
    Copy-SqlDatabase $cfg $src.SqlServer $src.Database
} else {
    Write-Note "$($db.Database) already has tables; data not copied again (use -RecopyDatabase)"
}
$appId = Get-AzValue ad sp show --id $principal --query appId -o tsv
$sid = '0x' + ((([guid]$appId).ToByteArray() | ForEach-Object { $_.ToString('X2') }) -join '')
Invoke-SqlFile $cfg (Join-Path $PSScriptRoot 'sql\after-copy.sql') @{
    FUNC_APP_SID    = $sid
    SOURCE_BLOB_URL = "https://$($src.ImageStorage).blob.core.windows.net"
}
Copy-SqlGrants $cfg $src.SqlServer $src.Database $src.FunctionApp
Deploy-Sql $cfg -Baseline

Write-Step 'NET resources are ready (perimeter in Learning mode). Next: .\deploy\deploy-net.ps1'
