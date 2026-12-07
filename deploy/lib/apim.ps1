# APIM: one API per environment on the shared apim-eds-dev instance.
# The OpenAPI file and policy in apim/ are shared; the policy is adjusted per
# environment so each API reaches its own Function App, with its own key or, where
# FunctionApp.TokenAuth is set, with APIM's managed identity instead of a key.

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
    if ($Cfg.FunctionApp.TokenAuth) {
        # No key: APIM sends a token from its managed identity; the Function App checks it (api/src/apimAuth.js).
        $re = '(?s)<set-header name="x-functions-key".*?</set-header>'
        if ($xml -notmatch $re) { throw "apim/eds-data-api.policy.xml no longer sets x-functions-key; update deploy/lib/apim.ps1" }
        $xml = [regex]::Replace($xml, $re, "<authentication-managed-identity resource=`"api://$(Get-FunctionAuthAppId $Cfg)`" />")
    }
    elseif ($a.KeyNamedValue -ne 'func-eds-key') { $swaps['{{func-eds-key}}'] = "{{$($a.KeyNamedValue)}}" }
    # Rate-limit counters are keyed by the caller's token across the whole instance;
    # a prefix gives this API its own counter.
    if ($a.RateLimitPrefix) { $swaps['counter-key="@('] = "counter-key=`"@(`"$($a.RateLimitPrefix)`" + " }
    foreach ($k in $swaps.Keys) {
        if (-not $xml.Contains($k)) { throw "apim/eds-data-api.policy.xml no longer contains '$k'; update deploy/lib/apim.ps1" }
        $xml = $xml.Replace($k, $swaps[$k])
    }
    $xml
}

# The key that signs file links: the Function App's BLOB_LINK_KEY and APIM's secret named value
# Apim.LinkKeyNamedValue hold the same value. Made once (32 random bytes); -Rotate replaces it,
# which invalidates every link handed out so far. Through ARM, so the key never appears on a
# command line.
function Set-FileLinkKey($Cfg, [switch]$Rotate) {
    $fa = $Cfg.FunctionApp.Name
    $site = "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.Web/sites/$fa"
    $settings = (Invoke-Arm POST "$site/config/appsettings/list?api-version=2023-12-01").properties
    $key = $settings.BLOB_LINK_KEY
    if (-not $key -or $Rotate) {
        $bytes = New-Object byte[] 32
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $key = [Convert]::ToBase64String($bytes)
        $settings | Add-Member -NotePropertyName BLOB_LINK_KEY -NotePropertyValue $key -Force
        Invoke-Arm PUT "$site/config/appsettings?api-version=2023-12-01" @{ properties = $settings } | Out-Null
        Write-Note "$(if ($Rotate) { 'New' } else { 'Created' }) BLOB_LINK_KEY on $fa"
    } else { Write-Note "BLOB_LINK_KEY exists on $fa" }
    Set-ApimNamedValue $Cfg $Cfg.Apim.LinkKeyNamedValue $key $true
}

# Function App settings that turn the signed links on (FunctionApp.LinkSettings, e.g.
# BLOB_LINK_BASE_URL). Set only after the APIM operations exist, so no link is handed out
# that APIM cannot serve yet. Merged into the existing settings.
function Set-FileLinkSettings($Cfg) {
    $wanted = $Cfg.FunctionApp.LinkSettings
    if (-not $wanted) { return }
    $fa = $Cfg.FunctionApp.Name
    $site = "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.Web/sites/$fa"
    $settings = (Invoke-Arm POST "$site/config/appsettings/list?api-version=2023-12-01").properties
    $changed = @()
    foreach ($k in $wanted.Keys) {
        if ([string]$settings.$k -ceq [string]$wanted[$k]) { continue }
        $settings | Add-Member -NotePropertyName $k -NotePropertyValue ([string]$wanted[$k]) -Force
        $changed += "$k=$($wanted[$k])"
    }
    if (-not $changed) { Write-Note "File link settings on $fa are up to date"; return }
    Invoke-Arm PUT "$site/config/appsettings?api-version=2023-12-01" @{ properties = $settings } | Out-Null
    Write-Note "Set on ${fa}: $($changed -join ', ')"
}

# Signed, token-free file links (config.dev.ps1, config.net.ps1).
# GET /<api path>/files/<kind>/{*path}?se=<unix expiry>&sig=<signature> is opened by the browser
# (Power Apps Image control, Download()), so it carries no token. Instead of the API policy
# (no <base /> in inbound) APIM checks the signature that the Function App made with the same
# key (api/src/blobImages.js): sig = base64url(HMAC-SHA256(key, "<kind>/<path>\n<se>")), and that
# the link has not expired and lives at most LinkMaxSeconds. Then APIM reads the blob with its
# managed identity (Storage Blob Data Reader; the storage perimeter lets APIM's IP in) and
# streams it back: images inline, CSV files as attachments.
# OneTime operations (downloads) let each link through once: the first request stores the
# link's signature in APIM's built-in cache for LinkMaxSeconds, and a second request with it
# gets 403. The cache is per APIM instance and is lost on a restart; a link then still ends
# at its expiry (60 s).
function Deploy-ApimBlobOperations($Cfg) {
    $a = $Cfg.Apim
    $account = $a.BlobAccountUrl.TrimEnd('/')
    # The policies reference the key's named value, so it must exist first.
    Set-FileLinkKey $Cfg
    $apimPrincipal = Get-AzValue apim show -g $Cfg.ResourceGroup -n $a.Name --query identity.principalId -o tsv
    if (-not $apimPrincipal) { throw "$($a.Name) has no system-assigned identity" }
    $accountName = ([uri]$account).Host.Split('.')[0]
    Grant-Role $apimPrincipal 'ServicePrincipal' 'Storage Blob Data Reader' "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.Storage/storageAccounts/$accountName"
    $apiPath = "$(Get-ApimPath $Cfg)/apis/$($a.ApiId)"
    foreach ($old in @($a.RemovedOperations)) {
        if (-not $old) { continue }
        try { Invoke-Arm DELETE "$apiPath/operations/$($old)?api-version=$ApimApiVersion" | Out-Null; Write-Note "Removed operation $old" } catch { }
    }
    foreach ($op in $a.BlobOperations) {
        $opPath = "$apiPath/operations/$($op.Id)"
        Invoke-Arm PUT "${opPath}?api-version=$ApimApiVersion" @{ properties = @{
            displayName = $op.DisplayName; method = 'GET'; urlTemplate = "/files/$($op.Kind)/{*path}"
            templateParameters = @(@{ name = 'path'; type = 'string'; required = $true })
            description = "Signed link to a blob in $($op.Container) (no token; see deploy/lib/apim.ps1)."
            responses = @() } } | Out-Null
        $disposition = if ($op.Download) {
            '@("attachment; filename=\"" + context.Request.MatchedParameters["path"].Split(''/'').Last() + "\"")'
        } else { 'inline' }
        $cache = if ($op.Download) { 'no-store' } else { 'private, max-age=600' }
        $usedKey = "@(&quot;$($a.RateLimitPrefix)used-$($op.Kind)-&quot; + context.Request.Url.Query.GetValueOrDefault(&quot;sig&quot;, &quot;&quot;))"
        $oneTime = if (-not $op.OneTime) { '' } else { @"
        <!-- One-time: a link whose signature is in the cache was used before. -->
        <cache-lookup-value key="$usedKey" variable-name="linkUsed" caching-type="internal" />
        <choose>
            <when condition="@(context.Variables.ContainsKey(&quot;linkUsed&quot;))">
                <return-response>
                    <set-status code="403" reason="Forbidden" />
                    <set-header name="Content-Type" exists-action="override"><value>text/plain; charset=utf-8</value></set-header>
                    <set-body>This link has already been used. Download the file again from the app.</set-body>
                </return-response>
            </when>
        </choose>
        <cache-store-value key="$usedKey" value="1" duration="$($a.LinkMaxSeconds)" caching-type="internal" />

"@ }
        $policy = @"
<policies>
    <inbound>
        <!-- No <base />: the browser has no token; the link's signature replaces it. -->
        <rate-limit-by-key calls="600" renewal-period="60" counter-key="@(&quot;$($a.RateLimitPrefix)files-&quot; + context.Request.IpAddress)" />
        <set-variable name="linkOk" value="@{
            var path = context.Request.MatchedParameters[&quot;path&quot;];
            var seText = context.Request.Url.Query.GetValueOrDefault(&quot;se&quot;, &quot;&quot;);
            var sig = context.Request.Url.Query.GetValueOrDefault(&quot;sig&quot;, &quot;&quot;);
            long se;
            if (path.Contains(&quot;..&quot;) || !long.TryParse(seText, out se)) { return false; }
            var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            if (now &gt; se || se &gt; now + $($a.LinkMaxSeconds)) { return false; }
            var hmac = new System.Security.Cryptography.HMACSHA256(Convert.FromBase64String(&quot;{{$($a.LinkKeyNamedValue)}}&quot;));
            var expected = Convert.ToBase64String(hmac.ComputeHash(System.Text.Encoding.UTF8.GetBytes(&quot;$($op.Kind)/&quot; + path + &quot;\n&quot; + seText)))
                .TrimEnd('=').Replace('+', '-').Replace('/', '_');
            if (expected.Length != sig.Length) { return false; }
            var diff = 0;
            for (var i = 0; expected.Length &gt; i; i++) { diff |= expected[i] ^ sig[i]; }
            return diff == 0;
        }" />
        <choose>
            <when condition="@(!(bool)context.Variables[&quot;linkOk&quot;])">
                <return-response>
                    <set-status code="403" reason="Forbidden" />
                    <set-header name="Content-Type" exists-action="override"><value>text/plain; charset=utf-8</value></set-header>
                    <set-body>The link is invalid or has expired.</set-body>
                </return-response>
            </when>
        </choose>
$oneTime        <set-backend-service base-url="$account/$($op.Container)" />
        <rewrite-uri template="/{path}" copy-unmatched-params="false" />
        <authentication-managed-identity resource="https://storage.azure.com/" />
        <set-header name="x-ms-version" exists-action="override"><value>2023-11-03</value></set-header>
    </inbound>
    <backend><forward-request /></backend>
    <outbound>
        <choose>
            <when condition="@(context.Response.StatusCode == 200)">
                <set-header name="Content-Disposition" exists-action="override"><value>$disposition</value></set-header>
                <set-header name="Cache-Control" exists-action="override"><value>$cache</value></set-header>
            </when>
            <otherwise>
                <!-- No storage error details to the browser. -->
                <set-header name="Content-Type" exists-action="override"><value>text/plain; charset=utf-8</value></set-header>
                <set-body>@(context.Response.StatusCode == 404 ? &quot;Not found.&quot; : &quot;The file could not be read.&quot;)</set-body>
            </otherwise>
        </choose>
        <set-header name="x-ms-request-id" exists-action="delete" />
        <set-header name="x-ms-version" exists-action="delete" />
        <set-header name="x-ms-creation-time" exists-action="delete" />
        <set-header name="x-ms-lease-status" exists-action="delete" />
        <set-header name="x-ms-lease-state" exists-action="delete" />
        <set-header name="x-ms-blob-type" exists-action="delete" />
        <set-header name="x-ms-server-encrypted" exists-action="delete" />
        <set-header name="Server" exists-action="delete" />
        <set-header name="apim-request-id" exists-action="delete" />
    </outbound>
    <on-error>
        <set-header name="apim-request-id" exists-action="delete" />
    </on-error>
</policies>
"@
        Invoke-Arm PUT "$opPath/policies/policy?api-version=$ApimApiVersion" @{ properties = @{ format = 'rawxml'; value = $policy } } | Out-Null
        Write-Note "Operation GET /$($a.Path)/files/$($op.Kind)/{*path} (signed link$(if ($op.OneTime) { ', one-time' })) -> $account/$($op.Container)"
    }
    Set-FileLinkSettings $Cfg
}

function Deploy-Apim($Cfg) {
    $a = $Cfg.Apim
    Write-Step "Deploy APIM API $($a.ApiId) (path /$($a.Path)) on $($a.Name)"

    if ($a.ManageNamedValues) {
        Set-ApimNamedValue $Cfg $a.UrlNamedValue "https://$($Cfg.FunctionApp.Name).azurewebsites.net/api" $false
        if (-not $Cfg.FunctionApp.TokenAuth) {   # with TokenAuth the policy uses no key
            $fa = "$(Get-ResourceGroupPath $Cfg)/providers/Microsoft.Web/sites/$($Cfg.FunctionApp.Name)"
            $key = (Invoke-Arm POST "$fa/host/default/listkeys?api-version=2022-03-01").functionKeys.default
            if (-not $key) { throw "Could not read the default host key of $($Cfg.FunctionApp.Name)" }
            Set-ApimNamedValue $Cfg $a.KeyNamedValue $key $true
        }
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
    # Re-done after every import of the spec (operations outside it are not touched by the import).
    if ($a.BlobOperations) { Deploy-ApimBlobOperations $Cfg }
    $gateway = Get-AzValue apim show -g $Cfg.ResourceGroup -n $a.Name --query gatewayUrl -o tsv
    Write-Note "Callers use $gateway/$($a.Path)"
}
