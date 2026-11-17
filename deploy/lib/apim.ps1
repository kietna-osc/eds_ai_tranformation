# APIM: one API per environment on the shared apim-eds-dev instance.
# The OpenAPI file and policy in apim/ are shared; the policy is adjusted per
# environment so each API reaches its own Function App with its own key.

$ApimApiVersion = '2022-08-01'

function Get-ApimPath($Cfg) { "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.ApiManagement/service/$($Cfg.Apim.Name)" }

# Creates or updates a named value and waits until APIM has applied it.
# Goes through ARM so the value (a function key) never appears on a command line.
function Set-ApimNamedValue($Cfg, [string]$Name, [string]$Value, [bool]$Secret) {
    $path = "$(Get-ApimPath $Cfg)/namedValues/${Name}?api-version=$ApimApiVersion"
    Invoke-Arm PUT $path @{ properties = @{ displayName = $Name; value = $Value; secret = $Secret } } | Out-Null
    for ($i = 0; $i -lt 30; $i++) {
        $state = (Invoke-Arm GET $path).properties.provisioningState
        if ($state -eq 'Succeeded') { Write-Note "Named value $Name is set"; return }
        Start-Sleep -Seconds 4
    }
    throw "Named value $Name did not finish provisioning"
}

# Returns the policy XML for this environment. Every replacement must match,
# so a change to the shared policy file that breaks one is caught here.
function Get-ApimPolicy($Cfg) {
    $xml = [IO.File]::ReadAllText((Join-Path $RepoRoot 'apim\eds-data-api.policy.xml'))
    $a = $Cfg.Apim
    $swaps = [ordered]@{}
    if ($a.UrlNamedValue -ne 'func-eds-url') { $swaps['{{func-eds-url}}'] = "{{$($a.UrlNamedValue)}}" }
    if ($a.KeyNamedValue -ne 'func-eds-key') { $swaps['{{func-eds-key}}'] = "{{$($a.KeyNamedValue)}}" }
    # Rate-limit counters are keyed by the caller's token across the whole instance;
    # a prefix gives this API its own counter.
    if ($a.RateLimitPrefix) { $swaps['counter-key="@('] = "counter-key=`"@(`"$($a.RateLimitPrefix)`" + " }
    foreach ($k in $swaps.Keys) {
        if (-not $xml.Contains($k)) { throw "apim/eds-data-api.policy.xml no longer contains '$k'; update deploy/lib/apim.ps1" }
        $xml = $xml.Replace($k, $swaps[$k])
    }
    $xml
}

function Deploy-Apim($Cfg) {
    $a = $Cfg.Apim
    Write-Step "Deploy APIM API $($a.ApiId) (path /$($a.Path)) on $($a.Name)"

    if ($a.ManageNamedValues) {
        $fa = "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.Web/sites/$($Cfg.FunctionApp.Name)"
        $key = (Invoke-Arm POST "$fa/host/default/listkeys?api-version=2022-03-01").functionKeys.default
        if (-not $key) { throw "Could not read the default host key of $($Cfg.FunctionApp.Name)" }
        Set-ApimNamedValue $Cfg $a.UrlNamedValue "https://$($Cfg.FunctionApp.Name).azurewebsites.net/api" $false
        Set-ApimNamedValue $Cfg $a.KeyNamedValue $key $true
    }

    # Imported through ARM, not `az apim api import`: az reads the file in the Windows
    # ANSI code page and fails on the spec's Japanese text.
    $spec = [IO.File]::ReadAllText((Join-Path $RepoRoot 'apim\eds-data-api.openapi.json'))
    $apiPath = "$(Get-ApimPath $Cfg)/apis/$($a.ApiId)"
    Invoke-Arm PUT "${apiPath}?api-version=$ApimApiVersion" @{ properties = @{
        format = 'openapi+json'; value = $spec; path = $a.Path; displayName = $a.DisplayName
        serviceUrl = $a.ServiceUrl; protocols = @('https'); subscriptionRequired = $false } } | Out-Null
    # The import finishes asynchronously; wait until every operation in the spec exists.
    $expected = 0
    foreach ($p in ($spec | ConvertFrom-Json).paths.PSObject.Properties) {
        $expected += @($p.Value.PSObject.Properties | Where-Object { $_.Name -match '^(get|put|post|patch|delete|head|options)$' }).Count
    }
    $count = 0
    for ($i = 0; $i -lt 30 -and $count -lt $expected; $i++) {
        Start-Sleep -Seconds 4
        try { $count = @((Invoke-Arm GET "$apiPath/operations?api-version=$ApimApiVersion").value).Count } catch { $count = 0 }
    }
    if ($count -lt $expected) { throw "APIM imported $count of $expected operations into $($a.ApiId)" }
    Write-Note "$count operations imported from apim/eds-data-api.openapi.json"

    $policyPath = "$(Get-ApimPath $Cfg)/apis/$($a.ApiId)/policies/policy?api-version=$ApimApiVersion"
    Invoke-Arm PUT $policyPath @{ properties = @{ format = 'rawxml'; value = (Get-ApimPolicy $Cfg) } } | Out-Null
    Write-Note 'Policy applied from apim/eds-data-api.policy.xml'

    # file-download is opened by the browser without a token: its own policy replaces the
    # API policy (no <base />). Same named-value swaps as the API policy.
    $dl = [IO.File]::ReadAllText((Join-Path $RepoRoot 'apim\eds-data-api.download.policy.xml'))
    if ($a.UrlNamedValue -ne 'func-eds-url') { $dl = $dl.Replace('{{func-eds-url}}', "{{$($a.UrlNamedValue)}}") }
    if ($a.KeyNamedValue -ne 'func-eds-key') { $dl = $dl.Replace('{{func-eds-key}}', "{{$($a.KeyNamedValue)}}") }
    if ($a.RateLimitPrefix) { $dl = $dl.Replace('counter-key="@(', "counter-key=`"@(`"$($a.RateLimitPrefix)`" + ") }
    Invoke-Arm PUT "$(Get-ApimPath $Cfg)/apis/$($a.ApiId)/operations/file-download/policies/policy?api-version=$ApimApiVersion" `
        @{ properties = @{ format = 'rawxml'; value = $dl } } | Out-Null
    Write-Note 'Operation policy applied from apim/eds-data-api.download.policy.xml'
    $gateway = Get-AzValue apim show -g $Cfg.ResourceGroup -n $a.Name --query gatewayUrl -o tsv
    Write-Note "Callers use $gateway/$($a.Path)"
}
