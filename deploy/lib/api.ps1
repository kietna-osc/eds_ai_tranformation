# Function App (api/): build a Linux package and zip-deploy it; how APIM authenticates to it.

# Builds deploy/.out/api.zip from api/. Dependencies are installed for Linux x64
# even on Windows: sharp ships a native binary per platform, and a Windows build
# of it cannot load on the Linux Function App. The zip is written with tar.exe,
# which uses "/" separators (Compress-Archive writes "\", which Linux cannot read).
function Build-ApiPackage {
    Write-Step 'Build the Function App package (Linux x64)'
    $stage = New-CleanDir (Join-Path $OutRoot 'api-build')
    $api = Join-Path $RepoRoot 'api'
    foreach ($f in 'package.json', 'package-lock.json', 'host.json') { Copy-Item (Join-Path $api $f) $stage }
    Copy-Item (Join-Path $api 'src') (Join-Path $stage 'src') -Recurse

    Push-Location $stage
    try {
        & { $ErrorActionPreference = 'Continue'; & npm ci --omit=dev --os=linux --cpu=x64 --libc=glibc --no-audit --no-fund } |
            ForEach-Object { Write-Note $_ }
        if ($LASTEXITCODE -ne 0) { throw "npm ci failed (exit code $LASTEXITCODE)" }
    } finally { Pop-Location }
    if (-not (Test-Path (Join-Path $stage 'node_modules\@img\sharp-linux-x64'))) {
        throw 'The Linux build of sharp (@img/sharp-linux-x64) was not installed. Check that npm is version 10 or later.'
    }

    $zip = Join-Path $OutRoot 'api.zip'
    if (Test-Path $zip) { Remove-Item $zip -Force }
    & { $ErrorActionPreference = 'Continue'; & "$env:SystemRoot\System32\tar.exe" -a -c -f $zip -C $stage package.json host.json src node_modules } |
        Out-Null
    if ($LASTEXITCODE -ne 0) { throw "tar failed (exit code $LASTEXITCODE)" }
    Write-Note ("Built {0} ({1:N1} MB)" -f $zip, ((Get-Item $zip).Length / 1MB))
    $zip
}

# -KeepKey (TokenAuth only): token check on top of the function key, for switching an environment.
function Deploy-Api($Cfg, [string]$Zip, [switch]$KeepKey) {
    $app = $Cfg.FunctionApp.Name
    # Settings first (restarts the app), then the code. The code turns the token check on
    # whenever FUNC_AUTH_LEVEL=anonymous, so the routes never run with neither key nor check.
    Set-FunctionTokenAuth $Cfg -KeepKey:$KeepKey
    Set-OcrAccess $Cfg
    Write-Step "Deploy the package to $app"
    Invoke-Az functionapp deployment source config-zip -g $Cfg.ResourceGroup -n $app --src $Zip --timeout 600 -o none

    # On Linux Consumption the function list only changes after a trigger sync, and a
    # sync right after the deployment still sees the old package. So: wait, sync, and
    # repeat until the app lists as many functions as api/src registers.
    $expected = @(Get-ChildItem (Join-Path $RepoRoot 'api\src') -Filter *.js |
        Select-String -Pattern "(app\.http|route)\('" -AllMatches | ForEach-Object { $_.Matches }).Count
    $site = "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.Web/sites/$app"
    $count = 0
    for ($i = 1; $i -le 8 -and $count -ne $expected; $i++) {
        Start-Sleep -Seconds 20
        Invoke-Arm POST "$site/syncfunctiontriggers?api-version=2023-12-01" | Out-Null
        Start-Sleep -Seconds 10
        $count = @(Invoke-Az functionapp function list -g $Cfg.ResourceGroup -n $app --query '[].name' -o tsv).Count
    }
    if ($count -eq 0) { throw "$app reports no functions after deployment. Check its logs in Application Insights." }
    if ($count -ne $expected) { Write-Warn "$app lists $count functions; api/src registers $expected." }
    else { Write-Note "$app is running all $count functions" }
}

# ---- APIM's managed identity instead of the function key (FunctionApp.TokenAuth) -----------
# APIM gets an Entra token with its managed identity (policy <authentication-managed-identity>,
# Get-ApimPolicy) and the Function App checks it in its own code (api/src/apimAuth.js); the
# routes run as authLevel anonymous. No key is involved anywhere.
# Why in code and not App Service Authentication (Easy Auth): it works the same on every plan,
# is covered by tests, and its support on Flex Consumption is unclear. Easy Auth stays off.
# Without TokenAuth the settings are removed and the routes need the host key APIM adds.

$script:FunctionAuthAppIds = @{}

# Audience: TokenAuth.AppId, an existing app registration. It needs a service principal and must
# not require role assignment, or APIM's identity gets no token for it. (Making a dedicated
# registration needs permission to register applications, which the deploy account lacks.)
function Get-FunctionAuthAppId($Cfg) {
    $id = $Cfg.FunctionApp.TokenAuth.AppId
    if ($script:FunctionAuthAppIds[$id]) { return $id }
    $required = Get-AzValue ad sp show --id $id --query appRoleAssignmentRequired -o tsv
    if ($required -eq 'true') { throw "App registration $id requires role assignment; APIM's managed identity would get no token" }
    $script:FunctionAuthAppIds[$id] = $true
    $id
}

# Client (app) ID of APIM's system-assigned managed identity: the only caller let in.
function Get-ApimIdentityAppId($Cfg) {
    $principal = Get-AzValue apim show -g $Cfg.ResourceGroup -n $Cfg.Apim.Name --query identity.principalId -o tsv
    if (-not $principal) { throw "$($Cfg.Apim.Name) has no system-assigned managed identity" }
    Get-AzValue ad sp show --id $principal --query appId -o tsv
}

# The app settings api/src/index.js and apimAuth.js read. -KeepKey: token check on top of the key
# (the step in between when an environment is switched; FUNC_AUTH_LEVEL is left unset).
function Set-FunctionTokenAuth($Cfg, [switch]$KeepKey) {
    $fa = $Cfg.FunctionApp.Name
    $want = [ordered]@{ FUNC_AUTH_LEVEL = $null; APIM_TOKEN_TENANT = $null; APIM_TOKEN_AUDIENCE = $null; APIM_TOKEN_APP_ID = $null }
    if ($Cfg.FunctionApp.TokenAuth) {
        $want.APIM_TOKEN_TENANT   = Get-AzValue account show --query tenantId -o tsv
        $want.APIM_TOKEN_AUDIENCE = "api://$(Get-FunctionAuthAppId $Cfg)"
        $want.APIM_TOKEN_APP_ID   = Get-ApimIdentityAppId $Cfg
        if (-not $KeepKey) { $want.FUNC_AUTH_LEVEL = 'anonymous' }
    }
    $site = "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.Web/sites/$fa"
    $settings = (Invoke-Arm POST "$site/config/appsettings/list?api-version=2023-12-01").properties
    $changed = @()
    foreach ($k in $want.Keys) {
        if ([string]$settings.$k -ceq [string]$want[$k]) { continue }
        if ($want[$k]) { $settings | Add-Member -NotePropertyName $k -NotePropertyValue $want[$k] -Force; $changed += "$k=$($want[$k])" }
        else { $settings.PSObject.Properties.Remove($k); $changed += "$k removed" }
    }
    if (-not $changed) { Write-Note "Token check settings on $fa are up to date"; return }
    Invoke-Arm PUT "$site/config/appsettings?api-version=2023-12-01" @{ properties = $settings } | Out-Null
    Write-Note "Set on ${fa}: $($changed -join ', ')"
}

# ---- OCR: the Function App's access to Document Intelligence (FunctionApp.Ocr) ----------------
# POST /ocr/read-voted (api/src/ocrVariantVote.js) calls Document Intelligence itself, with the app's
# managed identity. Like the AI services behind APIM, the resource accepts one source only: here the
# Function App subnet (service endpoint Microsoft.CognitiveServices + a virtual network rule), and no
# keys. Other environments' rules on a shared resource are kept. Idempotent; called by Deploy-Api.
function Set-OcrAccess($Cfg) {
    $ocr = $Cfg.FunctionApp.Ocr
    if (-not $ocr) { return }
    $fa = $Cfg.FunctionApp.Name; $net = $Cfg.Network; $rg = $Cfg.ResourceGroup
    Write-Step "OCR: $fa -> Document Intelligence $($ocr.DiAccount)"

    # 1. Service endpoint on the Function App subnet (keeps the others, e.g. Microsoft.Sql)
    $subnetId = Get-AzValue network vnet subnet show -g $rg --vnet-name $net.VNet -n $net.FuncSubnet.Name --query id -o tsv
    $endpoints = @(Invoke-Az network vnet subnet show --ids $subnetId --query 'serviceEndpoints[].service' -o tsv)
    if ($endpoints -notcontains 'Microsoft.CognitiveServices') {
        Invoke-Az network vnet subnet update --ids $subnetId --service-endpoints @($endpoints + 'Microsoft.CognitiveServices') -o none
        Write-Note "Service endpoint Microsoft.CognitiveServices on $($net.VNet)/$($net.FuncSubnet.Name)"
    }

    # 2. Role for the app's identity
    $di = "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.CognitiveServices/accounts/$($ocr.DiAccount)"
    $principal = Get-AzValue functionapp identity show -g $rg -n $fa --query principalId -o tsv
    Grant-Role $principal 'ServicePrincipal' 'Cognitive Services User' $di

    # 3. Network: selected networks with this subnet (other rules kept), no keys
    $p = (Invoke-Arm GET "${di}?api-version=2023-05-01").properties
    $rules = @($p.networkAcls.virtualNetworkRules | Where-Object { $_ } | ForEach-Object { $_.id })
    $hasRule = @($rules | Where-Object { $_ -ieq $subnetId }).Count -gt 0
    if (-not $hasRule -or $p.networkAcls.defaultAction -ne 'Deny' -or -not $p.disableLocalAuth) {
        $all = @($rules | Where-Object { $_ -ine $subnetId }) + $subnetId
        Invoke-Arm PATCH "${di}?api-version=2023-05-01" @{ properties = @{
            publicNetworkAccess = 'Enabled'
            networkAcls = @{ defaultAction = 'Deny'; ipRules = @($p.networkAcls.ipRules | Where-Object { $_ })
                virtualNetworkRules = @($all | ForEach-Object { @{ id = $_; ignoreMissingVnetServiceEndpoint = $false } }) }
            disableLocalAuth = $true } } | Out-Null
        Write-Note "$($ocr.DiAccount): selected networks ($($all.Count) virtual network rule(s)), key authentication off"
    } else { Write-Note "$($ocr.DiAccount): network rule and key setting are up to date" }

    # 4. Endpoint setting (no VARIANT_DI_KEY: the app signs in with its identity)
    $endpoint = (Get-AzValue cognitiveservices account show -g $rg -n $ocr.DiAccount --query properties.endpoint -o tsv)
    $site = "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.Web/sites/$fa"
    $settings = (Invoke-Arm POST "$site/config/appsettings/list?api-version=2023-12-01").properties
    $changed = @()
    if ([string]$settings.VARIANT_DI_ENDPOINT -cne $endpoint) { $settings | Add-Member -NotePropertyName VARIANT_DI_ENDPOINT -NotePropertyValue $endpoint -Force; $changed += "VARIANT_DI_ENDPOINT=$endpoint" }
    if ($settings.PSObject.Properties['VARIANT_DI_KEY']) { $settings.PSObject.Properties.Remove('VARIANT_DI_KEY'); $changed += 'VARIANT_DI_KEY removed' }
    if ($changed) { Invoke-Arm PUT "$site/config/appsettings?api-version=2023-12-01" @{ properties = $settings } | Out-Null; Write-Note "Set on ${fa}: $($changed -join ', ')" }
    else { Write-Note "VARIANT_DI_ENDPOINT on $fa is up to date" }
}
