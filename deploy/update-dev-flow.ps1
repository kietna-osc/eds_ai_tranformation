<#
.SYNOPSIS
  Adds the History image actions to dev's live EDS-APIManagement1 flow.

.DESCRIPTION
  Reads the live flow from the Power Automate management API, applies
  deploy/lib/flow-images.js and saves it in place (PATCH):
    historyList           passes image_mode, so the app gets previews as bytes
    historyImage          full image as bytes (GET /history/{id}/image)
    historyImageDownload  a new one-time download link (GET /history/{id}/image/download-link)
  Safe to run again. The flow before the change is saved to
  deploy/.out/flow-backup/ (git-ignored). It contains the flow's client secret: delete it
  once the change is confirmed. To undo, PATCH that file's properties.definition back.

.EXAMPLE
  .\deploy\update-dev-flow.ps1
#>
param([string]$Flow = 'EDS-APIManagement1', [switch]$Yes)
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$cfg = & (Join-Path $PSScriptRoot 'config.dev.ps1')
$environment = 'Default-d4e484ed-0018-471f-b7c2-3265f48203f3'   # smartosc.com (default), dev's environment

Assert-AzureLogin $cfg
Confirm-Run "Update the live flow $Flow in $environment (History image actions)." -Yes:$Yes

$base = "https://api.flow.microsoft.com/providers/Microsoft.ProcessSimple/environments/$environment"
$headers = @{ Authorization = "Bearer $(Get-AccessToken 'https://service.flow.microsoft.com/')" }
function Invoke-Flow([string]$Method, [string]$Path, [string]$JsonBody) {
    $p = @{ Method = $Method; Uri = "$base$Path"; Headers = $headers; UseBasicParsing = $true }
    if ($JsonBody) { $p.Body = [Text.Encoding]::UTF8.GetBytes($JsonBody); $p.ContentType = 'application/json; charset=utf-8' }
    $r = Invoke-WebRequest @p
    [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
}

$id = $null
$next = '/flows?api-version=2016-11-01'
while ($next -and -not $id) {
    $page = (Invoke-Flow GET $next) | ConvertFrom-Json
    $id = ($page.value | Where-Object { $_.properties.displayName -eq $Flow } | Select-Object -First 1).name
    $next = if ($page.nextLink) { $page.nextLink.Substring($page.nextLink.IndexOf('/flows')) } else { $null }
}
if (-not $id) { throw "Flow $Flow not found in $environment" }

$backupDir = Join-Path $OutRoot 'flow-backup'
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
$backup = Join-Path $backupDir ("{0}-{1:yyyyMMdd-HHmmss}.json" -f $Flow, (Get-Date))
Write-Utf8File $backup (Invoke-Flow GET "/flows/$($id)?api-version=2016-11-01")
Write-Warn "Saved the current flow to $backup. It contains the client secret; delete it when done."

$out = Join-Path $backupDir "$Flow.patch.json"
try {
    & { $ErrorActionPreference = 'Continue'; & node (Join-Path $PSScriptRoot 'lib\flow-images.js') $backup $out } | ForEach-Object { Write-Note "$_" }
    if ($LASTEXITCODE -ne 0) { throw 'flow-images.js failed' }
    Invoke-Flow PATCH "/flows/$($id)?api-version=2016-11-01" ([IO.File]::ReadAllText($out)) | Out-Null
    Write-Note "Updated $Flow ($id)"
} finally { if (Test-Path $out) { Remove-Item $out -Force } }
