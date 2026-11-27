# Network-isolated copy of dev ("net"). Read by setup-net.ps1 and deploy-net.ps1.
# Shares the resource group, the APIM instance and the AI services with dev; every other
# resource is its own, named with "net", in Central US.
#
#   Upload:   flow -> APIM /eds-net -> func-eds-net (VNet integration) -> private endpoint -> blob
#   Download: 1. the flow asks the API (token) -> func-eds-net returns a signed, short-lived link
#             2. the browser opens it: APIM /eds-net/files/... checks the signature, reads the
#                blob with its managed identity -> NSP inbound IP rule -> blob
#   SQL:      func-eds-net -> snet-func (Microsoft.Sql service endpoint) -> VNet rule on sql-eds-net2
#             No "Allow Azure services". Your machine gets an IP rule (deploy-<user>) when needed.
@{
    Name           = 'net'
    SubscriptionId = '4f338a7a-f335-4d6a-9c7e-c0a53475f408'   # SUB-D1-EDS-DEV
    ResourceGroup  = 'rg-kietna-1422'
    # Everything in one region: VNet integration needs the VNet in the app's region, and a SQL
    # service endpoint only reaches servers in the VNet's region. Central US, as dev's SQL and
    # storage: in 2026-11 this subscription could not create SQL servers in East US, East US 2,
    # West US 2, North Central US or Canada Central ("Provisioning is restricted"), and Flex
    # Consumption apps can be created in Central US (Consumption plans cannot, see README).
    Location       = 'centralus'

    Network = @{
        VNet          = 'vnet-eds-net'
        AddressSpace  = '10.60.0.0/16'
        # Flex Consumption VNet integration: delegated to Microsoft.App/environments.
        # defaultOutboundAccess on, so the app still reaches Entra, Graph and the AI services.
        FuncSubnet    = @{ Name = 'snet-func'; Prefix = '10.60.1.0/24' }
        PeSubnet      = @{ Name = 'snet-pe';   Prefix = '10.60.2.0/24' }
        DnsZone       = 'privatelink.blob.core.windows.net'
        PrivateEndpoint = 'pe-stedsimagesnet1125-blob'
    }

    # Only the download path. The Function App's uploads come in through the private
    # endpoint, which the perimeter does not filter.
    Perimeter = @{
        Name         = 'nsp-eds-net'
        Profile      = 'profile-eds-net'
        Association  = 'assoc-stedsimagesnet1125'
        InboundRule  = 'allow-apim'                 # APIM's public IPs, read from apim-eds-dev
        LogWorkspace = 'log-eds-net'                # NSP access logs
    }

    FunctionApp = @{
        Name           = 'func-eds-net'
        RuntimeStorage = 'stedsnet1125'     # the Functions host's own storage and deployment packages (public)
        PlanType       = 'FlexConsumption'  # Consumption cannot join a VNet
        NodeVersion    = '22'
        Settings = [ordered]@{
            SQL_SERVER            = 'sql-eds-net2.database.windows.net'
            SQL_DATABASE          = 'eds-db-net'
            BLOB_ACCOUNT_URL      = 'https://stedsimagesnet1125.blob.core.windows.net'
            BLOB_CONTAINER        = 'history-images'
            BLOB_EXPORT_CONTAINER = 'history-exports'
            BLOB_PREVIEW_WIDTH    = '320'
            # No SAS links: the storage is not public. Signed links to APIM instead (blobImages.js).
            # The signing key, BLOB_LINK_KEY, is made by setup-net.ps1 and is not kept here.
            BLOB_LINK_BASE_URL         = 'https://apim-eds-dev.azure-api.net/eds-net'
            BLOB_LINK_IMAGE_SECONDS    = '900'   # previews and full images: the History page stays open
            BLOB_LINK_DOWNLOAD_SECONDS = '60'    # CSV files: Download() runs at once; leaves time for the flow
        }
    }

    ImageStorage = @{ Name = 'stedsimagesnet1125'; Containers = @('history-images', 'history-exports') }

    Sql = @{
        ServerName  = 'sql-eds-net2'
        Database    = 'eds-db-net'
        Edition     = 'GeneralPurpose'   # serverless Gen5, max 2 / min 0.5 vCores: GP_S_Gen5_2, as dev
        Family      = 'Gen5'
        MaxVcores   = '2'
        MinVcores   = '0.5'
        AutoPauseMinutes = '60'
        MaxSize     = '32GB'
        BackupRedundancy = 'Local'
        Collation   = 'SQL_Latin1_General_CP1_CI_AS'
        FreeOffer   = $true              # falls back to a normal serverless database if the offer is used up
    }

    SqlTokens = [ordered]@{
        FUNC_APP         = 'func-eds-net'
        BLOB_ACCOUNT_URL = 'https://stedsimagesnet1125.blob.core.windows.net'
    }
    SqlReplace = [ordered]@{
        'https://stedsimages1008.blob.core.windows.net' = 'https://stedsimagesnet1125.blob.core.windows.net'
        'func-eds-dev'                                  = 'func-eds-net'
    }

    Apim = @{
        Name              = 'apim-eds-dev'           # shared with dev and test
        ApiId             = 'eds-data-api-net'
        Path              = 'eds-net'
        DisplayName       = 'EDS Data API (net)'
        ServiceUrl        = 'https://func-eds-net.azurewebsites.net/api'
        UrlNamedValue     = 'func-eds-net-url'
        KeyNamedValue     = 'func-eds-net-key'
        ManageNamedValues = $true                    # set from func-eds-net's host key on every deploy
        RateLimitPrefix   = 'net-'
        # Signed-link file operations, served by APIM itself (managed identity), not by the function.
        # No token: the browser opens them. The signature and expiry are checked instead.
        # Downloads (OneTime) work once.
        BlobOperations = @(
            @{ Id = 'net-file-image';  Kind = 'images';  Container = 'history-images';  DisplayName = 'Image (signed link)'; Download = $false }
            @{ Id = 'net-file-export'; Kind = 'exports'; Container = 'history-exports'; DisplayName = 'CSV file (signed link)'; Download = $true; OneTime = $true }
            # The image viewer's download button: the original image, saved instead of shown.
            @{ Id = 'net-file-image-download'; Kind = 'image-downloads'; Container = 'history-images'; DisplayName = 'Image download (signed link)'; Download = $true; OneTime = $true }
        )
        RemovedOperations  = @('net-image-get', 'net-export-get')   # the earlier token + JSON version
        BlobAccountUrl     = 'https://stedsimagesnet1125.blob.core.windows.net'
        LinkKeyNamedValue  = 'net-link-key'          # secret; same value as func-eds-net's BLOB_LINK_KEY
        LinkMaxSeconds     = 3600                    # APIM refuses links that live longer than this
    }

    # What setup-net.ps1 copies from dev.
    Source = @{
        SqlServer      = 'sql-eds-dev1'
        Database       = 'eds-db'
        FunctionApp    = 'func-eds-dev'                 # its database user is replaced by func-eds-net's
        ImageStorage   = 'stedsimages1008'
        ImageContainer = 'history-images'
    }

    # Clones in dev's environment (smartosc.com default), made by setup-net-flows.ps1.
    # SharePoint, Teams and Planner stay shared with dev.
    PowerPlatform = @{
        Environment = 'Default-d4e484ed-0018-471f-b7c2-3265f48203f3'
        Suffix      = '-net'
        # Every flow that calls the data API. EDS-PlannerStatusSync runs hourly; its copy
        # posts only failures to the shared Teams channel (deploy/lib/flows-net.js).
        Flows       = @('EDS-APIManagement1', 'EDS-EmployeeImport', 'EDS-NotifySelected', 'EDS-ProcessLabel', 'EDS-PlannerStatusSync')
        Replace     = [ordered]@{
            'https://apim-eds-dev.azure-api.net/eds/' = 'https://apim-eds-dev.azure-api.net/eds-net/'
        }
        ApiBase     = 'https://apim-eds-dev.azure-api.net/eds-net/'
        App         = 'EDS-App-Desktop-phase2'
    }
}
