# Dev environment: the system as it runs today. Read by deploy-dev.ps1.
@{
    Name           = 'dev'
    SubscriptionId = '4f338a7a-f335-4d6a-9c7e-c0a53475f408'   # SUB-D1-EDS-DEV
    ResourceGroup  = 'rg-kietna-1422'
    Location       = 'centralus'

    # SQL accepts func-eds-dev only through this VNet (service endpoint + VNet rule on
    # sql-eds-dev1); no "Allow Azure services", no IP rules. Made by setup-dev-vnet.ps1.
    Network = @{
        VNet         = 'vnet-eds-dev'
        AddressSpace = '10.61.0.0/16'
        # Flex Consumption VNet integration: delegated to Microsoft.App/environments.
        # defaultOutboundAccess on, so the app still reaches Entra, storage and the AI services.
        FuncSubnet   = @{ Name = 'snet-func'; Prefix = '10.61.1.0/24' }
        # Image storage (setup-dev-blob.ps1): func-eds-dev reaches stedsimages1008 through this
        # private endpoint. The DNS zone is shared with net (one zone, linked to both VNets).
        PeSubnet        = @{ Name = 'snet-pe'; Prefix = '10.61.2.0/24' }
        DnsZone         = 'privatelink.blob.core.windows.net'
        PrivateEndpoint = 'pe-stedsimages1008-blob'
    }

    # Only the download path: APIM reads the blobs for the signed links (its public IPs).
    # The Function App comes in through the private endpoint, which the perimeter does not filter.
    Perimeter = @{
        Name         = 'nsp-eds-dev'
        Profile      = 'profile-eds-dev'
        Association  = 'assoc-stedsimages1008'
        InboundRule  = 'allow-apim'
        LogWorkspace = 'log-eds-dev'
    }

    FunctionApp = @{
        Name           = 'func-eds-dev'
        PlanType       = 'FlexConsumption'   # Linux Consumption cannot join a VNet (moved 2026-11-30)
        NodeVersion    = '22'
        RuntimeStorage = 'stedsdev31963'     # the Functions host's own storage and deployment packages
        ImageStorage   = 'stedsimages1008'   # its identity gets Storage Blob Data Contributor here
        # No function key (2026-12-03): APIM sends a token from its managed identity, the app checks
        # it in code (api/src/apimAuth.js) and the routes run as authLevel anonymous.
        # Audience: EDS-Package-API, the registration the callers' tokens are for too. Those are
        # still refused by the app: only tokens issued to APIM's identity pass.
        TokenAuth      = @{ AppId = '652e20e5-6a5a-46c6-a42a-67076fcce01e' }   # EDS-Package-API
        # OCR (POST /ocr/read-voted, line-variant vote): the app calls Document Intelligence itself with its
        # managed identity. The resource accepts only the Function App subnets (Microsoft.CognitiveServices
        # service endpoint + virtual network rule) and no keys. Shared with test. Set by Deploy-Api (Set-OcrAccess).
        Ocr            = @{ DiAccount = 'eds-adi-variant' }
        # Download links go through APIM (signed, 60 s, once) instead of SAS links. Set by
        # -Parts apim after the file operations below exist. The signing key, BLOB_LINK_KEY,
        # is made there too and is not kept here.
        LinkSettings = [ordered]@{
            BLOB_EXPORT_CONTAINER      = 'history-exports'
            BLOB_LINK_BASE_URL         = 'https://apim-eds-dev.azure-api.net/eds'
            BLOB_LINK_IMAGE_SECONDS    = '900'   # image links of callers without image_mode=inline
            BLOB_LINK_DOWNLOAD_SECONDS = '60'    # CSV files and the image viewer's download button
        }
    }

    Sql = @{ ServerName = 'sql-eds-dev1'; Database = 'eds-db' }

    # $(NAME) tokens that SQL scripts can use instead of environment-specific names.
    SqlTokens = [ordered]@{
        FUNC_APP         = 'func-eds-dev'
        BLOB_ACCOUNT_URL = 'https://stedsimages1008.blob.core.windows.net'
    }
    SqlReplace = [ordered]@{}

    Apim = @{
        Name              = 'apim-eds-dev'
        ApiId             = 'eds-data-api'
        Path              = 'eds'
        DisplayName       = 'EDS Data API'
        ServiceUrl        = 'https://apim-eds-dev.azure-api.net/eds'   # as live; the policy sets the real backend
        UrlNamedValue     = 'func-eds-url'
        KeyNamedValue     = 'func-eds-key'   # unused while FunctionApp.TokenAuth is set
        ManageNamedValues = $false   # dev's named values already exist and are left alone
        RateLimitPrefix   = ''
        # Signed-link file operations, served by APIM itself (managed identity), not by the
        # function. No token: the browser opens them; the signature and expiry are checked
        # instead (deploy/lib/apim.ps1). Downloads work once.
        BlobOperations = @(
            # Images for callers without image_mode=inline. The History screen gets bytes instead.
            @{ Id = 'file-image';          Kind = 'images';          Container = 'history-images';  DisplayName = 'Image (signed link)';          Download = $false; OneTime = $false }
            @{ Id = 'file-image-download'; Kind = 'image-downloads'; Container = 'history-images';  DisplayName = 'Image download (signed link)'; Download = $true;  OneTime = $true }
            @{ Id = 'file-export';         Kind = 'exports';         Container = 'history-exports'; DisplayName = 'CSV file (signed link)';       Download = $true;  OneTime = $true }
        )
        BlobAccountUrl    = 'https://stedsimages1008.blob.core.windows.net'
        LinkKeyNamedValue = 'eds-link-key'           # secret; same value as func-eds-dev's BLOB_LINK_KEY
        LinkMaxSeconds    = 3600                     # APIM refuses links that live longer than this
    }
}
