<#
.SYNOPSIS
  Creates or updates the "-net" copies of the flows that call the data API, in dev's environment.

.DESCRIPTION
  For each flow in config.net.ps1 (PowerPlatform.Flows): reads the live flow from the Power
  Automate management API, turns it into its -net copy with deploy/lib/flows-net.js (API path
  /eds-net/; file links are signed APIM links) and creates <name>-net, or updates it when it
  exists. The copies use the same connections as dev's flows; SharePoint, Teams and Planner
  stay shared with dev. The live definitions contain the flows' client secret: they are kept
  in deploy/.out only while the script runs.

.EXAMPLE
  .\deploy\setup-net-flows.ps1
#>
param([switch]$Yes)
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$cfg = & (Join-Path $PSScriptRoot 'config.net.ps1')
$pp = $cfg.PowerPlatform

Assert-AzureLogin $cfg
Confirm-Run @"
Create or update in $($pp.Environment):
  $(($pp.Flows | ForEach-Object { "$_$($pp.Suffix)" }) -join ', ')
  from the live flows of the same name; API path $($pp.ApiBase)
"@ -Yes:$Yes

$base = "https://api.flow.microsoft.com/providers/Microsoft.ProcessSimple/environments/$($pp.Environment)"
$headers = @{ Authorization = "Bearer $(Get-AccessToken 'https://service.flow.microsoft.com/')" }
function Invoke-Flow([string]$Method, [string]$Path, [string]$JsonBody) {
    $p = @{ Method = $Method; Uri = "$base$Path"; Headers = $headers; UseBasicParsing = $true }
    if ($JsonBody) { $p.Body = [Text.Encoding]::UTF8.GetBytes($JsonBody); $p.ContentType = 'application/json; charset=utf-8' }
    $r = Invoke-WebRequest @p
    [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
}

$all = @()
$next = "/flows?api-version=2016-11-01"
while ($next) {
    $page = (Invoke-Flow GET $next) | ConvertFrom-Json
    $all += $page.value
    $next = if ($page.nextLink) { $page.nextLink.Substring($page.nextLink.IndexOf('/flows')) } else { $null }
}
$byName = @{}
foreach ($f in $all) { $byName[$f.properties.displayName] = $f.name }

$dir = New-CleanDir (Join-Path $OutRoot 'flows-net-work')   # client secret inside; deleted below
$varsFile = Join-Path $dir 'vars.json'
Write-Utf8File $varsFile (@{ suffix = $pp.Suffix; replace = $pp.Replace; apiBase = $pp.ApiBase } | ConvertTo-Json)
try {
    foreach ($name in $pp.Flows) {
        Write-Step "$name -> $name$($pp.Suffix)"
        if (-not $byName[$name]) { throw "Flow $name not found in $($pp.Environment)" }
        $liveFile = Join-Path $dir "$name.live.json"
        $outFile = Join-Path $dir "$name.net.json"
        Write-Utf8File $liveFile (Invoke-Flow GET "/flows/$($byName[$name])?api-version=2016-11-01")
        & { $ErrorActionPreference = 'Continue'; & node (Join-Path $PSScriptRoot 'lib\flows-net.js') $liveFile $outFile $varsFile } |
            ForEach-Object { Write-Note "$_" }
        if ($LASTEXITCODE -ne 0) { throw "flows-net.js failed for $name" }
        $body = [IO.File]::ReadAllText($outFile)
        $target = "$name$($pp.Suffix)"
        if ($byName[$target]) {
            Invoke-Flow PATCH "/flows/$($byName[$target])?api-version=2016-11-01" $body | Out-Null
            Write-Note "Updated $target ($($byName[$target]))"
        } else {
            $created = (Invoke-Flow POST "/flows?api-version=2016-11-01" $body) | ConvertFrom-Json
            $byName[$target] = $created.name
            Write-Note "Created $target ($($created.name))"
        }
    }
} finally { Remove-Item $dir -Recurse -Force }

Write-Step 'Flow copies'
foreach ($name in $pp.Flows) { Write-Note ("{0,-28} {1}" -f "$name$($pp.Suffix)", $byName["$name$($pp.Suffix)"]) }
