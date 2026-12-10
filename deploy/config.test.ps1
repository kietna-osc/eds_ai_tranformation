# Test environment. Shares the resource group and the APIM instance with dev;
# every other resource is its own, named with "test". Read by setup-test.ps1
# and deploy-test.ps1.
@{
    Name           = 'test'
    SubscriptionId = '4f338a7a-f335-4d6a-9c7e-c0a53475f408'   # SUB-D1-EDS-DEV
    ResourceGroup  = 'rg-kietna-1422'
    Location       = 'centralus'

    # As dev: SQL accepts func-eds-test only through this VNet, the image storage only through
    # its private endpoint (and APIM through the perimeter). Made by setup-vnet.ps1 and
    # setup-private-blob.ps1 -Environment test.
    Network = @{
        VNet            = 'vnet-eds-test'
        AddressSpace    = '10.62.0.0/16'
        FuncSubnet      = @{ Name = 'snet-func'; Prefix = '10.62.1.0/24' }   # Flex integration; Microsoft.Sql + Microsoft.CognitiveServices endpoints
        PeSubnet        = @{ Name = 'snet-pe';   Prefix = '10.62.2.0/24' }
        DnsZone         = 'privatelink.blob.core.windows.net'                 # shared with dev and net
        PrivateEndpoint = 'pe-stedsimagestest1013-blob'
    }
    Perimeter = @{
        Name         = 'nsp-eds-test'
        Profile      = 'profile-eds-test'
        Association  = 'assoc-stedsimagestest1013'
        InboundRule  = 'allow-apim'
        LogWorkspace = 'log-eds-test'
    }

    FunctionApp = @{
        Name           = 'func-eds-test'
        RuntimeStorage = 'stedstest1013'    # the Functions host's own storage and deployment packages
        # Flex Consumption in Central US, as dev (moved 2026-11-30 from Linux Consumption in East US:
        # Consumption cannot join a VNet, and a SQL service endpoint only works in the VNet's region).
        PlanType       = 'FlexConsumption'
        NodeVersion    = '22'
        ImageStorage   = 'stedsimagestest1013'   # its identity gets Storage Blob Data Contributor here
        # No function key (2026-12-03), as dev: APIM sends a token from its managed identity, the app
        # checks it in code (api/src/apimAuth.js) and the routes run as authLevel anonymous.
        TokenAuth      = @{ AppId = '652e20e5-6a5a-46c6-a42a-67076fcce01e' }   # EDS-Package-API
        # OCR (POST /ocr/read-voted): Document Intelligence shared with dev; see config.dev.ps1.
        Ocr            = @{ DiAccount = 'eds-adi-variant' }
        # Download links through APIM (signed, 60 s, once), as dev. Set by -Parts apim.
        LinkSettings = [ordered]@{
            BLOB_EXPORT_CONTAINER      = 'history-exports'
            BLOB_LINK_BASE_URL         = 'https://apim-eds-dev.azure-api.net/eds-test'
            BLOB_LINK_IMAGE_SECONDS    = '900'
            BLOB_LINK_DOWNLOAD_SECONDS = '60'
        }
        Settings = [ordered]@{
            SQL_SERVER            = 'sql-eds-test1.database.windows.net'
            SQL_DATABASE          = 'eds-db-test'
            BLOB_ACCOUNT_URL      = 'https://stedsimagestest1013.blob.core.windows.net'
            BLOB_CONTAINER        = 'history-images'
            BLOB_EXPORT_CONTAINER = 'history-exports'
            BLOB_SAS_MINUTES      = '60'
            BLOB_PREVIEW_WIDTH    = '320'
        }
    }

    ImageStorage = @{ Name = 'stedsimagestest1013'; Containers = @('history-images', 'history-exports') }

    # Created as a free-offer database with the same configuration as dev's eds-db,
    # then filled with eds-db's schema and data.
    Sql = @{
        ServerName  = 'sql-eds-test1'
        Database    = 'eds-db-test'
        Edition     = 'GeneralPurpose'   # serverless Gen5, max 2 / min 0.5 vCores: GP_S_Gen5_2, as dev
        Family      = 'Gen5'
        MaxVcores   = '2'
        MinVcores   = '0.5'
        AutoPauseMinutes = '60'
        MaxSize     = '32GB'
        BackupRedundancy = 'Local'
        Collation   = 'SQL_Latin1_General_CP1_CI_AS'
        FreeOffer   = $true              # 100,000 vCore-seconds a month; pauses (no charge) when used up
    }

    SqlTokens = [ordered]@{
        FUNC_APP         = 'func-eds-test'
        BLOB_ACCOUNT_URL = 'https://stedsimagestest1013.blob.core.windows.net'
    }
    # Literal replacements applied to every SQL script before it runs here, for
    # scripts that name dev's resources directly instead of using $(FUNC_APP) etc.
    SqlReplace = [ordered]@{
        'https://stedsimages1008.blob.core.windows.net' = 'https://stedsimagestest1013.blob.core.windows.net'
        'func-eds-dev'                                  = 'func-eds-test'
    }

    Apim = @{
        Name              = 'apim-eds-dev'           # shared with dev
        ApiId             = 'eds-data-api-test'
        Path              = 'eds-test'
        DisplayName       = 'EDS Data API (test)'
        ServiceUrl        = 'https://func-eds-test.azurewebsites.net/api'
        UrlNamedValue     = 'func-eds-test-url'
        KeyNamedValue     = 'func-eds-test-key'          # unused while FunctionApp.TokenAuth is set
        ManageNamedValues = $true                    # URL (and, without TokenAuth, the host key) set on every deploy
        RateLimitPrefix   = 'test-'                  # own rate-limit counter, separate from dev's
        # Signed-link file operations served by APIM itself, as dev (deploy/lib/apim.ps1).
        BlobOperations = @(
            @{ Id = 'test-file-image';          Kind = 'images';          Container = 'history-images';  DisplayName = 'Image (signed link)';          Download = $false; OneTime = $false }
            @{ Id = 'test-file-image-download'; Kind = 'image-downloads'; Container = 'history-images';  DisplayName = 'Image download (signed link)'; Download = $true;  OneTime = $true }
            @{ Id = 'test-file-export';         Kind = 'exports';         Container = 'history-exports'; DisplayName = 'CSV file (signed link)';       Download = $true;  OneTime = $true }
        )
        BlobAccountUrl    = 'https://stedsimagestest1013.blob.core.windows.net'
        LinkKeyNamedValue = 'test-link-key'          # secret; same value as func-eds-test's BLOB_LINK_KEY
        LinkMaxSeconds    = 3600
    }

    # What setup-test.ps1 copies from dev.
    Source = @{
        SqlServer      = 'sql-eds-dev1'
        Database       = 'eds-db'
        FunctionApp    = 'func-eds-dev'                 # its database user is replaced by func-eds-test's
        ImageStorage   = 'stedsimages1008'
        ImageContainer = 'history-images'
    }

    PowerPlatform = @{
        SourceEnvironment = 'https://org09638faf.crm5.dynamics.com/'   # smartosc.com (default) = dev
        TargetEnvironment = 'https://org41314255.crm7.dynamics.com/'   # EDS-test
        Solution          = 'EDSPADelivery'
        # Warned about when missing from the solution: they are only deployed if they are in it.
        ExpectedComponents = @('EDS-App-Desktop-phase2', 'EDS-APIManagement1', 'EDS-EmployeeImport')
        # Text replaced in the exported flows and in the canvas app (.msapp) before import.
        # The flows and the app hold these IDs directly, not through environment variables.
        Replace = [ordered]@{
            # Function API behind APIM
            'https://apim-eds-dev.azure-api.net/eds/' = 'https://apim-eds-dev.azure-api.net/eds-test/'
            # Since 2026-11-30 the flows build the URL from the base URL variable plus a fixed /eds/
            "(cr1d7_EDSAPIBaseURL)')}/eds/" = "(cr1d7_EDSAPIBaseURL)')}/eds-test/"
            # SharePoint: Reception site -> Test-Reception site, and its Documents library.
            # The site path alone: the app (cmpMatchPanel) holds the host and the path in
            # separate strings, so the full URL would not match there.
            '/sites/Teamresponsibleforreceivingexpressshipments' = '/sites/Test-Reception'
            'f22c3b9e-916b-450c-9494-8645d34e6e92' = '27932a89-aa7b-4239-a408-acd17a1f3b94'
            # Teams: Notification / RnD -> Test-Notification / channel notification
            'ed66985f-fd47-43fe-aaa2-dc487369ac73' = 'c245a31d-364e-4c29-b981-7ef378afd058'
            '19:15c6dceff0ab43958bdf39603b821b69@thread.tacv2' = '19:8hBA_waepabkhb5eRli5pXMEXw2aRgtI1U0PqF63p3U1@thread.tacv2'
            # Planner: EDSProcessLabel / EDS-Planner -> Test-Notification / EDS-Planner-test (same 15 buckets)
            'c21aaf6b-d3d0-4af9-99dc-a4dbba9cc69b' = 'c245a31d-364e-4c29-b981-7ef378afd058'
            'yiKgz9mJbUmRxmNx_gKtg8kAAuHj' = '1PxMhy3aGEq9l9rwwq4B2ckAGA-B'
            # Not mapped, stays shared with dev: the EDSProcessLabel2 site (PackageSlipLog,
            # EmployeeList, UnknownImage, UploadedImage); the current app barely uses it.
        }
        # Environment variable values for EDS-test. A variable not listed gets dev's current
        # value with Replace applied (lib/powerplatform.ps1), so the Reception site/library,
        # Planner and Notification Teams IDs become test's; anything Replace does not know
        # (e.g. the Reception Teams channel) stays dev's. List a variable here to override.
        EnvironmentVariables = [ordered]@{
            cr1d7_SharepointSite = 'https://smartosc0.sharepoint.com/sites/EDSProcessLabel2'   # TODO: test site
            # Added in dev on 2026-11-30 (the app uses them): Reception site and its Documents
            # library -> Test-Reception, as in Replace above.
            cr1d7_EDSTestSite    = 'https://smartosc0.sharepoint.com/sites/Test-Reception'
            cr1d7_EDSTestLibrary = '27932a89-aa7b-4239-a408-acd17a1f3b94'
        }
        # Connection IDs in EDS-test (anhndt's connections). Needed when the solution is
        # installed fresh; on an upgrade the existing connection references keep theirs.
        ConnectionIds = @{
            cr1d7_sharedexcelonlinebusiness_8d0a4 = 'shared-excelonlinebu-0a916d41-4715-452a-bc6a-ad0b84f99ae3'
            cr1d7_sharedplanner_bc1dd             = 'shared-planner-413ed5ab-f01f-4d32-b19b-9a794f14775b'
            cr1d7_sharedsharepointonline_a7051    = 'shared-sharepointonl-51767cac-bab7-40e6-bfe9-7b40725262f0'
            cr1d7_sharedteams_76c77               = 'shared-teams-43a39f62-a18d-4ff5-aa23-aea9c90630b2'
        }
    }
}
