<#
.SYNOPSIS
  Lets an environment's SQL server (dev, test) accept its Function App only through a VNet.

.DESCRIPTION
  Linux Consumption apps cannot join a VNet, so the Function App is deleted and created again,
  with the same name, on Flex Consumption in the config's Location. Safe to re-run: a
  finished step is skipped. The names below are dev's; -Environment test uses config.test.ps1
  (func-eds-test, vnet-eds-test, sql-eds-test1, stedsimagestest1013).
    1. While func-eds-dev is still the Consumption app: its app settings are saved to
       deploy/.out/dev-func-settings.json (git-ignored; holds secrets, deleted at the end)
       and its database permissions are copied to a holder user, func-eds-dev-grants.
    2. Network: vnet-eds-dev with snet-func (Flex Consumption integration, Microsoft.Sql (+ Microsoft.CognitiveServices with FunctionApp.Ocr)
       service endpoint, default outbound access) and a VNet rule for it on sql-eds-dev1.
    3. func-eds-dev is deleted and created on Flex Consumption (Node 22, VNet integration,
       runtime storage stedsdev31963, the existing Application Insights).
    4. Identity: Storage Blob Data Contributor on stedsimages1008; the saved settings;
       inbound only from APIM.
    5. SQL: the database user is recreated for the new identity and gets the holder's
       permissions back; the holder is dropped.
    6. Code (api/) is deployed and APIM's func-eds-key is set to the new host key.
  Then test, and run again with -LockSql: removes "Allow Azure services" and every IP rule
  from sql-eds-dev1, so only the VNet rule is left. Deploy scripts that run SQL afterwards
  add a rule for your IP (deploy-<user>) when they are blocked; remove it when done.

.EXAMPLE
  .\deploy\setup-vnet.ps1 -Environment test
.EXAMPLE
  .\deploy\setup-vnet.ps1 -Environment test -LockSql   # after testing
#>
param([ValidateSet('dev', 'test')][string]$Environment = 'dev', [switch]$LockSql, [switch]$Yes)
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$cfg = & (Join-Path $PSScriptRoot "config.$Environment.ps1")
$rg = $cfg.ResourceGroup
$loc = $cfg.Location
$fa = $cfg.FunctionApp
$net = $cfg.Network
$server = $cfg.Sql.ServerName
$sqlHost = Get-SqlServerHost $cfg
$db = $cfg.Sql.Database
$holder = "$($fa.Name)-grants"
$site = "$(Get-ResourceGroupPath $cfg)/providers/Microsoft.Web/sites/$($fa.Name)"
$saved = Join-Path $OutRoot "$Environment-func-settings.json"
$vnetRule = "allow-$($net.VNet)-$($net.FuncSubnet.Name)"
# Settings of the Consumption app that Flex Consumption does not accept or sets itself.
$NotOnFlex = @('AzureWebJobsStorage', 'AzureWebJobsDashboard', 'ENABLE_ORYX_BUILD', 'FUNCTIONS_EXTENSION_VERSION', 'FUNCTIONS_WORKER_RUNTIME',
    'SCM_DO_BUILD_DURING_DEPLOYMENT', 'WEBSITE_CONTENTAZUREFILECONNECTIONSTRING', 'WEBSITE_CONTENTSHARE',
    'WEBSITE_RUN_FROM_PACKAGE', 'WEBSITE_NODE_DEFAULT_VERSION')

Assert-AzureLogin $cfg

function Get-Site { try { Invoke-Arm GET "${site}?api-version=2023-12-01" } catch { $null } }
function Invoke-SqlText([string]$Name, [string]$Text, [hashtable]$Tokens) {
    $file = Join-Path $OutRoot $Name
    Write-Utf8File $file $Text
    try { Invoke-SqlFile $cfg $file $Tokens } finally { Remove-Item $file -Force }
}

if ($LockSql) {
    $rules = @(Invoke-Az sql server vnet-rule list -g $rg -s $server --query '[].name' -o tsv)
    if ($rules -notcontains $vnetRule) { throw "$server has no VNet rule $vnetRule; run setup-vnet.ps1 -Environment $Environment without -LockSql first" }
    $fw = @(Invoke-Az sql server firewall-rule list -g $rg -s $server --query '[].name' -o tsv)
    Confirm-Run "Remove $($fw.Count) firewall rules from $server (Allow Azure services and every IP rule). Only $vnetRule stays." -Yes:$Yes
    Write-Step "Lock $server to the VNet"
    foreach ($r in $fw) {
        Invoke-Az sql server firewall-rule delete -g $rg -s $server -n $r -o none
        Write-Note "Removed $r"
    }
    Write-Note "$server accepts only $($net.VNet)/$($net.FuncSubnet.Name)"
    return
}

$current = Get-Site
$isConsumption = $current -and $current.properties.sku -eq 'Dynamic'
Confirm-Run @"
Move $($Environment.ToUpper())'s Function App into a VNet:
  Function App  $($fa.Name)$(if ($isConsumption) { ' (Linux Consumption) WILL BE DELETED and' }) created on Flex Consumption, Node $($fa.NodeVersion)
  Network       $($net.VNet) $($net.AddressSpace): $($net.FuncSubnet.Name) (Microsoft.Sql endpoint)
  SQL           $server`: VNet rule $vnetRule; database user $($fa.Name) recreated for the new identity
  APIM          $($cfg.Apim.Name): $($cfg.Apim.KeyNamedValue) set to the new host key
"@ -Yes:$Yes

# 1. Save what the new app needs -------------------------------------------------
if ($isConsumption) {
    Write-Step "Save $($fa.Name)'s settings and database permissions"
    $all = (Invoke-Arm POST "$site/config/appsettings/list?api-version=2023-12-01").properties
    $keep = [ordered]@{}
    foreach ($p in $all.PSObject.Properties) { if ($NotOnFlex -notcontains $p.Name) { $keep[$p.Name] = $p.Value } }
    New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null
    Write-Utf8File $saved ($keep | ConvertTo-Json)
    Write-Note "Saved $($keep.Count) settings to $saved (secrets; deleted at the end)"
    Invoke-SqlText 'holder.sql' "IF DATABASE_PRINCIPAL_ID(N'$holder') IS NULL CREATE USER [$holder] WITHOUT LOGIN;" @{}
    Invoke-SqlTool $cfg @('copy-grants', $sqlHost, $db, $fa.Name, $sqlHost, $db, $holder) | Out-Null
} elseif (-not (Test-Path $saved)) {
    if (-not $current) { throw "$($fa.Name) does not exist and $saved is missing; its settings are lost" }
    Write-Note "$($fa.Name) is already on $($current.properties.sku); no saved settings to apply"
}

# 2. Network -------------------------------------------------------------------
Write-Step "Network $($net.VNet)"
if (@(Invoke-Az network vnet list -g $rg --query '[].name' -o tsv) -contains $net.VNet) {
    Write-Note "$($net.VNet) exists"
} else {
    Invoke-Az network vnet create -g $rg -n $net.VNet -l $loc --address-prefixes $net.AddressSpace -o none
    Write-Note "Created $($net.VNet)"
}
if (@(Invoke-Az network vnet subnet list -g $rg --vnet-name $net.VNet --query '[].name' -o tsv) -contains $net.FuncSubnet.Name) {
    Write-Note "$($net.FuncSubnet.Name) exists"
} else {
    # Microsoft.Sql for the SQL VNet rule; Microsoft.CognitiveServices too when the app calls Document
    # Intelligence for OCR (FunctionApp.Ocr; Set-OcrAccess adds it to an existing subnet).
    $endpoints = @('Microsoft.Sql') + @(if ($fa.Ocr) { 'Microsoft.CognitiveServices' })
    Invoke-Az network vnet subnet create -g $rg --vnet-name $net.VNet -n $net.FuncSubnet.Name `
        --address-prefixes $net.FuncSubnet.Prefix --delegations Microsoft.App/environments `
        --service-endpoints $endpoints --default-outbound-access true -o none
    Write-Note "Created $($net.FuncSubnet.Name) (delegated to Microsoft.App/environments, endpoints $($endpoints -join ', '), default outbound)"
}
if (@(Invoke-Az sql server vnet-rule list -g $rg -s $server --query '[].name' -o tsv) -contains $vnetRule) {
    Write-Note "VNet rule $vnetRule exists"
} else {
    Invoke-Az sql server vnet-rule create -g $rg -s $server -n $vnetRule --vnet-name $net.VNet `
        --subnet $net.FuncSubnet.Name -o none
    Write-Note "VNet rule $vnetRule on $server"
}

# 3. Function App on Flex Consumption ---------------------------------------------
Write-Step "Function App $($fa.Name)"
if ($isConsumption) {
    Invoke-Az functionapp delete -g $rg -n $fa.Name -o none
    Write-Note "Deleted the Consumption app $($fa.Name)"
    $current = $null
}
if (-not $current) {
    # The name can stay taken for a short while after the delete.
    Invoke-WithRetry {
        Invoke-Az functionapp create -g $rg -n $fa.Name --storage-account $fa.RuntimeStorage `
            --flexconsumption-location $loc --runtime node --runtime-version $fa.NodeVersion `
            --vnet $net.VNet --subnet $net.FuncSubnet.Name --disable-app-insights -o none
    } "Create $($fa.Name)" 10 30
    Write-Note "Created $($fa.Name) (Flex Consumption, VNet $($net.VNet)/$($net.FuncSubnet.Name))"
} else { Write-Note "$($fa.Name) exists ($($current.properties.sku))" }
# `functionapp show` leaves virtualNetworkSubnetId empty for Flex apps; the list has it.
$vnetId = Get-AzValue functionapp vnet-integration list -g $rg -n $fa.Name --query '[0].vnetResourceId' -o tsv
if (-not $vnetId) {
    Invoke-Az functionapp vnet-integration add -g $rg -n $fa.Name --vnet $net.VNet --subnet $net.FuncSubnet.Name -o none
    Write-Note "VNet integration -> $($net.FuncSubnet.Name)"
} else { Write-Note "VNet integration: $($vnetId.Split('/')[-1])" }
Invoke-Arm PATCH "${site}?api-version=2023-12-01" @{ properties = @{ httpsOnly = $true } } | Out-Null
Invoke-Arm PATCH "$site/config/web?api-version=2023-12-01" @{ properties = @{ minTlsVersion = '1.2'; ftpsState = 'Disabled' } } | Out-Null
Write-Note 'HTTPS only, TLS 1.2, FTP off'

# 4. Identity, settings, inbound --------------------------------------------------
$principal = Get-AzValue functionapp identity assign -g $rg -n $fa.Name --query principalId -o tsv
Write-Note "Managed identity $principal"
$imageScope = Get-AzValue storage account show -g $rg -n $fa.ImageStorage --query id -o tsv
Grant-Role $principal 'ServicePrincipal' 'Storage Blob Data Contributor' $imageScope

if (Test-Path $saved) {
    $merged = @{}
    foreach ($p in (Invoke-Arm POST "$site/config/appsettings/list?api-version=2023-12-01").properties.PSObject.Properties) { $merged[$p.Name] = $p.Value }
    $keep = [IO.File]::ReadAllText($saved) | ConvertFrom-Json
    foreach ($p in $keep.PSObject.Properties) { $merged[$p.Name] = $p.Value }
    Invoke-Arm PUT "$site/config/appsettings?api-version=2023-12-01" @{ properties = $merged } | Out-Null
    Write-Note "App settings: $(($keep.PSObject.Properties.Name) -join ', ')"
}

$rules = @(Invoke-Az functionapp config access-restriction show -g $rg -n $fa.Name --query 'ipSecurityRestrictions[].name' -o tsv)
$ips = @(Invoke-Az apim show -g $rg -n $cfg.Apim.Name --query 'publicIpAddresses' -o tsv)
for ($i = 0; $i -lt $ips.Count; $i++) {
    $name = if ($i -eq 0) { 'AllowAPIM' } else { "AllowAPIM$($i + 1)" }
    if ($rules -contains $name) { Write-Note "Access rule $name exists"; continue }
    Invoke-Az functionapp config access-restriction add -g $rg -n $fa.Name --rule-name $name --action Allow `
        --ip-address "$($ips[$i])/32" --priority (100 + $i) -o none
    Write-Note "Inbound allowed only from APIM $($ips[$i])"
}

# 5. Database user for the new identity -------------------------------------------
Write-Step "Database user $($fa.Name)"
$appId = Get-AzValue ad sp show --id $principal --query appId -o tsv
$sid = '0x' + ((([guid]$appId).ToByteArray() | ForEach-Object { $_.ToString('X2') }) -join '')
Invoke-SqlFile $cfg (Join-Path $PSScriptRoot 'sql\func-user.sql') @{ FUNC_APP_SID = $sid }
# The holder exists while the saved settings do (both made in step 1, removed at the end).
if (Test-Path $saved) { Invoke-SqlTool $cfg @('copy-grants', $sqlHost, $db, $holder, $sqlHost, $db, $fa.Name) | Out-Null }

# 6. Code and APIM ----------------------------------------------------------------
Deploy-Api $cfg (Build-ApiPackage)
$hostName = (Get-Site).properties.defaultHostName
Set-ApimNamedValue $cfg $cfg.Apim.UrlNamedValue "https://$hostName/api" $false
if ($cfg.FunctionApp.TokenAuth) {
    # Deploy-Api has set the token check on the new app; APIM uses its managed identity, no key.
    Write-Note "APIM $($cfg.Apim.UrlNamedValue) = https://$hostName/api (no key: APIM managed identity)"
} else {
    $key = (Invoke-Arm POST "$site/host/default/listkeys?api-version=2022-03-01").functionKeys.default
    if (-not $key) { throw "Could not read the default host key of $($fa.Name)" }
    Set-ApimNamedValue $cfg $cfg.Apim.KeyNamedValue $key $true
    Write-Note "APIM $($cfg.Apim.UrlNamedValue) = https://$hostName/api, $($cfg.Apim.KeyNamedValue) = the new host key"
}

if (Test-Path $saved) {
    Invoke-SqlText 'holder-drop.sql' "IF DATABASE_PRINCIPAL_ID(N'$holder') IS NOT NULL DROP USER [$holder];" @{}
    Write-Note "Dropped the holder user $holder"
    Remove-Item $saved -Force
    Write-Note "Deleted $saved"
}
Write-Step "$($fa.Name) runs in $($net.VNet). Test, then: .\deploy\setup-vnet.ps1 -Environment $Environment -LockSql"
