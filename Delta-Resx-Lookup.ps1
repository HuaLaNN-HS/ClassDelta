# Delta-Resx-Lookup.ps1
# ClassDelta RESX lookup, audit, key synchronization and backup manager.
# Compatible with Windows PowerShell 5.1 and PowerShell 7+.
# Key synchronization adds missing deltaXXXXX entries only. It NEVER translates,
# overwrites existing values, or fills existing empty values.

[CmdletBinding()]
param(
    [string]$Root = (Join-Path $PSScriptRoot "ClassIsland\Assets\Localization"),
    [string]$Id = "",
    [string]$Keyword = "",
    [switch]$Check,
    [switch]$SyncKeys,
    [switch]$WhatIf
)

$ErrorActionPreference = "Stop"
$script:BackupRoot = $null

function Get-FullPath {
    param([string]$Path)
    return [System.IO.Path]::GetFullPath($Path)
}

function Get-RelativePathCompat {
    param([string]$Base, [string]$Path)

    $baseUri = New-Object System.Uri(($Base.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar))
    $pathUri = New-Object System.Uri($Path)
    return [System.Uri]::UnescapeDataString(
        $baseUri.MakeRelativeUri($pathUri).ToString()
    ).Replace('/', [System.IO.Path]::DirectorySeparatorChar)
}

function Get-ResxIdentity {
    param([System.IO.FileInfo]$File, [string]$BaseDir)

    $stem = $File.BaseName
    $language = "neutral"

    if ($stem -match '^(?<base>.+)\.(?<locale>[a-zA-Z]{2,3}(?:-[A-Za-z0-9]{2,8})*)$') {
        $stem = $Matches["base"]
        $language = $Matches["locale"]
    }

    $relativeDir = $File.DirectoryName.Substring($BaseDir.Length).TrimStart([char[]]@('\', '/'))
    $relativeDir = $relativeDir.Replace('\', '/')
    $group = if ($relativeDir) { "$relativeDir/$stem" } else { $stem }

    return [pscustomobject]@{
        Group = $group
        Language = $language
        File = $File.FullName
        RelativePath = Get-RelativePathCompat -Base $BaseDir -Path $File.FullName
    }
}

function Read-ResxFile {
    param([string]$Path)

    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.XmlResolver = $null
    try {
        $doc.Load($Path)
    }
    catch {
        throw "Failed to parse RESX '$Path': $($_.Exception.Message)"
    }

    if ($null -eq $doc.DocumentElement -or $doc.DocumentElement.Name -ne "root") {
        throw "Invalid RESX root element: $Path"
    }

    $map = @{}
    $duplicates = New-Object 'System.Collections.Generic.List[string]'

    foreach ($node in $doc.DocumentElement.SelectNodes("data")) {
        $key = $node.GetAttribute("name")
        if ([string]::IsNullOrWhiteSpace($key)) { continue }

        if ($map.ContainsKey($key)) {
            $duplicates.Add($key)
            continue
        }

        $valueNode = $node.SelectSingleNode("value")
        $value = if ($null -ne $valueNode) { [string]$valueNode.InnerText } else { "" }

        $map[$key] = [pscustomobject]@{
            Value = $value
            Node = $node
        }
    }

    return [pscustomobject]@{
        Path = $Path
        Xml = $doc
        Map = $map
        Duplicates = @($duplicates.ToArray())
    }
}

function Read-ResxIndex {
    param([string]$Folder)

    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) {
        throw "RESX directory not found: $Folder"
    }

    $baseDir = (Resolve-Path -LiteralPath $Folder).ProviderPath.TrimEnd([char[]]@('\', '/'))
    $script:BackupRoot = Join-Path (Split-Path $baseDir -Parent) ".delta-resx-backups"

    $records = New-Object 'System.Collections.Generic.List[object]'
    $catalogs = New-Object 'System.Collections.Generic.List[object]'
    $files = @(Get-ChildItem -LiteralPath $baseDir -Filter "*.resx" -File -Recurse |
        Where-Object {
            $_.FullName -notmatch '[\\/](bin|obj|\.git|\.delta-resx-backups)[\\/]'
        })

    foreach ($file in $files) {
        $identity = Get-ResxIdentity -File $file -BaseDir $baseDir
        $catalogs.Add($identity)

        $parsed = Read-ResxFile -Path $file.FullName
        foreach ($key in $parsed.Map.Keys) {
            if ($key -notmatch '^delta[0-9]{3,}$') { continue }

            $records.Add([pscustomobject]@{
                Group = $identity.Group
                Language = $identity.Language
                Id = $key
                Value = $parsed.Map[$key].Value
                File = $file.FullName
            })
        }
    }

    return [pscustomobject]@{
        Records = @($records.ToArray())
        Catalogs = @($catalogs.ToArray())
        FileCount = $files.Count
        Root = $baseDir
    }
}

function Normalize-DeltaId {
    param([string]$InputId)
    $value = $InputId.Trim()
    if ($value -match '^[0-9]+$') {
        return "delta" + $value.PadLeft(3, '0')
    }
    return $value
}

function Show-Entry {
    param($Data, [string]$Group, [string]$Key)

    Write-Host ""
    Write-Host ("[{0}] {1}" -f $Group, $Key) -ForegroundColor Cyan
    $languages = @($Data.Catalogs |
        Where-Object { $_.Group -eq $Group } |
        Select-Object -ExpandProperty Language -Unique |
        Sort-Object)

    foreach ($lang in $languages) {
        $rows = @($Data.Records | Where-Object {
            $_.Group -eq $Group -and $_.Language -eq $lang -and $_.Id -eq $Key
        })

        if ($rows.Count -eq 0) { $value = "[MISSING]" }
        elseif ($rows.Count -gt 1) { $value = "[DUPLICATE]" }
        elseif ([string]::IsNullOrWhiteSpace($rows[0].Value)) { $value = "[EMPTY]" }
        else { $value = $rows[0].Value }

        Write-Host ("  {0,-12} {1}" -f $lang, $value)
    }
}

function Find-ById {
    param($Data, [string]$InputId)

    $key = Normalize-DeltaId $InputId
    if ($key -notmatch '^delta[0-9]{3,}$') {
        Write-Host "Invalid ID. Example: delta00001" -ForegroundColor Yellow
        return
    }

    $groups = @($Data.Records |
        Where-Object { $_.Id -eq $key } |
        Select-Object -ExpandProperty Group -Unique |
        Sort-Object)

    if ($groups.Count -eq 0) {
        Write-Host "ID not found: $key" -ForegroundColor Yellow
        return
    }

    foreach ($group in $groups) { Show-Entry -Data $Data -Group $group -Key $key }
}

function Find-ByKeyword {
    param($Data, [string]$InputKeyword)

    $words = @($InputKeyword -split '\|' |
        ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })

    if ($words.Count -eq 0) {
        Write-Host "Please enter a keyword." -ForegroundColor Yellow
        return
    }

    $matched = @($Data.Records | Where-Object {
        $record = $_
        foreach ($word in $words) {
            if ($record.Value.IndexOf($word, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                return $true
            }
        }
        return $false
    })

    if ($matched.Count -eq 0) {
        Write-Host "No matching resources." -ForegroundColor Yellow
        return
    }

    $groups = @($matched | Group-Object -Property Group, Id | Sort-Object Name)
    Write-Host ("Found {0} matching IDs." -f $groups.Count) -ForegroundColor Green
    foreach ($item in $groups) {
        $first = $item.Group[0]
        Show-Entry -Data $Data -Group $first.Group -Key $first.Id
    }
}

function Test-ResxTranslations {
    param($Data)

    $issues = 0
    $keyCount = 0

    foreach ($groupInfo in @($Data.Catalogs | Group-Object Group)) {
        $groupName = $groupInfo.Name
        $languages = @($groupInfo.Group | Select-Object -ExpandProperty Language -Unique)
        $ids = @($Data.Records | Where-Object { $_.Group -eq $groupName } |
            Select-Object -ExpandProperty Id -Unique)
        $keyCount += $ids.Count

        foreach ($key in $ids) {
            foreach ($lang in $languages) {
                $rows = @($Data.Records | Where-Object {
                    $_.Group -eq $groupName -and $_.Id -eq $key -and $_.Language -eq $lang
                })
                if ($rows.Count -eq 0) {
                    Write-Host "[MISSING] $groupName / $key / $lang" -ForegroundColor Yellow
                    $issues++
                }
                elseif ($rows.Count -gt 1) {
                    Write-Host "[DUPLICATE] $groupName / $key / $lang" -ForegroundColor Red
                    $issues++
                }
                elseif ([string]::IsNullOrWhiteSpace($rows[0].Value)) {
                    Write-Host "[EMPTY] $groupName / $key / $lang" -ForegroundColor Yellow
                    $issues++
                }
            }
        }

        foreach ($dup in @($groupInfo.Group | Group-Object Language | Where-Object { $_.Count -gt 1 })) {
            Write-Host "[DUPLICATE FILE LOCALE] $groupName / $($dup.Name)" -ForegroundColor Red
            $issues++
        }
    }

    Write-Host ""
    Write-Host "RESX files: $($Data.FileCount)"
    Write-Host "Indexed resource keys: $keyCount"
    Write-Host "Issues: $issues"
    if ($keyCount -eq 0) { Write-Host "No deltaXXX keys yet." -ForegroundColor Yellow }
    elseif ($issues -eq 0) { Write-Host "Audit passed." -ForegroundColor Green }
}

function New-BackupSet {
    param(
        [string]$RootPath,
        [string[]]$Files,
        [string]$Reason
    )

    if ($Files.Count -eq 0) { return $null }

    if (-not (Test-Path -LiteralPath $script:BackupRoot)) {
        New-Item -ItemType Directory -Path $script:BackupRoot -Force | Out-Null
    }

    $id = (Get-Date -Format "yyyyMMdd-HHmmss-fff") + "-" + ([guid]::NewGuid().ToString("N").Substring(0, 6))
    $folder = Join-Path $script:BackupRoot $id
    New-Item -ItemType Directory -Path $folder -Force | Out-Null

    $manifest = [ordered]@{
        Id = $id
        CreatedUtc = [DateTime]::UtcNow.ToString("o")
        Root = $RootPath
        Reason = $Reason
        Files = @()
    }

    foreach ($file in $Files) {
        $full = Get-FullPath $file
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "Cannot back up missing file: $full"
        }

        $relative = Get-RelativePathCompat -Base $RootPath -Path $full
        $destination = Join-Path $folder $relative
        $destDir = Split-Path $destination -Parent
        if (-not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }

        Copy-Item -LiteralPath $full -Destination $destination
        $manifest.Files += $relative
    }

    $manifestPath = Join-Path $folder "manifest.json"
    $manifest | ConvertTo-Json -Depth 6 |
        Set-Content -LiteralPath $manifestPath -Encoding UTF8

    return $id
}

function Get-BackupSets {
    if (-not (Test-Path -LiteralPath $script:BackupRoot)) { return @() }

    $items = @()
    foreach ($dir in @(Get-ChildItem -LiteralPath $script:BackupRoot -Directory | Sort-Object Name -Descending)) {
        $manifestPath = Join-Path $dir.FullName "manifest.json"
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        try {
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $items += [pscustomobject]@{
                Id = $dir.Name
                CreatedUtc = $manifest.CreatedUtc
                Reason = $manifest.Reason
                FileCount = @($manifest.Files).Count
                Path = $dir.FullName
                Manifest = $manifest
            }
        }
        catch {
            Write-Host "[WARNING] Invalid backup manifest: $($dir.Name)" -ForegroundColor Yellow
        }
    }
    return $items
}

function Sync-MissingKeys {
    param([string]$Folder, [switch]$Preview)

    $data = Read-ResxIndex $Folder
    $groups = @($data.Catalogs | Group-Object Group)
    $plan = New-Object 'System.Collections.Generic.List[object]'
    $errors = New-Object 'System.Collections.Generic.List[string]'

    foreach ($groupInfo in $groups) {
        $groupName = $groupInfo.Name
        $neutralFiles = @($groupInfo.Group | Where-Object { $_.Language -eq "neutral" })

        if ($neutralFiles.Count -ne 1) {
            $errors.Add("[$groupName] Expected exactly one neutral RESX; found $($neutralFiles.Count). Skipped.")
            continue
        }

        $source = Read-ResxFile $neutralFiles[0].File
        if ($source.Duplicates.Count -gt 0) {
            $errors.Add("[$groupName] Neutral RESX has duplicate keys: $($source.Duplicates -join ', '). Skipped.")
            continue
        }

        $sourceKeys = @($source.Map.Keys | Where-Object { $_ -match '^delta[0-9]{3,}$' } | Sort-Object)
        foreach ($targetInfo in @($groupInfo.Group | Where-Object { $_.Language -ne "neutral" })) {
            $target = Read-ResxFile $targetInfo.File
            if ($target.Duplicates.Count -gt 0) {
                $errors.Add("[$groupName/$($targetInfo.Language)] Duplicate keys: $($target.Duplicates -join ', '). Skipped.")
                continue
            }

            $missing = @($sourceKeys | Where-Object { -not $target.Map.ContainsKey($_) })
            if ($missing.Count -gt 0) {
                $plan.Add([pscustomobject]@{
                    Group = $groupName
                    Language = $targetInfo.Language
                    File = $targetInfo.File
                    Missing = $missing
                    Xml = $target.Xml
                })
            }
        }
    }

    foreach ($err in $errors) { Write-Host "[WARNING] $err" -ForegroundColor Yellow }

    $total = 0
    foreach ($item in $plan) {
        $total += $item.Missing.Count
        Write-Host ("{0} / {1}: {2} missing keys" -f $item.Group, $item.Language, $item.Missing.Count)
    }

    Write-Host ""
    Write-Host "Files requiring updates: $($plan.Count)"
    Write-Host "Missing keys to add: $total"

    if ($total -eq 0) {
        Write-Host "All target language files already contain the neutral keys." -ForegroundColor Green
        return
    }

    if ($Preview) {
        Write-Host "Preview only. No files changed." -ForegroundColor Yellow
        return
    }

    $answer = Read-Host "Type SYNC to add missing keys only"
    if ($answer -cne "SYNC") {
        Write-Host "Cancelled. No files changed." -ForegroundColor Yellow
        return
    }

    $filesToBackup = @($plan | Select-Object -ExpandProperty File -Unique)
    $backupId = New-BackupSet -RootPath $data.Root -Files $filesToBackup -Reason "Before key synchronization"

    $updated = 0
    foreach ($item in $plan) {
        $doc = $item.Xml
        $rootNode = $doc.DocumentElement

        # Use the final root whitespace as the closing indentation; insert before it.
        $closingWhitespace = $null
        if ($rootNode.LastChild -and
            ($rootNode.LastChild.NodeType -eq [System.Xml.XmlNodeType]::Whitespace -or
             $rootNode.LastChild.NodeType -eq [System.Xml.XmlNodeType]::SignificantWhitespace)) {
            $closingWhitespace = $rootNode.LastChild
        }

        # Infer indentation used for <data> entries.
        $entryIndent = "`r`n  "
        for ($n = $rootNode.LastChild; $null -ne $n; $n = $n.PreviousSibling) {
            if ($n.NodeType -eq [System.Xml.XmlNodeType]::Element) {
                $prev = $n.PreviousSibling
                if ($null -ne $prev -and
                    ($prev.NodeType -eq [System.Xml.XmlNodeType]::Whitespace -or
                     $prev.NodeType -eq [System.Xml.XmlNodeType]::SignificantWhitespace)) {
                    $entryIndent = $prev.Value
                }
                break
            }
        }

        foreach ($key in $item.Missing) {
            $dataNode = $doc.CreateElement("data")
            $dataNode.SetAttribute("name", $key)
            $dataNode.SetAttribute("space", "http://www.w3.org/XML/1998/namespace", "preserve")
            $valueNode = $doc.CreateElement("value")
            $dataNode.AppendChild($valueNode) | Out-Null

            $whitespace = $doc.CreateWhitespace($entryIndent)
            if ($null -ne $closingWhitespace) {
                $rootNode.InsertBefore($whitespace, $closingWhitespace) | Out-Null
                $rootNode.InsertBefore($dataNode, $closingWhitespace) | Out-Null
            }
            else {
                $rootNode.AppendChild($whitespace) | Out-Null
                $rootNode.AppendChild($dataNode) | Out-Null
            }
            $updated++
        }

        $temp = "$($item.File).delta-tmp"
        $settings = New-Object System.Xml.XmlWriterSettings
        $settings.Encoding = New-Object System.Text.UTF8Encoding($true)
        $settings.Indent = $false
        $settings.NewLineHandling = [System.Xml.NewLineHandling]::None

        $writer = [System.Xml.XmlWriter]::Create($temp, $settings)
        try { $doc.Save($writer) }
        finally { $writer.Dispose() }

        # Validate generated XML before replacing original.
        $check = New-Object System.Xml.XmlDocument
        $check.XmlResolver = $null
        $check.Load($temp)
        if ($check.DocumentElement.Name -ne "root") {
            Remove-Item -LiteralPath $temp -Force
            throw "Generated XML validation failed: $($item.File)"
        }

        Move-Item -LiteralPath $temp -Destination $item.File -Force
    }

    Write-Host ""
    Write-Host "Key synchronization completed." -ForegroundColor Green
    Write-Host "Added keys: $updated"
    Write-Host "Backup ID: $backupId"
    Write-Host "Existing values and existing empty values were not changed."
}

function Show-Backups {
    $backups = @(Get-BackupSets)
    if ($backups.Count -eq 0) {
        Write-Host "No backups found." -ForegroundColor Yellow
        return
    }

    Write-Host ""
    Write-Host "Backup directory: $script:BackupRoot" -ForegroundColor Cyan
    for ($i = 0; $i -lt $backups.Count; $i++) {
        $b = $backups[$i]
        Write-Host ("{0}. {1} | {2} files | {3} | {4}" -f
            ($i + 1), $b.Id, $b.FileCount, $b.Reason, $b.CreatedUtc)
    }
}

function Restore-Backup {
    $backups = @(Get-BackupSets)
    if ($backups.Count -eq 0) {
        Write-Host "No backups found." -ForegroundColor Yellow
        return
    }

    Show-Backups
    $choice = Read-Host "Enter backup number or ID to restore"
    $selected = $null

    if ($choice -match '^[0-9]+$' -and [int]$choice -ge 1 -and [int]$choice -le $backups.Count) {
        $selected = $backups[[int]$choice - 1]
    }
    else {
        $selected = $backups | Where-Object { $_.Id -eq $choice } | Select-Object -First 1
    }

    if ($null -eq $selected) {
        Write-Host "Backup not found." -ForegroundColor Yellow
        return
    }

    $manifest = $selected.Manifest
    $backupRoot = (Resolve-Path -LiteralPath $script:BackupRoot).ProviderPath
    $rootPath = Get-FullPath $manifest.Root

    if ($rootPath -ne (Get-FullPath $Root)) {
        Write-Host "This backup belongs to a different RESX root:" -ForegroundColor Yellow
        Write-Host $rootPath
        return
    }

    $restoreFiles = @()
    foreach ($relative in @($manifest.Files)) {
        $source = Get-FullPath (Join-Path $selected.Path $relative)
        $destination = Get-FullPath (Join-Path $rootPath $relative)

        if (-not $source.StartsWith($selected.Path, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Invalid backup path detected."
        }
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
            throw "Backup file missing: $source"
        }
        $restoreFiles += [pscustomobject]@{ Source = $source; Destination = $destination }
    }

    Write-Host ""
    Write-Host "This will replace $($restoreFiles.Count) RESX file(s)." -ForegroundColor Yellow
    $confirm = Read-Host "Type RESTORE to continue"
    if ($confirm -cne "RESTORE") {
        Write-Host "Restore cancelled."
        return
    }

    $currentFiles = @($restoreFiles | ForEach-Object { $_.Destination } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
    $safetyId = New-BackupSet -RootPath $rootPath -Files $currentFiles -Reason "Safety backup before restore"

    foreach ($entry in $restoreFiles) {
        $destinationDir = Split-Path $entry.Destination -Parent
        if (-not (Test-Path -LiteralPath $destinationDir)) {
            New-Item -ItemType Directory -Path $destinationDir -Force | Out-Null
        }
        Copy-Item -LiteralPath $entry.Source -Destination $entry.Destination -Force
    }

    Write-Host "Restore completed." -ForegroundColor Green
    Write-Host "Safety backup of previous files: $safetyId"
}

function Remove-Backup {
    $backups = @(Get-BackupSets)
    if ($backups.Count -eq 0) {
        Write-Host "No backups found." -ForegroundColor Yellow
        return
    }

    Show-Backups
    $choice = Read-Host "Enter backup number or ID to DELETE"
    $selected = $null

    if ($choice -match '^[0-9]+$' -and [int]$choice -ge 1 -and [int]$choice -le $backups.Count) {
        $selected = $backups[[int]$choice - 1]
    }
    else {
        $selected = $backups | Where-Object { $_.Id -eq $choice } | Select-Object -First 1
    }

    if ($null -eq $selected) {
        Write-Host "Backup not found." -ForegroundColor Yellow
        return
    }

    Write-Host "Selected: $($selected.Id)" -ForegroundColor Yellow
    $confirm = Read-Host "Type the exact backup ID to permanently delete"
    if ($confirm -cne $selected.Id) {
        Write-Host "Deletion cancelled."
        return
    }

    $backupRoot = (Resolve-Path -LiteralPath $script:BackupRoot).ProviderPath
    $target = (Resolve-Path -LiteralPath $selected.Path).ProviderPath
    if (-not $target.StartsWith($backupRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Backup path validation failed."
    }

    Remove-Item -LiteralPath $target -Recurse -Force
    Write-Host "Backup deleted." -ForegroundColor Green
}

function Prune-Backups {
    $backups = @(Get-BackupSets)
    if ($backups.Count -eq 0) {
        Write-Host "No backups found."
        return
    }

    $keepText = Read-Host "How many newest backups should be kept?"
    $keep = 0
    if (-not [int]::TryParse($keepText, [ref]$keep) -or $keep -lt 1) {
        Write-Host "Enter a positive integer." -ForegroundColor Yellow
        return
    }

    $remove = @($backups | Select-Object -Skip $keep)
    if ($remove.Count -eq 0) {
        Write-Host "No old backups to remove."
        return
    }

    Write-Host "The following backups will be deleted:"
    $remove | ForEach-Object { Write-Host $_.Id }
    $confirm = Read-Host "Type PRUNE to confirm"
    if ($confirm -cne "PRUNE") {
        Write-Host "Prune cancelled."
        return
    }

    foreach ($b in $remove) {
        Remove-Item -LiteralPath $b.Path -Recurse -Force
    }
    Write-Host "Removed $($remove.Count) old backup(s)." -ForegroundColor Green
}

function Show-Menu {
    Write-Host ""
    Write-Host "========== ClassDelta RESX Lookup ==========" -ForegroundColor Cyan
    Write-Host "1. Look up ID (all languages)"
    Write-Host "2. Search text (any language; use | for OR)"
    Write-Host "3. Check missing / empty / duplicate translations"
    Write-Host "4. Change RESX directory"
    Write-Host "5. Reload RESX files"
    Write-Host "6. Synchronize missing keys to language files"
    Write-Host "7. Preview missing keys (no changes)"
    Write-Host "8. List backups"
    Write-Host "9. Restore a backup"
    Write-Host "10. Delete a backup"
    Write-Host "11. Prune old backups (keep newest N)"
    Write-Host "0. Exit"
    Write-Host "============================================"
}

# Non-interactive modes
if ($Id -ne "" -and ($Keyword -ne "" -or $Check -or $SyncKeys)) {
    throw "Use only one of -Id, -Keyword, -Check or -SyncKeys."
}
if ($Keyword -ne "" -and ($Check -or $SyncKeys)) {
    throw "Use only one of -Keyword, -Check or -SyncKeys."
}

try {
    $data = Read-ResxIndex $Root
}
catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}

if ($Id -ne "") {
    Find-ById -Data $data -InputId $Id
    exit 0
}
if ($Keyword -ne "") {
    Find-ByKeyword -Data $data -InputKeyword $Keyword
    exit 0
}
if ($Check) {
    Test-ResxTranslations -Data $data
    exit 0
}
if ($SyncKeys) {
    Sync-MissingKeys -Folder $Root -Preview:$WhatIf
    exit 0
}

while ($true) {
    Write-Host ""
    Write-Host "Directory: $Root"
    Write-Host "Loaded RESX files: $($data.FileCount)"
    Write-Host "Backup directory: $script:BackupRoot"
    Show-Menu
    $choice = Read-Host "Select"

    switch ($choice) {
        "1" {
            $inputId = Read-Host "Enter ID (delta00001 or 00001)"
            Find-ById -Data $data -InputId $inputId
        }
        "2" {
            $inputKeyword = Read-Host "Enter keyword(s)"
            Find-ByKeyword -Data $data -InputKeyword $inputKeyword
        }
        "3" {
            Test-ResxTranslations -Data $data
        }
        "4" {
            $newRoot = Read-Host "Enter new RESX directory"
            try {
                $newData = Read-ResxIndex $newRoot
                $Root = $newRoot
                $data = $newData
                Write-Host "Directory changed." -ForegroundColor Green
            }
            catch {
                Write-Host $_.Exception.Message -ForegroundColor Red
            }
        }
        "5" {
            try {
                $data = Read-ResxIndex $Root
                Write-Host "Reloaded." -ForegroundColor Green
            }
            catch {
                Write-Host $_.Exception.Message -ForegroundColor Red
            }
        }
        "6" {
            Sync-MissingKeys -Folder $Root
            try { $data = Read-ResxIndex $Root } catch { Write-Host $_.Exception.Message -ForegroundColor Red }
        }
        "7" {
            Sync-MissingKeys -Folder $Root -Preview
        }
        "8" { Show-Backups }
        "9" { Restore-Backup; try { $data = Read-ResxIndex $Root } catch {} }
        "10" { Remove-Backup }
        "11" { Prune-Backups }
        "0" { exit 0 }
        default { Write-Host "Invalid selection." -ForegroundColor Yellow }
    }
}
