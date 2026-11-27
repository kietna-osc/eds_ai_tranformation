# Dev environment: the system as it runs today. Read by deploy-dev.ps1.
@{
    Name           = 'dev'
    SubscriptionId = '4f338a7a-f335-4d6a-9c7e-c0a53475f408'   # SUB-D1-EDS-DEV
    ResourceGroup  = 'rg-kietna-1422'
    Location       = 'centralus'

    FunctionApp = @{
        Name = 'func-eds-dev'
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
        KeyNamedValue     = 'func-eds-key'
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
