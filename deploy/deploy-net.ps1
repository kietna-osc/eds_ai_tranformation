<#
.SYNOPSIS
  Deploys the current working tree to the network-isolated copy of dev ("net").

.DESCRIPTION
  Run setup-net.ps1 once first. Parts, run in this order:
    sql   new NN_*.sql scripts at the repository root -> sql-eds-net2/eds-db-net
    api   api/ -> func-eds-net (Flex Consumption)
    apim  apim/eds-data-api.* -> API eds-data-api-net (path /eds-net) on apim-eds-dev, the named
          values holding func-eds-net's URL and key, and the signed-link operations
          GET /eds-net/files/images/{*path} and GET /eds-net/files/exports/{*path}
  The Power Automate copies are made by setup-net-flows.ps1.

.EXAMPLE
  .\deploy\deploy-net.ps1
.EXAMPLE
  .\deploy\deploy-net.ps1 -Parts api
#>
param(
    [ValidateSet('sql', 'api', 'apim')]
    [string[]]$Parts = @('sql', 'api', 'apim'),
    [switch]$BaselineSql,
    [switch]$Yes
)
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$cfg = & (Join-Path $PSScriptRoot 'config.net.ps1')

Assert-AzureLogin $cfg
Confirm-Run @"
Deploy to NET: $($Parts -join ', ')
  Function App  $($cfg.FunctionApp.Name)
  SQL           $($cfg.Sql.ServerName)/$($cfg.Sql.Database)$(if ($BaselineSql) { ' (baseline only)' })
  APIM API      $($cfg.Apim.Name)/$($cfg.Apim.ApiId) (path /$($cfg.Apim.Path)) + blob operations
"@ -Yes:$Yes

if ($Parts -contains 'sql')  { Deploy-Sql $cfg -Baseline:$BaselineSql }
if ($Parts -contains 'api')  { Deploy-Api $cfg (Build-ApiPackage) }
if ($Parts -contains 'apim') { Deploy-Apim $cfg }
Write-Step 'NET deployment finished'
