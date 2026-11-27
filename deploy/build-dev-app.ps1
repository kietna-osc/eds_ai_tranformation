<#
.SYNOPSIS
  Builds EDS-App-Desktop-phase2.msapp with History images as bytes and one-time downloads.

.DESCRIPTION
  Downloads dev's current EDS-App-Desktop-phase2 (its last saved version, through the Power
  Apps API with your az login), unpacks it, applies deploy/lib/app-images.js and packs it to
  deploy/.out/app-dev/EDS-App-Desktop-phase2.msapp:
    - the History list asks for previews as bytes (image_mode=inline)
    - the viewer shows the full image as bytes (flow action historyImage)
    - a download button in the viewer gets a new one-time link per click (historyImageDownload)
  Needs update-dev-flow.ps1 (the flow actions) and deploy-dev.ps1 -Parts api,apim first.
  Then, in Power Apps Studio: open EDS-App-Desktop-phase2, File > Open > Browse > the .msapp,
  Save, Publish.

.EXAMPLE
  .\deploy\build-dev-app.ps1
#>
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$cfg = & (Join-Path $PSScriptRoot 'config.dev.ps1')
$environment = 'Default-d4e484ed-0018-471f-b7c2-3265f48203f3'   # smartosc.com (default), dev's environment
$appName = 'EDS-App-Desktop-phase2'

Assert-AzureLogin $cfg
$dir = New-CleanDir (Join-Path $OutRoot 'app-dev')

Write-Step "Download $appName from $environment"
$paToken = Get-AccessToken 'https://service.powerapps.com/'
$apps = Invoke-RestMethod -Headers @{ Authorization = "Bearer $paToken" } `
    "https://api.powerapps.com/providers/Microsoft.PowerApps/apps?api-version=2016-11-01&`$filter=environment%20eq%20'$environment'"
$app = @($apps.value | Where-Object { $_.properties.displayName -eq $appName })
if ($app.Count -ne 1) { throw "Expected one app named $appName, found $($app.Count)" }
$detail = Invoke-RestMethod -Headers @{ Authorization = "Bearer $paToken" } `
    "https://api.powerapps.com/providers/Microsoft.PowerApps/apps/$($app[0].name)?api-version=2016-11-01"
$doc = $detail.properties.appUris.documentUri.value
if (-not $doc) { throw "The Power Apps API returned no document link for $appName" }
$devMsapp = Join-Path $dir 'dev.msapp'
Invoke-WebRequest -UseBasicParsing $doc -OutFile $devMsapp
Write-Note "Version $($detail.properties.appVersion) ($([math]::Round((Get-Item $devMsapp).Length / 1KB)) KB)"

Write-Step 'Unpack, change, pack'
$src = Join-Path $dir 'src'
Invoke-Pac canvas unpack --msapp $devMsapp --sources $src
& { $ErrorActionPreference = 'Continue'; & node (Join-Path $PSScriptRoot 'lib\app-images.js') $src } | ForEach-Object { Write-Note "$_" }
if ($LASTEXITCODE -ne 0) { throw 'app-images.js failed' }
$out = Join-Path $dir "$appName.msapp"
Invoke-Pac canvas pack --msapp $out --sources $src
Write-Note "Built $out"
Write-Note "Power Apps Studio: open $appName, File > Open > Browse > this file, Save, Publish."
