<#
.SYNOPSIS
  Builds EDS-App-Desktop-phase2-net.msapp: dev's current app, wired to the -net flows.

.DESCRIPTION
  Run after setup-net-flows.ps1. Downloads EDS-App-Desktop-phase2 from dev's environment
  (pac canvas download), unpacks it, applies deploy/lib/app-net.js (calls go to the -net
  flows) and packs it again to
  deploy/.out/app-net/EDS-App-Desktop-phase2-net.msapp.
  Then, in Power Apps Studio: File > Open > Browse > the .msapp, File > Save as
  EDS-App-Desktop-phase2-net, allow the connections, Publish.

.EXAMPLE
  .\deploy\build-net-app.ps1
#>
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$cfg = & (Join-Path $PSScriptRoot 'config.net.ps1')
$pp = $cfg.PowerPlatform
$appName = "$($pp.App)$($pp.Suffix)"
$appFlows = @('EDS-APIManagement1', 'EDS-EmployeeImport', 'EDS-NotifySelected', 'EDS-ProcessLabel')   # the ones the app calls

Assert-AzureLogin $cfg
$dir = New-CleanDir (Join-Path $OutRoot 'app-net')

Write-Step "Find $($pp.App) and the -net flows in $($pp.Environment)"
$paToken = Get-AccessToken 'https://service.powerapps.com/'
$apps = Invoke-RestMethod -Headers @{ Authorization = "Bearer $paToken" } `
    "https://api.powerapps.com/providers/Microsoft.PowerApps/apps?api-version=2016-11-01&`$filter=environment%20eq%20'$($pp.Environment)'"
$app = @($apps.value | Where-Object { $_.properties.displayName -eq $pp.App })
if ($app.Count -ne 1) { throw "Expected one app named $($pp.App), found $($app.Count)" }

$flowToken = Get-AccessToken 'https://service.flow.microsoft.com/'
$flows = @()
$next = "https://api.flow.microsoft.com/providers/Microsoft.ProcessSimple/environments/$($pp.Environment)/flows?api-version=2016-11-01"
while ($next) { $page = Invoke-RestMethod -Headers @{ Authorization = "Bearer $flowToken" } $next; $flows += $page.value; $next = $page.nextLink }
$ids = [ordered]@{}
foreach ($f in $appFlows) {
    $match = @($flows | Where-Object { $_.properties.displayName -eq "$f$($pp.Suffix)" })
    if ($match.Count -ne 1) { throw "Flow $f$($pp.Suffix) not found; run setup-net-flows.ps1 first" }
    $ids[$f] = $match[0].name
    Write-Note "$f$($pp.Suffix)  $($match[0].name)"
}

Write-Step "Download and unpack $($pp.App)"
$devMsapp = Join-Path $dir 'dev.msapp'
$src = Join-Path $dir 'src'
Push-Location $dir
try {
    Invoke-Pac canvas download --name $app[0].name --file-name dev.msapp --overwrite
    Wait-FileUnlocked $devMsapp
    Invoke-Pac canvas unpack --msapp $devMsapp --sources $src
} finally { Pop-Location }

Write-Step "Wire it to the -net flows"
$vars = Join-Path $dir 'vars.json'
Write-Utf8File $vars (@{ appName = $appName; suffix = $pp.Suffix; flows = $ids } | ConvertTo-Json)
& { $ErrorActionPreference = 'Continue'; & node (Join-Path $PSScriptRoot 'lib\app-net.js') $src $vars } | ForEach-Object { Write-Note "$_" }
if ($LASTEXITCODE -ne 0) { throw 'app-net.js failed' }

Write-Step "Pack $appName.msapp"
$out = Join-Path $dir "$appName.msapp"
Invoke-Pac canvas pack --msapp $out --sources $src
Write-Note "Built $out"
Write-Note "Power Apps Studio: File > Open > Browse > this file; File > Save as '$appName'; allow the connections; Publish."
