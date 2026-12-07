# Power Platform: promotes the solution from the dev environment to another one.
#
# Dev is where the app and flows are edited, so dev is the source: the solution is
# exported from it as managed, the flows are re-pointed (APIM path, etc.), its
# version is raised above the target's, and it is imported with the target's
# environment variable values and connections.
#
# The export contains the flows' real client secret, so the working folder is
# deleted after the import unless -KeepOutput is given. It is git-ignored either way.

function Get-DataverseRows([string]$EnvUrl, [string]$Query) {
    $base = $EnvUrl.TrimEnd('/')
    $h = @{ Authorization = "Bearer $(Get-AccessToken $base)"; Accept = 'application/json' }
    (Invoke-RestMethod -Headers $h -Uri "$base/api/data/v9.2/$Query").value
}

Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

# Applies every replacement to $Text; adds the number of hits per key to $Hits.
function Update-Text([string]$Text, $Replace, [hashtable]$Hits) {
    foreach ($from in $Replace.Keys) {
        $n = ([regex]::Matches($Text, [regex]::Escape($from))).Count
        if ($n -eq 0) { continue }
        $Text = $Text.Replace($from, $Replace[$from])
        $Hits[$from] += $n
    }
    $Text
}

function Test-Utf8Bom([byte[]]$Bytes) {
    $Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF
}

# A canvas app is a zip (.msapp) whose data sources and connections are JSON inside it.
# Passes each text entry to $Transform (name, text) and rewrites the ones it changes.
function Edit-MsappText([string]$Path, [scriptblock]$Transform) {
    $zip = [IO.Compression.ZipFile]::Open($Path, 'Update')
    try {
        foreach ($entry in @($zip.Entries)) {
            if ($entry.FullName -notmatch '\.(json|yaml|xml)$') { continue }
            $ms = New-Object IO.MemoryStream
            $s = $entry.Open(); try { $s.CopyTo($ms) } finally { $s.Close() }
            $bytes = $ms.ToArray()
            $bom = Test-Utf8Bom $bytes
            $text = (New-Object Text.UTF8Encoding $false).GetString($bytes, [int]$bom * 3, $bytes.Length - [int]$bom * 3)
            $new = & $Transform $entry.FullName $text
            if ($new -ceq $text) { continue }
            $name = $entry.FullName
            $entry.Delete()
            $w = $zip.CreateEntry($name, 'Optimal').Open()
            try { $out = (New-Object Text.UTF8Encoding $bom).GetPreamble() + (New-Object Text.UTF8Encoding $false).GetBytes($new); $w.Write($out, 0, $out.Length) }
            finally { $w.Close() }
        }
    } finally { $zip.Dispose() }
}

function Update-MsappText([string]$Path, $Replace, [hashtable]$Hits) {
    Edit-MsappText $Path { param($name, $text) Update-Text $text $Replace $Hits }
}

# An app that called a flow before the flow was added to the solution links it only by
# its Power Automate ID (workflowName), with no workflowEntityId. That ID exists only in
# dev, so after import the app fails with FlowNotFound. The workflow ID is the same in
# every environment the solution is imported into, so fill it in from the solution:
# in the app's solution metadata (CanvasApps/*.meta.xml: ConnectionReferences and
# CdsDependencies), which is what the imported app uses, and inside the .msapp.
function Set-AppFlowLinks([string]$Folder) {
    $ids = @{}
    foreach ($f in Get-ChildItem (Join-Path $Folder 'Workflows') -File -Filter *.json -ErrorAction SilentlyContinue) {
        $m = [regex]::Match($f.Name, '^(.+)-([0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})\.json$')
        if ($m.Success) { $ids[$m.Groups[1].Value] = $m.Groups[2].Value.ToLowerInvariant() }
    }
    foreach ($meta in Get-ChildItem $Folder -Recurse -File -Filter *.meta.xml | Where-Object { $_.Directory.Name -eq 'CanvasApps' }) {
        $text = [IO.File]::ReadAllText($meta.FullName)
        $new = $text
        foreach ($flow in $ids.Keys) {
            $id = $ids[$flow]
            $linked = [regex]::Replace($new, "(""workflowDisplayName"":\{""value"":""$([regex]::Escape($flow))""\},""workflowEntityId"":)\{\}", "`${1}{""value"":""$id""}")
            if ($linked -ceq $new) { continue }
            $new = $linked
            if ($new -notmatch """dependencyid"":""$id""") {
                $dep = "{`"dependencyid`":`"$id`",`"componenttype`":29,`"componenttypeplatformname`":`"Workflow`"}"
                $new = [regex]::Replace($new, '"cdsdependencies":\[(\s*\])?', { param($m) '"cdsdependencies":[' + $dep + $(if ($m.Groups[1].Success) { ']' } else { ',' }) })
            }
            Write-Note "Linked flow $flow in $($meta.Name) to workflow $id"
        }
        if ($new -cne $text) { [IO.File]::WriteAllText($meta.FullName, $new, (New-Object Text.UTF8Encoding (Test-Utf8Bom ([IO.File]::ReadAllBytes($meta.FullName))))) }
    }
    foreach ($app in Get-ChildItem $Folder -Recurse -File -Filter *.msapp) {
        # flowName -> workflowid, from the app's flow connection references without a workflowEntityId
        $links = @{}
        Edit-MsappText $app.FullName {
            param($name, $text)
            if ($name -eq 'Properties.json') {
                $refs = ($text | ConvertFrom-Json).LocalConnectionReferences | ConvertFrom-Json
                foreach ($r in $refs.PSObject.Properties.Value) {
                    $h = $r.connectionRef.parameterHints
                    if ($r.connectionRef.id -notlike '*/shared_logicflows' -or $h.workflowEntityId.value) { continue }
                    $flow = $h.workflowDisplayName.value
                    if ($ids.ContainsKey($flow)) { $links[$h.workflowName.value] = $ids[$flow] }
                    else { Write-Warn "The app calls flow '$flow', which is not in the solution; it will not be found after import." }
                }
            }
            $text
        }
        if (-not $links.Count) { continue }
        Edit-MsappText $app.FullName {
            param($name, $text)
            foreach ($flowName in $links.Keys) {
                $id = $links[$flowName]; $fn = [regex]::Escape($flowName)
                if ($name -eq 'References\DataSources.json' -or $name -eq 'References/DataSources.json') {
                    $text = [regex]::Replace($text, "(""FlowNameId""\s*:\s*""$fn""\s*,\s*""WorkflowEntityId""\s*:\s*)null", "`${1}""$id""")
                } elseif ($name -eq 'Properties.json') {
                    # LocalConnectionReferences is JSON inside a JSON string, so its quotes are escaped
                    $text = [regex]::Replace($text, "(\\""workflowEntityId\\"":)\{\}(,\\""workflowName\\"":\{\\""value\\"":\\""$fn\\""\})", "`${1}{\""value\"":\""$id\""}`${2}")
                }
            }
            $text
        }
        foreach ($flowName in $links.Keys) { Write-Note "Linked flow $flowName in $($app.Name) to workflow $($links[$flowName])" }
    }
}

# The app finds a flow by its Power Automate ID (workflowName) first; only when that ID
# does not exist does it look up the Dataverse record (workflowEntityId), and that lookup
# needs Read on the record, which Basic User has only for the user's own flows. The
# export puts made-up IDs in workflowName, so in the target every call would take the
# Dataverse route. Put the target's real flow IDs in instead. A flow keeps its ID across
# imports; a flow the target does not have yet is left as exported. Returns the number
# of those, so the caller can import again once the import has created them.
function Set-AppFlowNames([string]$Folder, [string]$Target) {
    $missing = 0
    $names = @{}
    foreach ($w in Get-DataverseRows $Target 'workflows?$select=workflowid,resourceid,name&$filter=category%20eq%205') {
        if ($w.resourceid) { $names[$w.workflowid] = $w }
    }
    $entityRefs = [regex]'"workflowEntityId":\{"value":"([0-9a-f-]{36})"\}'
    foreach ($meta in Get-ChildItem $Folder -Recurse -File -Filter *.meta.xml | Where-Object { $_.Directory.Name -eq 'CanvasApps' }) {
        $text = [IO.File]::ReadAllText($meta.FullName)
        $new = $text
        $set = @{}
        foreach ($id in ($entityRefs.Matches($text) | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)) {
            if (-not $names.ContainsKey($id)) { Write-Note "Workflow $id is not in the target yet; its flow ID is set after the import."; $missing++; continue }
            $flowId = $names[$id].resourceid
            $new = [regex]::Replace($new, "(""workflowEntityId"":\{""value"":""$id""\},""workflowName"":\{""value"":"")[^""]*("")", "`${1}$flowId`${2}")
            $set[$id] = $flowId
            Write-Note "App calls $($names[$id].name) by flow ID $flowId"
        }
        if ($new -cne $text) { [IO.File]::WriteAllText($meta.FullName, $new, (New-Object Text.UTF8Encoding (Test-Utf8Bom ([IO.File]::ReadAllBytes($meta.FullName))))) }
        if (-not $set.Count) { continue }
        foreach ($app in Get-ChildItem $meta.Directory.FullName -File -Filter *.msapp) {
            Edit-MsappText $app.FullName {
                param($name, $text)
                foreach ($id in $set.Keys) {
                    $flowId = $set[$id]
                    if ($name -eq 'References\DataSources.json' -or $name -eq 'References/DataSources.json') {
                        $text = [regex]::Replace($text, "(""FlowNameId""\s*:\s*"")[^""]*(""\s*,\s*""WorkflowEntityId""\s*:\s*""$id"")", "`${1}$flowId`${2}")
                    } elseif ($name -eq 'Properties.json') {
                        $text = [regex]::Replace($text, "(\\""workflowEntityId\\"":\{\\""value\\"":\\""$id\\""\},\\""workflowName\\"":\{\\""value\\"":\\"")[^\\""]*(\\"")", "`${1}$flowId`${2}")
                    }
                }
                $text
            }
        }
    }
    $missing
}

function Update-SolutionText([string]$Folder, $Replace) {
    $hits = @{}
    foreach ($k in $Replace.Keys) { $hits[$k] = 0 }
    foreach ($f in Get-ChildItem $Folder -Recurse -File -Include *.json, *.xml) {
        $bytes = [IO.File]::ReadAllBytes($f.FullName)
        $text = [IO.File]::ReadAllText($f.FullName)
        $new = Update-Text $text $Replace $hits
        if ($new -cne $text) { [IO.File]::WriteAllText($f.FullName, $new, (New-Object Text.UTF8Encoding (Test-Utf8Bom $bytes))) }
    }
    foreach ($f in Get-ChildItem $Folder -Recurse -File -Filter *.msapp) { Update-MsappText $f.FullName $Replace $hits }
    foreach ($k in $Replace.Keys) {
        if ($hits[$k] -eq 0) { Write-Warn "'$k' was not found in the solution" }
        else { Write-Note "Replaced '$k' -> '$($Replace[$k])' ($($hits[$k]) times)" }
    }
}

function Set-SolutionVersion([string]$Folder, [string]$Target, [string]$Solution) {
    $file = Join-Path $Folder 'Other\Solution.xml'
    $text = [IO.File]::ReadAllText($file)
    $m = [regex]::Match($text, '<Version>([\d.]+)</Version>')
    $exported = [version]$m.Groups[1].Value
    $installed = Get-DataverseRows $Target "solutions?`$select=version&`$filter=uniquename%20eq%20'$Solution'" |
        Select-Object -First 1
    $base = $exported
    if ($installed -and [version]$installed.version -gt $base) { $base = [version]$installed.version }
    $new = New-Object Version $base.Major, $base.Minor, $base.Build, ($base.Revision + 1)
    [IO.File]::WriteAllText($file, $text.Replace($m.Value, "<Version>$new</Version>"), (New-Object Text.UTF8Encoding $false))
    $was = if ($installed) { $installed.version } else { 'not installed' }
    Write-Note "Version $new (dev exported $exported; target has $was)"
}

function Write-DeploymentSettings($Cfg, [string]$Zip, [string]$File) {
    $pp = $Cfg.PowerPlatform
    Invoke-Pac solution create-settings --solution-zip $Zip --settings-file $File
    $s = [IO.File]::ReadAllText($File) | ConvertFrom-Json

    # A managed import does not bring dev's current values, so a variable left out of the
    # settings would be empty in the target. Each one gets: the config's value, or else dev's
    # current value with the Replace map applied (SharePoint, Teams, Planner IDs ...).
    # Dev's values can include secrets; they stay in memory and in the settings file, which
    # Deploy-PowerPlatform deletes.
    $devValues = @{}
    foreach ($d in Get-DataverseRows $pp.SourceEnvironment ('environmentvariabledefinitions?$select=schemaname,defaultvalue' +
            '&$expand=environmentvariabledefinition_environmentvariablevalue($select=value)')) {
        $v = @($d.environmentvariabledefinition_environmentvariablevalue | ForEach-Object { $_.value }) | Select-Object -First 1
        if ($null -eq $v) { $v = $d.defaultvalue }
        $devValues[$d.schemaname] = $v
    }
    $vars = @(); $copied = @(); $mapped = @(); $empty = @()
    foreach ($ev in @($s.EnvironmentVariables)) {
        if ($null -eq $ev) { continue }
        if ($pp.EnvironmentVariables.Contains($ev.SchemaName)) {
            $ev.Value = [string]$pp.EnvironmentVariables[$ev.SchemaName]
        } elseif ($null -ne $devValues[$ev.SchemaName] -and "$($devValues[$ev.SchemaName])" -ne '') {
            $dev = [string]$devValues[$ev.SchemaName]
            $ev.Value = Update-Text $dev $pp.Replace @{}
            if ($ev.Value -cne $dev) { $mapped += $ev.SchemaName } else { $copied += $ev.SchemaName }
        } else { $empty += $ev.SchemaName; continue }
        $vars += $ev
    }
    $s.EnvironmentVariables = $vars
    if ($mapped) { Write-Note "Dev's values, mapped by Replace: $($mapped -join ', ')" }
    if ($copied) { Write-Warn "Same values as dev (not in the config, no Replace match): $($copied -join ', ')" }
    if ($empty) { Write-Note "No value in dev or the config, left empty: $($empty -join ', ')" }

    $bound = @{}
    foreach ($r in Get-DataverseRows $pp.TargetEnvironment 'connectionreferences?$select=connectionreferencelogicalname,connectionid') {
        if ($r.connectionid) { $bound[$r.connectionreferencelogicalname] = $r.connectionid }
    }
    $missing = @()
    foreach ($cr in @($s.ConnectionReferences)) {
        if ($null -eq $cr) { continue }
        if ($pp.ConnectionIds.Contains($cr.LogicalName)) { $cr.ConnectionId = $pp.ConnectionIds[$cr.LogicalName] }
        elseif ($bound.ContainsKey($cr.LogicalName)) { $cr.ConnectionId = $bound[$cr.LogicalName] }
        else { $missing += "$($cr.LogicalName) ($($cr.ConnectorId.Split('/')[-1]))" }
    }
    if ($missing) {
        throw ("The target has no connection for: $($missing -join ', '). Create the connection in the target " +
            "environment (make.powerapps.com > Connections), then put its ID in PowerPlatform.ConnectionIds in the config.")
    }
    Write-Utf8File $File ($s | ConvertTo-Json -Depth 10)
}

function Deploy-PowerPlatform($Cfg, [switch]$KeepOutput) {
    $pp = $Cfg.PowerPlatform
    $sol = $pp.Solution
    $dir = New-CleanDir (Join-Path $OutRoot "powerplatform-$($Cfg.Name)")
    try {
        Write-Step "Export $sol (managed) from $($pp.SourceEnvironment)"
        $exported = Join-Path $dir "${sol}_dev_managed.zip"
        Invoke-Pac solution export --environment $pp.SourceEnvironment --name $sol --managed --path $exported --overwrite `
            --async --max-async-wait-time 30

        Write-Step 'Adjust the solution for the target environment'
        $src = Join-Path $dir 'src'
        Wait-FileUnlocked $exported
        Invoke-Pac solution unpack --zipfile $exported --folder $src --packagetype Managed
        foreach ($name in $pp.ExpectedComponents) {
            $found = Get-ChildItem $src -Recurse -File -Include *.json, *.xml | Select-String -SimpleMatch $name -List |
                Select-Object -First 1
            if (-not $found) { Write-Warn "'$name' is not in the $sol solution, so it will not be deployed. Add it to the solution in dev." }
        }
        Update-SolutionText $src $pp.Replace
        Set-AppFlowLinks $src
        $missing = Set-AppFlowNames $src $pp.TargetEnvironment

        $zip = Join-Path $dir "${sol}_$($Cfg.Name)_managed.zip"
        $settings = Join-Path $dir 'settings.json'
        $import = {
            Set-SolutionVersion $src $pp.TargetEnvironment $sol
            if (Test-Path $zip) { Remove-Item $zip -Force }
            Invoke-Pac solution pack --zipfile $zip --folder $src --packagetype Managed
            Wait-FileUnlocked $zip
            Write-DeploymentSettings $Cfg $zip $settings
            Write-Step "Import into $($pp.TargetEnvironment)"
            Invoke-Pac solution import --environment $pp.TargetEnvironment --path $zip --settings-file $settings `
                --activate-plugins --force-overwrite --async --max-async-wait-time 30
        }
        . $import
        if ($missing) {
            # The import created flows the app could not be given IDs for; now they exist.
            Write-Step 'Set the IDs of the new flows in the app and import again'
            $missing = Set-AppFlowNames $src $pp.TargetEnvironment
            if ($missing) { Write-Warn "$missing flow(s) still not found in the target; the app reaches them only through Dataverse." }
            . $import
        }
        Write-Note 'Imported. Flows are turned on.'
    } finally {
        if ($KeepOutput) { Write-Warn "Kept $dir. It contains the flows' client secret; delete it when done." }
        elseif (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
    }
}
