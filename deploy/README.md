# Deploy scripts

Deploy dev and test from your own machine. Run them in Windows PowerShell from the repository root.

| Script | What it does |
|---|---|
| `setup-test.ps1` | Creates the test resources and copies dev's data into them. Run it once; re-running it is safe. |
| `deploy-test.ps1` | Deploys the working tree to test: `sql`, `api`, `apim`, `powerplatform` |
| `deploy-dev.ps1` | Deploys the working tree to dev: `sql`, `api`, `apim` |
| `update-dev-flow.ps1`, `build-dev-app.ps1` | History images as bytes and one-time downloads in dev's flow and app. See [History images and downloads (dev)](#history-images-and-downloads-dev). |
| `setup-vnet.ps1 -Environment dev\|test` | Moves the Function App to Flex Consumption in the environment's VNet, so its SQL accepts it only through the VNet. See [Dev SQL network](#dev-sql-network). |
| `setup-private-blob.ps1 -Environment dev\|test` | Closes the environment's image storage like net's: private endpoint, network perimeter, no public access. See [Dev SQL network](#dev-sql-network). |
| `config.dev.ps1`, `config.test.ps1` | All names, URLs and values for each environment. The scripts hardcode none of them. |
| `setup-net.ps1`, `deploy-net.ps1`, `setup-net-flows.ps1`, `build-net-app.ps1`, `config.net.ps1` | The network-isolated copy of dev. See [Net](#net-network-isolated-copy-of-dev). |

```powershell
az login                               # the scripts use your account; nothing is stored
pac auth create                        # once, for -Parts powerplatform
cd tools; npm ci; cd ..                # once: the SQL runner uses tools/node_modules/mssql

.\deploy\setup-test.ps1                # once
.\deploy\deploy-test.ps1               # every time you want test updated
.\deploy\deploy-test.ps1 -Parts api    # only the Function App
.\deploy\deploy-dev.ps1 -Parts api,apim
```

Every script shows what it will change and asks before it starts. Pass `-Yes` to skip the question.

## Environments

| | Dev | Test |
|---|---|---|
| Function App | `func-eds-dev` (Flex Consumption, Central US, VNet `vnet-eds-dev`) | `func-eds-test` (Flex Consumption, Central US, VNet `vnet-eds-test`) |
| SQL | `sql-eds-dev1` / `eds-db` (VNet rule only) | `sql-eds-test1` / `eds-db-test` (VNet rule only) |
| Image storage | `stedsimages1008` (private endpoint + perimeter `nsp-eds-dev`) | `stedsimagestest1013` (private endpoint + perimeter `nsp-eds-test`) |
| APIM API | `eds-data-api`, path `/eds` | `eds-data-api-test`, path `/eds-test` |
| APIM to Function App | APIM's managed identity, no key | APIM's managed identity, no key |
| OCR (Document Intelligence) | `eds-adi-variant`, shared: virtual network rules for both `snet-func` subnets, no keys | same resource |
| Power Platform | smartosc.com (default) | EDS-test |

Both environments use resource group `rg-kietna-1422` and APIM instance `apim-eds-dev`.

### No function key (dev, test)

Since 2026-12-03 APIM reaches `func-eds-dev` and `func-eds-test` without a function key (`FunctionApp.TokenAuth` in `config.dev.ps1` and `config.test.ps1`):

- **APIM:** the `/eds` policy gets an Entra token with APIM's system-assigned managed identity (`<authentication-managed-identity resource="api://652e20e5-…">`, audience `EDS-Package-API`) instead of sending `x-functions-key`. `deploy/lib/apim.ps1` makes that swap (also for `/eds-test`); net keeps the key.
- **Function App:** the routes are `authLevel: anonymous` (`FUNC_AUTH_LEVEL=anonymous`), and `api/src/apimAuth.js` checks every request except `GET /api/health`. It checks the signature against the tenant's signing keys, then the tenant, issuer, audience (`APIM_TOKEN_AUDIENCE`), caller (`APIM_TOKEN_APP_ID`, APIM's identity) and lifetime. Anything else gets 401. Callers' own tokens for `EDS-Package-API` are refused, because they come from another app. If the settings are missing, every request is refused.
- **Settings:** `deploy-dev.ps1 / deploy-test.ps1 -Parts api` sets the four app settings before deploying the code; `-Parts apim` deploys the policy. The access restriction (APIM's IP only) stays.
- **Why in code:** App Service Authentication would need a dedicated app registration, which the deploy account can't create, and its support on Flex Consumption is unclear. The code check works on any plan and is covered by `api/test/apimAuth.test.js`.

To switch another environment without an outage, do it in steps: (1) a policy that sends the token **and** the key, (2) `Deploy-Api $cfg $zip -KeepKey`, which checks the token while still requiring the key, (3) `Set-FunctionTokenAuth $cfg`, which drops the key, (4) `-Parts apim`, (5) delete the key's named value.

### OCR and Document Intelligence (dev, test)

Since 2026-12-07 the flow `EDS-ProcessLabel` in dev reads slips through `POST /eds/ocr/read-voted` (the line-variant vote, `api/src/ocrVariantVote.js`): the Function App calls Document Intelligence (prebuilt-read) itself. Test's backend has the same endpoint (`/eds-test/ocr/read-voted`), but test's flow still calls APIM's OCR API (`/ocr`, Document Intelligence `eds-adi`) until a solution with the new flow is promoted. Remove the OCR API, its named values `di-endpoint` / `ocr-gateway-url` and `eds-adi` only after that.

- **Resource:** `eds-adi-variant` (Central US, S0), shared by `func-eds-dev` and `func-eds-test` (`FunctionApp.Ocr` in both configs). Each slip costs one call plus seven per handwritten line read with low confidence; at most 12 at a time per request (`VARIANT_DI_CONCURRENCY`), 60 s per request (`VARIANT_DEADLINE_MS`).
- **Sign-in:** the Function App's managed identity (Cognitive Services User). Key authentication is off (`disableLocalAuth`), and `VARIANT_DI_KEY` must not be set.
- **Network:** like the old `eds-adi` (which accepts only APIM's IP), the resource accepts one kind of source: the Function App subnets. `snet-func` of `vnet-eds-dev` and `vnet-eds-test` have the `Microsoft.CognitiveServices` service endpoint, and the resource has selected networks with a virtual network rule for each, no IP rules. Anything else gets 403 "A Virtual Network is configured for this resource", even with a valid role (checked 2026-12-10).
- **Deploy:** `Deploy-Api` runs `Set-OcrAccess` (`deploy/lib/api.ps1`), which adds the service endpoint, the role, this environment's network rule (other environments' rules are kept), turns keys off and sets `VARIANT_DI_ENDPOINT`. It is idempotent, so `deploy-dev.ps1 -Parts api` / `deploy-test.ps1 -Parts api` and `setup-vnet.ps1` keep it in place.
- **From your machine:** the experiment scripts (`experiments/variant_vote`, `ocr_kietna.py`, `tools/run-label-extract.ps1`) can no longer use `eds-adi-variant`: keys are off and your network is not allowed. Use another Document Intelligence resource for experiments, or add your IP for a while and sign in with `az login` (needs a role on the resource).

### Dev SQL network

The same applies to test since 2026-11-30, with test's names (`vnet-eds-test` 10.62.0.0/16, `sql-eds-test1`, `stedsimagestest1013`, `pe-stedsimagestest1013-blob`, `nsp-eds-test`, `log-eds-test`). Both scripts take `-Environment dev|test`.

Since 2026-11-30 `sql-eds-dev1` has no firewall rules at all: no "Allow Azure services" and no IP rules. Its only rule is the VNet rule `allow-vnet-eds-dev-snet-func`. `func-eds-dev` reaches it from `snet-func` through the `Microsoft.Sql` service endpoint. Linux Consumption can't join a VNet, so `setup-vnet.ps1` deleted the app and created it again on Flex Consumption, with the same name, settings, database permissions and APIM key. For test it also moved `func-eds-test` from East US to Central US, since a SQL service endpoint only works in the VNet's region. `func-eds-blob-dev` was deleted. `func-eds-testguide` (database `eds-db-testguide`) is not in the VNet and can no longer reach SQL.

- **Deploy scripts:** a script that runs SQL (`-Parts sql`, `-SqlFile`) adds a rule for your IP, `deploy-<windows user>`, when it is blocked. Remove it afterwards with `.\deploy\setup-vnet.ps1 -Environment <dev|test> -LockSql`, which removes every IP rule.
- **Query editor / SSMS:** add a rule for your IP in the portal, and remove it when you are done.

Since the same day the image storage `stedsimages1008` is closed like net's (`setup-private-blob.ps1`). Its public network access is `SecuredByPerimeter`, and only two paths reach it:

- **`func-eds-dev`:** through the private endpoint `pe-stedsimages1008-blob` in `snet-pe`, for uploads, previews, full images and CSV files. The private DNS zone `privatelink.blob.core.windows.net` is shared by dev, test and net, and linked to all three VNets.
- **APIM:** for the signed file links, through perimeter `nsp-eds-dev` (inbound rule `allow-apim`, access logs in `log-eds-dev`).

Everything else gets 403, even with valid credentials. That includes the portal's blob browser, Storage Explorer, `az storage blob ...`, `setup-net.ps1`'s image copy from dev and `setup-test.ps1`'s. For a one-off job from your machine, set the association back to Learning (or add your IP to the perimeter profile), then run `.\deploy\setup-private-blob.ps1 -Environment <dev|test> -EnforcePerimeter` again.

## SQL scripts

The numbered scripts at the repository root (`17_something.sql` and later) are the migrations. `-Parts sql` runs each script that the database has not run yet, in number order. Each script runs in its own transaction, so a script that fails changes nothing. The script names are recorded in `dbo.deploy_log`.

- **First run against dev:** the scripts up to now were run by hand, so record them first with `.\deploy\deploy-dev.ps1 -Parts sql -BaselineSql`. That runs nothing. `setup-test.ps1` records them on test automatically.
- **A script you already ran by hand on dev:** run `-BaselineSql` again on dev so it isn't run twice.
- **Don't name dev's resources in new scripts.** Use `$(FUNC_APP)` for the Function App's database user and `$(BLOB_ACCOUNT_URL)` for the image storage. The values come from the config file. `config.test.ps1` also rewrites `func-eds-dev` and the dev storage URL in older-style scripts, but don't rely on that.
- **Never recreate the Function App's database user in a migration.** The user's SID differs between environments. `setup-test.ps1` creates it.
- **Dev has no `dbo.deploy_log` yet** (2026-11): `-Parts sql` on dev would run every script from `17_*` again. Until `-BaselineSql` has been run there, run single scripts with `-SqlFile`, e.g. `.\deploy\deploy-dev.ps1 -Parts sql -SqlFile 25_history_image_get.sql`.
- **Scripts that can't run inside a transaction** (e.g. `ALTER DATABASE`): make the first line `-- deploy: no-transaction`.

## History images and downloads (dev)

The History screen gets images as bytes, not links. Every download link works once and lives 60 seconds.

| What | How |
|---|---|
| Previews | `historyList` with `image_mode=inline`: `preview_url` is the 320 px preview as a data URI. `image_in_blob` is true for images in Blob Storage, whose `image_url` is then hidden. |
| Full image | `GET /history/{id}/image` (flow action `historyImage`): `{ image: "data:...", content_type, bytes, original }` |
| Image download | `GET /history/{id}/image/download-link` (flow action `historyImageDownload`): a new link for each click of ⬇ ダウンロード in the image viewer |
| CSV downloads | History and Employee export, and the import error file: as before, but the link is the one-time APIM link |

Download links are signed APIM links (`/eds/files/image-downloads/...`, `/eds/files/exports/...`), like the net stack's (see [Signed file links](#signed-file-links)). APIM checks the signature and the 60-second expiry and lets each link through once: its signature goes into APIM's built-in cache, and a second request gets 403 "This link has already been used". APIM reads the blob with its managed identity. Callers that do not send `image_mode=inline` (an app not updated yet) get `/eds/files/images/...` view links (15 minutes, not one-time) instead of SAS links.

```powershell
.\deploy\deploy-dev.ps1 -Parts sql -SqlFile 25_history_image_get.sql   # sp_history_image_get
.\deploy\deploy-dev.ps1 -Parts api,apim   # code; file operations, key eds-link-key, link settings on func-eds-dev
.\deploy\update-dev-flow.ps1              # EDS-APIManagement1: image_mode, historyImage, historyImageDownload
.\deploy\build-dev-app.ps1                # deploy/.out/app-dev/EDS-App-Desktop-phase2.msapp
```

`update-dev-flow.ps1` saves the flow as it was before the change to `deploy/.out/flow-backup/`. That file contains the client secret. Open the `.msapp` in Power Apps Studio over `EDS-App-Desktop-phase2` (File > Open > Browse), then Save and Publish.

- **The import error file** is downloaded by the popup's OK button. With a 60-second link, a user who leaves the popup open longer gets 403.
- **One-time is per APIM instance and not durable:** an APIM restart forgets the used links. They still end at their expiry.

## Power Platform

People edit the app and flows in dev, so dev is the source. Nothing is deployed to dev. `deploy-test.ps1 -Parts powerplatform` works like this:

1. Exports the `EDSPADelivery` solution from dev as managed. EDS-test already has it as managed.
2. Replaces dev's IDs with test's in the flows and inside the canvas app's `.msapp`, using the `Replace` list in `config.test.ps1`:
   - API path `/eds/` → `/eds-test/`
   - Reception SharePoint site and its Documents library → Test-Reception
   - Teams *Notification / RnD* → *Test-Notification / channel notification*
   - Planner *EDS-Planner* → *EDS-Planner-test*

   The flows and the app contain these IDs directly; they don't read environment variables. The EDSProcessLabel2 site (PackageSlipLog, EmployeeList, UnknownImage, UploadedImage) stays shared with dev.
   The app calls `EDS-APIManagement1` and `EDS-EmployeeImport` through links made before those flows were in the solution, which only work in dev (in test: `FlowNotFound`). The script links them to the solution's flows, in the app and in its solution metadata.
3. Raises the version above the one installed in EDS-test.
4. Imports it into EDS-test, using that environment's connections and the environment variable values in `config.test.ps1`.

**Only what is in the solution is deployed.** Add these to `EDSPADelivery` in dev once (make.powerapps.com → Solutions → EDS-PA-Delivery → Add existing):

- Canvas app `EDS-App-Desktop-phase2`
- Cloud flows `EDS-APIManagement1` and `EDS-EmployeeImport`. These sit outside Dataverse, so add them from that tab.

Until you do, the script warns that they are missing. Test then has no API flow, and an app outside the solution would call dev's flows.

The exported solution contains the flows' client secret. It is written to `deploy/.out/` (git-ignored) and deleted after the import.

## If something fails

- **The test database:** `eds-db-test` is a free-offer database configured like dev's `eds-db` (serverless Gen5, 0.5–2 vCores, 32 GB, pauses after 60 idle minutes). It gets 100,000 vCore-seconds a month and pauses, without charge, when they run out. SqlPackage fills it with dev's schema and data, but only while it has no tables, so a re-run never overwrites test data. To start over from dev's current data, use `-RecopyDatabase`.
- **SqlPackage fails during Publish:** the database is left partly filled. Re-run with `-RecopyDatabase` after fixing the cause.
- **`func-eds-test` region:** it ran in East US on Linux Consumption until 2026-11-30, because Azure did not let this subscription create Consumption plans in Central US. Flex Consumption apps can be created there, so it now runs in Central US with its storage, database and VNet.
- **The SQL firewall blocks you:** the scripts add a rule named `deploy-<your Windows user>` for your current IP automatically.

## Net: network-isolated copy of dev

A separate copy of dev in which the database and the image storage cannot be reached from the internet. It shares the resource group, `apim-eds-dev` and the AI services with dev. Everything else is its own, in **Central US**.

| | Dev | Net |
|---|---|---|
| Function App | `func-eds-dev` (Linux Consumption) | `func-eds-net` (**Flex Consumption**, VNet integration into `vnet-eds-net/snet-func`) |
| SQL | `sql-eds-dev1` / `eds-db`, Azure services allowed | `sql-eds-net2` / `eds-db-net`, **no** "Allow Azure services": a VNet rule for `snet-func` (service endpoint `Microsoft.Sql`) and an IP rule for your machine |
| Image storage | `stedsimages1008`, public endpoint + SAS links | `stedsimagesnet1125`: private endpoint in `snet-pe` for uploads, network security perimeter `nsp-eds-net` for downloads (APIM's IP only) |
| APIM API | `eds-data-api`, `/eds` | `eds-data-api-net`, `/eds-net`, plus the signed-link operations `GET /eds-net/files/images/{*path}`, `/files/image-downloads/{*path}` and `/files/exports/{*path}` |
| Flows | `EDS-APIManagement1`, `EDS-EmployeeImport`, `EDS-NotifySelected`, `EDS-ProcessLabel`, `EDS-PlannerStatusSync` | the same names with `-net`, in dev's environment |
| App | `EDS-App-Desktop-phase2` | `EDS-App-Desktop-phase2-net`, in dev's environment |

SharePoint, Teams and Planner are shared with dev.

```
Upload:   app -> EDS-NotifySelected-net -> APIM /eds-net/images -> func-eds-net -> private endpoint -> blob
Download: 1. app -> EDS-APIManagement1-net (token) -> APIM /eds-net -> func-eds-net: returns a signed link
          2. browser -> APIM /eds-net/files/... (checks signature + expiry) -> APIM's managed identity -> perimeter rule -> blob
SQL:      func-eds-net -> snet-func (service endpoint) -> sql-eds-net2 VNet rule
```

The perimeter only concerns downloads. The function's uploads arrive through the private endpoint, which the perimeter does not filter.

### Signed file links

The storage is not public, so there are no SAS links. With `BLOB_LINK_BASE_URL` and `BLOB_LINK_KEY` set, the function returns signed APIM links instead, in the same fields the app already reads: `preview_url`, `image_blob_url`, `file.url` and `errorFile.url`. History rows also get `image_download_url` for the image viewer's download button:

```
https://apim-eds-dev.azure-api.net/eds-net/files/images/2026/11/<id>_preview.jpg?se=<unix expiry>&sig=<signature>
sig = base64url(HMAC-SHA256(key, "<images|image-downloads|exports>/<blob path>\n<se>"))
```

Getting the link (step 1) goes through the existing flow and needs the API token. Opening the link (step 2) needs no token: the browser opens it from the Image control or `Download()`. The APIM operation:

- refuses with **403** any link whose signature does not match, that has expired, or that lives longer than `LinkMaxSeconds` (1 hour);
- reads the blob with APIM's managed identity;
- streams it back: images `inline` with `Cache-Control: private, max-age=600`; image downloads and CSV files as `attachment; filename="..."` with `no-store`. Storage error details are not passed on.

The link kind is part of the signature, so a view link cannot be turned into a download link or back.

The flows need no change for files. The app handles these links like the SAS links before; the only addition is the **⬇ ダウンロード** button in the History image viewer, next to ✕ 閉じる, which `build-net-app.ps1` adds. It is hidden for old images that are not in Blob Storage.

| Setting on `func-eds-net` | Value |
|---|---|
| `BLOB_LINK_IMAGE_SECONDS` | `900`: previews and full images. The History page stays open, and the gallery reloads images. |
| `BLOB_LINK_DOWNLOAD_SECONDS` | `60`: CSV files. The app downloads at once; this leaves time for the flow. |
| `BLOB_LINK_KEY` | Made by `setup-net.ps1`. The same value is in APIM's secret named value `net-link-key`. Not in any file. |

A link is a bearer link: anyone who has it can use it until it expires. `.\deploy\setup-net.ps1 -RotateLinkKey` replaces the key in both places, which invalidates every link handed out so far.

### Setting it up

```powershell
.\deploy\setup-net.ps1                     # Azure resources, dev's data and images; perimeter in Learning mode
.\deploy\deploy-net.ps1                    # code, SQL scripts, APIM API and signed-link operations
.\deploy\setup-net-flows.ps1               # the five -net flows, from the live dev flows
.\deploy\build-net-app.ps1                 # deploy/.out/app-net/EDS-App-Desktop-phase2-net.msapp
.\deploy\setup-net.ps1 -EnforcePerimeter   # after testing: only APIM and the private endpoint reach the storage
```

Open the `.msapp` in Power Apps Studio (File > Open > Browse), then File > Save as `EDS-App-Desktop-phase2-net`, allow the connections and publish.

To pick up later changes to dev's flows or app, run `setup-net-flows.ps1` or `build-net-app.ps1` again. Both start from the live dev version.

- **Region:** everything is in one region, because a SQL service endpoint only reaches servers in the VNet's region. In 2026-11 this subscription could not create SQL servers in East US, so the stack is in Central US. Flex Consumption apps can be created there; Consumption plans cannot.
- **Your machine and the storage:** once the perimeter is Enforced, your own `az storage blob` commands are refused. To copy images again, add your IP as a perimeter inbound rule, or switch the association back to Learning mode.
- **Perimeter logs:** workspace `log-eds-net`, table `NSPAccessLogs`.
- **`EDS-PlannerStatusSync-net`** runs hourly like dev's. It posts only failures to the shared Teams channel, marked `【EDS-net】`.
