[CmdletBinding()]
param(
    [string]$Repository = "T3chnobone/wipeout-rewrite",
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA "Programs\Wipeout Rewrite"),
    [string]$AssetPath,
    [string]$ReleaseApiUrl,
    [switch]$CheckOnly,
    [switch]$Force,
    [switch]$NoShortcuts
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($ReleaseApiUrl)) {
    $ReleaseApiUrl = "https://api.github.com/repos/$Repository/releases/latest"
}

$VersionFileName = ".wipeout-rewrite-version.json"
$GitHubHeaders = @{
    Accept = "application/vnd.github+json"
    "User-Agent" = "Wipeout-Rewrite-Setup"
}

function Write-Step {
    param([string]$Message)
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Test-WipeoutAssets {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Container)) {
        return $false
    }

    # PSX NTSC track/texture data and the PC common models are all required.
    foreach ($directory in @("track01", "textures", "common")) {
        if (-not (Test-Path -LiteralPath (Join-Path $Path $directory) -PathType Container)) {
            return $false
        }
    }
    return $true
}

function Resolve-WipeoutAssetSource {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "No Wipeout game-data folder was selected."
    }

    $resolved = (Resolve-Path -LiteralPath $Path).ProviderPath
    if (Test-WipeoutAssets -Path $resolved) {
        return $resolved
    }

    $child = Join-Path $resolved "wipeout"
    if (Test-WipeoutAssets -Path $child) {
        return $child
    }

    throw "That folder does not contain the required Wipeout data. Select either the 'wipeout' folder or its parent. The wipeout folder must contain track01, textures, and common."
}

function Request-WipeoutAssetSource {
    param([string]$InitialPath)

    if (-not [string]::IsNullOrWhiteSpace($InitialPath)) {
        return Resolve-WipeoutAssetSource -Path $InitialPath
    }

    Write-Host "Select your original Wipeout game-data folder." -ForegroundColor Yellow
    Write-Host "Choose the folder named 'wipeout', or the folder that contains it."
    Write-Host "Required subfolders: track01, textures, and common (PC models)."
    Write-Host "The setup does not download proprietary game assets."

    try {
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = "Select your Wipeout folder or its parent"
        $dialog.ShowNewFolderButton = $false
        try {
            if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                return Resolve-WipeoutAssetSource -Path $dialog.SelectedPath
            }
        }
        finally {
            $dialog.Dispose()
        }
    }
    catch [System.Management.Automation.RuntimeException] {
        Write-Warning "The folder picker is unavailable. Enter the path instead."
    }

    $typedPath = Read-Host "Wipeout game-data path (or press Enter to cancel)"
    if ([string]::IsNullOrWhiteSpace($typedPath)) {
        throw "Setup was cancelled because no game-data folder was selected."
    }
    return Resolve-WipeoutAssetSource -Path $typedPath
}

function Get-LatestWindowsRelease {
    Write-Step "Checking GitHub for the latest Wipeout Rewrite release"
    $release = Invoke-RestMethod -Uri $ReleaseApiUrl -Headers $GitHubHeaders -Method Get
    $assets = @($release.assets)
    $windowsAssets = @($assets | Where-Object {
        $_.name -match "(?i)\.zip$" -and
        $_.name -match "(?i)(windows|win32|win64|x64|x86)" -and
        $_.name -notmatch "(?i)source"
    })

    if ($windowsAssets.Count -eq 0) {
        $available = ($assets | ForEach-Object { $_.name }) -join ", "
        if ([string]::IsNullOrWhiteSpace($available)) {
            $available = "none"
        }
        throw "The latest release ($($release.tag_name)) has no suitable Windows ZIP. Publish a Windows build ZIP as a release asset. Assets found: $available"
    }

    # Prefer a 64-bit Windows build when a release contains several ZIPs.
    $asset = $windowsAssets | Sort-Object -Property @{
        Expression = {
            if ($_.name -match "(?i)(win(dows)?[^\r\n]*64|x64)") { 0 }
            elseif ($_.name -match "(?i)(win(dows)?|x86)") { 1 }
            else { 2 }
        }
    } | Select-Object -First 1

    return [pscustomobject]@{
        Release = $release
        Asset = $asset
    }
}

function Get-InstalledVersion {
    param([string]$Path)

    $versionPath = Join-Path $Path $VersionFileName
    if (-not (Test-Path -LiteralPath $versionPath -PathType Leaf)) {
        return $null
    }

    try {
        return Get-Content -LiteralPath $versionPath -Raw | ConvertFrom-Json
    }
    catch {
        Write-Warning "The existing version record could not be read; the installation will be repaired."
        return $null
    }
}

function Test-ZipArchiveSafety {
    param([string]$Path)

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        foreach ($entry in $archive.Entries) {
            $entryName = $entry.FullName.Replace("\", "/")
            if (
                [System.IO.Path]::IsPathRooted($entry.FullName) -or
                $entryName.StartsWith("/") -or
                $entryName.Split("/") -contains ".."
            ) {
                throw "The downloaded ZIP contains an unsafe path: $($entry.FullName)"
            }
        }
    }
    finally {
        $archive.Dispose()
    }
}

function Copy-DirectoryContents {
    param(
        [string]$Source,
        [string]$Destination
    )

    if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }

    foreach ($item in Get-ChildItem -LiteralPath $Source -Force) {
        Copy-Item -LiteralPath $item.FullName -Destination $Destination -Recurse -Force
    }
}

function Copy-EngineFiles {
    param(
        [string]$Source,
        [string]$Destination
    )

    if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }

    foreach ($item in Get-ChildItem -LiteralPath $Source -Force) {
        # Game data is installed separately and must survive every engine update.
        if ($item.PSIsContainer -and $item.Name -in @("wipeout", "wipeout2", "wipeout64")) {
            continue
        }
        # Preserve the local save and optional intro video as well.
        if (-not $item.PSIsContainer -and $item.Name -in @("save.dat", "intro.mpeg")) {
            continue
        }

        if ($item.PSIsContainer) {
            $target = Join-Path $Destination $item.Name
            Copy-EngineFiles -Source $item.FullName -Destination $target
        }
        else {
            Copy-Item -LiteralPath $item.FullName -Destination (Join-Path $Destination $item.Name) -Force
        }
    }
}

function Install-WipeoutAssets {
    param(
        [string]$Source,
        [string]$Destination
    )

    Write-Step "Copying your Wipeout game data"
    Copy-DirectoryContents -Source $Source -Destination $Destination
    if (-not (Test-WipeoutAssets -Path $Destination)) {
        throw "The game-data copy did not produce a valid wipeout folder."
    }

    # The intro is optional; when present it is a sibling of the wipeout folder.
    $intro = Join-Path (Split-Path -Parent $Source) "intro.mpeg"
    if (Test-Path -LiteralPath $intro -PathType Leaf) {
        Copy-Item -LiteralPath $intro -Destination (Join-Path $InstallDir "intro.mpeg") -Force
    }
}

function New-WipeoutShortcuts {
    param([string]$Executable)

    $shell = New-Object -ComObject WScript.Shell
    $shortcutPaths = @(
        Join-Path ([Environment]::GetFolderPath("Desktop")) "Wipeout Rewrite.lnk"
        Join-Path ([Environment]::GetFolderPath("Programs")) "Wipeout Rewrite.lnk"
    )

    foreach ($shortcutPath in $shortcutPaths) {
        $shortcutDirectory = Split-Path -Parent $shortcutPath
        if (-not (Test-Path -LiteralPath $shortcutDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $shortcutDirectory -Force | Out-Null
        }
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = $Executable
        $shortcut.WorkingDirectory = $InstallDir
        $shortcut.IconLocation = $Executable
        $shortcut.Save()
    }
}

try {
    $latest = Get-LatestWindowsRelease
    $release = $latest.Release
    $asset = $latest.Asset
    $installed = Get-InstalledVersion -Path $InstallDir
    $installedAssets = Join-Path $InstallDir "wipeout"
    $assetsAreValid = Test-WipeoutAssets -Path $installedAssets
    $isCurrent = $null -ne $installed -and
        $installed.PSObject.Properties.Name -contains "release_asset_id" -and
        [string]$installed.release_asset_id -eq [string]$asset.id
    $engineIsPresent =
        (Test-Path -LiteralPath (Join-Path $InstallDir "wipeout.exe") -PathType Leaf) -or
        (Test-Path -LiteralPath (Join-Path $InstallDir "wipegame.exe") -PathType Leaf)

    Write-Host "Latest:  $($release.tag_name) — $($asset.name)"
    if ($null -ne $installed -and $installed.PSObject.Properties.Name -contains "release_tag") {
        Write-Host "Current: $($installed.release_tag)"
    }
    else {
        Write-Host "Current: not installed or no version record"
    }

    if ($CheckOnly) {
        if ($isCurrent -and $engineIsPresent) {
            Write-Host "Wipeout Rewrite is up to date." -ForegroundColor Green
        }
        else {
            Write-Host "An update is available." -ForegroundColor Yellow
        }
        return
    }

    if ($isCurrent -and $assetsAreValid -and $engineIsPresent -and -not $Force) {
        Write-Host "Wipeout Rewrite is already up to date; no update is needed." -ForegroundColor Green
        return
    }

    $assetSource = $null
    if ($AssetPath -or -not $assetsAreValid) {
        $assetSource = Request-WipeoutAssetSource -InitialPath $AssetPath
    }

    $temporaryRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("WipeoutRewriteSetup-" + [Guid]::NewGuid().ToString("N"))
    $zipPath = Join-Path $temporaryRoot "release.zip"
    $extractPath = Join-Path $temporaryRoot "release"

    try {
        New-Item -ItemType Directory -Path $temporaryRoot -Force | Out-Null
        Write-Step "Downloading $($asset.name)"
        Invoke-WebRequest -Uri $asset.browser_download_url -Headers $GitHubHeaders -OutFile $zipPath -UseBasicParsing

        Write-Step "Checking and extracting the release"
        Test-ZipArchiveSafety -Path $zipPath
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractPath -Force

        $executables = @(Get-ChildItem -LiteralPath $extractPath -Recurse -File | Where-Object {
            $_.Name -ieq "wipeout.exe" -or $_.Name -ieq "wipegame.exe"
        })
        if ($executables.Count -eq 0) {
            throw "The release ZIP does not contain wipeout.exe or wipegame.exe."
        }
        $engineExecutable = $executables | Sort-Object { $_.FullName.Length } | Select-Object -First 1
        $engineRoot = $engineExecutable.Directory.FullName

        Write-Step ($(if ($isCurrent) { "Repairing Wipeout Rewrite" } elseif ($installed) { "Updating Wipeout Rewrite" } else { "Installing Wipeout Rewrite" }))
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        Copy-EngineFiles -Source $engineRoot -Destination $InstallDir

        if ($null -ne $assetSource) {
            Install-WipeoutAssets -Source $assetSource -Destination $installedAssets
        }

        $installedExecutable = Join-Path $InstallDir $engineExecutable.Name
        if (-not (Test-Path -LiteralPath $installedExecutable -PathType Leaf)) {
            throw "The game executable was not installed correctly."
        }

        if (-not $NoShortcuts) {
            New-WipeoutShortcuts -Executable $installedExecutable
        }

        $version = [pscustomobject]@{
            repository = $Repository
            release_tag = [string]$release.tag_name
            release_asset_id = [long]$asset.id
            asset_name = [string]$asset.name
            installed_utc = [DateTime]::UtcNow.ToString("o")
        }
        $version | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $InstallDir $VersionFileName) -Encoding ASCII

        Write-Host "`nWipeout Rewrite is ready at: $InstallDir" -ForegroundColor Green
        Write-Host "Run this setup again at any time to check for and install updates."
        Write-Host "Your wipeout game-data folder and save.dat were preserved."
    }
    finally {
        if (Test-Path -LiteralPath $temporaryRoot) {
            Remove-Item -LiteralPath $temporaryRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
catch {
    Write-Host "`nERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
