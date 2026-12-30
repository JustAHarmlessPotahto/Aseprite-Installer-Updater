@echo off
setlocal EnableExtensions

rem Aseprite source builder/updater. The PowerShell payload begins below.
set "TEMP_PS=%TEMP%\AsepriteMasterUpdater-%RANDOM%-%RANDOM%.ps1"
set "PAYLOAD_LINE="
for /f "tokens=1 delims=:" %%L in ('findstr /n /b /c:"#<POWERSHELL_PAYLOAD>" "%~f0"') do set "PAYLOAD_LINE=%%L"
if not defined PAYLOAD_LINE (
  echo ERROR: PowerShell payload marker was not found.
  pause
  exit /b 1
)
more +%PAYLOAD_LINE% "%~f0" > "%TEMP_PS%"
set "PS_CLEAN="
for %%A in (%*) do if /I "%%~A"=="--clean" set "PS_CLEAN=-Clean"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%TEMP_PS%" -BatPath "%~f0" %PS_CLEAN%
set "RC=%ERRORLEVEL%"
del "%TEMP_PS%" >nul 2>nul
echo.
if not "%RC%"=="0" echo The updater finished with an error. See the message above.
pause
exit /b %RC%
#<POWERSHELL_PAYLOAD>
param(
    [string]$BatPath,
    [switch]$Clean
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:StateRoot = Join-Path $env:LOCALAPPDATA 'AsepriteMasterUpdater'
$script:StateFile = Join-Path $script:StateRoot 'state.json'
$script:LogFile = Join-Path $script:StateRoot 'updater.log'
$script:GitPath = $null
$script:SourceDir = $null
$script:InstallDir = $null
$script:State = @{}
$script:ExitCode = 0

function Write-Log {
    param([string]$Message, [ConsoleColor]$Color = [ConsoleColor]::Gray)
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$stamp] $Message"
    Write-Host $Message -ForegroundColor $Color
    try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
}

function Write-Stage {
    param([string]$Number, [string]$Message)
    Write-Host ''
    Write-Host ('=' * 72) -ForegroundColor DarkCyan
    Write-Host ("STAGE $Number - $Message") -ForegroundColor Cyan
    Write-Host ('=' * 72) -ForegroundColor DarkCyan
    Write-Log "STAGE $Number - $Message"
}

function Stop-WithError {
    param([string]$Message)
    throw $Message
}

function Confirm-Action {
    param([string]$Message, [bool]$DefaultYes = $false)
    if ($DefaultYes) { $suffix = '[Y/n]' } else { $suffix = '[y/N]' }
    $answer = Read-Host "$Message $suffix"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $DefaultYes }
    return ($answer.Trim().ToLowerInvariant() -in @('y', 'yes'))
}

function ConvertTo-Hashtable {
    param($InputObject)

    if ($null -eq $InputObject) { return $null }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $result = @{}
        foreach ($key in $InputObject.Keys) {
            $result[[string]$key] = ConvertTo-Hashtable $InputObject[$key]
        }
        return $result
    }

    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $result = @{}
        foreach ($property in $InputObject.PSObject.Properties) {
            $result[$property.Name] = ConvertTo-Hashtable $property.Value
        }
        return $result
    }

    if ($InputObject -is [System.Array]) {
        $result = @()
        foreach ($item in $InputObject) {
            $result += ,(ConvertTo-Hashtable $item)
        }
        return ,$result
    }

    return $InputObject
}

function Read-State {
    if (-not (Test-Path -LiteralPath $script:StateFile -PathType Leaf)) {
        return @{}
    }
    try {
        $raw = Get-Content -LiteralPath $script:StateFile -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $parsed = $raw | ConvertFrom-Json
        $converted = ConvertTo-Hashtable $parsed
        if ($converted -is [hashtable]) { return $converted }
        return @{}
    }
    catch {
        Write-Log "Could not read saved settings; starting with defaults. $($_.Exception.Message)" Yellow
        return @{}
    }
}

function Save-State {
    try {
        $json = $script:State | ConvertTo-Json -Depth 12
        Set-Content -LiteralPath $script:StateFile -Value $json -Encoding UTF8
    }
    catch {
        Write-Log "Could not save settings: $($_.Exception.Message)" Yellow
    }
}

function Select-Folder {
    param([string]$Description, [string]$InitialPath)
    Add-Type -AssemblyName System.Windows.Forms
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = $Description
    $dialog.ShowNewFolderButton = $true
    if (-not [string]::IsNullOrWhiteSpace($InitialPath) -and (Test-Path -LiteralPath $InitialPath -PathType Container)) {
        $dialog.SelectedPath = $InitialPath
    }
    elseif (Test-Path -LiteralPath ([Environment]::GetFolderPath('MyDocuments'))) {
        $dialog.SelectedPath = [Environment]::GetFolderPath('MyDocuments')
    }
    $result = $dialog.ShowDialog()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) { return $dialog.SelectedPath }
    return $null
}

function Get-CommandPath {
    param([string]$Name)
    $command = Get-Command $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    return $null
}

function Find-Winget {
    $path = Get-CommandPath 'winget.exe'
    if ($path) { return $path }
    $candidate = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    return $null
}

function ConvertTo-WindowsArgument {
    param([AllowEmptyString()][string]$Value)

    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append([char]34)
    $slashes = 0

    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq [char]92) {
            $slashes++
            continue
        }

        if ($character -eq [char]34) {
            [void]$builder.Append(('\' * (($slashes * 2) + 1)))
            [void]$builder.Append([char]34)
            $slashes = 0
            continue
        }

        if ($slashes -gt 0) {
            [void]$builder.Append(('\' * $slashes))
            $slashes = 0
        }
        [void]$builder.Append($character)
    }

    if ($slashes -gt 0) {
        [void]$builder.Append(('\' * ($slashes * 2)))
    }
    [void]$builder.Append([char]34)
    return $builder.ToString()
}

function Invoke-Winget {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [switch]$Elevate
    )

    $winget = Find-Winget
    if (-not $winget) { Stop-WithError 'Windows Package Manager (winget) was not found. Install or update App Installer from Microsoft Store, then rerun this tool.' }

    # Start-Process joins ArgumentList into one command line. Quote each argument
    # explicitly so values such as the Visual Studio --override string stay intact.
    $argumentLine = (($Arguments | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' ')
    Write-Log "Running winget $($Arguments -join ' ')" Cyan

    if ($Elevate) {
        $process = Start-Process -FilePath $winget -ArgumentList $argumentLine -Verb RunAs -Wait -PassThru
    }
    else {
        $process = Start-Process -FilePath $winget -ArgumentList $argumentLine -Wait -PassThru
    }

    if ($process.ExitCode -ne 0) {
        Stop-WithError "winget failed with exit code $($process.ExitCode)."
    }
}

function Find-Git {
    $path = Get-CommandPath 'git.exe'
    if ($path) { return $path }

    $candidates = @(
        (Join-Path $env:ProgramFiles 'Git\cmd\git.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Git\cmd\git.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }
    return $null
}

function Ensure-Git {
    $script:GitPath = Find-Git
    if ($script:GitPath) { return }

    Write-Log 'Git for Windows was not found.' Yellow
    if (-not (Confirm-Action 'Install Git for Windows using winget?' $true)) {
        Stop-WithError 'Git is required. Install Git for Windows and rerun the updater.'
    }

    Invoke-Winget -Elevate -Arguments @(
        'install', '--id', 'Git.Git', '-e', '--source', 'winget',
        '--accept-source-agreements', '--accept-package-agreements'
    )

    $script:GitPath = Find-Git
    if (-not $script:GitPath) {
        Stop-WithError 'Git installation completed, but git.exe could not be located. Restart Windows or add Git for Windows to PATH, then rerun.'
    }
}

function Invoke-Git {
    param([string[]]$Arguments)
    & $script:GitPath -C $script:SourceDir @Arguments
    $code = $LASTEXITCODE
    if ($code -ne 0) { Stop-WithError "Git command failed (exit code $code): git $($Arguments -join ' ')" }
}

function Get-GitText {
    param([string[]]$Arguments)
    $output = & $script:GitPath -C $script:SourceDir @Arguments 2>$null
    $code = $LASTEXITCODE
    if ($code -ne 0) { Stop-WithError "Git query failed (exit code $code): git $($Arguments -join ' ')" }
    return (($output -join "`n").Trim())
}

function Test-IsEmptyDirectory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $true }
    return (@(Get-ChildItem -LiteralPath $Path -Force | Select-Object -First 1).Count -eq 0)
}

function Test-AsepriteRepo {
    param([string]$Path)
    return (Test-Path -LiteralPath (Join-Path $Path '.git'))
}

function Normalize-RepoUrl {
    param([string]$Url)
    $value = $Url.Trim().ToLowerInvariant()
    $value = $value -replace '^git@github\.com:', 'https://github.com/'
    $value = $value -replace '^ssh://git@github\.com/', 'https://github.com/'
    $value = $value.TrimEnd('/')
    if ($value.EndsWith('.git')) { $value = $value.Substring(0, $value.Length - 4) }
    return $value
}

function Select-SourceDirectory {
    $batDirectory = $null
    if ($BatPath) { $batDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $BatPath).Path }

    if ($batDirectory) {
        if (Test-AsepriteRepo $batDirectory) { return $batDirectory }
        $sibling = Join-Path $batDirectory 'aseprite'
        if (Test-AsepriteRepo $sibling) { return $sibling }
    }

    $saved = [string]$script:State.SourceDir
    if ($saved -and (Test-Path -LiteralPath $saved -PathType Container)) {
        if (Test-AsepriteRepo $saved) { return $saved }
    }

    $default = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Aseprite-source'
    $selected = Select-Folder 'Select the Aseprite source folder, or an empty folder where it can be cloned.' $default
    if ([string]::IsNullOrWhiteSpace($selected)) { Stop-WithError 'No source folder was selected.' }
    return $selected
}

function Ensure-SourceRepository {
    param([string]$Branch)

    # Preserve the user's original path: Resolve-Path returns nothing for a
    # folder that has not been created yet.
    $rawPath = [string]$script:SourceDir
    if ([string]::IsNullOrWhiteSpace($rawPath)) {
        Stop-WithError 'The source folder path is empty.'
    }
    if (Test-Path -LiteralPath $rawPath -PathType Container) {
        $resolved = Resolve-Path -LiteralPath $rawPath -ErrorAction Stop
        $script:SourceDir = $resolved.ProviderPath
    }
    else {
        $script:SourceDir = [IO.Path]::GetFullPath($rawPath)
        New-Item -ItemType Directory -Path $script:SourceDir -Force | Out-Null
    }

    if (-not (Test-AsepriteRepo $script:SourceDir)) {
        if (-not (Test-IsEmptyDirectory $script:SourceDir)) {
            Stop-WithError "The selected folder is not an Aseprite Git repository and is not empty: $script:SourceDir"
        }
        Write-Log "Cloning Aseprite into $script:SourceDir" Cyan
        if ($Branch -eq 'stable') {
            # Clone the default branch first; stable is a release tag, not a Git branch.
            & $script:GitPath clone --recursive 'https://github.com/aseprite/aseprite.git' $script:SourceDir
        }
        else {
            & $script:GitPath clone --recursive --branch $Branch 'https://github.com/aseprite/aseprite.git' $script:SourceDir
        }
        if ($LASTEXITCODE -ne 0) { Stop-WithError 'Git clone failed.' }
    }

    $remote = Get-GitText @('remote', 'get-url', 'origin')
    $normalized = Normalize-RepoUrl $remote
    if ($normalized -ne 'https://github.com/aseprite/aseprite') {
        Stop-WithError "The selected repository's origin is not the official Aseprite repository. Found: $remote"
    }

    $status = Get-GitText @('status', '--porcelain', '--untracked-files=all')
    if (-not [string]::IsNullOrWhiteSpace($status)) {
        Stop-WithError "The Aseprite source folder has local changes or untracked files. Commit, stash, or move them before updating:`n$status"
    }

    if ($Branch -eq 'stable') {
        $release = Get-GitHubApi 'https://api.github.com/repos/aseprite/aseprite/releases/latest'
        $tag = [string]$release.tag_name
        if ([string]::IsNullOrWhiteSpace($tag)) { Stop-WithError 'GitHub did not return the latest stable Aseprite release tag.' }
        Write-Log "Updating source to stable release $tag" Cyan
        Invoke-Git @('fetch', '--tags', 'origin')
        Invoke-Git @('checkout', '--detach', $tag)
    }
    else {
        Write-Log "Updating source branch '$Branch'" Cyan
        Invoke-Git @('fetch', 'origin', $Branch, '--tags')
        $localBranch = & $script:GitPath -C $script:SourceDir 'show-ref' '--verify' '--quiet' "refs/heads/$Branch"
        $localExists = ($LASTEXITCODE -eq 0)
        if ($localExists) {
            Invoke-Git @('checkout', $Branch)
            Invoke-Git @('pull', '--ff-only', 'origin', $Branch)
        }
        else {
            Invoke-Git @('checkout', '-b', $Branch, '--track', "origin/$Branch")
        }
    }

    Invoke-Git @('submodule', 'update', '--init', '--recursive')
    return (Get-GitText @('rev-parse', 'HEAD'))
}

function Get-GitHubApi {
    param([string]$Url)
    try {
        return Invoke-RestMethod -Uri $Url -Headers @{
            'User-Agent' = 'Aseprite-Master-Updater'
            'Accept' = 'application/vnd.github+json'
            'X-GitHub-Api-Version' = '2022-11-28'
        } -Method Get -UseBasicParsing
    }
    catch {
        Stop-WithError "GitHub API request failed: $Url`n$($_.Exception.Message)"
    }
}

function Get-AssetSha256 {
    param($Asset, [string]$Description)
    $digest = [string]$Asset.digest
    if ($digest -notmatch '^sha256:([0-9a-fA-F]{64})$') {
        Stop-WithError "GitHub did not provide a SHA-256 digest for $Description. The updater will not install an archive without a trusted digest."
    }
    return $Matches[1].ToLowerInvariant()
}

function Get-VerifiedGitHubArchive {
    param($Asset, [string]$CacheDirectory, [string]$Description)

    $expected = Get-AssetSha256 $Asset $Description
    New-Item -ItemType Directory -Path $CacheDirectory -Force | Out-Null
    $assetUri = [Uri]$Asset.browser_download_url
    $fileName = [IO.Path]::GetFileName($assetUri.AbsolutePath)
    if ([string]::IsNullOrWhiteSpace($fileName)) { Stop-WithError "Could not determine the archive filename for $Description." }
    $archive = Join-Path $CacheDirectory $fileName

    $mustDownload = $true
    if (Test-Path -LiteralPath $archive -PathType Leaf) {
        $existingHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($existingHash -eq $expected) { $mustDownload = $false }
        else { Remove-Item -LiteralPath $archive -Force }
    }

    if ($mustDownload) {
        $partial = "$archive.download"
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        Write-Log "Downloading $Description..." Cyan
        Invoke-WebRequest -Uri $Asset.browser_download_url -OutFile $partial -UseBasicParsing
        $downloadHash = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($downloadHash -ne $expected) {
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            Stop-WithError "$Description SHA-256 verification failed. Expected $expected, received $downloadHash."
        }
        Move-Item -LiteralPath $partial -Destination $archive -Force
    }

    return $archive
}

function Get-LatestCMake {
    # Fetch the latest release once and reuse that response for both the tag
    # and asset lookup (avoids unnecessary unauthenticated API requests).
    $latestCMake = Get-GitHubApi 'https://api.github.com/repos/Kitware/CMake/releases/latest'
    $asset = $latestCMake.assets |
        Where-Object { $_.name -match '^cmake-.+-windows-x86_64\.zip$' } |
        Select-Object -First 1
    if (-not $asset) { Stop-WithError "No Windows x64 ZIP asset was found in the latest CMake release ($($latestCMake.tag_name))." }
    return [pscustomobject]@{ Release = $latestCMake; Asset = $asset }
}

function Ensure-CMake {
    $minimumVersion = [version]'0.0'
    $cmakeLists = Join-Path $script:SourceDir 'CMakeLists.txt'
    if (Test-Path -LiteralPath $cmakeLists -PathType Leaf) {
        $sourceText = Get-Content -LiteralPath $cmakeLists -Raw
        if ($sourceText -match 'cmake_minimum_required\s*\(\s*VERSION\s+([0-9]+(?:\.[0-9]+){1,2})') {
            $minimumVersion = [version]$Matches[1]
        }
    }
    $cached = @()
    $toolRoot = Join-Path $script:StateRoot 'tools\cmake'
    if (Test-Path -LiteralPath $toolRoot -PathType Container) {
        foreach ($candidate in (Get-ChildItem -LiteralPath $toolRoot -Filter 'cmake.exe' -File -Recurse -ErrorAction SilentlyContinue)) {
            $versionOutput = & $candidate.FullName --version 2>$null
            if ($LASTEXITCODE -eq 0 -and $versionOutput -match 'cmake version ([0-9]+(?:\.[0-9]+){1,2})') {
                $cached += [pscustomobject]@{ Version = [version]$Matches[1]; Path = $candidate.FullName }
            }
        }
    }
    $usable = $cached | Where-Object { $_.Version -ge $minimumVersion } | Sort-Object Version -Descending | Select-Object -First 1
    if ($usable) {
        Write-Log "Using cached CMake $($usable.Version)." Green
        return $usable.Path
    }

    $releaseInfo = Get-LatestCMake
    $version = ([string]$releaseInfo.Release.tag_name).TrimStart('v')
    if ([version]$version -lt $minimumVersion) {
        Stop-WithError "The latest available CMake ($version) does not meet this source's minimum version ($minimumVersion)."
    }
    $safeVersion = $version -replace '[^0-9A-Za-z._-]', '_'
    $destination = Join-Path $script:StateRoot "tools\cmake\$safeVersion"
    $archive = Get-VerifiedGitHubArchive $releaseInfo.Asset $destination "CMake $version"
    $exe = Get-ChildItem -LiteralPath $destination -Filter 'cmake.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    $exeVersion = $null
    if ($exe) {
        $versionOutput = & $exe.FullName --version 2>$null
        if ($LASTEXITCODE -eq 0 -and $versionOutput -match 'cmake version ([0-9]+(?:\.[0-9]+){1,2})') {
            $exeVersion = [version]$Matches[1]
        }
    }
    if (-not $exeVersion -or $exeVersion -lt $minimumVersion) {
        Get-ChildItem -LiteralPath $destination -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne (Split-Path -Leaf $archive) } |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        Expand-Archive -LiteralPath $archive -DestinationPath $destination -Force
        $exe = Get-ChildItem -LiteralPath $destination -Filter 'cmake.exe' -File -Recurse | Select-Object -First 1
    }
    if (-not $exe) { Stop-WithError 'CMake archive was extracted, but cmake.exe was not found.' }
    $versionOutput = & $exe.FullName --version 2>$null
    if ($LASTEXITCODE -ne 0 -or $versionOutput -notmatch 'cmake version ([0-9]+(?:\.[0-9]+){1,2})' -or [version]$Matches[1] -lt $minimumVersion) {
        Stop-WithError "The selected CMake executable does not meet the required version $minimumVersion."
    }
    Write-Log "Using CMake $version" Green
    return $exe.FullName
}

function Ensure-Ninja {
    $toolRoot = Join-Path $script:StateRoot 'tools\ninja'
    if (Test-Path -LiteralPath $toolRoot -PathType Container) {
        $cachedCandidates = Get-ChildItem -LiteralPath $toolRoot -Filter 'ninja.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending
        $cached = $null
        foreach ($candidate in $cachedCandidates) {
            $versionOutput = & $candidate.FullName --version 2>$null
            if ($LASTEXITCODE -eq 0 -and $versionOutput -match '^[0-9]+(?:\.[0-9]+)*$') {
                $cached = $candidate
                break
            }
        }
        if ($cached) {
            $cachedVersion = & $cached.FullName --version
            Write-Log "Using cached Ninja $cachedVersion." Green
            return $cached.FullName
        }
    }

    $release = Get-GitHubApi 'https://api.github.com/repos/ninja-build/ninja/releases/latest'
    $asset = $release.assets | Where-Object { $_.name -eq 'ninja-win.zip' } | Select-Object -First 1
    if (-not $asset) { Stop-WithError "The latest Ninja release ($($release.tag_name)) did not contain ninja-win.zip." }
    $version = ([string]$release.tag_name).TrimStart('v')
    $safeVersion = $version -replace '[^0-9A-Za-z._-]', '_'
    $destination = Join-Path $script:StateRoot "tools\ninja\$safeVersion"
    $archive = Get-VerifiedGitHubArchive $asset $destination "Ninja $version"
    $exe = Get-ChildItem -LiteralPath $destination -Filter 'ninja.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    $versionOutput = $null
    if ($exe) {
        $versionOutput = & $exe.FullName --version 2>$null
        if ($LASTEXITCODE -ne 0 -or $versionOutput -notmatch '^[0-9]+(?:\.[0-9]+)*$') { $exe = $null }
    }
    if (-not $exe) {
        Expand-Archive -LiteralPath $archive -DestinationPath $destination -Force
        $exe = Get-ChildItem -LiteralPath $destination -Filter 'ninja.exe' -File -Recurse | Select-Object -First 1
        if ($exe) {
            $versionOutput = & $exe.FullName --version 2>$null
            if ($LASTEXITCODE -ne 0 -or $versionOutput -notmatch '^[0-9]+(?:\.[0-9]+)*$') { $exe = $null }
        }
    }
    if (-not $exe) { Stop-WithError 'Ninja archive was extracted, but ninja.exe was not found.' }
    Write-Log "Using Ninja $version" Green
    return $exe.FullName
}

function Find-VisualStudio {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) { return $null }

    $installPath = & $vswhere -latest -products '*' -requires 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' -property installationPath 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($installPath -join ''))) { return $null }
    $installPath = ($installPath | Select-Object -First 1).Trim()

    $versionText = & $vswhere -latest -products '*' -requires 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' -property installationVersion 2>$null
    $versionText = ($versionText | Select-Object -First 1).Trim()
    try { $version = [version]$versionText } catch { return $null }
    if ($version.Major -lt 17) { return $null }

    $devCmd = Join-Path $installPath 'Common7\Tools\VsDevCmd.bat'
    if (-not (Test-Path -LiteralPath $devCmd -PathType Leaf)) { return $null }
    return [pscustomobject]@{ InstallPath = $installPath; Version = $versionText; VsDevCmd = $devCmd }
}

function Get-RequiredWindowsSdk {
    $kitsRoot = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10'
    $includeRoot = Join-Path $kitsRoot 'Include'
    $libRoot = Join-Path $kitsRoot 'Lib'
    if (-not (Test-Path -LiteralPath $includeRoot -PathType Container)) { return $null }

    $valid = @()
    foreach ($folder in (Get-ChildItem -LiteralPath $includeRoot -Directory -ErrorAction SilentlyContinue)) {
        try { $version = [version]$folder.Name } catch { continue }
        $header = Join-Path $folder.FullName 'um\Windows.h'
        $library = Join-Path (Join-Path (Join-Path $libRoot $folder.Name) 'um\x64') 'kernel32.lib'
        # Aseprite builds with supported Windows 10/11 SDKs from 19041 onward.
        # Prefer the newest installed SDK instead of forcing an unnecessary update.
        if ($version -ge [version]'10.0.19041.0' -and (Test-Path -LiteralPath $header) -and (Test-Path -LiteralPath $library)) {
            $valid += [pscustomobject]@{ Version = $version; Root = $kitsRoot }
        }
    }
    if ($valid.Count -eq 0) { return $null }
    return ($valid | Sort-Object Version -Descending | Select-Object -First 1)
}

function Invoke-VsInstallerModify {
    param([string]$InstallPath)
    $installer = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vs_installer.exe'
    if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) { return $false }
    $args = @(
        'modify', '--installPath', $InstallPath,
        '--add', 'Microsoft.VisualStudio.Component.Windows10SDK.19041',
        '--passive', '--norestart'
    )
    $line = (($args | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' ')
    $process = Start-Process -FilePath $installer -ArgumentList $line -Verb RunAs -Wait -PassThru
    return ($process.ExitCode -eq 0)
}

function Ensure-VisualStudio {
    $vs = Find-VisualStudio
    if (-not $vs) {
        Write-Log 'Visual Studio 2022 or newer with the x64 C++ tools was not detected.' Yellow
        if (-not (Confirm-Action 'Install Visual Studio 2022 Build Tools and the required C++/Windows SDK components using winget?' $false)) {
            Stop-WithError 'Visual Studio 2022+ with the C++ workload is required.'
        }
        $override = '--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --add Microsoft.VisualStudio.Component.Windows10SDK.19041 --includeRecommended'
        Invoke-Winget -Elevate -Arguments @(
            'install', '--id', 'Microsoft.VisualStudio.2022.BuildTools', '-e', '--source', 'winget',
            '--accept-source-agreements', '--accept-package-agreements', '--override', $override
        )
        $vs = Find-VisualStudio
        if (-not $vs) { Stop-WithError 'Visual Studio installation finished, but its x64 C++ tools were not detected. Check Visual Studio Installer and rerun.' }
    }

    $sdk = Get-RequiredWindowsSdk
    if (-not $sdk) {
        Write-Log 'No usable Windows SDK 10.0.19041.0 or newer was detected.' Yellow
        if (Confirm-Action 'Open Visual Studio Installer to add the Windows 10.0.19041.0 SDK or newer?' $true) {
            if (-not (Invoke-VsInstallerModify $vs.InstallPath)) {
                Stop-WithError 'Visual Studio Installer did not complete the SDK modification. Install a Windows SDK version 10.0.19041.0 or newer and rerun.'
            }
            $sdk = Get-RequiredWindowsSdk
        }
    }
    if (-not $sdk) {
        Stop-WithError 'A Windows SDK version 10.0.19041.0 or newer is required. Install it through Visual Studio Installer, then rerun.'
    }

    Write-Log "Using Visual Studio $($vs.Version) and Windows SDK $($sdk.Version)." Green
    return $vs
}

function Import-VsEnvironment {
    param($VisualStudio)

    # Use a temporary .cmd file so paths containing spaces are handled safely.
    $cmdFile = Join-Path $env:TEMP ("Aseprite-VsEnv-{0}.cmd" -f [Guid]::NewGuid().ToString('N'))
    $content = @(
        '@echo off',
        ('call "' + $VisualStudio.VsDevCmd + '" -arch=x64 -host_arch=x64'),
        'if errorlevel 1 exit /b %errorlevel%',
        'set'
    )
    Set-Content -LiteralPath $cmdFile -Value $content -Encoding ASCII
    try {
        $lines = & $env:ComSpec /d /c "`"$cmdFile`""
        $code = $LASTEXITCODE
        if ($code -ne 0) { Stop-WithError "VsDevCmd.bat failed with exit code $code." }
        foreach ($line in $lines) {
            $separator = $line.IndexOf('=')
            if ($separator -le 0) { continue }
            $name = $line.Substring(0, $separator)
            $value = $line.Substring($separator + 1)
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
        }
    }
    finally {
        Remove-Item -LiteralPath $cmdFile -Force -ErrorAction SilentlyContinue
    }

    if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
        Stop-WithError 'Visual Studio developer environment was loaded, but cl.exe was not found.'
    }
}

function Get-SkiaInfo {
    param([string]$GitBashPath)

    $tagFile = Join-Path $script:SourceDir 'laf\misc\skia-tag.txt'
    $urlScript = Join-Path $script:SourceDir 'laf\misc\skia-url.sh'
    if (-not (Test-Path -LiteralPath $tagFile -PathType Leaf) -or -not (Test-Path -LiteralPath $urlScript -PathType Leaf)) {
        Stop-WithError 'Aseprite source does not contain the expected laf/misc Skia metadata files.'
    }

    $tag = (Get-Content -LiteralPath $tagFile -Raw).Trim()
    if ([string]::IsNullOrWhiteSpace($tag)) { Stop-WithError 'Aseprite skia-tag.txt is empty.' }

    Push-Location $script:SourceDir
    try {
        $output = & $GitBashPath 'laf/misc/skia-url.sh' 'Release' 2>&1
        $code = $LASTEXITCODE
    }
    finally { Pop-Location }

    if ($code -ne 0) { Stop-WithError "Aseprite's official skia-url.sh script failed: $($output -join ' ')" }
    $urlLine = $output | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -match '^https://\S+$' } | Select-Object -Last 1
    if (-not $urlLine) { Stop-WithError "Could not read a HTTPS Skia download URL from Aseprite's official script. Output: $($output -join ' ')" }

    return [pscustomobject]@{ Tag = $tag; Url = [string]$urlLine }
}

function Get-SkiaArchiveDigest {
    param([string]$Url)
    $uri = [Uri]$Url
    if ($uri.Host -ne 'github.com') { Stop-WithError "Aseprite's Skia script returned a non-GitHub download host: $($uri.Host). Refusing an unverified source." }

    $segments = @($uri.AbsolutePath.Trim('/').Split('/'))
    if ($segments.Count -lt 3 -or $segments[0] -ne 'aseprite' -or $segments[1] -ne 'skia') {
        Stop-WithError "The Skia URL was not from the official aseprite/skia GitHub repository: $Url"
    }
    $downloadIndex = [Array]::IndexOf($segments, 'download')
    if ($downloadIndex -lt 1 -or $downloadIndex + 2 -ge $segments.Count) {
        Stop-WithError "Could not parse the Skia GitHub release URL: $Url"
    }

    $owner = $segments[0]
    $repo = $segments[1]
    $tag = [Uri]::UnescapeDataString($segments[$downloadIndex + 1])
    $assetName = [Uri]::UnescapeDataString($segments[$downloadIndex + 2])
    $releaseUrl = "https://api.github.com/repos/$owner/$repo/releases/tags/$([Uri]::EscapeDataString($tag))"
    $release = Get-GitHubApi $releaseUrl
    $asset = $release.assets | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
    if (-not $asset) { Stop-WithError "The Skia release API did not list the expected asset '$assetName'." }
    return (Get-AssetSha256 $asset "Skia $($release.tag_name)")
}

function Ensure-Skia {
    param([string]$GitBashPath)

    $info = Get-SkiaInfo $GitBashPath
    $safeTag = $info.Tag -replace '[^0-9A-Za-z._-]', '_'
    $destination = Join-Path $script:StateRoot "deps\skia\$safeTag"
    $libraryDirectory = Join-Path $destination 'out\Release-x64'
    $library = Join-Path $libraryDirectory 'skia.lib'
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    $uri = [Uri]$info.Url
    $fileName = [IO.Path]::GetFileName($uri.AbsolutePath)
    $archive = Join-Path $destination $fileName
    $expected = Get-SkiaArchiveDigest $info.Url

    $archiveValid = $false
    if (Test-Path -LiteralPath $archive -PathType Leaf) {
        $archiveValid = ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -eq $expected)
    }
    if ((Test-Path -LiteralPath $library -PathType Leaf) -and $archiveValid) {
        Write-Log "Using cached, verified Skia $($info.Tag)." Green
        return [pscustomobject]@{ Root = $destination; LibraryDir = $libraryDirectory; Tag = $info.Tag }
    }

    if (-not $archiveValid) {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        $partial = "$archive.download"
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        Write-Log "Downloading Skia package $($info.Tag)..." Cyan
        Invoke-WebRequest -Uri $info.Url -OutFile $partial -UseBasicParsing
        $actual = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected) {
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            Stop-WithError "Skia SHA-256 verification failed. Expected $expected, received $actual."
        }
        Move-Item -LiteralPath $partial -Destination $archive -Force
    }

    # Only trust extracted files when the associated archive was verified above.
    # Recreate the extracted output if the archive was missing or did not match.
    $skiaOutput = Join-Path $destination 'out'
    if (Test-Path -LiteralPath $skiaOutput -PathType Container) {
        Remove-Item -LiteralPath $skiaOutput -Recurse -Force
    }
    Write-Log 'Extracting verified Skia archive...' Cyan
    Expand-Archive -LiteralPath $archive -DestinationPath $destination -Force
    if (-not (Test-Path -LiteralPath $library -PathType Leaf)) {
        Stop-WithError "Skia archive was verified and extracted, but the expected library was not found: $library"
    }
    return [pscustomobject]@{ Root = $destination; LibraryDir = $libraryDirectory; Tag = $info.Tag }
}

function Get-BuildCacheDirectory {
    return (Join-Path $script:SourceDir '.build\AsepriteMasterUpdater')
}

function Validate-BuildCache {
    param([string]$BuildDirectory)
    $cacheFile = Join-Path $BuildDirectory 'CMakeCache.txt'
    if (-not (Test-Path -LiteralPath $cacheFile -PathType Leaf)) { return }

    $cacheLines = Get-Content -LiteralPath $cacheFile
    $homeLine = $cacheLines | Where-Object { $_ -match '^CMAKE_HOME_DIRECTORY:INTERNAL=' } | Select-Object -First 1
    $mustReset = (-not $homeLine)
    if ($homeLine) {
        $cachedSource = $homeLine.Substring($homeLine.IndexOf('=') + 1).Replace('/', '\').TrimEnd('\').ToLowerInvariant()
        $actualSource = $script:SourceDir.Replace('/', '\').TrimEnd('\').ToLowerInvariant()
        if ($cachedSource -ne $actualSource) { $mustReset = $true }
    }
    $generatorLine = $cacheLines | Where-Object { $_ -match '^CMAKE_GENERATOR:INTERNAL=' } | Select-Object -First 1
    if (-not $generatorLine -or $generatorLine -ne 'CMAKE_GENERATOR:INTERNAL=Ninja') { $mustReset = $true }
    $cachedCompilerLine = $cacheLines | Where-Object { $_ -match '^CMAKE_CXX_COMPILER:FILEPATH=' } | Select-Object -First 1
    if (-not $cachedCompilerLine) { $mustReset = $true }
    $currentCompiler = (Get-Command 'cl.exe' -ErrorAction SilentlyContinue).Source
    if ($cachedCompilerLine -and $currentCompiler) {
        $cachedCompiler = $cachedCompilerLine.Substring($cachedCompilerLine.IndexOf('=') + 1).Replace('/', '\').ToLowerInvariant()
        $actualCompiler = $currentCompiler.Replace('/', '\').ToLowerInvariant()
        if ($cachedCompiler -ne $actualCompiler) { $mustReset = $true }
    }
    if ($mustReset) {
        Write-Log 'The existing CMake cache uses a different source path, generator, or compiler. Recreating only this updater build folder.' Yellow
        Remove-Item -LiteralPath $BuildDirectory -Recurse -Force
    }
}

function Invoke-NativeTool {
    param([string]$Path, [string[]]$Arguments, [string]$Description)
    Write-Log $Description Cyan
    & $Path @Arguments
    $code = $LASTEXITCODE
    if ($code -ne 0) { Stop-WithError "$Description failed with exit code $code." }
}

function Get-FileManifest {
    param([string]$Root)
    $manifest = @{}
    foreach ($file in (Get-ChildItem -LiteralPath $Root -File -Recurse -Force)) {
        $relative = $file.FullName.Substring($Root.TrimEnd('\').Length + 1)
        $manifest[$relative] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return $manifest
}

function Test-InstalledBuildMatchesStage {
    param([string]$StageDirectory, [string]$DestinationDirectory)

    if (-not (Test-Path -LiteralPath $StageDirectory -PathType Container) -or
        -not (Test-Path -LiteralPath (Join-Path $DestinationDirectory 'aseprite.exe') -PathType Leaf)) {
        return $false
    }

    $manifest = Get-FileManifest $StageDirectory
    foreach ($relative in $manifest.Keys) {
        $target = Join-Path $DestinationDirectory $relative
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest[$relative]) {
            return $false
        }
    }
    foreach ($file in (Get-ChildItem -LiteralPath $DestinationDirectory -File -Recurse -Force)) {
        $relative = $file.FullName.Substring($DestinationDirectory.TrimEnd('\').Length + 1)
        if (-not $manifest.ContainsKey($relative)) { return $false }
    }
    return $true
}

function Offer-BackupCleanup {
    $backupRoot = Join-Path $script:StateRoot 'backups'
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { return }

    $backups = @(Get-ChildItem -LiteralPath $backupRoot -Force)
    if ($backups.Count -eq 0) { return }
    if (Confirm-Action 'No Aseprite or required dependency updates were found. Delete previous backup files?' $false) {
        foreach ($backup in $backups) {
            Remove-Item -LiteralPath $backup.FullName -Recurse -Force
        }
        Write-Log 'Previous backup files were deleted.' Green
    }
}

function Stop-AsepriteBeforeInstall {
    param([string]$Destination)

    # Aseprite can lock shared resources even when launched from another folder.
    # Ask the user to close all running Aseprite instances rather than guess paths.
    $matching = @(Get-Process -Name 'aseprite' -ErrorAction SilentlyContinue)
    if ($matching.Count -eq 0) { return }

    Write-Log 'Aseprite is currently running. It must be closed before installation.' Yellow
    if (-not (Confirm-Action 'Close Aseprite normally now? The updater will not force-terminate it.' $false)) {
        Stop-WithError 'Installation cancelled because Aseprite is still running.'
    }

    foreach ($process in $matching) {
        try {
            if ($process.MainWindowHandle -ne 0) { [void]$process.CloseMainWindow() }
        }
        catch { }
    }
    $deadline = (Get-Date).AddSeconds(25)
    do {
        Start-Sleep -Seconds 1
        $stillRunning = @()
        foreach ($process in $matching) {
            try { $process.Refresh(); if (-not $process.HasExited) { $stillRunning += $process } } catch { }
        }
    } while ($stillRunning.Count -gt 0 -and (Get-Date) -lt $deadline)

    if ($stillRunning.Count -gt 0) {
        Stop-WithError 'Aseprite did not close within 25 seconds. Close it manually and rerun the updater.'
    }
}

function Select-InstallDirectory {
    $saved = [string]$script:State.InstallDir
    if ($saved -and (Test-Path -LiteralPath $saved -PathType Container)) {
        return [IO.Path]::GetFullPath($saved)
    }

    $default = Join-Path $env:LOCALAPPDATA 'Programs\Aseprite'
    if (-not (Test-Path -LiteralPath $default -PathType Container)) {
        New-Item -ItemType Directory -Path $default -Force | Out-Null
    }
    $selected = Select-Folder 'Select the folder where Aseprite should be installed.' $default
    if ([string]::IsNullOrWhiteSpace($selected)) { Stop-WithError 'No installation folder was selected.' }
    return [IO.Path]::GetFullPath($selected)
}

function Install-StagedBuild {
    param([string]$StageDirectory, [string]$DestinationDirectory)

    if (-not (Test-Path -LiteralPath (Join-Path $StageDirectory 'aseprite.exe') -PathType Leaf)) {
        Stop-WithError 'The staged build does not contain aseprite.exe.'
    }

    $stageManifest = Get-FileManifest $StageDirectory
    $existingExecutable = Test-Path -LiteralPath (Join-Path $DestinationDirectory 'aseprite.exe') -PathType Leaf
    $obsoleteFiles = @()
    if ($existingExecutable) {
        $destinationFullPath = [IO.Path]::GetFullPath($DestinationDirectory)
        $normalizeDirectoryPath = {
            param([string]$Path)
            return [IO.Path]::GetFullPath($Path).TrimEnd([char[]]@('\', '/'))
        }
        $normalizedDestination = & $normalizeDirectoryPath $destinationFullPath
        $protectedPaths = @(
            [IO.Path]::GetPathRoot($destinationFullPath),
            $env:USERPROFILE,
            [Environment]::GetFolderPath('Desktop'),
            [Environment]::GetFolderPath('MyDocuments')
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

        foreach ($file in (Get-ChildItem -LiteralPath $DestinationDirectory -File -Recurse -Force)) {
            $relative = $file.FullName.Substring($destinationFullPath.TrimEnd('\').Length + 1)
            if (-not $stageManifest.ContainsKey($relative)) {
                $obsoleteFiles += $file
            }
        }

        if ($obsoleteFiles.Count -gt 0) {
            foreach ($protectedPath in $protectedPaths) {
                if ((& $normalizeDirectoryPath $protectedPath).Equals(
                    $normalizedDestination,
                    [StringComparison]::OrdinalIgnoreCase
                )) {
                    Stop-WithError "Refusing to remove obsolete files from a protected folder: $DestinationDirectory"
                }
            }

            $normalizedStateRoot = & $normalizeDirectoryPath $script:StateRoot
            if ($normalizedDestination.Equals($normalizedStateRoot, [StringComparison]::OrdinalIgnoreCase) -or
                $normalizedDestination.StartsWith($normalizedStateRoot + '\', [StringComparison]::OrdinalIgnoreCase) -or
                $normalizedStateRoot.StartsWith($normalizedDestination + '\', [StringComparison]::OrdinalIgnoreCase)) {
                Stop-WithError "Refusing to remove obsolete files from a folder that overlaps updater state: $DestinationDirectory"
            }
        }
    }

    $needsInstall = ($obsoleteFiles.Count -gt 0)
    foreach ($relative in $stageManifest.Keys) {
        $target = Join-Path $DestinationDirectory $relative
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { $needsInstall = $true; break }
        $targetHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($targetHash -ne $stageManifest[$relative]) { $needsInstall = $true; break }
    }

    if (-not $needsInstall) {
        Write-Log 'The installed executable and runtime files already match the staged build.' Green
        return $false
    }

    Stop-AsepriteBeforeInstall $DestinationDirectory

    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupDirectory = Join-Path $script:StateRoot "backups\$timestamp"
    $changes = New-Object System.Collections.Generic.List[object]

    try {
        New-Item -ItemType Directory -Path $DestinationDirectory -Force | Out-Null
        foreach ($relative in ($stageManifest.Keys | Sort-Object)) {
            $target = Join-Path $DestinationDirectory $relative
            $backup = Join-Path $backupDirectory $relative
            $existed = Test-Path -LiteralPath $target -PathType Leaf
            if ($existed) {
                New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
                Copy-Item -LiteralPath $target -Destination $backup -Force
            }
            $changes.Add([pscustomobject]@{ Target = $target; Backup = $backup; Existed = $existed })
        }

        foreach ($file in $obsoleteFiles) {
            $relative = $file.FullName.Substring($DestinationDirectory.TrimEnd('\').Length + 1)
            $backup = Join-Path $backupDirectory $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
            Copy-Item -LiteralPath $file.FullName -Destination $backup -Force
            $changes.Add([pscustomobject]@{ Target = $file.FullName; Backup = $backup; Existed = $true })
        }

        foreach ($file in $obsoleteFiles) {
            Remove-Item -LiteralPath $file.FullName -Force
        }

        foreach ($relative in ($stageManifest.Keys | Sort-Object)) {
            $source = Join-Path $StageDirectory $relative
            $target = Join-Path $DestinationDirectory $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            Copy-Item -LiteralPath $source -Destination $target -Force
        }

        foreach ($relative in $stageManifest.Keys) {
            $target = Join-Path $DestinationDirectory $relative
            $actual = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -ne $stageManifest[$relative]) { Stop-WithError "Post-install verification failed for '$relative'." }
        }
    }
    catch {
        Write-Log 'Installation failed. Rolling back files changed by this run...' Red
        $reverseChanges = $changes.ToArray()
        [Array]::Reverse($reverseChanges)
        foreach ($change in $reverseChanges) {
            try {
                if ($change.Existed -and (Test-Path -LiteralPath $change.Backup -PathType Leaf)) {
                    New-Item -ItemType Directory -Path (Split-Path -Parent $change.Target) -Force | Out-Null
                    Copy-Item -LiteralPath $change.Backup -Destination $change.Target -Force
                }
                elseif (-not $change.Existed -and (Test-Path -LiteralPath $change.Target -PathType Leaf)) {
                    Remove-Item -LiteralPath $change.Target -Force
                }
            }
            catch { Write-Log "Rollback warning for $($change.Target): $($_.Exception.Message)" Yellow }
        }
        throw
    }

    if (Test-Path -LiteralPath $backupDirectory -PathType Container) {
        Write-Log "Backup of replaced files saved to: $backupDirectory" Green
    }
    return $true
}

function Create-Shortcut {
    param([string]$ShortcutPath, [string]$TargetPath)
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($ShortcutPath)
    $shortcut.TargetPath = $TargetPath
    $shortcut.WorkingDirectory = Split-Path -Parent $TargetPath
    $shortcut.IconLocation = "$TargetPath,0"
    $shortcut.Save()
}

function Offer-Shortcuts {
    param([string]$Executable)
    if (Confirm-Action 'Create a Desktop shortcut?' $true) {
        $desktop = [Environment]::GetFolderPath('Desktop')
        Create-Shortcut (Join-Path $desktop 'Aseprite.lnk') $Executable
        Write-Log 'Desktop shortcut created.' Green
    }
    if (Confirm-Action 'Create a Start Menu shortcut?' $true) {
        $startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
        Create-Shortcut (Join-Path $startMenu 'Aseprite.lnk') $Executable
        Write-Log 'Start Menu shortcut created.' Green
    }
}

function Main {
    New-Item -ItemType Directory -Path $script:StateRoot -Force | Out-Null
    $script:State = Read-State

    Write-Host ''
    Write-Host 'Aseprite Master Updater' -ForegroundColor Cyan
    Write-Host 'Unofficial community utility. Not affiliated with Aseprite.' -ForegroundColor DarkGray
    Write-Host 'This tool builds Aseprite from the official source repository.' -ForegroundColor DarkGray

    Write-Stage '1/9' 'Load settings and check Windows'
    if ([Environment]::OSVersion.Version.Build -lt 22000) {
        Write-Log 'Aseprite currently documents Windows 11 as its supported Windows build platform. This computer appears to be running Windows 10; the build may not be supported.' Yellow
    }
    if (-not $script:State.Branch) { $script:State.Branch = 'main' }
    if (-not $script:State.SourceDir) { $script:State.SourceDir = '' }

    $savedBranch = [string]$script:State.Branch
    Write-Host 'Choose source track: [1] main (development)  [2] beta  [3] stable release'
    $choice = Read-Host "Press Enter to keep '$savedBranch', or type 1, 2, or 3"
    switch ($choice.Trim()) {
        '1' { $branch = 'main' }
        '2' { $branch = 'beta' }
        '3' { $branch = 'stable' }
        ''  { $branch = $savedBranch }
        default { Stop-WithError 'Invalid branch selection.' }
    }
    if ($branch -notin @('main', 'beta', 'stable')) { $branch = 'main' }

    Write-Stage '2/9' 'Locate or install Git for Windows'
    Ensure-Git

    Write-Stage '3/9' 'Locate Aseprite source repository'
    $script:SourceDir = Select-SourceDirectory
    $script:SourceDir = [IO.Path]::GetFullPath($script:SourceDir)
    $commit = Ensure-SourceRepository $branch
    Write-Log "Source revision: $commit" Green

    $script:InstallDir = [string]$script:State.InstallDir
    $stageDirectory = Join-Path $script:StateRoot ("staging\" + $commit.Substring(0, [Math]::Min(12, $commit.Length)))
    if ($script:InstallDir -and (Test-InstalledBuildMatchesStage $stageDirectory $script:InstallDir)) {
        $script:State.Branch = $branch
        $script:State.SourceDir = $script:SourceDir
        $script:State.LastBuiltCommit = $commit
        Save-State
        Write-Log 'Aseprite and its source-matched build dependencies are already up to date.' Green
        Offer-BackupCleanup
        return
    }
    Write-Log 'Aseprite needs to be built or the installed files do not match the current source.' Cyan

    Write-Stage '4/9' 'Check Visual Studio and Windows SDK'
    $visualStudio = Ensure-VisualStudio
    Import-VsEnvironment $visualStudio

    Write-Stage '5/9' 'Prepare verified build tools'
    $cmake = Ensure-CMake
    $ninja = Ensure-Ninja
    # CMake's Ninja generator resolves ninja.exe through PATH unless explicitly set.
    $env:PATH = (Split-Path -Parent $ninja) + ';' + $env:PATH

    Write-Stage '6/9' 'Prepare the matching Skia dependency'
    $gitDirectory = Split-Path -Parent (Split-Path -Parent $script:GitPath)
    $gitBashCandidates = @(
        (Join-Path $gitDirectory 'bin\bash.exe'),
        (Join-Path $gitDirectory 'usr\bin\bash.exe'),
        (Join-Path (Split-Path -Parent $script:GitPath) '..\bin\bash.exe')
    )
    $gitBash = $gitBashCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $gitBash) { Stop-WithError 'Git Bash (bash.exe) was not found in the Git for Windows installation.' }
    $skia = Ensure-Skia $gitBash

    Write-Stage '7/9' 'Configure and build Aseprite'
    $buildDirectory = Get-BuildCacheDirectory
    if ($Clean -and (Test-Path -LiteralPath $buildDirectory)) {
        Write-Log "--clean requested: removing only the updater build cache: $buildDirectory" Yellow
        Remove-Item -LiteralPath $buildDirectory -Recurse -Force
    }
    New-Item -ItemType Directory -Path $buildDirectory -Force | Out-Null
    Validate-BuildCache $buildDirectory
    New-Item -ItemType Directory -Path $buildDirectory -Force | Out-Null

    $cmakeArguments = @(
        '-S', $script:SourceDir,
        '-B', $buildDirectory,
        '-G', 'Ninja',
        '-DCMAKE_BUILD_TYPE=RelWithDebInfo',
        ('-DCMAKE_MAKE_PROGRAM=' + $ninja),
        '-DLAF_BACKEND=skia',
        ('-DSKIA_DIR=' + $skia.Root),
        ('-DSKIA_LIBRARY_DIR=' + $skia.LibraryDir)
    )
    Invoke-NativeTool $cmake $cmakeArguments 'Configuring Aseprite with CMake'
    Invoke-NativeTool $cmake @('--build', $buildDirectory, '--target', 'aseprite', '--config', 'RelWithDebInfo') 'Compiling Aseprite'

    $builtExecutable = Join-Path $buildDirectory 'bin\aseprite.exe'
    if (-not (Test-Path -LiteralPath $builtExecutable -PathType Leaf)) {
        Stop-WithError "Build completed, but aseprite.exe was not found at the expected location: $builtExecutable"
    }

    Write-Stage '8/9' 'Stage, verify, back up, and install'
    if (Test-Path -LiteralPath $stageDirectory) { Remove-Item -LiteralPath $stageDirectory -Recurse -Force }
    New-Item -ItemType Directory -Path $stageDirectory -Force | Out-Null
    Copy-Item -Path (Join-Path $buildDirectory 'bin\*') -Destination $stageDirectory -Recurse -Force

    $builtHash = (Get-FileHash -LiteralPath $builtExecutable -Algorithm SHA256).Hash.ToLowerInvariant()
    $stagedExecutable = Join-Path $stageDirectory 'aseprite.exe'
    $stagedHash = (Get-FileHash -LiteralPath $stagedExecutable -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($builtHash -ne $stagedHash) { Stop-WithError 'Staged executable SHA-256 does not match the freshly built executable.' }

    $script:InstallDir = Select-InstallDirectory
    if ($script:InstallDir.TrimEnd('\').Equals($script:SourceDir.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase) -or
        $script:InstallDir.StartsWith($script:SourceDir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
        Stop-WithError 'The installation folder must not be inside the Aseprite source repository.'
    }
    $didInstall = Install-StagedBuild $stageDirectory $script:InstallDir

    Write-Stage '9/9' 'Save settings and finish'
    $script:State.Branch = $branch
    $script:State.SourceDir = $script:SourceDir
    $script:State.InstallDir = $script:InstallDir
    $script:State.LastBuiltCommit = $commit
    $script:State.LastSkiaTag = $skia.Tag
    $script:State.LastBuiltUtc = (Get-Date).ToUniversalTime().ToString('o')
    Save-State

    $installedExecutable = Join-Path $script:InstallDir 'aseprite.exe'
    if (-not (Test-Path -LiteralPath $installedExecutable -PathType Leaf)) {
        Stop-WithError 'The installation step finished, but the installed aseprite.exe is missing.'
    }

    Offer-Shortcuts $installedExecutable

    Write-Host ''
    if ($didInstall) { Write-Log 'Aseprite was installed/updated successfully.' Green }
    else { Write-Log 'Aseprite was already up to date.' Green }
    Write-Log "Installed executable: $installedExecutable" Green
    if (Confirm-Action 'Launch Aseprite now?' $false) {
        Start-Process -FilePath $installedExecutable
    }
}

try {
    Main
}
catch {
    $script:ExitCode = 1
    Write-Log "ERROR: $($_.Exception.Message)" Red
    Write-Host 'The updater stopped. No running Aseprite process was force-terminated.' -ForegroundColor Yellow
}
finally {
    Write-Host ''
    Write-Host "Log file: $script:LogFile" -ForegroundColor DarkGray
}

exit $script:ExitCode
