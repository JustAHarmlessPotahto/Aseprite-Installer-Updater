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
set "PS_CONFIG="
set "PS_RESET_CONFIG="
set "PS_BACKUPS="
for %%A in (%*) do (
  if /I "%%~A"=="--clean" set "PS_CLEAN=-Clean"
  if /I "%%~A"=="--config" set "PS_CONFIG=-Configure"
  if /I "%%~A"=="--reset-config" set "PS_RESET_CONFIG=-ResetConfig"
  if /I "%%~A"=="--backups" set "PS_BACKUPS=-ManageBackups"
)
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%TEMP_PS%" -BatPath "%~f0" %PS_CLEAN% %PS_CONFIG% %PS_RESET_CONFIG% %PS_BACKUPS%
set "RC=%ERRORLEVEL%"
del "%TEMP_PS%" >nul 2>nul
echo.
if not "%RC%"=="0" echo The updater finished with an error. See the message above.
pause
exit /b %RC%
#<POWERSHELL_PAYLOAD>
param(
    [string]$BatPath,
    [switch]$Clean,
    [switch]$Configure,
    [switch]$ResetConfig,
    [switch]$ManageBackups
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:StateRoot = Join-Path $env:LOCALAPPDATA 'AsepriteMasterUpdater'
$script:StateFile = Join-Path $script:StateRoot 'state.json'
$script:ConfigFile = Join-Path $script:StateRoot 'config.json'
$script:LogFile = Join-Path $script:StateRoot 'updater.log'
$script:BatDirectory = if ($BatPath) { Split-Path -Parent ([IO.Path]::GetFullPath($BatPath)) } else { (Get-Location).Path }
$script:Config = @{}
$script:GitPath = $null
$script:SourceDir = $null
$script:InstallDir = $null
$script:State = @{}
$script:ExitCode = 0
$script:Mutex = $null
$script:MutexHeld = $false
$script:LastBackupDirectory = $null
$script:DependenciesRemoved = $false
$script:CleanedTemporaryRuns = 0

function Get-NormalizedDirectoryPath {
    param([string]$Path)
    $fullPath = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($fullPath)
    if ($fullPath.Equals($root, [StringComparison]::OrdinalIgnoreCase)) { return $root }
    return $fullPath.TrimEnd([char[]]@('\', '/'))
}

function Write-Log {
    param([string]$Message, [ConsoleColor]$Color = [ConsoleColor]::Gray)
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$stamp] $Message"
    Write-Host $Message -ForegroundColor $Color
    try {
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    }
    catch {
        try {
            $fallbackLog = Join-Path $script:StateRoot 'updater.log'
            Add-Content -LiteralPath $fallbackLog -Value $line -Encoding UTF8
        }
        catch {
            Write-Host "WARNING: Could not write to the updater log: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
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

function Write-AtomicTextFile {
    param([string]$Path, [string]$Text)
    $temporaryFile = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        Set-Content -LiteralPath $temporaryFile -Value $Text -Encoding UTF8
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            [IO.File]::Replace($temporaryFile, $Path, $null)
        }
        else {
            [IO.File]::Move($temporaryFile, $Path)
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporaryFile -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Save-State {
    try {
        $json = $script:State | ConvertTo-Json -Depth 12
        Write-AtomicTextFile $script:StateFile $json
        Write-Log 'Updater state saved.' Green
    }
    catch {
        Stop-WithError "Could not save state to '$($script:StateFile)': $($_.Exception.Message)"
    }
}

function Get-DefaultConfig {
    return @{
        Version = 1
        InstallationDirectory = ''
        Installations = @{ main = ''; beta = ''; stable = '' }
        SourceDirectory = ''
        BuildDirectory = ''
        DependencyCacheDirectory = (Join-Path $script:BatDirectory 'AIU-Dependencies')
        DependencyDiscoveries = @{}
        TemporaryDirectory = (Join-Path $script:StateRoot 'temporary')
        BackupDirectory = (Join-Path $script:StateRoot 'backups')
        LogDirectory = (Join-Path $script:StateRoot 'logs')
        PreferredChannel = 'main'
        BackupRetention = 'Keep1'
        CleanupDependenciesAfterInstall = $false
        DesktopShortcut = $null
        StartMenuShortcut = $null
    }
}

function Read-Config {
    $config = Get-DefaultConfig
    if (Test-Path -LiteralPath $script:ConfigFile -PathType Leaf) {
        try {
            $raw = Get-Content -LiteralPath $script:ConfigFile -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = ConvertTo-Hashtable ($raw | ConvertFrom-Json)
                if ($parsed -is [hashtable]) {
                    foreach ($key in $parsed.Keys) {
                        if ($config.ContainsKey($key)) { $config[$key] = $parsed[$key] }
                    }
                }
            }
        }
        catch {
            Write-Log "Could not read configuration; defaults will be used. $($_.Exception.Message)" Yellow
        }
    }

    if (-not $config.SourceDirectory -and $script:State.SourceDir) {
        $config.SourceDirectory = [string]$script:State.SourceDir
    }
    if (-not $config.InstallationDirectory -and $script:State.InstallDir) {
        $config.InstallationDirectory = [string]$script:State.InstallDir
    }
    if (-not ($config.Installations -is [System.Collections.IDictionary])) {
        $config.Installations = @{ main = ''; beta = ''; stable = '' }
    }
    if (-not ($config.DependencyDiscoveries -is [System.Collections.IDictionary])) {
        $config.DependencyDiscoveries = @{}
    }
    foreach ($channel in @('main', 'beta', 'stable')) {
        if (-not $config.Installations.Contains($channel)) { $config.Installations[$channel] = '' }
    }
    if ($config.PreferredChannel -notin @('main', 'beta', 'stable')) { $config.PreferredChannel = 'main' }
    if ($config.BackupRetention -notin @('Keep1', 'KeepAll', 'Ask')) { $config.BackupRetention = 'Keep1' }
    return $config
}

function Save-Config {
    try {
        $json = $script:Config | ConvertTo-Json -Depth 12
        Write-AtomicTextFile $script:ConfigFile $json
        Write-Log 'Configuration saved.' Green
    }
    catch {
        Stop-WithError "Could not save configuration: $($_.Exception.Message)"
    }
}

function Set-ConfiguredLogDirectory {
    $path = [string]$script:Config.LogDirectory
    if ([string]::IsNullOrWhiteSpace($path)) {
        Stop-WithError 'The configured log directory is empty. Run with --config to set it.'
    }
    $script:LogFile = Join-Path ([IO.Path]::GetFullPath($path)) 'updater.log'
}

function Configure-Directories {
    $pathFields = @(
        @{ Key = 'SourceDirectory'; Label = 'Aseprite source repository'; Default = '' },
        @{ Key = 'InstallationDirectory'; Label = 'Aseprite installation'; Default = '' },
        @{ Key = 'BuildDirectory'; Label = 'Build intermediates'; Default = '' },
        @{ Key = 'DependencyCacheDirectory'; Label = 'Dependency cache'; Default = (Join-Path $script:BatDirectory 'AIU-Dependencies') },
        @{ Key = 'TemporaryDirectory'; Label = 'Temporary files'; Default = (Join-Path $script:StateRoot 'temporary') },
        @{ Key = 'BackupDirectory'; Label = 'Installation backups'; Default = (Join-Path $script:StateRoot 'backups') },
        @{ Key = 'LogDirectory'; Label = 'Logs'; Default = (Join-Path $script:StateRoot 'logs') }
    )
    foreach ($field in $pathFields) {
        $current = [string]$script:Config[$field.Key]
        if (-not $current) { $current = [string]$field.Default }
        $selected = Select-Folder ("Choose the directory for " + $field.Label + '. Press Cancel to keep the current setting.') $current
        if ($selected) { $script:Config[$field.Key] = [IO.Path]::GetFullPath($selected) }
    }
    Assert-ConfiguredDirectoryLayout

    Write-Host 'Release channel: [1] Development (main)  [2] Beta  [3] Stable'
    switch ((Read-Host "Press Enter to keep '$($script:Config.PreferredChannel)', or choose 1, 2, or 3").Trim()) {
        '1' { $script:Config.PreferredChannel = 'main' }
        '2' { $script:Config.PreferredChannel = 'beta' }
        '3' { $script:Config.PreferredChannel = 'stable' }
        '' { }
        default { Stop-WithError 'Invalid release channel selection.' }
    }
    Write-Host 'Backup retention: [1] Keep 1 (default)  [2] Keep all  [3] Ask every time'
    switch ((Read-Host "Press Enter to keep '$($script:Config.BackupRetention)', or choose 1, 2, or 3").Trim()) {
        '1' { $script:Config.BackupRetention = 'Keep1' }
        '2' { $script:Config.BackupRetention = 'KeepAll' }
        '3' { $script:Config.BackupRetention = 'Ask' }
        '' { }
        default { Stop-WithError 'Invalid backup retention selection.' }
    }
    $script:Config.CleanupDependenciesAfterInstall = Confirm-Action 'Offer to remove portable dependency downloads and extracted caches after successful installations?' ([bool]$script:Config.CleanupDependenciesAfterInstall)
    $script:Config.DesktopShortcut = Confirm-Action 'Create or maintain a Desktop shortcut?' ([bool]$script:Config.DesktopShortcut)
    $script:Config.StartMenuShortcut = Confirm-Action 'Create or maintain a Start Menu shortcut?' ([bool]$script:Config.StartMenuShortcut)
    if (-not (Test-Path -LiteralPath $script:Config.LogDirectory -PathType Container)) {
        if (-not (Confirm-Action "Create log directory '$($script:Config.LogDirectory)'?" $true)) {
            $replacement = Select-Folder 'Select an existing log directory.' ([Environment]::GetFolderPath('MyDocuments'))
            if (-not $replacement) { Stop-WithError 'No log directory was selected.' }
            $script:Config.LogDirectory = [IO.Path]::GetFullPath($replacement)
        }
        else { New-Item -ItemType Directory -Path $script:Config.LogDirectory -Force | Out-Null }
    }
    Assert-ConfiguredDirectoryLayout
    Save-Config
    Set-ConfiguredLogDirectory
    Write-Log 'Configuration saved. Installations, backups, and dependency caches were not deleted.' Green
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
    $saved = [string]$script:Config.SourceDirectory
    if (-not $saved) { $saved = [string]$script:State.SourceDir }
    if ($saved) {
        if ((Test-Path -LiteralPath $saved -PathType Container) -and (Test-AsepriteRepo $saved)) {
            return [IO.Path]::GetFullPath($saved)
        }
        Write-Log "Saved source directory is missing or is not an Aseprite Git repository: $saved" Yellow
        $selected = Select-Folder 'The saved source folder is unavailable. Select the Aseprite source folder, or an empty folder where it can be cloned.' $saved
        if ([string]::IsNullOrWhiteSpace($selected)) { Stop-WithError 'No source folder was selected.' }
        return [IO.Path]::GetFullPath($selected)
    }

    $batDirectory = $null
    if ($BatPath) { $batDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $BatPath).Path }
    if ($batDirectory) {
        if (Test-AsepriteRepo $batDirectory) { return $batDirectory }
        $sibling = Join-Path $batDirectory 'aseprite'
        if (Test-AsepriteRepo $sibling) { return $sibling }
    }

    $default = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Aseprite-source'
    $selected = Select-Folder 'Select the Aseprite source folder, or an empty folder where it can be cloned.' $default
    if ([string]::IsNullOrWhiteSpace($selected)) { Stop-WithError 'No source folder was selected.' }
    $script:Config.SourceDirectory = [IO.Path]::GetFullPath($selected)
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
    param($Asset, [string]$CacheDirectory, [string]$Description, [string]$Component)

    $expected = Get-AssetSha256 $Asset $Description
    $cacheExisted = Test-Path -LiteralPath $CacheDirectory -PathType Container
    if ($cacheExisted) { [void](Assert-CacheDirectoryOwnership $CacheDirectory $Component) }
    New-Item -ItemType Directory -Path $CacheDirectory -Force | Out-Null
    $cacheMarker = Join-Path $CacheDirectory '.aiu-cache.json'
    $assetUri = [Uri]$Asset.browser_download_url
    $fileName = [IO.Path]::GetFileName($assetUri.AbsolutePath)
    if ([string]::IsNullOrWhiteSpace($fileName)) { Stop-WithError "Could not determine the archive filename for $Description." }
    $archive = Join-Path $CacheDirectory $fileName

    $mustDownload = $true
    if (Test-Path -LiteralPath $archive -PathType Leaf) {
        $existingHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($existingHash -eq $expected) { $mustDownload = $false }
        else {
            if (-not (Test-CacheFileOwnership $CacheDirectory $Component $archive)) {
                Stop-WithError "Refusing to replace an unowned or modified archive in the dependency cache: $archive"
            }
        }
    }

    if ($mustDownload) {
        $partial = "$archive.$([Guid]::NewGuid().ToString('N')).download"
        Write-Log "Downloading $Description..." Cyan
        try {
            Invoke-WebRequest -Uri $Asset.browser_download_url -OutFile $partial -UseBasicParsing
            $downloadHash = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($downloadHash -ne $expected) {
                Stop-WithError "$Description SHA-256 verification failed. Expected $expected, received $downloadHash."
            }
            Move-Item -LiteralPath $partial -Destination $archive -Force
        }
        finally {
            if (Test-Path -LiteralPath $partial -PathType Leaf) {
                Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            }
        }
    }

    return $archive
}

function Write-CacheOwnershipMarker {
    param([string]$Directory, [string]$Component, [string]$Version, [switch]$Finalize)
    $markerPath = Join-Path $Directory '.aiu-cache.json'
    if ((Test-Path -LiteralPath $markerPath -PathType Leaf) -and -not $Finalize) { return }
    $files = @()
    $hashes = @{}
    $directories = @()
    if ($Finalize) {
        $manifest = Get-FileManifest $Directory
        [void]$manifest.Remove('.aiu-cache.json')
        $files = @($manifest.Keys)
        $hashes = $manifest
        $normalizedDirectory = Get-NormalizedDirectoryPath $Directory
        $directories = @(
            Get-DirectoriesWithoutReparsePoints $Directory |
                ForEach-Object { $_.FullName.Substring($normalizedDirectory.Length).TrimStart('\', '/') }
        )
    }
    $marker = @{
        ManagedBy = 'AsepriteMasterUpdater'
        Component = $Component
        Version = $Version
        Complete = [bool]$Finalize
        Files = $files
        Hashes = $hashes
        Directories = $directories
    }
    Write-AtomicTextFile $markerPath ($marker | ConvertTo-Json -Depth 8)
}

function Assert-CacheDirectoryOwnership {
    param([string]$Directory, [string]$Component)
    $markerPath = Join-Path $Directory '.aiu-cache.json'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
    try {
        $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch {
        Stop-WithError "Could not validate cache ownership marker '$markerPath': $($_.Exception.Message)"
    }
    if ($marker.ManagedBy -ne 'AsepriteMasterUpdater' -or $marker.Component -ne $Component) {
        Stop-WithError "Refusing to use a cache directory with an unrelated ownership marker: $Directory"
    }
    return $true
}

function Test-CacheFileOwnership {
    param([string]$Directory, [string]$Component, [string]$FilePath)
    $markerPath = Join-Path $Directory '.aiu-cache.json'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
    try {
        $root = Get-NormalizedDirectoryPath $Directory
        $fullFilePath = [IO.Path]::GetFullPath($FilePath)
        if (-not $fullFilePath.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
        $currentPath = $fullFilePath
        while (-not $currentPath.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
            $item = Get-Item -LiteralPath $currentPath -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
            $currentPath = Split-Path -Parent $currentPath
        }
        $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($marker.ManagedBy -ne 'AsepriteMasterUpdater' -or
            $marker.Component -ne $Component -or -not $marker.Complete) { return $false }
        $relative = $fullFilePath.Substring($root.Length).TrimStart('\', '/')
        $hashes = ConvertTo-Hashtable $marker.Hashes
        if (-not $hashes.ContainsKey($relative)) { return $false }
        $expected = [string]$hashes[$relative]
        $actual = (Get-FileHash -LiteralPath $fullFilePath -Algorithm SHA256).Hash.ToLowerInvariant()
        return ($actual -eq $expected.ToLowerInvariant())
    }
    catch {
        Write-Log "Could not validate cached $Component file '$FilePath': $($_.Exception.Message)" Yellow
        return $false
    }
}

function Test-VerifiedCacheDirectory {
    param([string]$Directory, [string]$Component, [string]$Version)
    $markerPath = Join-Path $Directory '.aiu-cache.json'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
    try {
        $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($marker.ManagedBy -ne 'AsepriteMasterUpdater' -or $marker.Component -ne $Component -or
            -not $marker.Complete -or ($Version -and [string]$marker.Version -ne $Version)) { return $false }
        $expected = ConvertTo-Hashtable $marker.Hashes
        $actual = Get-FileManifest $Directory
        [void]$actual.Remove('.aiu-cache.json')
        if ($actual.Count -ne $expected.Count) { return $false }
        foreach ($relative in $expected.Keys) {
            if (-not $actual.ContainsKey([string]$relative) -or
                $actual[[string]$relative] -ne [string]$expected[$relative]) { return $false }
        }
        $actualDirectories = @(
            Get-DirectoriesWithoutReparsePoints $Directory |
                ForEach-Object { $_.FullName.Substring((Get-NormalizedDirectoryPath $Directory).Length).TrimStart('\', '/') }
        )
        if ($marker.PSObject.Properties.Name -contains 'Directories') {
            $expectedDirectories = @($marker.Directories)
        }
        else {
            $expectedDirectories = @()
            foreach ($relativeFile in @($marker.Files)) {
                $parent = Split-Path -Parent ([string]$relativeFile)
                while ($parent) {
                    if ($expectedDirectories -notcontains $parent) { $expectedDirectories += $parent }
                    $parent = Split-Path -Parent $parent
                }
            }
        }
        if (@($expectedDirectories | Select-Object -Unique).Count -ne $expectedDirectories.Count -or
            $actualDirectories.Count -ne $expectedDirectories.Count) { return $false }
        foreach ($relativeDirectory in $expectedDirectories) {
            if ($actualDirectories -notcontains [string]$relativeDirectory) { return $false }
        }
        return $true
    }
    catch {
        Write-Log "Could not verify cached $Component directory '$Directory': $($_.Exception.Message)" Yellow
        return $false
    }
}

function Complete-CacheOwnershipMarker {
    param([string]$Directory, [string]$Component, [string]$Version)
    $markerPath = Join-Path $Directory '.aiu-cache.json'
    if (Test-Path -LiteralPath $markerPath -PathType Leaf) {
        try {
            $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($marker.ManagedBy -ne 'AsepriteMasterUpdater' -or $marker.Component -ne $Component) {
                Write-Log "Refusing to replace an unrelated cache marker: $markerPath" Yellow
                return
            }
            if ($marker.Complete) { return }
        }
        catch {
            Write-Log "Cache ownership marker is unreadable and will not be refreshed: $markerPath" Yellow
            return
        }
    }
    else {
        Write-Log "No ownership marker exists for this cache; it will not be claimed automatically: $Directory" Yellow
        return
    }
    Write-CacheOwnershipMarker $Directory $Component $Version -Finalize
}

function Get-CMakeMinimumVersion {
    $minimumVersion = [version]'0.0'
    $cmakeLists = Join-Path $script:SourceDir 'CMakeLists.txt'
    if (Test-Path -LiteralPath $cmakeLists -PathType Leaf) {
        $sourceText = Get-Content -LiteralPath $cmakeLists -Raw -ErrorAction Stop
        if ($sourceText -match 'cmake_minimum_required\s*\(\s*VERSION\s+([0-9]+(?:\.[0-9]+){1,2})') {
            $minimumVersion = [version]$Matches[1]
        }
    }
    return $minimumVersion
}

function Get-DependencyPathCandidate {
    param([string]$Component, [string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $fullPath = [IO.Path]::GetFullPath($Path.Trim().Trim('"'))
    if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
        $expectedName = if ($Component -eq 'CMake') { 'cmake.exe' } elseif ($Component -eq 'Ninja') { 'ninja.exe' } else { return $null }
        if ([IO.Path]::GetFileName($fullPath) -ine $expectedName) { return $null }
        return $fullPath
    }
    if (-not (Test-Path -LiteralPath $fullPath -PathType Container)) { return $null }
    switch ($Component) {
        'CMake' {
            $direct = Join-Path $fullPath 'cmake.exe'
            $bin = Join-Path $fullPath 'bin\cmake.exe'
            if (Test-Path -LiteralPath $direct -PathType Leaf) { return $direct }
            if (Test-Path -LiteralPath $bin -PathType Leaf) { return $bin }
        }
        'Ninja' {
            $direct = Join-Path $fullPath 'ninja.exe'
            $bin = Join-Path $fullPath 'bin\ninja.exe'
            if (Test-Path -LiteralPath $direct -PathType Leaf) { return $direct }
            if (Test-Path -LiteralPath $bin -PathType Leaf) { return $bin }
        }
        'Skia' { return $fullPath }
    }
    return $null
}

function Test-CMakeCandidate {
    param([string]$Path, [version]$MinimumVersion)

    $exe = Get-DependencyPathCandidate 'CMake' $Path
    if (-not $exe) { return $null }
    try {
        $output = & $exe --version 2>$null
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0 -or ($output -join "`n") -notmatch 'cmake version ([0-9]+(?:\.[0-9]+){1,2})') { return $null }
        $version = [version]$Matches[1]
        $binDirectory = Split-Path -Parent $exe
        $installationRoot = if ((Split-Path -Leaf $binDirectory) -ieq 'bin') {
            Split-Path -Parent $binDirectory
        }
        else { $binDirectory }
        $shareDirectory = Join-Path $installationRoot 'share'
        $modules = @(Get-ChildItem -LiteralPath $shareDirectory -Directory -Filter 'cmake-*' -ErrorAction Stop)
        if ($modules.Count -eq 0) { return $null }
        return [pscustomobject]@{
            Component = 'CMake'
            Path = [IO.Path]::GetFullPath($exe)
            Root = [IO.Path]::GetFullPath($installationRoot)
            Version = [string]$version
            Compatible = ($version -ge $MinimumVersion)
            TrustLevel = if ($version -ge $MinimumVersion) {
                'Version-Compatible (Unverified Origin)'
            }
            else { 'Version-Incompatible (Unverified Origin)' }
            RequiresConfirmation = $false
            Cache = $false
        }
    }
    catch { return $null }
}

function Test-NinjaCandidate {
    param([string]$Path)

    $exe = Get-DependencyPathCandidate 'Ninja' $Path
    if (-not $exe) { return $null }
    try {
        $output = & $exe --version 2>$null
        $exitCode = $LASTEXITCODE
        $versionText = ($output -join '').Trim()
        if ($exitCode -ne 0 -or $versionText -notmatch '^[0-9]+(?:\.[0-9]+)*$') { return $null }
        return [pscustomobject]@{
            Component = 'Ninja'
            Path = [IO.Path]::GetFullPath($exe)
            Root = Split-Path -Parent $exe
            Version = $versionText
            TrustLevel = 'Version-Compatible (Unverified Origin)'
            Compatible = $true
            RequiresConfirmation = $false
            Cache = $false
        }
    }
    catch { return $null }
}

function Test-SkiaCandidate {
    param([string]$Path, [string]$ExpectedTag, [string]$ExpectedDigest)

    $root = Get-DependencyPathCandidate 'Skia' $Path
    if (-not $root -or -not (Test-Path -LiteralPath (Join-Path $root 'include') -PathType Container) -or
        -not (Test-Path -LiteralPath (Join-Path $root 'include\core\SkCanvas.h') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $root 'out\Release-x64\skia.lib') -PathType Leaf)) {
        return $null
    }
    $tagMatches = $false
    $foundTag = $null
    $cacheMarkerPath = Join-Path $root '.aiu-cache.json'
    $cacheManifestVerified = $false
    if (Test-Path -LiteralPath $cacheMarkerPath -PathType Leaf) {
        try {
            $cacheMarker = Get-Content -LiteralPath $cacheMarkerPath -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($cacheMarker.ManagedBy -eq 'AsepriteMasterUpdater' -and
                $cacheMarker.Component -eq 'Skia' -and [string]$cacheMarker.Version -eq $ExpectedTag) {
                $cacheManifestVerified = Test-VerifiedCacheDirectory $root 'Skia' $ExpectedTag
                $tagMatches = $cacheManifestVerified
                if ($tagMatches) { $foundTag = [string]$cacheMarker.Version }
            }
        }
        catch { }
    }
    foreach ($tagFile in @('skia-tag.txt', 'tag.txt')) {
        if ($tagMatches) { break }
        $candidateTagFile = Join-Path $root $tagFile
        if (Test-Path -LiteralPath $candidateTagFile -PathType Leaf) {
            try {
                if ((Get-Content -LiteralPath $candidateTagFile -Raw -ErrorAction Stop).Trim() -eq $ExpectedTag) {
                    $tagMatches = $true
                    $foundTag = $ExpectedTag
                    break
                }
            }
            catch { }
        }
    }
    $archiveVerified = $false
    if ($ExpectedDigest -and $cacheManifestVerified) {
        foreach ($archive in (Get-ChildItem -LiteralPath $root -File -Filter '*.zip' -ErrorAction SilentlyContinue)) {
            try {
                if ((Get-FileHash -LiteralPath $archive.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -eq $ExpectedDigest) {
                    $archiveVerified = $true
                    break
                }
            }
            catch { }
        }
    }
    $needsConfirmation = -not ($tagMatches -and ($archiveVerified -or $cacheManifestVerified))
    return [pscustomobject]@{
        Component = 'Skia'
        Path = [IO.Path]::GetFullPath($root)
        Root = [IO.Path]::GetFullPath($root)
        Version = if ($foundTag) { $foundTag } else { 'unknown' }
        ExpectedTag = $ExpectedTag
        Compatible = $tagMatches
        TrustLevel = if ($archiveVerified) {
            'Cryptographically Verified'
        }
        elseif ($tagMatches) {
            'Version-Compatible (Unverified Origin)'
        }
        else { 'Version-Incompatible (Unverified Origin)' }
        RequiresConfirmation = $needsConfirmation
        Cache = $false
        TagMatches = $tagMatches
        ArchiveVerified = $archiveVerified
    }
}

function Get-DependencySearchDirectories {
    param(
        [string[]]$Roots,
        [int]$MaximumDepth = -1,
        [switch]$FullDriveSearch,
        [string]$SearchingFor = 'dependencies'
    )

    $visited = @{}
    $stack = New-Object 'System.Collections.Generic.Stack[object]'
    $lastSkipLog = [DateTime]::MinValue
    $skippedFolderCount = 0
    foreach ($root in @($Roots | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        try {
            $fullRoot = [IO.Path]::GetFullPath($root.Trim().Trim('"'))
            if (Test-Path -LiteralPath $fullRoot -PathType Container) {
                $stack.Push([pscustomobject]@{ Path = $fullRoot; Depth = 0 })
            }
        }
        catch { Write-Log "Skipping invalid dependency search root '$root': $($_.Exception.Message)" Yellow }
    }
    $lastProgress = [DateTime]::MinValue
    $excludedNames = @('.git', 'node_modules', '$Recycle.Bin', 'System Volume Information', 'Windows')
    while ($stack.Count -gt 0) {
        $entry = $stack.Pop()
        $canonical = Get-NormalizedDirectoryPath $entry.Path
        if ($visited.ContainsKey($canonical)) { continue }
        $visited[$canonical] = $true
        try {
            $directoryItem = Get-Item -LiteralPath $canonical -Force -ErrorAction Stop
            if (-not $directoryItem.PSIsContainer -or
                ($directoryItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        }
        catch {
            $now = Get-Date
            $skippedFolderCount++
            if ($now - $lastSkipLog -gt [TimeSpan]::FromSeconds(2)) {
                Write-Log "Skipping inaccessible dependency search folder '$canonical': $($_.Exception.Message)" Yellow
                $lastSkipLog = $now
            }
            continue
        }
        $now = Get-Date
        if ($now - $lastProgress -gt [TimeSpan]::FromSeconds(1)) {
            Write-Host ("Searching {0} for {1}: {2}" -f
                $(if ($FullDriveSearch) { [IO.Path]::GetPathRoot($canonical) } else { 'local folders' }),
                $SearchingFor, $canonical) -ForegroundColor DarkGray
            $lastProgress = $now
        }
        if ($MaximumDepth -ge 0 -and $entry.Depth -ge $MaximumDepth) { continue }
        try {
            $children = @(Get-ChildItem -LiteralPath $canonical -Directory -Force -ErrorAction Stop)
        }
        catch {
            $skippedFolderCount++
            if ((Get-Date) - $lastSkipLog -gt [TimeSpan]::FromSeconds(2)) {
                Write-Log "Skipping inaccessible dependency search folder '$canonical': $($_.Exception.Message)" Yellow
                $lastSkipLog = Get-Date
            }
            continue
        }
        foreach ($child in $children) {
            if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($FullDriveSearch -and $excludedNames -contains $child.Name) { continue }
            if ((Get-NormalizedDirectoryPath $child.FullName).Equals(
                (Get-NormalizedDirectoryPath ([string]$script:Config.DependencyCacheDirectory)),
                [StringComparison]::OrdinalIgnoreCase
            )) { continue }
            if ($FullDriveSearch -and
                ($canonical -match '^[A-Za-z]:\\ProgramData$') -and
                $child.Name -in @('Microsoft', 'Package Cache')) { continue }
            $stack.Push([pscustomobject]@{ Path = $child.FullName; Depth = ($entry.Depth + 1) })
        }
        Write-Output $canonical
    }
    if ($skippedFolderCount -gt 0) {
        Write-Log "Dependency search skipped $skippedFolderCount inaccessible folder(s)." Yellow
    }
}

function Get-QuickSearchRoots {
    $roots = New-Object 'System.Collections.Generic.List[string]'
    foreach ($path in @($env:PATH -split ';')) {
        if (-not [string]::IsNullOrWhiteSpace($path)) { $roots.Add($path.Trim().Trim('"')) }
    }
    foreach ($path in @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:LOCALAPPDATA,
        $env:USERPROFILE,
        $script:BatDirectory,
        $script:SourceDir
    )) {
        if (-not [string]::IsNullOrWhiteSpace([string]$path)) { $roots.Add([string]$path) }
    }
    return @($roots | Select-Object -Unique)
}

function Get-CachedDependencyCandidate {
    param([string]$Component, [version]$MinimumCMakeVersion, [string]$SkiaTag, [string]$SkiaDigest)

    $componentRoot = Get-DependencyComponentCacheRoot $Component
    if (-not (Test-Path -LiteralPath $componentRoot -PathType Container)) { return $null }
    foreach ($directory in (Get-ChildItem -LiteralPath $componentRoot -Directory -Force -ErrorAction SilentlyContinue)) {
        if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        if (Test-DependencyCacheRollbackOnly $directory.FullName) { continue }
        if (-not (Test-VerifiedCacheDirectory $directory.FullName $Component $null)) { continue }
        $candidate = $null
        switch ($Component) {
            'CMake' {
                $exes = @(Get-ChildItem -LiteralPath $directory.FullName -Filter 'cmake.exe' -File -Recurse -ErrorAction SilentlyContinue)
                foreach ($exe in $exes) {
                    $candidate = Test-CMakeCandidate $exe.FullName $MinimumCMakeVersion
                    if ($candidate) { break }
                }
            }
            'Ninja' {
                $exes = @(Get-ChildItem -LiteralPath $directory.FullName -Filter 'ninja.exe' -File -Recurse -ErrorAction SilentlyContinue)
                foreach ($exe in $exes) {
                    $candidate = Test-NinjaCandidate $exe.FullName
                    if ($candidate) { break }
                }
            }
            'Skia' {
                $candidate = Test-SkiaCandidate $directory.FullName $SkiaTag $SkiaDigest
                if ($candidate -and -not $candidate.RequiresConfirmation) { }
                else { $candidate = $null }
            }
        }
        if ($candidate) {
            $candidate.Cache = $true
            if (-not $candidate.ArchiveVerified) { $candidate.TrustLevel = 'AIU Cache Integrity-Checked' }
            return $candidate
        }
    }
    return $null
}

function Get-SavedDependencyCandidate {
    param([string]$Component, [version]$MinimumCMakeVersion, [string]$SkiaTag, [string]$SkiaDigest)

    if (-not $script:Config.DependencyDiscoveries.Contains($Component)) { return $null }
    $record = $script:Config.DependencyDiscoveries[$Component]
    if (-not ($record -is [System.Collections.IDictionary]) -or -not $record.Path) { return $null }
    $candidate = switch ($Component) {
        'CMake' { Test-CMakeCandidate ([string]$record.Path) $MinimumCMakeVersion }
        'Ninja' { Test-NinjaCandidate ([string]$record.Path) }
        'Skia' { Test-SkiaCandidate ([string]$record.Path) $SkiaTag $SkiaDigest }
    }
    if ($candidate) {
        $componentCacheRoot = Get-DependencyComponentCacheRoot $Component
        if (Test-DirectoryIsDescendant $candidate.Path $componentCacheRoot) {
            $relative = $candidate.Path.Substring((Get-NormalizedDirectoryPath $componentCacheRoot).Length).TrimStart('\', '/')
            $cacheVersionDirectory = Join-Path $componentCacheRoot ($relative.Split([char[]]@('\', '/'))[0])
            if ((Test-DependencyCacheRollbackOnly $cacheVersionDirectory) -or
                -not (Test-VerifiedCacheDirectory $cacheVersionDirectory $Component $null)) {
                Write-Log "Saved $Component path points inside an invalid AIU cache and was not reused." Yellow
                return $null
            }
            $candidate.Cache = $true
            $candidate.TrustLevel = if ($candidate.ArchiveVerified) { 'Cryptographically Verified' } else { 'AIU Cache Integrity-Checked' }
        }
        $candidate.SourcePath = [string]$record.SourcePath
        return $candidate
    }
    Write-Log "Saved $Component discovery path is missing or no longer compatible; searching again." Yellow
    return $null
}

function Get-DependencyComponentCacheRoot {
    param([string]$Component)

    $cacheRoot = [string]$script:Config.DependencyCacheDirectory
    switch ($Component) {
        'CMake' { return (Join-Path $cacheRoot 'tools\cmake') }
        'Ninja' { return (Join-Path $cacheRoot 'tools\ninja') }
        'Skia' { return (Join-Path $cacheRoot 'skia') }
    }
    Stop-WithError "Unknown dependency component: $Component"
}

function Get-NewDependencyCacheDirectory {
    param([string]$BasePath)

    while ($true) {
        $candidatePath = "$BasePath-$([Guid]::NewGuid().ToString('N'))"
        try {
            New-Item -ItemType Directory -Path $candidatePath -ErrorAction Stop | Out-Null
            return $candidatePath
        }
        catch {
            if ($_.CategoryInfo.Category -ne 'ResourceExists') { throw }
        }
    }
}

function Test-DependencyCacheRollbackOnly {
    param([string]$Directory)

    $markerPath = Join-Path $Directory '.aiu-cache.json'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
    try {
        $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        return [bool]$marker.RollbackOnly
    }
    catch { return $false }
}

function Find-DependencyCandidates {
    param(
        [string[]]$Components,
        [string[]]$Directories,
        [version]$MinimumCMakeVersion,
        [string]$SkiaTag,
        [string]$SkiaDigest,
        [switch]$FullDriveSearch
    )

    $found = @{}
    foreach ($directory in $Directories) {
        if (Test-DirectoryIsDescendant $directory ([string]$script:Config.DependencyCacheDirectory) -or
            (Get-NormalizedDirectoryPath $directory).Equals(
                (Get-NormalizedDirectoryPath ([string]$script:Config.DependencyCacheDirectory)),
                [StringComparison]::OrdinalIgnoreCase
            )) { continue }
        foreach ($component in $Components) {
            $candidate = $null
            switch ($component) {
                'CMake' {
                    $exe = Join-Path $directory 'cmake.exe'
                    if (Test-Path -LiteralPath $exe -PathType Leaf) { $candidate = Test-CMakeCandidate $exe $MinimumCMakeVersion }
                }
                'Ninja' {
                    $exe = Join-Path $directory 'ninja.exe'
                    if (Test-Path -LiteralPath $exe -PathType Leaf) { $candidate = Test-NinjaCandidate $exe }
                }
                'Skia' {
                    $candidate = Test-SkiaCandidate $directory $SkiaTag $SkiaDigest
                }
            }
            if ($candidate) {
                $candidate | Add-Member -NotePropertyName DriveRank -NotePropertyValue (Get-DependencyDriveRank $candidate.Path) -Force
                if (-not $found.ContainsKey($component) -or
                    (Test-DependencyCandidatePreferred $candidate $found[$component])) {
                    $found[$component] = $candidate
                    Write-Log "Found $component $($candidate.Version) at '$($candidate.Path)' ($($candidate.TrustLevel))." Cyan
                }
            }
        }
    }
    return $found
}

function Get-DependencyDriveRank {
    param([string]$Path)

    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
        foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
            if ($drive.RootDirectory.FullName.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
                if ($drive.DriveType -eq [IO.DriveType]::Fixed) { return 0 }
                if ($drive.DriveType -eq [IO.DriveType]::Removable) { return 1 }
                return 2
            }
        }
    }
    catch { }
    return 3
}

function Test-DependencyCandidatePreferred {
    param($Candidate, $Current)

    if (-not $Current) { return $true }
    if ($Candidate.RequiresConfirmation -and -not $Current.RequiresConfirmation) { return $false }
    if (-not $Candidate.RequiresConfirmation -and $Current.RequiresConfirmation) { return $true }
    if ($Candidate.DriveRank -lt $Current.DriveRank) { return $true }
    if ($Candidate.DriveRank -gt $Current.DriveRank) { return $false }
    if ($Candidate.Component -eq 'Skia') {
        return ($Candidate.ArchiveVerified -and -not $Current.ArchiveVerified)
    }
    try { return ([version]$Candidate.Version -gt [version]$Current.Version) }
    catch { return $false }
}

function Confirm-SkiaCandidate {
    param($Candidate)

    if (-not $Candidate.RequiresConfirmation) { return $true }
    Write-Log "Skia candidate '$($Candidate.Path)' does not have both the expected '$($Candidate.ExpectedTag)' tag and a verified official archive SHA-256. Exact compatibility cannot be confirmed." Yellow
    return (Confirm-Action 'Use this external Skia folder anyway? AIU will not modify or copy it.' $false)
}

function Save-DependencyDiscovery {
    param($Candidate)

    $sourcePath = if ($Candidate.SourcePath) { [string]$Candidate.SourcePath } else { [string]$Candidate.Path }
    $script:Config.DependencyDiscoveries[$Candidate.Component] = @{
        Component = [string]$Candidate.Component
        Version = [string]$Candidate.Version
        SourcePath = $sourcePath
        Path = [string]$Candidate.Path
        TrustLevel = [string]$Candidate.TrustLevel
        VerifiedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
}

function Get-DependencyOwnedCacheDirectory {
    param($Candidate)

    $componentRoot = Get-NormalizedDirectoryPath (Get-DependencyComponentCacheRoot $Candidate.Component)
    $candidatePath = Get-NormalizedDirectoryPath $Candidate.Path
    if (-not (Test-DirectoryIsDescendant $candidatePath $componentRoot)) { return $null }
    $relative = $candidatePath.Substring($componentRoot.Length).TrimStart('\', '/')
    $cacheDirectory = Join-Path $componentRoot ($relative.Split([char[]]@('\', '/'))[0])
    if (-not (Test-VerifiedCacheDirectory $cacheDirectory $Candidate.Component $null)) { return $null }
    return $cacheDirectory
}

function Set-DependencyCacheRollbackOnly {
    param([string]$Directory, [string]$Component, [bool]$RollbackOnly = $true)

    if (-not (Test-VerifiedCacheDirectory $Directory $Component $null)) {
        Stop-WithError "Refusing to preserve an unverified $Component cache as a rollback copy: $Directory"
    }
    $markerPath = Join-Path $Directory '.aiu-cache.json'
    $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($marker.ManagedBy -ne 'AsepriteMasterUpdater' -or $marker.Component -ne $Component) {
        Stop-WithError "Refusing to relabel an unowned dependency cache: $Directory"
    }
    if ($marker.PSObject.Properties.Name -contains 'RollbackOnly') {
        $marker.PSObject.Properties['RollbackOnly'].Value = $RollbackOnly
    }
    else {
        $marker | Add-Member -NotePropertyName RollbackOnly -NotePropertyValue $RollbackOnly
    }
    Write-AtomicTextFile $markerPath ($marker | ConvertTo-Json -Depth 8)
}

function Move-UpdatedDependencyIntoPlace {
    param($CurrentCandidate, $UpdatedCandidate)

    $component = [string]$CurrentCandidate.Component
    $componentRoot = Get-DependencyComponentCacheRoot $component
    $oldDirectory = Get-DependencyOwnedCacheDirectory $CurrentCandidate
    $newDirectory = Get-DependencyOwnedCacheDirectory $UpdatedCandidate
    if (-not $oldDirectory -or -not $newDirectory) {
        Stop-WithError "In-place update of $component requires valid AIU ownership records for both current and updated versions."
    }
    if ((Get-NormalizedDirectoryPath $oldDirectory).Equals(
        (Get-NormalizedDirectoryPath $newDirectory), [StringComparison]::OrdinalIgnoreCase
    )) { return $UpdatedCandidate }
    Assert-NoReparsePointsInTree $oldDirectory
    Assert-NoReparsePointsInTree $newDirectory

    $rollbackDirectory = Join-Path $componentRoot ('.aiu-rollback-{0}-{1}' -f
        $component.ToLowerInvariant(), [Guid]::NewGuid().ToString('N'))
    Move-Item -LiteralPath $oldDirectory -Destination $rollbackDirectory
    try {
        Set-DependencyCacheRollbackOnly $rollbackDirectory $component
        Move-Item -LiteralPath $newDirectory -Destination $oldDirectory
        if (-not (Test-VerifiedCacheDirectory $oldDirectory $component $null)) {
            Stop-WithError "The in-place $component update failed post-move cache verification."
        }
    }
    catch {
        try {
            if (Test-Path -LiteralPath $oldDirectory -PathType Container) {
                $failedDirectory = Join-Path $componentRoot ('.aiu-failed-{0}-{1}' -f
                    $component.ToLowerInvariant(), [Guid]::NewGuid().ToString('N'))
                Move-Item -LiteralPath $oldDirectory -Destination $failedDirectory
            }
            if ((Test-Path -LiteralPath $rollbackDirectory -PathType Container) -and
                -not (Test-Path -LiteralPath $oldDirectory)) {
                Move-Item -LiteralPath $rollbackDirectory -Destination $oldDirectory
                Set-DependencyCacheRollbackOnly $oldDirectory $component $false
            }
        }
        catch {
            Write-Log "Could not fully restore the previous $component cache after an in-place update failure: $($_.Exception.Message)" Red
        }
        throw
    }

    if ($component -eq 'Skia') {
        $UpdatedCandidate.Path = $oldDirectory
        $UpdatedCandidate.Root = $oldDirectory
    }
    else {
        $relativePath = $UpdatedCandidate.Path.Substring((Get-NormalizedDirectoryPath $newDirectory).Length).TrimStart('\', '/')
        $UpdatedCandidate.Path = Join-Path $oldDirectory $relativePath
        $UpdatedCandidate.Root = if ($component -eq 'CMake') {
            Split-Path -Parent (Split-Path -Parent $UpdatedCandidate.Path)
        }
        else { Split-Path -Parent $UpdatedCandidate.Path }
    }
    $UpdatedCandidate.Cache = $true
    return $UpdatedCandidate
}

function Install-LatestDependency {
    param(
        [string]$Component,
        [string]$GitBashPath,
        [version]$MinimumCMakeVersion,
        [string]$SkiaTag,
        [string]$SkiaDigest
    )

    switch ($Component) {
        'CMake' {
            $path = Ensure-CMake -Latest
            $candidate = Test-CMakeCandidate $path $MinimumCMakeVersion
        }
        'Ninja' {
            $path = Ensure-Ninja -Latest
            $candidate = Test-NinjaCandidate $path
        }
        'Skia' {
            $skia = Ensure-Skia $GitBashPath
            $candidate = Test-SkiaCandidate $skia.Root $SkiaTag $SkiaDigest
        }
    }
    if (-not $candidate -or -not $candidate.Compatible) {
        Stop-WithError "Updated $Component did not pass Aseprite's required compatibility checks."
    }
    if ($Component -ne 'Ninja' -and $Component -ne 'CMake' -and
        -not $candidate.ArchiveVerified) {
        Stop-WithError "Updated $Component did not pass trusted release SHA-256 verification."
    }
    if ($Component -eq 'Ninja' -or $Component -eq 'CMake') {
        $candidate.TrustLevel = 'Cryptographically Verified'
    }
    elseif ($candidate.ArchiveVerified) {
        $candidate.TrustLevel = 'Cryptographically Verified'
    }
    $candidate.RequiresConfirmation = $false
    $candidate.Cache = $true
    return $candidate
}

function Update-OutdatedDependencies {
    param(
        [hashtable]$Resolved,
        [string]$GitBashPath,
        [version]$MinimumCMakeVersion,
        [string]$SkiaTag,
        [string]$SkiaDigest
    )

    $latestVersions = @{}
    try {
        $latestCMake = Get-LatestCMake
        $latestCMakeText = ([string]$latestCMake.Release.tag_name).TrimStart('v')
        $latestVersions.CMake = [version]$latestCMakeText
    }
    catch {
        Write-Log "Could not determine the latest CMake release; keeping the compatible selected version unless its minimum version check fails. $($_.Exception.Message)" Yellow
    }
    try {
        $latestNinja = Get-LatestNinja
        $latestNinjaText = ([string]$latestNinja.Release.tag_name).TrimStart('v')
        $latestVersions.Ninja = [version]$latestNinjaText
    }
    catch {
        Write-Log "Could not determine the latest Ninja release; keeping the selected version. $($_.Exception.Message)" Yellow
    }

    $outdated = New-Object 'System.Collections.Generic.List[string]'
    $incompatible = New-Object 'System.Collections.Generic.List[string]'
    foreach ($component in @('CMake', 'Ninja', 'Skia')) {
        $candidate = $Resolved[$component]
        $isOutdated = $false
        if (-not $candidate.Compatible) {
            $isOutdated = $true
            $incompatible.Add($component)
        }
        if ($component -eq 'CMake' -and $latestVersions.ContainsKey('CMake')) {
            if ([version]$candidate.Version -lt $latestVersions.CMake) { $isOutdated = $true }
        }
        elseif ($component -eq 'Ninja' -and $latestVersions.ContainsKey('Ninja')) {
            if ([version]$candidate.Version -lt $latestVersions.Ninja) { $isOutdated = $true }
        }
        elseif ($component -eq 'Skia' -and [string]$candidate.Version -ne $SkiaTag) {
            $isOutdated = $true
            if ($incompatible -notcontains $component) { $incompatible.Add($component) }
        }
        if ($isOutdated) { $outdated.Add($component) }
    }

    if ($outdated.Count -eq 0) {
        Write-Log 'Selected CMake, Ninja, and Skia dependencies are current for this source and compatible with the required checks.' Green
        return $Resolved
    }

    $outdatedList = $outdated -join ', '
    $selection = ''
    while ($true) {
        Write-Host ''
        Write-Host "Your dependencies for Aseprite ($outdatedList) are not up-to-date! Would you like AIU to update them?" -ForegroundColor Yellow
        Write-Host '[1] Yes, update in place'
        Write-Host '[2] Update in an AIU-managed directory (keeping the old version intact) [DEFAULT]'
        Write-Host '[3] Do not update'
        Write-Host 'Note: Option [1] may affect other applications using an AIU-managed dependency. Externally managed dependencies are never modified in place.'
        $selection = (Read-Host 'Choose 1, 2, or 3').Trim()
        if ([string]::IsNullOrWhiteSpace($selection)) { $selection = '2' }
        if ($selection -in @('1', '2')) { break }
        if ($selection -eq '3') {
            if ($incompatible.Count -eq 0) {
                Write-Log "Keeping existing compatible dependencies; no dependency files were changed. Outdated: $outdatedList." Yellow
                return $Resolved
            }
            $incompatibleList = $incompatible -join ', '
            Write-Log "Cannot build Aseprite with incompatible dependencies: $incompatibleList." Red
            if (-not (Confirm-Action 'Return to the dependency update choices? Choose No to exit.' $true)) {
                Stop-WithError "Build cancelled because these dependencies must be updated: $incompatibleList."
            }
            continue
        }
        Write-Log 'Choose 1, 2, or 3. Press Enter to use the default option 2.' Yellow
    }

    if ($selection -eq '1') {
        $externallyManaged = @($outdated | Where-Object { -not (Get-DependencyOwnedCacheDirectory $Resolved[$_]) })
        if ($externallyManaged.Count -gt 0) {
            Write-Log "In-place update is refused for externally managed dependencies: $($externallyManaged -join ', '). They will be updated only in the AIU-managed directory; external files will remain unchanged." Yellow
        }
    }

    foreach ($component in $outdated) {
        $current = $Resolved[$component]
        $mayUpdateInPlace = ($selection -eq '1' -and
            (Get-DependencyOwnedCacheDirectory $current))
        if ($selection -eq '1' -and -not $mayUpdateInPlace) {
            Write-Log "$component has no valid AIU ownership record; preserving it and using a separate AIU-managed update." Yellow
        }
        $updated = Install-LatestDependency $component $GitBashPath $MinimumCMakeVersion $SkiaTag $SkiaDigest
        if ($mayUpdateInPlace) {
            $updated = Move-UpdatedDependencyIntoPlace $current $updated
            Write-Log "$component was updated in its AIU-managed location; its previous verified version remains available for rollback." Green
        }
        else {
            Write-Log "$component was updated in the AIU-managed directory. The previous installation was left untouched." Green
        }
        $Resolved[$component] = $updated
    }
    return $Resolved
}

function Resolve-Dependencies {
    param([string]$GitBashPath)

    $minimumCMakeVersion = Get-CMakeMinimumVersion
    $skiaInfo = Get-SkiaInfo $GitBashPath
    $skiaDigest = $null
    try { $skiaDigest = Get-SkiaArchiveDigest $skiaInfo.Url }
    catch { Write-Log "Could not retrieve trusted Skia release hash metadata; external Skia candidates will require confirmation. $($_.Exception.Message)" Yellow }
    $components = @('CMake', 'Ninja', 'Skia')
    $resolved = @{}
    foreach ($component in $components) {
        $candidate = Get-SavedDependencyCandidate $component $minimumCMakeVersion $skiaInfo.Tag $skiaDigest
        if ($candidate -and (Confirm-SkiaCandidate $candidate)) {
            $resolved[$component] = $candidate
            Write-Log "Revalidated saved $component path '$($candidate.Path)'." Green
            continue
        }
        $candidate = Get-CachedDependencyCandidate $component $minimumCMakeVersion $skiaInfo.Tag $skiaDigest
        if ($candidate) {
            $resolved[$component] = $candidate
            Write-Log "Reused verified AIU cache for $component at '$($candidate.Path)'." Green
        }
    }

    while ($true) {
        $missing = @($components | Where-Object { -not $resolved.ContainsKey($_) })
        if ($missing.Count -gt 0) {
            $quickResults = Find-DependencyCandidates $missing (Get-DependencySearchDirectories (Get-QuickSearchRoots) -MaximumDepth 4 -SearchingFor ($missing -join ', ')) $minimumCMakeVersion $skiaInfo.Tag $skiaDigest
            foreach ($component in $missing) {
                if ($quickResults.ContainsKey($component) -and
                    (Confirm-SkiaCandidate $quickResults[$component])) {
                    $resolved[$component] = $quickResults[$component]
                }
            }
        }
        $missing = @($components | Where-Object { -not $resolved.ContainsKey($_) })
        if ($missing.Count -eq 0) { break }

        $missingList = $missing -join ', '
        Write-Host ("AIU was unable to find the required dependencies ({0}) during its quick-search. Would you like to" -f $missingList) -ForegroundColor Yellow
        Write-Host '[1] search all drives'
        Write-Host ("[2] download dependencies ({0})" -f $missingList)
        Write-Host '[3] try quick-search again'
        Write-Host '[4] paste file path for AIU to use'
        switch ((Read-Host 'Choose an option').Trim()) {
            '1' {
                $driveRoots = @()
                foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
                    try {
                        if ($drive.DriveType -in @([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -and $drive.IsReady) {
                            $driveRoots += $drive.RootDirectory.FullName
                        }
                    }
                    catch { Write-Log "Skipping unavailable drive '$($drive.Name)': $($_.Exception.Message)" Yellow }
                }
                foreach ($component in $missing) {
                    Write-Log "Full-drive search is looking for missing dependency: $component" Cyan
                }
                $driveResults = Find-DependencyCandidates $missing `
                    (Get-DependencySearchDirectories $driveRoots -FullDriveSearch -SearchingFor ($missing -join ', ')) `
                    $minimumCMakeVersion $skiaInfo.Tag $skiaDigest -FullDriveSearch
                foreach ($component in $missing) {
                    if ($driveResults.ContainsKey($component)) {
                        $candidate = $driveResults[$component]
                        if (Confirm-SkiaCandidate $candidate) { $resolved[$component] = $candidate }
                    }
                }
            }
            '2' {
                Write-Log "Downloading only the missing dependencies ($missingList). This may create a duplicate if a compatible copy exists elsewhere on disk." Yellow
                foreach ($component in $missing) {
                    switch ($component) {
                        'CMake' {
                            $path = Ensure-CMake
                            $candidate = Test-CMakeCandidate $path $minimumCMakeVersion
                        }
                        'Ninja' {
                            $path = Ensure-Ninja
                            $candidate = Test-NinjaCandidate $path
                        }
                        'Skia' {
                            $skia = Ensure-Skia $GitBashPath
                            $candidate = Test-SkiaCandidate $skia.Root $skiaInfo.Tag $skiaDigest
                        }
                    }
                    if (-not $candidate) { Stop-WithError "Downloaded $component did not pass dependency validation." }
                    $candidate.TrustLevel = 'Cryptographically Verified'
                    $candidate.RequiresConfirmation = $false
                    $candidate.Cache = $true
                    $resolved[$component] = $candidate
                }
            }
            '3' { continue }
            '4' {
                foreach ($component in $missing) {
                    while (-not $resolved.ContainsKey($component)) {
                        $path = (Read-Host "Paste the $component executable path or dependency root folder (blank to return to choices)").Trim().Trim('"')
                        if ([string]::IsNullOrWhiteSpace($path)) { break }
                        $candidate = switch ($component) {
                            'CMake' { Test-CMakeCandidate $path $minimumCMakeVersion }
                            'Ninja' { Test-NinjaCandidate $path }
                            'Skia' { Test-SkiaCandidate $path $skiaInfo.Tag $skiaDigest }
                        }
                        if (-not $candidate) {
                            $requirements = switch ($component) {
                                'CMake' { "cmake.exe must report at least $minimumCMakeVersion and its installation must contain share\cmake-* modules." }
                                'Ninja' { 'ninja.exe must run successfully and return a valid version string.' }
                                'Skia' { "the root must contain include\core\SkCanvas.h and out\Release-x64\skia.lib, and exact tag compatibility must be confirmed." }
                            }
                            Write-Log "Rejected $component path '$path': $requirements The path may also be inaccessible." Yellow
                            continue
                        }
                        if (-not (Confirm-SkiaCandidate $candidate)) { continue }
                        $candidate.SourcePath = $path
                        $resolved[$component] = $candidate
                    }
                }
            }
            default { Write-Log 'Choose 1, 2, 3, or 4.' Yellow }
        }
        if ($missing.Count -gt 0 -and $resolved.Count -eq $components.Count) { break }
    }

    $resolved = Update-OutdatedDependencies $resolved $GitBashPath $minimumCMakeVersion $skiaInfo.Tag $skiaDigest
    foreach ($component in $components) {
        Save-DependencyDiscovery $resolved[$component]
    }
    Save-Config
    return [pscustomobject]@{
        CMake = $resolved['CMake'].Path
        Ninja = $resolved['Ninja'].Path
        Skia = [pscustomobject]@{
            Root = $resolved['Skia'].Root
            LibraryDir = Join-Path $resolved['Skia'].Root 'out\Release-x64'
            Tag = $skiaInfo.Tag
        }
    }
}

function Get-LatestCMake {
    if ($script:LatestCMakeReleaseInfo) { return $script:LatestCMakeReleaseInfo }
    # Fetch the latest release once and reuse that response for both the tag
    # and asset lookup (avoids unnecessary unauthenticated API requests).
    $latestCMake = Get-GitHubApi 'https://api.github.com/repos/Kitware/CMake/releases/latest'
    $asset = $latestCMake.assets |
        Where-Object { $_.name -match '^cmake-.+-windows-x86_64\.zip$' } |
        Select-Object -First 1
    if (-not $asset) { Stop-WithError "No Windows x64 ZIP asset was found in the latest CMake release ($($latestCMake.tag_name))." }
    $script:LatestCMakeReleaseInfo = [pscustomobject]@{ Release = $latestCMake; Asset = $asset }
    return $script:LatestCMakeReleaseInfo
}

function Get-LatestNinja {
    if ($script:LatestNinjaReleaseInfo) { return $script:LatestNinjaReleaseInfo }
    $release = Get-GitHubApi 'https://api.github.com/repos/ninja-build/ninja/releases/latest'
    $asset = $release.assets | Where-Object { $_.name -eq 'ninja-win.zip' } | Select-Object -First 1
    if (-not $asset) { Stop-WithError "The latest Ninja release ($($release.tag_name)) did not contain ninja-win.zip." }
    $script:LatestNinjaReleaseInfo = [pscustomobject]@{ Release = $release; Asset = $asset }
    return $script:LatestNinjaReleaseInfo
}

function Ensure-CMake {
    param([switch]$Latest)

    $minimumVersion = Get-CMakeMinimumVersion
    $cached = @()
    $toolRoot = Join-Path $script:Config.DependencyCacheDirectory 'tools\cmake'
    if (Test-Path -LiteralPath $toolRoot -PathType Container) {
        foreach ($candidate in (Get-ChildItem -LiteralPath $toolRoot -Filter 'cmake.exe' -File -Recurse -ErrorAction SilentlyContinue)) {
            $relativeCandidate = $candidate.FullName.Substring((Get-NormalizedDirectoryPath $toolRoot).Length).TrimStart('\', '/')
            $versionDirectory = Join-Path $toolRoot ($relativeCandidate.Split([char[]]@('\', '/'))[0])
            if (Test-DependencyCacheRollbackOnly $versionDirectory) { continue }
            if (-not (Test-VerifiedCacheDirectory $versionDirectory 'CMake' $null) -or
                -not (Test-CacheFileOwnership $versionDirectory 'CMake' $candidate.FullName)) { continue }
            $validated = Test-CMakeCandidate $candidate.FullName $minimumVersion
            if ($validated) {
                $cached += [pscustomobject]@{ Version = [version]$validated.Version; Path = $validated.Path }
            }
        }
    }
    $usable = $cached | Where-Object { $_.Version -ge $minimumVersion } | Sort-Object Version -Descending | Select-Object -First 1
    if ($usable -and -not $Latest) {
        Write-Log "Using cached CMake $($usable.Version)." Green
        return $usable.Path
    }

    $releaseInfo = Get-LatestCMake
    $version = ([string]$releaseInfo.Release.tag_name).TrimStart('v')
    if ([version]$version -lt $minimumVersion) {
        Stop-WithError "The latest available CMake ($version) does not meet this source's minimum version ($minimumVersion)."
    }
    $safeVersion = $version -replace '[^0-9A-Za-z._-]', '_'
    $destination = Join-Path $script:Config.DependencyCacheDirectory "tools\cmake\$safeVersion"
    $destinationExisted = Test-Path -LiteralPath $destination -PathType Container
    if ($destinationExisted -and -not (Test-VerifiedCacheDirectory $destination 'CMake' $version)) {
        Write-Log "Existing CMake cache is incomplete, modified, or unowned; preserving it and preparing a separate verified cache." Yellow
        $destination = Get-NewDependencyCacheDirectory $destination
        $destinationExisted = $false
    }
    if (-not $destinationExisted) {
        New-Item -ItemType Directory -Path $destination -Force | Out-Null
        Write-CacheOwnershipMarker $destination 'CMake' $version
    }
    $archive = Get-VerifiedGitHubArchive $releaseInfo.Asset $destination "CMake $version" 'CMake'
    $exe = Get-ChildItem -LiteralPath $destination -Filter 'cmake.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    $exeVersion = $null
    if ($exe) {
        $versionOutput = & $exe.FullName --version 2>$null
        if ($LASTEXITCODE -eq 0 -and $versionOutput -match 'cmake version ([0-9]+(?:\.[0-9]+){1,2})') {
            $exeVersion = [version]$Matches[1]
        }
    }
    if (-not $exeVersion -or $exeVersion -lt $minimumVersion) {
        $markerPath = Join-Path $destination '.aiu-cache.json'
        $unownedContents = @(Get-ChildItem -LiteralPath $destination -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -ne $archive -and $_.FullName -ne $markerPath })
        if ($unownedContents.Count -gt 0 -and -not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
            Stop-WithError "Refusing to replace unowned files in the CMake cache directory: $destination"
        }
        Expand-Archive -LiteralPath $archive -DestinationPath $destination -Force
        $exe = Get-ChildItem -LiteralPath $destination -Filter 'cmake.exe' -File -Recurse | Select-Object -First 1
    }
    if (-not $exe) { Stop-WithError 'CMake archive was extracted, but cmake.exe was not found.' }
    $versionOutput = & $exe.FullName --version 2>$null
    if ($LASTEXITCODE -ne 0 -or $versionOutput -notmatch 'cmake version ([0-9]+(?:\.[0-9]+){1,2})') {
        Stop-WithError 'The selected CMake executable did not return a valid version.'
    }
    $verifiedVersion = [version]$Matches[1]
    if ($verifiedVersion -lt $minimumVersion -or $verifiedVersion -ne [version]$version) {
        Stop-WithError "The selected CMake executable reports $verifiedVersion; expected the verified release version $version and minimum $minimumVersion."
    }
    Complete-CacheOwnershipMarker $destination 'CMake' $version
    Write-Log "Using CMake $version" Green
    return $exe.FullName
}

function Ensure-Ninja {
    param([switch]$Latest)

    $toolRoot = Join-Path $script:Config.DependencyCacheDirectory 'tools\ninja'
    if (Test-Path -LiteralPath $toolRoot -PathType Container) {
        $cachedCandidates = Get-ChildItem -LiteralPath $toolRoot -Filter 'ninja.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending
        $cached = $null
        foreach ($candidate in $cachedCandidates) {
            $relativeCandidate = $candidate.FullName.Substring((Get-NormalizedDirectoryPath $toolRoot).Length).TrimStart('\', '/')
            $versionDirectory = Join-Path $toolRoot ($relativeCandidate.Split([char[]]@('\', '/'))[0])
            if (Test-DependencyCacheRollbackOnly $versionDirectory) { continue }
            if (-not (Test-VerifiedCacheDirectory $versionDirectory 'Ninja' $null) -or
                -not (Test-CacheFileOwnership $versionDirectory 'Ninja' $candidate.FullName)) { continue }
            $versionOutput = & $candidate.FullName --version 2>$null
            if ($LASTEXITCODE -eq 0 -and $versionOutput -match '^[0-9]+(?:\.[0-9]+)*$') {
                $cached = $candidate
                break
            }
        }
        if ($cached -and -not $Latest) {
            $cachedVersion = & $cached.FullName --version
            Write-Log "Using cached Ninja $cachedVersion." Green
            return $cached.FullName
        }
    }

    $releaseInfo = Get-LatestNinja
    $release = $releaseInfo.Release
    $asset = $releaseInfo.Asset
    $version = ([string]$release.tag_name).TrimStart('v')
    $safeVersion = $version -replace '[^0-9A-Za-z._-]', '_'
    $destination = Join-Path $script:Config.DependencyCacheDirectory "tools\ninja\$safeVersion"
    $destinationExisted = Test-Path -LiteralPath $destination -PathType Container
    if ($destinationExisted -and -not (Test-VerifiedCacheDirectory $destination 'Ninja' $version)) {
        Write-Log "Existing Ninja cache is incomplete, modified, or unowned; preserving it and preparing a separate verified cache." Yellow
        $destination = Get-NewDependencyCacheDirectory $destination
        $destinationExisted = $false
    }
    if (-not $destinationExisted) {
        New-Item -ItemType Directory -Path $destination -Force | Out-Null
        Write-CacheOwnershipMarker $destination 'Ninja' $version
    }
    $archive = Get-VerifiedGitHubArchive $asset $destination "Ninja $version" 'Ninja'
    $exe = Get-ChildItem -LiteralPath $destination -Filter 'ninja.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    $versionOutput = $null
    if ($exe) {
        $versionOutput = & $exe.FullName --version 2>$null
        if ($LASTEXITCODE -ne 0 -or $versionOutput -notmatch '^[0-9]+(?:\.[0-9]+)*$') { $exe = $null }
    }
    if (-not $exe) {
        $markerPath = Join-Path $destination '.aiu-cache.json'
        $unownedContents = @(Get-ChildItem -LiteralPath $destination -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -ne $archive -and $_.FullName -ne $markerPath })
        if ($unownedContents.Count -gt 0 -and -not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
            Stop-WithError "Refusing to extract into an unowned Ninja cache directory: $destination"
        }
        Expand-Archive -LiteralPath $archive -DestinationPath $destination -Force
        $exe = Get-ChildItem -LiteralPath $destination -Filter 'ninja.exe' -File -Recurse | Select-Object -First 1
        if ($exe) {
            $versionOutput = & $exe.FullName --version 2>$null
            if ($LASTEXITCODE -ne 0 -or $versionOutput -notmatch '^[0-9]+(?:\.[0-9]+)*$') { $exe = $null }
        }
    }
    if (-not $exe) { Stop-WithError 'Ninja archive was extracted, but ninja.exe was not found.' }
    if (([version]$versionOutput) -ne [version]$version) {
        Stop-WithError "The selected Ninja executable reports version $versionOutput; expected verified release version $version."
    }
    Complete-CacheOwnershipMarker $destination 'Ninja' $version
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
    $cmdFile = Join-Path $script:Config.TemporaryDirectory ("Aseprite-VsEnv-{0}.cmd" -f [Guid]::NewGuid().ToString('N'))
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
    $baseDestination = Join-Path $script:Config.DependencyCacheDirectory "skia\$safeTag"
    $destination = $baseDestination
    $destinationExisted = Test-Path -LiteralPath $destination -PathType Container
    $uri = [Uri]$info.Url
    $fileName = [IO.Path]::GetFileName($uri.AbsolutePath)
    $expected = Get-SkiaArchiveDigest $info.Url
    if ($destinationExisted -and -not (Test-VerifiedCacheDirectory $destination 'Skia' $info.Tag)) {
        $hasContents = @(Get-ChildItem -LiteralPath $destination -Force | Select-Object -First 1).Count -gt 0
        if ($hasContents) {
            Write-Log "Existing Skia cache is incomplete or modified; preserving it and preparing a separate verified cache." Yellow
            $destination = Get-NewDependencyCacheDirectory $baseDestination
            $destinationExisted = $false
        }
    }
    if ($destinationExisted -and -not (Test-Path -LiteralPath (Join-Path $destination '.aiu-cache.json') -PathType Leaf)) {
        Write-CacheOwnershipMarker $destination 'Skia' $info.Tag
    }
    $libraryDirectory = Join-Path $destination 'out\Release-x64'
    $library = Join-Path $libraryDirectory 'skia.lib'
    $archive = Join-Path $destination $fileName
    if (-not $destinationExisted) {
        New-Item -ItemType Directory -Path $destination -Force | Out-Null
        Write-CacheOwnershipMarker $destination 'Skia' $info.Tag
    }

    $archiveValid = $false
    if (Test-Path -LiteralPath $archive -PathType Leaf) {
        $archiveValid = ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -eq $expected)
    }
    $cachedSkia = Test-SkiaCandidate $destination $info.Tag $expected
    if ($cachedSkia -and -not $cachedSkia.RequiresConfirmation -and $archiveValid -and
        (Test-VerifiedCacheDirectory $destination 'Skia' $info.Tag)) {
        Write-Log "Using cached, verified Skia $($info.Tag)." Green
        return [pscustomobject]@{ Root = $destination; LibraryDir = $libraryDirectory; Tag = $info.Tag }
    }
    if ($destinationExisted) {
        Write-Log "Skia cache does not match the current verified package; preserving it and preparing a separate cache." Yellow
        $destination = Get-NewDependencyCacheDirectory $baseDestination
        $libraryDirectory = Join-Path $destination 'out\Release-x64'
        $library = Join-Path $libraryDirectory 'skia.lib'
        $archive = Join-Path $destination $fileName
        $destinationExisted = $false
        New-Item -ItemType Directory -Path $destination -Force | Out-Null
        Write-CacheOwnershipMarker $destination 'Skia' $info.Tag
        $archiveValid = $false
    }

    if (-not $archiveValid) {
        if (Test-Path -LiteralPath $archive -PathType Leaf) {
            if (-not (Test-CacheFileOwnership $destination 'Skia' $archive)) {
                Stop-WithError "Refusing to replace an unowned or modified Skia archive: $archive"
            }
        }
        $partial = "$archive.$([Guid]::NewGuid().ToString('N')).download"
        Write-Log "Downloading Skia package $($info.Tag)..." Cyan
        try {
            Invoke-WebRequest -Uri $info.Url -OutFile $partial -UseBasicParsing
            $actual = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -ne $expected) {
                Stop-WithError "Skia SHA-256 verification failed. Expected $expected, received $actual."
            }
            Move-Item -LiteralPath $partial -Destination $archive -Force
        }
        finally {
            if (Test-Path -LiteralPath $partial -PathType Leaf) {
                Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Only trust extracted files when the associated archive was verified above.
    # Recreate the extracted output if the archive was missing or did not match.
    $skiaOutput = Join-Path $destination 'out'
    if (Test-Path -LiteralPath $skiaOutput -PathType Container) {
        if ($destinationExisted -and -not (Test-Path -LiteralPath (Join-Path $destination '.aiu-cache.json') -PathType Leaf)) {
            Stop-WithError "Refusing to replace unowned extracted Skia files: $skiaOutput"
        }
        $skiaMarkerPath = Join-Path $destination '.aiu-cache.json'
        try {
            $skiaMarker = Get-Content -LiteralPath $skiaMarkerPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($skiaMarker.ManagedBy -ne 'AsepriteMasterUpdater' -or
                $skiaMarker.Component -ne 'Skia' -or -not $skiaMarker.Complete) {
                Stop-WithError "Refusing to replace Skia output with an incomplete ownership marker: $skiaOutput"
            }
            $ownedHashes = ConvertTo-Hashtable $skiaMarker.Hashes
            foreach ($skiaFile in (Get-FilesWithoutReparsePoints $skiaOutput)) {
                $skiaRelative = $skiaFile.FullName.Substring((Get-NormalizedDirectoryPath $skiaOutput).Length).TrimStart('\', '/')
                $manifestRelative = 'out\' + $skiaRelative
                if (-not $ownedHashes.ContainsKey($manifestRelative)) {
                    Stop-WithError "Refusing to delete unclassified Skia cache file: $($skiaFile.FullName)"
                }
                $actualHash = (Get-FileHash -LiteralPath $skiaFile.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($actualHash -ne [string]$ownedHashes[$manifestRelative]) {
                    Stop-WithError "Refusing to delete modified Skia cache file: $($skiaFile.FullName)"
                }
            }
        }
        catch {
            if ($_.Exception.Message -like 'Refusing to delete*' -or
                $_.Exception.Message -like 'Refusing to replace*') { throw }
            Stop-WithError "Could not validate extracted Skia ownership before cleanup: $($_.Exception.Message)"
        }
        Remove-Item -LiteralPath $skiaOutput -Recurse -Force
    }
    Write-Log 'Extracting verified Skia archive...' Cyan
    Expand-Archive -LiteralPath $archive -DestinationPath $destination -Force
    if (-not (Test-Path -LiteralPath $library -PathType Leaf)) {
        Stop-WithError "Skia archive was verified and extracted, but the expected library was not found: $library"
    }
    Complete-CacheOwnershipMarker $destination 'Skia' $info.Tag
    return [pscustomobject]@{ Root = $destination; LibraryDir = $libraryDirectory; Tag = $info.Tag }
}

function Get-BuildCacheDirectory {
    if (-not [string]::IsNullOrWhiteSpace([string]$script:Config.BuildDirectory)) {
        return [IO.Path]::GetFullPath([string]$script:Config.BuildDirectory)
    }
    return (Join-Path $script:SourceDir '.build\AsepriteMasterUpdater')
}

function Test-DirectoryIsDescendant {
    param([string]$Child, [string]$Parent)
    $childPath = Get-NormalizedDirectoryPath $Child
    $parentPath = Get-NormalizedDirectoryPath $Parent
    if ($childPath.Equals($parentPath, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    $parentPrefix = $parentPath.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
    return $childPath.StartsWith($parentPrefix,
        [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoReparsePointsInDirectoryPath {
    param([string]$Path)
    $normalized = Get-NormalizedDirectoryPath $Path
    $root = [IO.Path]::GetPathRoot($normalized)
    $current = $root
    $remaining = $normalized.Substring($root.Length)
    foreach ($part in ($remaining -split '[\\/]')) {
        if ([string]::IsNullOrWhiteSpace($part)) { continue }
        $current = Join-Path $current $part
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Stop-WithError "Configured directory path uses a junction or symbolic link: $current"
            }
        }
    }
}

function Assert-ConfiguredDirectoryLayout {
    param(
        [string]$InstallationDirectory,
        [string]$SourceDirectory,
        [string]$BuildDirectory,
        [string]$StagingDirectory
    )

    if (-not $InstallationDirectory) { $InstallationDirectory = [string]$script:Config.InstallationDirectory }
    if (-not $SourceDirectory) { $SourceDirectory = [string]$script:SourceDir }
    if (-not $SourceDirectory) { $SourceDirectory = [string]$script:Config.SourceDirectory }
    if (-not $BuildDirectory) {
        if ($script:Config.BuildDirectory) { $BuildDirectory = [string]$script:Config.BuildDirectory }
        elseif ($SourceDirectory) { $BuildDirectory = Join-Path $SourceDirectory '.build\AsepriteMasterUpdater' }
    }
    if (-not $StagingDirectory -and $script:Config.TemporaryDirectory) {
        $StagingDirectory = Join-Path $script:Config.TemporaryDirectory 'staging'
    }

    $directories = @(
        [pscustomobject]@{ Name = 'Installation'; Path = $InstallationDirectory },
        [pscustomobject]@{ Name = 'Source repository'; Path = $SourceDirectory },
        [pscustomobject]@{ Name = 'Build'; Path = $BuildDirectory },
        [pscustomobject]@{ Name = 'Staging'; Path = $StagingDirectory },
        [pscustomobject]@{ Name = 'Dependency cache'; Path = [string]$script:Config.DependencyCacheDirectory },
        [pscustomobject]@{ Name = 'Backup'; Path = [string]$script:Config.BackupDirectory },
        [pscustomobject]@{ Name = 'Temporary'; Path = [string]$script:Config.TemporaryDirectory },
        [pscustomobject]@{ Name = 'Updater state'; Path = [string]$script:StateRoot },
        [pscustomobject]@{ Name = 'Log'; Path = [string]$script:Config.LogDirectory }
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Path) }

    foreach ($directory in $directories) {
        Assert-NoReparsePointsInDirectoryPath $directory.Path
    }

    for ($leftIndex = 0; $leftIndex -lt $directories.Count; $leftIndex++) {
        $left = $directories[$leftIndex]
        $leftPath = Get-NormalizedDirectoryPath $left.Path
        for ($rightIndex = $leftIndex + 1; $rightIndex -lt $directories.Count; $rightIndex++) {
            $right = $directories[$rightIndex]
            $rightPath = Get-NormalizedDirectoryPath $right.Path
            $overlaps = $leftPath.Equals($rightPath, [StringComparison]::OrdinalIgnoreCase) -or
                (Test-DirectoryIsDescendant $leftPath $rightPath) -or
                (Test-DirectoryIsDescendant $rightPath $leftPath)
            if (-not $overlaps) { continue }

            $allowedNesting = $false
            if ($left.Name -eq 'Source repository' -and $right.Name -eq 'Build' -and
                (Test-DirectoryIsDescendant $rightPath $leftPath)) { $allowedNesting = $true }
            if ($left.Name -eq 'Temporary' -and $right.Name -eq 'Staging' -and
                (Test-DirectoryIsDescendant $rightPath $leftPath)) { $allowedNesting = $true }
            if ($right.Name -eq 'Temporary' -and $left.Name -eq 'Staging' -and
                (Test-DirectoryIsDescendant $leftPath $rightPath)) { $allowedNesting = $true }
            if ($left.Name -eq 'Updater state' -and
                $right.Name -in @('Dependency cache', 'Backup', 'Temporary', 'Staging', 'Log') -and
                (Test-DirectoryIsDescendant $rightPath $leftPath)) { $allowedNesting = $true }
            if ($right.Name -eq 'Updater state' -and
                $left.Name -in @('Dependency cache', 'Backup', 'Temporary', 'Staging', 'Log') -and
                (Test-DirectoryIsDescendant $leftPath $rightPath)) { $allowedNesting = $true }
            if (-not $allowedNesting) {
                Stop-WithError "Configured directories overlap: $($left.Name) '$($left.Path)' and $($right.Name) '$($right.Path)'. Choose separate folders."
            }
        }
    }
}

function Initialize-BuildDirectory {
    param([string]$BuildDirectory, [switch]$Clean)

    $path = Get-NormalizedDirectoryPath $BuildDirectory
    $marker = Join-Path $path '.aiu-build-owner.json'
    $protectedPaths = @(
        [IO.Path]::GetPathRoot($path),
        $env:USERPROFILE,
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('MyDocuments'),
        [string]$script:StateRoot,
        [string]$script:InstallDir,
        [string]$script:Config.DependencyCacheDirectory,
        [string]$script:Config.BackupDirectory,
        [string]$script:Config.TemporaryDirectory,
        [string]$script:Config.LogDirectory
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    foreach ($protectedPath in $protectedPaths) {
        $protected = Get-NormalizedDirectoryPath $protectedPath
        $isSpecialRoot = $protected.Equals(
            (Get-NormalizedDirectoryPath ([IO.Path]::GetPathRoot($protected))),
            [StringComparison]::OrdinalIgnoreCase
        )
        foreach ($specialPath in @(
            $env:USERPROFILE,
            [Environment]::GetFolderPath('Desktop'),
            [Environment]::GetFolderPath('MyDocuments')
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) {
            if ($protected.Equals((Get-NormalizedDirectoryPath $specialPath), [StringComparison]::OrdinalIgnoreCase)) {
                $isSpecialRoot = $true
            }
        }
        $overlaps = if ($isSpecialRoot) {
            $path.Equals($protected, [StringComparison]::OrdinalIgnoreCase) -or
            $protected.StartsWith($path + '\', [StringComparison]::OrdinalIgnoreCase)
        }
        else {
            $path.Equals($protected, [StringComparison]::OrdinalIgnoreCase) -or
            $path.StartsWith($protected + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $protected.StartsWith($path + '\', [StringComparison]::OrdinalIgnoreCase)
        }
        if ($overlaps) {
            Stop-WithError "The build directory overlaps a protected user or updater directory: $path"
        }
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$script:SourceDir)) {
        $sourcePath = Get-NormalizedDirectoryPath $script:SourceDir
        if ($path.Equals($sourcePath, [StringComparison]::OrdinalIgnoreCase) -or
            $sourcePath.StartsWith($path + '\', [StringComparison]::OrdinalIgnoreCase)) {
            Stop-WithError "The build directory must be dedicated and cannot be the source directory or its parent: $path"
        }
    }

    $writeInitialMarker = $true
    if (Test-Path -LiteralPath $path -PathType Container) {
        $buildItem = Get-Item -LiteralPath $path -Force
        if (($buildItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            Stop-WithError "Refusing to clean or reuse a build directory through a junction or symbolic link: $path"
        }
        $hasMarker = Test-Path -LiteralPath $marker -PathType Leaf
        $contentsOwned = $hasMarker -and (Test-BuildDirectoryOwnership $path)
        $hasContents = @(Get-ChildItem -LiteralPath $path -Force | Select-Object -First 1).Count -gt 0
        if ($hasContents -and -not $contentsOwned) {
            Stop-WithError "The selected build directory contains files not fully verified by AIU's ownership manifest. Choose an empty dedicated folder or configure another build directory: $path"
        }
        if ($Clean) {
            if (-not $contentsOwned) {
                Stop-WithError "--clean refused because AIU cannot verify ownership of this build directory: $path"
            }
            Write-Log "--clean requested: removing only the dedicated updater build directory: $path" Yellow
            Assert-NoReparsePointsInTree $path
            Remove-Item -LiteralPath $path -Recurse -Force
        }
        elseif ($contentsOwned) {
            $writeInitialMarker = $false
        }
    }

    New-Item -ItemType Directory -Path $path -Force | Out-Null
    if ($writeInitialMarker) { Write-BuildOwnershipMarker $path }
}

function Validate-BuildCache {
    param(
        [string]$BuildDirectory,
        [string]$CMakePath,
        [string]$NinjaPath,
        [string]$SkiaDirectory,
        [string]$SkiaLibraryDirectory
    )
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
    $makeProgramLine = $cacheLines | Where-Object { $_ -match '^CMAKE_MAKE_PROGRAM:FILEPATH=' } | Select-Object -First 1
    if (-not $makeProgramLine -or
        -not $makeProgramLine.Substring($makeProgramLine.IndexOf('=') + 1).Replace('/', '\').Equals(
            $NinjaPath.Replace('/', '\'), [StringComparison]::OrdinalIgnoreCase
        )) { $mustReset = $true }
    $cmakeCommandLine = $cacheLines | Where-Object { $_ -match '^CMAKE_COMMAND:INTERNAL=' } | Select-Object -First 1
    if (-not $cmakeCommandLine -or
        -not $cmakeCommandLine.Substring($cmakeCommandLine.IndexOf('=') + 1).Replace('/', '\').Equals(
            $CMakePath.Replace('/', '\'), [StringComparison]::OrdinalIgnoreCase
        )) { $mustReset = $true }
    $buildTypeLine = $cacheLines | Where-Object { $_ -match '^CMAKE_BUILD_TYPE:STRING=' } | Select-Object -First 1
    if (-not $buildTypeLine -or $buildTypeLine -ne 'CMAKE_BUILD_TYPE:STRING=RelWithDebInfo') { $mustReset = $true }
    $backendLine = $cacheLines | Where-Object { $_ -match '^LAF_BACKEND:STRING=' } | Select-Object -First 1
    if (-not $backendLine -or $backendLine -ne 'LAF_BACKEND:STRING=skia') { $mustReset = $true }
    foreach ($cacheSetting in @(
        @{ Name = 'SKIA_DIR'; Value = $SkiaDirectory },
        @{ Name = 'SKIA_LIBRARY_DIR'; Value = $SkiaLibraryDirectory }
    )) {
        $line = $cacheLines | Where-Object { $_ -match ('^' + [Regex]::Escape($cacheSetting.Name) + ':[^=]+=') } | Select-Object -First 1
        if (-not $line -or
            -not $line.Substring($line.IndexOf('=') + 1).Replace('/', '\').TrimEnd('\').Equals(
                $cacheSetting.Value.Replace('/', '\').TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase
            )) { $mustReset = $true }
    }
    if ($mustReset) {
        Write-Log 'The existing CMake cache uses a different source path, generator, or compiler. Recreating only this updater build folder.' Yellow
        if (-not (Test-BuildDirectoryOwnership $BuildDirectory)) {
            Stop-WithError "Refusing to recreate a build directory whose complete contents are not verified as AIU-managed: $BuildDirectory"
        }
        Assert-NoReparsePointsInTree $BuildDirectory
        Remove-Item -LiteralPath $BuildDirectory -Recurse -Force
        New-Item -ItemType Directory -Path $BuildDirectory -Force | Out-Null
        Write-BuildOwnershipMarker $BuildDirectory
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
    $normalizedRoot = Get-NormalizedDirectoryPath $Root
    foreach ($file in (Get-FilesWithoutReparsePoints $normalizedRoot)) {
        $relative = $file.FullName.Substring($normalizedRoot.TrimEnd('\').Length + 1)
        $manifest[$relative] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return $manifest
}

function Get-FilesWithoutReparsePoints {
    param([string]$Root)
    $rootItem = Get-Item -LiteralPath $Root -Force
    if (($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        Stop-WithError "Refusing to inspect a directory through a junction or symbolic link: $Root"
    }
    $directories = New-Object 'System.Collections.Generic.Stack[string]'
    $directories.Push($Root)
    while ($directories.Count -gt 0) {
        $current = $directories.Pop()
        foreach ($item in (Get-ChildItem -LiteralPath $current -Force)) {
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Stop-WithError "Refusing to inspect a directory containing a junction or symbolic link: $($item.FullName)"
            }
            if ($item.PSIsContainer) {
                $directories.Push($item.FullName)
            }
            else {
                $item
            }
        }
    }
}

function Get-DirectoriesWithoutReparsePoints {
    param([string]$Root)
    $rootPath = Get-NormalizedDirectoryPath $Root
    $rootItem = Get-Item -LiteralPath $rootPath -Force
    if (($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        Stop-WithError "Refusing to inspect a directory through a junction or symbolic link: $rootPath"
    }
    $directories = New-Object 'System.Collections.Generic.Stack[string]'
    $directories.Push($rootPath)
    while ($directories.Count -gt 0) {
        $current = $directories.Pop()
        foreach ($item in (Get-ChildItem -LiteralPath $current -Directory -Force)) {
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Stop-WithError "Refusing to inspect a directory containing a junction or symbolic link: $($item.FullName)"
            }
            $item
            $directories.Push($item.FullName)
        }
    }
}

function Assert-NoReparsePointsInTree {
    param([string]$Root)
    $rootPath = Get-NormalizedDirectoryPath $Root
    $rootItem = Get-Item -LiteralPath $rootPath -Force
    if (($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        Stop-WithError "Refusing recursive deletion through a junction or symbolic link: $rootPath"
    }
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($rootPath)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        foreach ($item in (Get-ChildItem -LiteralPath $current -Force)) {
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Stop-WithError "Refusing recursive deletion because the directory contains a junction or symbolic link: $($item.FullName)"
            }
            if ($item.PSIsContainer) { $stack.Push($item.FullName) }
        }
    }
}

function Write-BuildOwnershipMarker {
    param([string]$BuildDirectory, [switch]$Complete)

    $path = Get-NormalizedDirectoryPath $BuildDirectory
    $markerPath = Join-Path $path '.aiu-build-owner.json'
    $files = @{}
    $directories = @()
    if ($Complete) {
        $files = Get-FileManifest $path
        [void]$files.Remove('.aiu-build-owner.json')
        $directories = @(
            Get-DirectoriesWithoutReparsePoints $path |
                ForEach-Object { $_.FullName.Substring($path.Length).TrimStart('\', '/') }
        )
    }
    $marker = @{
        Version = 1
        BuildDirectory = $path
        ManagedBy = 'AsepriteMasterUpdater'
        Complete = [bool]$Complete
        Files = @($files.Keys)
        Hashes = $files
        Directories = $directories
    }
    Write-AtomicTextFile $markerPath ($marker | ConvertTo-Json -Depth 8)
}

function Test-BuildDirectoryOwnership {
    param([string]$BuildDirectory)

    try {
        $path = Get-NormalizedDirectoryPath $BuildDirectory
        $markerPath = Join-Path $path '.aiu-build-owner.json'
        if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
        $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($marker.ManagedBy -ne 'AsepriteMasterUpdater' -or
            -not ([string]$marker.BuildDirectory).Equals($path, [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
        $actualFiles = Get-FileManifest $path
        [void]$actualFiles.Remove('.aiu-build-owner.json')
        $actualDirectories = @(
            Get-DirectoriesWithoutReparsePoints $path |
                ForEach-Object { $_.FullName.Substring($path.Length).TrimStart('\', '/') }
        )
        if (-not $marker.Complete) {
            return ($actualFiles.Count -eq 0 -and $actualDirectories.Count -eq 0)
        }
        $expectedFiles = @($marker.Files)
        $expectedHashes = ConvertTo-Hashtable $marker.Hashes
        $expectedDirectories = @($marker.Directories)
        if (@($expectedFiles | Select-Object -Unique).Count -ne $expectedFiles.Count -or
            @($expectedDirectories | Select-Object -Unique).Count -ne $expectedDirectories.Count -or
            $expectedHashes.Count -ne $expectedFiles.Count -or
            $actualFiles.Count -ne $expectedFiles.Count -or
            $actualDirectories.Count -ne $expectedDirectories.Count) {
            return $false
        }
        foreach ($relative in $expectedFiles) {
            if (-not $actualFiles.ContainsKey([string]$relative) -or
                $actualFiles[[string]$relative] -ne [string]$expectedHashes[[string]$relative]) {
                return $false
            }
        }
        foreach ($relative in $expectedDirectories) {
            if ($actualDirectories -notcontains [string]$relative) { return $false }
        }
        return $true
    }
    catch { return $false }
}

function Get-InstallManifestPath {
    param([string]$InstallDirectory)
    $normalized = (Get-NormalizedDirectoryPath $InstallDirectory).ToLowerInvariant()
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($normalized))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
    return (Join-Path (Join-Path $script:StateRoot 'install-manifests') "$hash.json")
}

function Read-InstallManifest {
    param([string]$InstallDirectory)
    $manifestPath = Get-InstallManifestPath $InstallDirectory
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return @() }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $files = @($manifest.Files)
        foreach ($relative in $files) {
            if ([string]::IsNullOrWhiteSpace([string]$relative) -or [IO.Path]::IsPathRooted([string]$relative) -or
                ([string]$relative).Split([char[]]@('\', '/')) -contains '..') {
                Stop-WithError "The managed-file manifest contains an unsafe path: $relative"
            }
        }
        return $files
    }
    catch {
        Stop-WithError "Could not safely read the AIU installation manifest '$manifestPath': $($_.Exception.Message)"
    }
}

function Save-InstallManifest {
    param([string]$InstallDirectory, [string[]]$Files)
    $manifestPath = Get-InstallManifestPath $InstallDirectory
    $manifestDirectory = Split-Path -Parent $manifestPath
    New-Item -ItemType Directory -Path $manifestDirectory -Force | Out-Null
    $temporaryManifest = "$manifestPath.$([Guid]::NewGuid().ToString('N')).tmp"
    $document = @{ Version = 1; InstallationDirectory = [IO.Path]::GetFullPath($InstallDirectory); Files = @($Files | Sort-Object -Unique) }
    try {
        $document | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temporaryManifest -Encoding UTF8
        Move-Item -LiteralPath $temporaryManifest -Destination $manifestPath -Force
    }
    finally {
        Remove-Item -LiteralPath $temporaryManifest -Force -ErrorAction SilentlyContinue
    }
}

function Get-DirectorySize {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return [long]0 }
    $size = [long]0
    foreach ($file in (Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue)) {
        $size += $file.Length
    }
    return $size
}

function Invoke-DiskSpacePreflight {
    param([string]$BuildDirectory, [string]$InstallDirectory)

    $installBytes = Get-DirectorySize $InstallDirectory
    $requirements = @(
        @{ Path = $BuildDirectory; Bytes = 18GB; Purpose = 'build intermediates' },
        @{ Path = $script:Config.DependencyCacheDirectory; Bytes = 3GB; Purpose = 'dependency downloads and extraction' },
        @{ Path = $script:Config.TemporaryDirectory; Bytes = [Math]::Max(2GB, $installBytes); Purpose = 'staging files' },
        @{ Path = $script:Config.BackupDirectory; Bytes = $installBytes; Purpose = 'installation backup' },
        @{ Path = $InstallDirectory; Bytes = [Math]::Max(2GB, $installBytes); Purpose = 'installed files' }
    )
    $byDrive = @{}
    foreach ($requirement in $requirements) {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath([string]$requirement.Path))
        if (-not $byDrive.ContainsKey($root)) { $byDrive[$root] = [long]0 }
        $byDrive[$root] += [long]$requirement.Bytes
    }

    $lowSpace = @()
    foreach ($root in $byDrive.Keys) {
        try {
            $drive = New-Object -TypeName System.IO.DriveInfo -ArgumentList $root
            if ($drive.AvailableFreeSpace -lt $byDrive[$root]) {
                $lowSpace += [pscustomobject]@{ Root = $root; Free = $drive.AvailableFreeSpace; Required = $byDrive[$root] }
            }
        }
        catch {
            Write-Log "Could not estimate free disk space for '$root': $($_.Exception.Message)" Yellow
        }
    }
    if ($lowSpace.Count -gt 0) {
        Write-Log 'Estimated disk-space requirements are not guarantees; actual usage varies.' Yellow
        foreach ($drive in $lowSpace) {
            Write-Log ("Drive {0}: approximately {1:N1} GiB available; estimated {2:N1} GiB needed." -f
                $drive.Root, ($drive.Free / 1GB), ($drive.Required / 1GB)) Yellow
        }
        if (-not (Confirm-Action 'Continue despite the estimated disk-space shortage?' $false)) {
            Stop-WithError 'Build cancelled because the available disk space may be insufficient.'
        }
    }
    else {
        Write-Log 'Disk-space preflight passed the rough estimates; actual usage may vary.' Green
    }
}

function Apply-BackupRetention {
    param([string]$CurrentBackup)

    if (-not (Test-Path -LiteralPath $CurrentBackup -PathType Container)) { return }
    $currentEntry = @(Get-BackupInventory | Where-Object {
        (Get-NormalizedDirectoryPath $_.Directory).Equals(
            (Get-NormalizedDirectoryPath $CurrentBackup), [StringComparison]::OrdinalIgnoreCase
        )
    } | Select-Object -First 1)
    if ($currentEntry.Count -eq 0 -or $currentEntry[0].Status -ne 'Valid') {
        Write-Log 'The new backup is not present as a complete, verified backup; older backups were retained.' Yellow
        return
    }
    $currentInstallation = Get-NormalizedDirectoryPath ([string]$currentEntry[0].Metadata.InstallationDirectory)
    $older = @()
    foreach ($backup in (Get-RecognizedBackups)) {
        if ($backup.Directory -eq $CurrentBackup) { continue }
        $oldInstallation = Get-NormalizedDirectoryPath ([string]$backup.Metadata.InstallationDirectory)
        if ($oldInstallation.Equals($currentInstallation, [StringComparison]::OrdinalIgnoreCase)) {
            $older += Get-Item -LiteralPath $backup.Directory
        }
    }
    if ($older.Count -eq 0 -or $script:Config.BackupRetention -eq 'KeepAll') { return }
    if ($script:Config.BackupRetention -eq 'Ask') {
        Write-Host 'Older AIU-managed backups eligible for removal:' -ForegroundColor Yellow
        foreach ($directory in $older) {
            try {
                $metadata = Get-Content -LiteralPath (Join-Path $directory.FullName 'aiu-backup.json') -Raw | ConvertFrom-Json
                Write-Host ("  {0}  revision {1}  ({2:N1} MiB)" -f $directory.FullName, $metadata.SourceRevision, ((Get-DirectorySize $directory.FullName) / 1MB))
            }
            catch { Write-Log "Skipping unrecognized backup metadata in '$($directory.FullName)'." Yellow }
        }
        if (-not (Confirm-Action 'Delete these older backups now? The new verified backup will be retained.' $false)) { return }
    }
    foreach ($directory in $older) {
        try {
            if (Remove-VerifiedBackup $directory.FullName) {
                Write-Log "Removed older AIU backup: $($directory.FullName)" Yellow
            }
            else {
                Write-Log "Retained older backup because it no longer verifies: $($directory.FullName)" Yellow
            }
        }
        catch {
            Write-Log "Could not remove older AIU backup '$($directory.FullName)': $($_.Exception.Message)" Yellow
        }
    }
}

function Remove-VerifiedBackup {
    param([string]$Directory)

    $backupRoot = Get-NormalizedDirectoryPath ([string]$script:Config.BackupDirectory)
    $target = Get-NormalizedDirectoryPath $Directory
    if (-not (([IO.Path]::GetDirectoryName($target)).Equals(
        $backupRoot, [StringComparison]::OrdinalIgnoreCase
    ))) {
        Stop-WithError "Refusing to delete a backup outside the configured backup folder: $target"
    }
    $currentEntry = @(Get-BackupInventory | Where-Object {
        (Get-NormalizedDirectoryPath $_.Directory).Equals($target, [StringComparison]::OrdinalIgnoreCase)
    } | Select-Object -First 1)
    if ($currentEntry.Count -eq 0 -or $currentEntry[0].Status -ne 'Valid') { return $false }

    $metadata = $currentEntry[0].Metadata
    $payloadCheck = Test-BackupPayload $target $metadata
    if (-not $payloadCheck.IsValid -or
        (($metadata.PSObject.Properties.Name -contains 'Complete') -and -not $metadata.Complete)) {
        return $false
    }
    Assert-NoReparsePointsInTree $target

    # Recheck metadata and payload immediately before recursive deletion.
    $finalEntry = @(Get-BackupInventory | Where-Object {
        (Get-NormalizedDirectoryPath $_.Directory).Equals($target, [StringComparison]::OrdinalIgnoreCase)
    } | Select-Object -First 1)
    if ($finalEntry.Count -eq 0 -or $finalEntry[0].Status -ne 'Valid') { return $false }
    $metadata = $finalEntry[0].Metadata
    $payloadCheck = Test-BackupPayload $target $metadata
    if (-not $payloadCheck.IsValid) { return $false }
    Remove-Item -LiteralPath $target -Recurse -Force
    return $true
}

function Get-ValidatedStageManifest {
    param([string]$StageDirectory, [string]$SourceRevision)

    $markerPath = "$StageDirectory.aiu-stage.json"
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $null }
    try {
        $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($marker.ManagedBy -ne 'AsepriteMasterUpdater' -or $marker.SourceRevision -ne $SourceRevision) { return $null }
        $expectedHashes = ConvertTo-Hashtable $marker.Hashes
        $expectedFiles = @($marker.Files)
        if (@($expectedFiles | Select-Object -Unique).Count -ne $expectedFiles.Count -or
            $expectedHashes.Count -ne $expectedFiles.Count) { return $null }
        $actualManifest = Get-FileManifest $StageDirectory
        if ($expectedFiles.Count -ne $actualManifest.Count) { return $null }
        foreach ($relativeValue in $expectedFiles) {
            $relative = [string]$relativeValue
            if (-not $actualManifest.ContainsKey($relative) -or
                -not $expectedHashes.ContainsKey($relative) -or
                $actualManifest[$relative] -ne [string]$expectedHashes[$relative]) {
                return $null
            }
        }
        $actualDirectories = @(
            Get-DirectoriesWithoutReparsePoints $StageDirectory |
                ForEach-Object { $_.FullName.Substring((Get-NormalizedDirectoryPath $StageDirectory).Length).TrimStart('\', '/') }
        )
        if ($marker.PSObject.Properties.Name -contains 'Directories') {
            $expectedDirectories = @($marker.Directories)
            if (@($expectedDirectories | Select-Object -Unique).Count -ne $expectedDirectories.Count) { return $null }
        }
        else {
            $expectedDirectories = @()
            foreach ($relativeFile in $expectedFiles) {
                $parent = Split-Path -Parent ([string]$relativeFile)
                while ($parent) {
                    if ($expectedDirectories -notcontains $parent) { $expectedDirectories += $parent }
                    $parent = Split-Path -Parent $parent
                }
            }
        }
        if ($actualDirectories.Count -ne $expectedDirectories.Count) { return $null }
        foreach ($relativeDirectory in $expectedDirectories) {
            if ($actualDirectories -notcontains [string]$relativeDirectory) { return $null }
        }
        return $actualManifest
    }
    catch {
        Write-Log "Could not validate staged build '$StageDirectory': $($_.Exception.Message)" Yellow
        return $null
    }
}

function Test-InstalledBuildMatchesStage {
    param([string]$StageDirectory, [string]$DestinationDirectory, [string]$SourceRevision)

    if (-not (Test-Path -LiteralPath $StageDirectory -PathType Container) -or
        -not (Test-Path -LiteralPath (Join-Path $DestinationDirectory 'aseprite.exe') -PathType Leaf)) {
        return $false
    }

    $manifest = Get-ValidatedStageManifest $StageDirectory $SourceRevision
    if (-not $manifest) { return $false }
    foreach ($relative in $manifest.Keys) {
        $target = Join-Path $DestinationDirectory $relative
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest[$relative]) {
            return $false
        }
    }
    $managedFiles = @(Read-InstallManifest $DestinationDirectory)
    foreach ($relative in $managedFiles) {
        if (-not $manifest.ContainsKey([string]$relative)) { return $false }
    }
    return $true
}

function Get-ManagedDependencyCaches {
    $roots = @(
        @{ Path = (Join-Path $script:Config.DependencyCacheDirectory 'tools\cmake'); Component = 'CMake' },
        @{ Path = (Join-Path $script:Config.DependencyCacheDirectory 'tools\ninja'); Component = 'Ninja' },
        @{ Path = (Join-Path $script:Config.DependencyCacheDirectory 'skia'); Component = 'Skia' }
    )
    $managed = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root.Path -PathType Container)) { continue }
        foreach ($directory in (Get-ChildItem -LiteralPath $root.Path -Directory -Force)) {
            if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Write-Log "Ignoring linked dependency cache directory: $($directory.FullName)" Yellow
                continue
            }
            $markerPath = Join-Path $directory.FullName '.aiu-cache.json'
            if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { continue }
            try {
                $markerItem = Get-Item -LiteralPath $markerPath -Force
                if (($markerItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    Write-Log "Ignoring linked dependency cache marker: $markerPath" Yellow
                    continue
                }
                $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($marker.RollbackOnly) {
                    Write-Log "Retaining rollback dependency cache: $($directory.FullName)" Gray
                    continue
                }
                if ($marker.ManagedBy -eq 'AsepriteMasterUpdater' -and $marker.Component -eq $root.Component -and $marker.Complete) {
                    if (-not (Test-VerifiedCacheDirectory $directory.FullName $root.Component ([string]$marker.Version))) {
                        Write-Log "Retaining dependency cache with an incomplete, modified, or unclassified inventory: $($directory.FullName)" Yellow
                        continue
                    }
                    $managed += [pscustomobject]@{
                        Directory = $directory.FullName
                        Component = $root.Component
                        Version = [string]$marker.Version
                        Size = Get-DirectorySize $directory.FullName
                        Files = @($marker.Files)
                        Directories = @($marker.Directories)
                        Hashes = ConvertTo-Hashtable $marker.Hashes
                        MarkerHash = (Get-FileHash -LiteralPath $markerPath -Algorithm SHA256).Hash.ToLowerInvariant()
                    }
                }
            }
            catch { Write-Log "Ignoring invalid dependency ownership marker: $markerPath" Yellow }
        }
    }
    return @($managed)
}

function Offer-DependencyCleanup {
    $caches = @(Get-ManagedDependencyCaches)
    if ($caches.Count -eq 0) {
        Write-Log 'No positively identified portable dependency caches are available for cleanup.' Gray
        return
    }
    Write-Host 'Portable dependency caches eligible for deletion (Git and Visual Studio are system-wide and will not be touched):' -ForegroundColor Yellow
    foreach ($cache in $caches) {
        Write-Host ("  {0} {1} | {2:N1} MiB | {3}" -f $cache.Component, $cache.Version, ($cache.Size / 1MB), $cache.Directory)
    }
    $remove = Confirm-Action 'Delete only these marked portable caches? They may need to be downloaded again next time.' ([bool]$script:Config.CleanupDependenciesAfterInstall)
    $script:Config.CleanupDependenciesAfterInstall = $remove
    Save-Config
    if (-not $remove) { return }
    foreach ($cache in $caches) {
        foreach ($relative in $cache.Files) {
            if ([string]::IsNullOrWhiteSpace([string]$relative) -or [IO.Path]::IsPathRooted([string]$relative) -or
                ([string]$relative).Split([char[]]@('\', '/')) -contains '..') {
                Write-Log "Skipping unsafe path in dependency-cache marker: $relative" Yellow
                continue
            }
            $filePath = [IO.Path]::GetFullPath((Join-Path $cache.Directory ([string]$relative)))
            if (-not $filePath.StartsWith((Get-NormalizedDirectoryPath $cache.Directory) + '\', [StringComparison]::OrdinalIgnoreCase)) {
                Write-Log "Skipping dependency-cache file outside its directory: $filePath" Yellow
                continue
            }
            if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) { continue }
            $cacheRoot = Get-NormalizedDirectoryPath $cache.Directory
            $relativeParts = ([string]$relative).Split([char[]]@('\', '/'))
            $currentPath = $cacheRoot
            $hasReparsePoint = $false
            foreach ($part in $relativeParts) {
                if ([string]::IsNullOrWhiteSpace($part)) { continue }
                $currentPath = Join-Path $currentPath $part
                if (Test-Path -LiteralPath $currentPath) {
                    $currentItem = Get-Item -LiteralPath $currentPath -Force
                    if (($currentItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                        $hasReparsePoint = $true
                        break
                    }
                }
            }
            if ($hasReparsePoint) {
                Write-Log "Retaining dependency-cache file whose path contains a junction or symbolic link: $filePath" Yellow
                continue
            }
            try {
                $expected = [string]$cache.Hashes[[string]$relative]
                $actual = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToLowerInvariant()
                if (-not $expected -or $actual -ne $expected.ToLowerInvariant()) {
                    Write-Log "Retaining unclassified or changed cache file: $filePath" Yellow
                    continue
                }
                Remove-Item -LiteralPath $filePath -Force
            }
            catch { Write-Log "Could not remove managed cache file '$filePath': $($_.Exception.Message)" Yellow }
        }
        $markerPath = Join-Path $cache.Directory '.aiu-cache.json'
        if (Test-Path -LiteralPath $markerPath -PathType Leaf) {
            $markerItem = Get-Item -LiteralPath $markerPath -Force
            $markerHash = (Get-FileHash -LiteralPath $markerPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if (($markerItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 -and
                $markerHash -eq $cache.MarkerHash) {
                Remove-Item -LiteralPath $markerPath -Force
            }
            else { Write-Log "Retaining changed dependency cache marker: $markerPath" Yellow }
        }
        foreach ($relativeDirectory in ($cache.Directories | Sort-Object { ([string]$_).Length } -Descending)) {
            if ([string]::IsNullOrWhiteSpace([string]$relativeDirectory) -or
                [IO.Path]::IsPathRooted([string]$relativeDirectory) -or
                ([string]$relativeDirectory).Split([char[]]@('\', '/')) -contains '..') {
                Write-Log "Skipping unsafe dependency-cache directory path: $relativeDirectory" Yellow
                continue
            }
            $emptyDirectoryPath = [IO.Path]::GetFullPath((Join-Path $cache.Directory ([string]$relativeDirectory)))
            if (-not $emptyDirectoryPath.StartsWith((Get-NormalizedDirectoryPath $cache.Directory) + '\', [StringComparison]::OrdinalIgnoreCase)) {
                Write-Log "Skipping dependency-cache directory outside its root: $emptyDirectoryPath" Yellow
                continue
            }
            if (Test-Path -LiteralPath $emptyDirectoryPath -PathType Container) {
                $emptyDirectoryItem = Get-Item -LiteralPath $emptyDirectoryPath -Force
                if (($emptyDirectoryItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    Write-Log "Retaining linked dependency-cache directory: $emptyDirectoryPath" Yellow
                    continue
                }
                if (@(Get-ChildItem -LiteralPath $emptyDirectoryPath -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                    Remove-Item -LiteralPath $emptyDirectoryPath -Force
                }
            }
        }
        $remaining = @(Get-ChildItem -LiteralPath $cache.Directory -Force -ErrorAction SilentlyContinue)
        if ($remaining.Count -eq 0) {
            $cacheRootItem = Get-Item -LiteralPath $cache.Directory -Force
            if (($cacheRootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 -and
                @(Get-ChildItem -LiteralPath $cache.Directory -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                Remove-Item -LiteralPath $cache.Directory -Force
                Write-Log "Removed portable $($cache.Component) cache $($cache.Version)." Yellow
            }
            else { Write-Log "Retaining cache root that changed during cleanup: $($cache.Directory)" Yellow }
        }
        else {
            Write-Log "Unclassified files remain in '$($cache.Directory)' and were preserved." Yellow
        }
    }
    $script:DependenciesRemoved = $true
    Write-Log 'System-wide Git, Visual Studio, and Windows SDK installations were retained.' Green
}

function Clean-AbandonedTemporaryRuns {
    $temporaryRoot = [string]$script:Config.TemporaryDirectory
    if (-not (Test-Path -LiteralPath $temporaryRoot -PathType Container)) { return }
    foreach ($directory in (Get-ChildItem -LiteralPath $temporaryRoot -Directory -Force |
        Where-Object { $_.Name -like 'restore-*' })) {
        if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        $markerPath = "$($directory.FullName).aiu-temp.json"
        if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { continue }
        try {
            if (Test-ValidatedRestoreTemp $directory.FullName) {
                Remove-Item -LiteralPath $directory.FullName -Recurse -Force
                Remove-Item -LiteralPath $markerPath -Force
                $script:CleanedTemporaryRuns++
                Write-Log "Removed abandoned temporary restore staging: $($directory.FullName)" Yellow
            }
            else {
                Write-Log "Temporary restore staging was modified or incomplete and was retained: $($directory.FullName)" Yellow
            }
        }
        catch { Write-Log "Could not safely classify temporary directory '$($directory.FullName)'; it was retained." Yellow }
    }
}

function Test-ValidatedRestoreTemp {
    param([string]$Directory)
    $markerPath = "$Directory.aiu-temp.json"
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
    try {
        $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($marker.ManagedBy -ne 'AsepriteMasterUpdater' -or $marker.Type -ne 'backup-restore' -or -not $marker.Complete) { return $false }
        $expectedHashes = ConvertTo-Hashtable $marker.Hashes
        $files = @($marker.Files)
        $actual = Get-FileManifest $Directory
        if ($files.Count -ne $actual.Count) { return $false }
        foreach ($relativeValue in $files) {
            $relative = [string]$relativeValue
            if (-not $actual.ContainsKey($relative) -or
                -not $expectedHashes.ContainsKey($relative) -or
                $actual[$relative] -ne [string]$expectedHashes[$relative]) { return $false }
        }
        if ($marker.PSObject.Properties.Name -notcontains 'Directories') { return $false }
        $actualDirectories = @(
            Get-DirectoriesWithoutReparsePoints $Directory |
                ForEach-Object { $_.FullName.Substring((Get-NormalizedDirectoryPath $Directory).Length).TrimStart('\', '/') }
        )
        $expectedDirectories = @($marker.Directories)
        if ($actualDirectories.Count -ne $expectedDirectories.Count) { return $false }
        foreach ($relative in $expectedDirectories) {
            if ($actualDirectories -notcontains [string]$relative) { return $false }
        }
        return $true
    }
    catch { return $false }
}

function Add-UnclassifiedPath {
    param([System.Collections.Generic.List[string]]$Collection, [string]$Path)
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $files = @(Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue)
        if ($files.Count -gt 0) {
            foreach ($file in $files) { $Collection.Add($file.FullName) }
            return
        }
    }
    $Collection.Add($Path)
}

function Report-UnclassifiedFiles {
    $unclassified = New-Object 'System.Collections.Generic.List[string]'
    $temporaryRoot = [string]$script:Config.TemporaryDirectory
    if (Test-Path -LiteralPath $temporaryRoot -PathType Container) {
        foreach ($item in (Get-ChildItem -LiteralPath $temporaryRoot -Force)) {
            if ($item.Name -ieq 'staging' -and $item.PSIsContainer) {
                foreach ($stage in (Get-ChildItem -LiteralPath $item.FullName -Directory -Force)) {
                    $stageMarkerPath = "$($stage.FullName).aiu-stage.json"
                    $sourceRevision = $null
                    if (Test-Path -LiteralPath $stageMarkerPath -PathType Leaf) {
                        try { $sourceRevision = [string]((Get-Content -LiteralPath $stageMarkerPath -Raw -Encoding UTF8 | ConvertFrom-Json).SourceRevision) }
                        catch { Write-Log "Could not read staging marker '$stageMarkerPath'." Yellow }
                    }
                    if (-not $sourceRevision -or -not (Get-ValidatedStageManifest $stage.FullName $sourceRevision)) {
                        Add-UnclassifiedPath $unclassified $stage.FullName
                    }
                }
                continue
            }
            if ($item.Name -like 'restore-*' -and (Test-ValidatedRestoreTemp $item.FullName)) { continue }
            Add-UnclassifiedPath $unclassified $item.FullName
        }
    }
    foreach ($root in @(
        (Join-Path $script:Config.DependencyCacheDirectory 'tools\cmake'),
        (Join-Path $script:Config.DependencyCacheDirectory 'tools\ninja'),
        (Join-Path $script:Config.DependencyCacheDirectory 'skia')
    )) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        foreach ($item in (Get-ChildItem -LiteralPath $root -Force)) {
            $markerPath = Join-Path $item.FullName '.aiu-cache.json'
            if ($item.PSIsContainer -and (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
                try {
                    $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($marker.Complete) {
                        $hashes = ConvertTo-Hashtable $marker.Hashes
                        foreach ($file in (Get-ChildItem -LiteralPath $item.FullName -File -Recurse -Force)) {
                            if ($file.FullName -eq $markerPath) { continue }
                            $relative = $file.FullName.Substring($item.FullName.TrimEnd('\').Length + 1)
                            $expected = [string]$hashes[$relative]
                            $actual = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
                            if (-not $expected -or $actual -ne $expected.ToLowerInvariant()) { $unclassified.Add($file.FullName) }
                        }
                        continue
                    }
                }
                catch { Write-Log "Could not classify dependency cache '$($item.FullName)': $($_.Exception.Message)" Yellow }
            }
            Add-UnclassifiedPath $unclassified $item.FullName
        }
    }
    $backupRoot = [string]$script:Config.BackupDirectory
    if (Test-Path -LiteralPath $backupRoot -PathType Container) {
        $recognizedBackupPaths = @((Get-RecognizedBackups | ForEach-Object { $_.Directory }))
        foreach ($item in (Get-ChildItem -LiteralPath $backupRoot -Force)) {
            if ($item.PSIsContainer -and $recognizedBackupPaths -contains $item.FullName) { continue }
            Add-UnclassifiedPath $unclassified $item.FullName
        }
    }
    if ($unclassified.Count -gt 0) {
        Write-Log 'Unclassified files/directories in AIU-managed roots were left untouched:' Yellow
        foreach ($path in $unclassified) { Write-Host "  $path" -ForegroundColor Yellow }
    }
    else {
        Write-Log 'No unclassified files were found in the inspected AIU-managed roots.' Green
    }
}

function Write-FinalSummary {
    param([string]$Channel, [string]$Revision, [string]$InstallationDirectory)
    Write-Host ''
    Write-Host 'Final summary' -ForegroundColor Cyan
    Write-Host "  Channel/source revision: $Channel / $Revision"
    Write-Host "  Installation:            $InstallationDirectory"
    if ($script:LastBackupDirectory) {
        Write-Host "  Previous version backup: $script:LastBackupDirectory"
    }
    else {
        Write-Host '  Previous version backup: none created for this operation'
    }
    if ($script:DependenciesRemoved) {
        Write-Host '  Portable dependencies:   removed by your choice; they may be downloaded again'
    }
    else {
        Write-Host '  Portable dependencies:   retained'
    }
    Write-Host "  Abandoned temp runs cleaned: $script:CleanedTemporaryRuns"
    Write-Host '  Unknown files:           reported if present and left untouched'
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

function Test-AsepriteInstallation {
    param([string]$Path)

    if (Test-Path -LiteralPath $Path -PathType Container) {
        $directory = Get-Item -LiteralPath $Path -Force
        if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $Path 'aseprite.exe') -PathType Leaf)) { return $false }
    $dataDirectory = Join-Path $Path 'data'
    if (-not (Test-Path -LiteralPath $dataDirectory -PathType Container)) { return $false }
    $dataItem = Get-Item -LiteralPath $dataDirectory -Force
    if (($dataItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
    $recognizedItems = @('palettes', 'gui', 'keys', 'scripts', 'extensions', 'masks', 'brushes', 'fonts', 'shaders', 'themes')
    $presentItems = 0
    foreach ($item in $recognizedItems) {
        if (Test-Path -LiteralPath (Join-Path $dataDirectory $item)) { $presentItems++ }
    }
    return ($presentItems -ge 1)
}

function Assert-SafeInstallDirectory {
    param([string]$Path)
    $normalized = Get-NormalizedDirectoryPath $Path
    $pathRoot = [IO.Path]::GetPathRoot($normalized)
    $currentPath = $pathRoot
    $remainingPath = $normalized.Substring($pathRoot.Length)
    foreach ($part in ($remainingPath -split '[\\/]')) {
        if ([string]::IsNullOrWhiteSpace($part)) { continue }
        $currentPath = Join-Path $currentPath $part
        if (Test-Path -LiteralPath $currentPath -PathType Container) {
            $pathItem = Get-Item -LiteralPath $currentPath -Force
            if (($pathItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Stop-WithError "Refusing to install through a junction or symbolic link: $currentPath"
            }
        }
    }
    $protected = @(
        [IO.Path]::GetPathRoot($normalized),
        $env:USERPROFILE,
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('MyDocuments')
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    foreach ($protectedPath in $protected) {
        if ($normalized.Equals((Get-NormalizedDirectoryPath $protectedPath), [StringComparison]::OrdinalIgnoreCase)) {
            Stop-WithError "Refusing to install into a protected folder: $Path"
        }
    }
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $directory = Get-Item -LiteralPath $Path -Force
        if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            Stop-WithError "Refusing to install through a junction or symbolic link: $Path"
        }
    }
    foreach ($managedPath in @(
        [string]$script:StateRoot,
        [string]$script:Config.DependencyCacheDirectory,
        [string]$script:Config.TemporaryDirectory,
        [string]$script:Config.BackupDirectory,
        [string]$script:Config.LogDirectory,
        [string]$script:Config.BuildDirectory
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) {
        $normalizedManagedPath = Get-NormalizedDirectoryPath $managedPath
        if ($normalized.Equals($normalizedManagedPath, [StringComparison]::OrdinalIgnoreCase) -or
            $normalized.StartsWith($normalizedManagedPath + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $normalizedManagedPath.StartsWith($normalized + '\', [StringComparison]::OrdinalIgnoreCase)) {
            Stop-WithError "The installation directory overlaps an AIU configuration/cache directory: $managedPath"
        }
    }
    $sourceDirectory = if ($script:SourceDir) { [string]$script:SourceDir } else { [string]$script:Config.SourceDirectory }
    if ($sourceDirectory) {
        $sourcePath = Get-NormalizedDirectoryPath $sourceDirectory
        if ($normalized.Equals($sourcePath, [StringComparison]::OrdinalIgnoreCase) -or
            $normalized.StartsWith($sourcePath + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $sourcePath.StartsWith($normalized + '\', [StringComparison]::OrdinalIgnoreCase)) {
            Stop-WithError 'The installation folder must not overlap the Aseprite source repository.'
        }
    }
}

function Assert-NoReparsePointInInstallPath {
    param([string]$InstallDirectory, [string]$RelativePath)
    $current = Get-NormalizedDirectoryPath $InstallDirectory
    $parts = [string]$RelativePath -split '[\\/]'
    foreach ($part in $parts) {
        $current = Join-Path $current $part
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Stop-WithError "Refusing to modify a file through a junction or symbolic link: $current"
            }
        }
    }
}

function Add-InstallationCandidate {
    param([System.Collections.Generic.List[string]]$Candidates, [string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    $fullPath = Get-NormalizedDirectoryPath $Path
    if ((Test-AsepriteInstallation $fullPath) -and
        -not ($Candidates | Where-Object { $_.Equals($fullPath, [StringComparison]::OrdinalIgnoreCase) })) {
        $Candidates.Add($fullPath)
    }
}

function Find-InstallationsNearUpdater {
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if (-not $BatPath) { return @() }
    $updaterDirectory = Split-Path -Parent ([IO.Path]::GetFullPath($BatPath))
    Add-InstallationCandidate $candidates $updaterDirectory

    $knownContainers = @('Aseprite', 'Aseprite-install', 'Aseprite-installations', 'installations', 'versions', 'stable', 'beta', 'development')
    foreach ($child in (Get-ChildItem -LiteralPath $updaterDirectory -Directory -Force -ErrorAction SilentlyContinue)) {
        Add-InstallationCandidate $candidates $child.FullName
        if ($child.Name -match '^(?i:aseprite|installations|versions|stable|beta|development)') {
            foreach ($nested in (Get-ChildItem -LiteralPath $child.FullName -Directory -Force -ErrorAction SilentlyContinue)) {
                Add-InstallationCandidate $candidates $nested.FullName
            }
        }
    }
    foreach ($container in $knownContainers) {
        $containerPath = Join-Path $updaterDirectory $container
        if (Test-Path -LiteralPath $containerPath -PathType Container) {
            foreach ($nested in (Get-ChildItem -LiteralPath $containerPath -Directory -Force -ErrorAction SilentlyContinue)) {
                Add-InstallationCandidate $candidates $nested.FullName
            }
        }
    }

    $saved = [string]$script:Config.InstallationDirectory
    if ($saved) { Add-InstallationCandidate $candidates $saved }
    if ($script:Config.Installations -is [System.Collections.IDictionary]) {
        foreach ($savedInstall in $script:Config.Installations.Values) {
            if ($savedInstall) { Add-InstallationCandidate $candidates ([string]$savedInstall) }
        }
    }
    return @($candidates.ToArray())
}

function Select-InstallDirectory {
    while ($true) {
        if ($script:Channel -and $script:Config.Installations -is [System.Collections.IDictionary]) {
            $channelPath = [string]$script:Config.Installations[$script:Channel]
            if ($channelPath -and (Test-AsepriteInstallation $channelPath)) {
                Write-Host "Configured $($script:Channel) installation: $channelPath" -ForegroundColor Cyan
                if (Confirm-Action 'Use this channel installation directory?' $true) {
                    $script:Config.InstallationDirectory = [IO.Path]::GetFullPath($channelPath)
                    return $script:Config.InstallationDirectory
                }
            }
            elseif ($channelPath) {
                Write-Log "Saved $($script:Channel) installation directory is missing or invalid: $channelPath" Yellow
            }
        }
        $detected = @(Find-InstallationsNearUpdater)
        if ($detected.Count -gt 0) {
            Write-Host ''
            Write-Host 'Recognized Aseprite installation(s):' -ForegroundColor Cyan
            for ($index = 0; $index -lt $detected.Count; $index++) {
                Write-Host ("  [{0}] {1}" -f ($index + 1), $detected[$index])
            }
            if ($detected.Count -eq 1) {
                if (Confirm-Action "Use this installation directory?" $true) {
                    $script:Config.InstallationDirectory = $detected[0]
                    if ($script:Config.Installations -is [System.Collections.IDictionary] -and $script:Channel) {
                        $script:Config.Installations[$script:Channel] = $detected[0]
                    }
                    return $detected[0]
                }
            }
            else {
                $choice = Read-Host 'Type a number to select an installation, or press Enter for other options'
                $selectedIndex = 0
                if ([int]::TryParse($choice, [ref]$selectedIndex) -and $selectedIndex -ge 1 -and $selectedIndex -le $detected.Count) {
                    $script:Config.InstallationDirectory = $detected[$selectedIndex - 1]
                    if ($script:Config.Installations -is [System.Collections.IDictionary] -and $script:Channel) {
                        $script:Config.Installations[$script:Channel] = $script:Config.InstallationDirectory
                    }
                    return $detected[$selectedIndex - 1]
                }
            }
        }
        else {
            Write-Log 'No recognized Aseprite installation was found beside the updater.' Yellow
        }

        Write-Host 'Choose: [1] select an existing installation  [2] specify a new installation directory  [3] retry detection  [4] exit'
        switch ((Read-Host 'Select an option').Trim()) {
            '1' {
                $selected = Select-Folder 'Select an existing Aseprite installation folder.' (Split-Path -Parent ([IO.Path]::GetFullPath($BatPath)))
                if (-not $selected) { continue }
                if (-not (Test-AsepriteInstallation $selected)) {
                    Write-Log 'The selected folder does not contain both aseprite.exe and recognizable Aseprite data.' Red
                    continue
                }
                $script:Config.InstallationDirectory = [IO.Path]::GetFullPath($selected)
                if ($script:Config.Installations -is [System.Collections.IDictionary] -and $script:Channel) {
                    $script:Config.Installations[$script:Channel] = $script:Config.InstallationDirectory
                }
                return $script:Config.InstallationDirectory
            }
            '2' {
                $newPath = (Read-Host 'Enter the full path for the new installation directory').Trim().Trim('"')
                if ([string]::IsNullOrWhiteSpace($newPath)) { continue }
                $newPath = [IO.Path]::GetFullPath($newPath)
                if (Test-Path -LiteralPath $newPath -PathType Container) {
                    if (-not (Test-IsEmptyDirectory $newPath)) {
                        Write-Log 'The new installation directory already exists and is not empty. Choose an existing installation or another folder.' Red
                        continue
                    }
                }
                $script:Config.InstallationDirectory = $newPath
                if ($script:Config.Installations -is [System.Collections.IDictionary] -and $script:Channel) {
                    $script:Config.Installations[$script:Channel] = $newPath
                }
                return $newPath
            }
            '3' { continue }
            '4' { Stop-WithError 'Installation selection cancelled by the user.' }
            default { Write-Log 'Invalid selection.' Yellow }
        }
    }
}

function Test-BackupPayload {
    param([string]$Directory, $Metadata)

    if ($Metadata.Version -ne 1 -or -not $Metadata.InstallationDirectory -or -not $Metadata.Files) {
        return [pscustomobject]@{ IsValid = $false; Reason = 'Required backup metadata is missing.' }
    }
    if ($Metadata.PSObject.Properties.Name -contains 'ManagedBy' -and
        $Metadata.ManagedBy -ne 'AsepriteMasterUpdater') {
        return [pscustomobject]@{ IsValid = $false; Reason = 'Backup ownership metadata is not recognized.' }
    }
    $expectedHashes = ConvertTo-Hashtable $Metadata.Hashes
    if (-not ($expectedHashes -is [System.Collections.IDictionary])) {
        return [pscustomobject]@{ IsValid = $false; Reason = 'Backup SHA-256 manifest is missing or invalid.' }
    }
    $expectedFiles = @($Metadata.Files)
    if (@($expectedFiles | Select-Object -Unique).Count -ne $expectedFiles.Count -or
        $expectedHashes.Count -ne $expectedFiles.Count) {
        return [pscustomobject]@{ IsValid = $false; Reason = 'Backup file manifest contains duplicate paths or inconsistent hashes.' }
    }
    $actualManifest = Get-FileManifest $Directory
    [void]$actualManifest.Remove('aiu-backup.json')
    if ($expectedFiles.Count -ne $actualManifest.Count) {
        return [pscustomobject]@{ IsValid = $false; Reason = 'Backup contains missing or unlisted files.' }
    }
    foreach ($relativeValue in $expectedFiles) {
        $relative = [string]$relativeValue
        if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or
            $relative.Split([char[]]@('\', '/')) -contains '..') {
            return [pscustomobject]@{ IsValid = $false; Reason = "Unsafe relative file path: $relative" }
        }
        if (-not $actualManifest.ContainsKey($relative) -or
            -not $expectedHashes.ContainsKey($relative) -or
            $actualManifest[$relative] -ne [string]$expectedHashes[$relative]) {
            return [pscustomobject]@{ IsValid = $false; Reason = "Missing or mismatched SHA-256 for '$relative'." }
        }
    }
    if ($Metadata.PSObject.Properties.Name -contains 'ManagedFiles') {
        foreach ($relativeValue in @($Metadata.ManagedFiles)) {
            $relative = [string]$relativeValue
            if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or
                $relative.Split([char[]]@('\', '/')) -contains '..' -or $expectedFiles -notcontains $relative) {
                return [pscustomobject]@{ IsValid = $false; Reason = "Unsafe or unbacked managed-file entry: $relative" }
            }
        }
    }

    $hasDirectoryManifest = $Metadata.PSObject.Properties.Name -contains 'Directories'
    if ($hasDirectoryManifest) {
        $actualDirectories = @(
            Get-DirectoriesWithoutReparsePoints $Directory |
                ForEach-Object { $_.FullName.Substring((Get-NormalizedDirectoryPath $Directory).Length).TrimStart('\', '/') }
        )
        $expectedDirectories = @($Metadata.Directories)
        if (@($expectedDirectories | Select-Object -Unique).Count -ne $expectedDirectories.Count) {
            return [pscustomobject]@{ IsValid = $false; Reason = 'Backup directory manifest contains duplicate paths.' }
        }
        if ($actualDirectories.Count -ne $expectedDirectories.Count) {
            return [pscustomobject]@{ IsValid = $false; Reason = 'Backup directory structure does not match its manifest.' }
        }
        foreach ($relativeValue in $expectedDirectories) {
            $relative = [string]$relativeValue
            if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or
                $relative.Split([char[]]@('\', '/')) -contains '..' -or $actualDirectories -notcontains $relative) {
                return [pscustomobject]@{ IsValid = $false; Reason = "Unsafe or missing directory entry: $relative" }
            }
        }
    }

    $warning = ''
    if ($Metadata.PSObject.Properties.Name -notcontains 'ManagedFiles') {
        $warning = 'This legacy backup has no AIU-managed-file list; restored files will not be treated as managed.'
    }
    if (-not $hasDirectoryManifest) {
        if ($warning) { $warning += ' ' }
        $warning += 'This backup predates directory metadata; empty folders and directory timestamps cannot be verified.'
    }
    if ($Metadata.PSObject.Properties.Name -notcontains 'Complete') {
        if ($warning) { $warning += ' ' }
        $warning += 'This legacy backup has no completion marker; all available files passed SHA-256 verification.'
    }
    return [pscustomobject]@{ IsValid = $true; Reason = $warning }
}

function Install-StagedBuild {
    param(
        [string]$StageDirectory,
        [string]$DestinationDirectory,
        [string]$Commit,
        [string[]]$ManagedFilesToRecord = $null
    )

    if (-not (Test-Path -LiteralPath (Join-Path $StageDirectory 'aseprite.exe') -PathType Leaf)) {
        Stop-WithError 'The staged build does not contain aseprite.exe.'
    }
    Assert-SafeInstallDirectory $DestinationDirectory

    $stageManifest = Get-FileManifest $StageDirectory
    $existingExecutable = Test-Path -LiteralPath (Join-Path $DestinationDirectory 'aseprite.exe') -PathType Leaf
    $obsoleteFiles = @()
    $managedFiles = @(Read-InstallManifest $DestinationDirectory)
    if ($existingExecutable) {
        $destinationFullPath = Get-NormalizedDirectoryPath $DestinationDirectory
        $normalizedDestination = $destinationFullPath
        $protectedPaths = @(
            [IO.Path]::GetPathRoot($destinationFullPath),
            $env:USERPROFILE,
            [Environment]::GetFolderPath('Desktop'),
            [Environment]::GetFolderPath('MyDocuments')
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

        foreach ($relative in $managedFiles) {
            $relative = [string]$relative
            if (-not $stageManifest.ContainsKey($relative)) {
                $managedPath = [IO.Path]::GetFullPath((Join-Path $destinationFullPath $relative))
                if (-not $managedPath.StartsWith($normalizedDestination + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    Stop-WithError "The managed-file manifest path escapes the installation folder: $relative"
                }
                Assert-NoReparsePointInInstallPath $destinationFullPath $relative
                if (Test-Path -LiteralPath $managedPath -PathType Leaf) {
                    $obsoleteFiles += [pscustomobject]@{ FullName = $managedPath; Relative = $relative }
                }
            }
        }

        if ($obsoleteFiles.Count -gt 0) {
            foreach ($protectedPath in $protectedPaths) {
                if ((Get-NormalizedDirectoryPath $protectedPath).Equals(
                    $normalizedDestination,
                    [StringComparison]::OrdinalIgnoreCase
                )) {
                    Stop-WithError "Refusing to remove obsolete files from a protected folder: $DestinationDirectory"
                }
            }

            $normalizedStateRoot = Get-NormalizedDirectoryPath $script:StateRoot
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
        Assert-NoReparsePointInInstallPath $DestinationDirectory $relative
        if (Test-Path -LiteralPath $target -PathType Container) {
            Stop-WithError "A directory blocks installation of the staged file '$relative': $target"
        }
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
    $revisionLabel = if ($Commit) { $Commit.Substring(0, [Math]::Min(12, $Commit.Length)) } else { 'manual' }
    $backupDirectory = Join-Path $script:Config.BackupDirectory ("{0}-{1}-{2}" -f $timestamp, $revisionLabel, ([Guid]::NewGuid().ToString('N').Substring(0, 6)))
    if (Test-Path -LiteralPath $backupDirectory) {
        Stop-WithError "Refusing to reuse an existing backup path: $backupDirectory"
    }
    $changes = New-Object System.Collections.Generic.List[object]
    $backupFiles = New-Object 'System.Collections.Generic.List[string]'
    $backupHashes = @{}
    $backupFileTimestamps = @{}
    $backupDirectories = New-Object 'System.Collections.Generic.List[string]'
    $backupDirectoryTimestamps = @{}
    $installManifestPath = Get-InstallManifestPath $DestinationDirectory
    $hadInstallManifest = Test-Path -LiteralPath $installManifestPath -PathType Leaf
    $previousInstallManifest = $null
    if ($hadInstallManifest) { $previousInstallManifest = Get-Content -LiteralPath $installManifestPath -Raw -Encoding UTF8 }

    try {
        New-Item -ItemType Directory -Path $DestinationDirectory -Force | Out-Null
        $snapshotPaths = @{}
        $snapshotDirectories = @{}
        if (Test-Path -LiteralPath $DestinationDirectory -PathType Container) {
            foreach ($file in (Get-FilesWithoutReparsePoints $DestinationDirectory)) {
                $relative = $file.FullName.Substring($DestinationDirectory.TrimEnd('\').Length + 1)
                $snapshotPaths[$relative] = $file.FullName
                $backupFileTimestamps[$relative] = @{
                    CreationTimeUtc = $file.CreationTimeUtc.ToString('o')
                    LastWriteTimeUtc = $file.LastWriteTimeUtc.ToString('o')
                }
            }
            foreach ($directory in (Get-DirectoriesWithoutReparsePoints $DestinationDirectory)) {
                $relative = $directory.FullName.Substring($DestinationDirectory.TrimEnd('\').Length + 1)
                $snapshotDirectories[$relative] = $directory.FullName
                $backupDirectoryTimestamps[$relative] = @{
                    CreationTimeUtc = $directory.CreationTimeUtc.ToString('o')
                    LastWriteTimeUtc = $directory.LastWriteTimeUtc.ToString('o')
                }
            }
        }
        if ($snapshotPaths.ContainsKey('aiu-backup.json')) {
            Stop-WithError "Cannot safely create a backup because the installation contains the reserved metadata filename 'aiu-backup.json'."
        }
        if ($snapshotPaths.Count -gt 0 -or $snapshotDirectories.Count -gt 0) {
            if (Test-Path -LiteralPath $backupDirectory) {
                Stop-WithError "The unique backup path was occupied before backup creation: $backupDirectory"
            }
            New-Item -ItemType Directory -Path $backupDirectory | Out-Null
        }
        foreach ($relative in ($snapshotDirectories.Keys | Sort-Object { $_.Length })) {
            $backupPath = Join-Path $backupDirectory $relative
            New-Item -ItemType Directory -Path $backupPath -Force | Out-Null
            $backupDirectories.Add($relative)
        }
        foreach ($relative in ($snapshotPaths.Keys | Sort-Object)) {
            Assert-NoReparsePointInInstallPath $DestinationDirectory $relative
            $backup = Join-Path $backupDirectory $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
            $expectedHash = (Get-FileHash -LiteralPath $snapshotPaths[$relative] -Algorithm SHA256).Hash.ToLowerInvariant()
            Copy-Item -LiteralPath $snapshotPaths[$relative] -Destination $backup -Force
            $actualHash = (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actualHash -ne $expectedHash) { Stop-WithError "Backup verification failed for '$relative'." }
            $fileTimes = $backupFileTimestamps[$relative]
            [IO.File]::SetCreationTimeUtc($backup, [DateTime]::Parse([string]$fileTimes.CreationTimeUtc).ToUniversalTime())
            [IO.File]::SetLastWriteTimeUtc($backup, [DateTime]::Parse([string]$fileTimes.LastWriteTimeUtc).ToUniversalTime())
            $backupFiles.Add($relative)
            $backupHashes[$relative] = $expectedHash
        }
        foreach ($relative in ($snapshotDirectories.Keys | Sort-Object { $_.Length } -Descending)) {
            $backupPath = Join-Path $backupDirectory $relative
            $directoryTimes = $backupDirectoryTimestamps[$relative]
            [IO.Directory]::SetCreationTimeUtc($backupPath, [DateTime]::Parse([string]$directoryTimes.CreationTimeUtc).ToUniversalTime())
            [IO.Directory]::SetLastWriteTimeUtc($backupPath, [DateTime]::Parse([string]$directoryTimes.LastWriteTimeUtc).ToUniversalTime())
        }

        foreach ($relative in ($stageManifest.Keys | Sort-Object)) {
            $target = Join-Path $DestinationDirectory $relative
            Assert-NoReparsePointInInstallPath $DestinationDirectory $relative
            $backup = Join-Path $backupDirectory $relative
            $existed = Test-Path -LiteralPath $target -PathType Leaf
            if ($existed -and -not $backupHashes.ContainsKey($relative)) {
                New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
                $expectedHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
                Copy-Item -LiteralPath $target -Destination $backup -Force
                $actualHash = (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($actualHash -ne $expectedHash) { Stop-WithError "Backup verification failed for '$relative'." }
                $backupFiles.Add($relative)
                $backupHashes[$relative] = $expectedHash
            }
            $changes.Add([pscustomobject]@{
                Target = $target
                Backup = $backup
                Existed = $existed
                ExpectedHash = [string]$stageManifest[$relative]
            })
        }

        foreach ($file in $obsoleteFiles) {
            $backup = Join-Path $backupDirectory $file.Relative
            if (-not $backupHashes.ContainsKey($file.Relative)) {
                New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
                $expectedHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
                Copy-Item -LiteralPath $file.FullName -Destination $backup -Force
                $actualHash = (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($actualHash -ne $expectedHash) { Stop-WithError "Backup verification failed for '$($file.Relative)'." }
                $backupFiles.Add($file.Relative)
                $backupHashes[$file.Relative] = $expectedHash
            }
            $changes.Add([pscustomobject]@{
                Target = $file.FullName
                Backup = $backup
                Existed = $true
                ExpectedHash = $null
            })
        }

        if ($backupFiles.Count -gt 0) {
            $backupMetadata = @{
                Version = 1
                ManagedBy = 'AsepriteMasterUpdater'
                InstallationDirectory = [IO.Path]::GetFullPath($DestinationDirectory)
                SourceRevision = $Commit
                CreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
                Complete = $false
                Files = @($backupFiles.ToArray())
                Directories = @($backupDirectories.ToArray())
                FileTimestampsUtc = $backupFileTimestamps
                DirectoryTimestampsUtc = $backupDirectoryTimestamps
                ManagedFiles = @($managedFiles)
                Hashes = $backupHashes
            }
            $metadataPath = Join-Path $backupDirectory 'aiu-backup.json'
            Write-AtomicTextFile $metadataPath ($backupMetadata | ConvertTo-Json -Depth 12)
            $payloadCheck = Test-BackupPayload $backupDirectory (Get-Content -LiteralPath $metadataPath -Raw -Encoding UTF8 | ConvertFrom-Json)
            if (-not $payloadCheck.IsValid) {
                Stop-WithError "Backup verification failed: $($payloadCheck.Reason) The existing installation was not replaced."
            }
            $backupMetadata.Complete = $true
            Write-AtomicTextFile $metadataPath ($backupMetadata | ConvertTo-Json -Depth 12)
            $payloadCheck = Test-BackupPayload $backupDirectory (Get-Content -LiteralPath $metadataPath -Raw -Encoding UTF8 | ConvertFrom-Json)
            if (-not $payloadCheck.IsValid) { Stop-WithError "Completed backup verification failed: $($payloadCheck.Reason)" }
        }

        foreach ($file in $obsoleteFiles) {
            Assert-NoReparsePointInInstallPath $DestinationDirectory $file.Relative
            $currentHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($currentHash -ne [string]$backupHashes[$file.Relative]) {
                Stop-WithError "An obsolete managed file changed after it was backed up; preserving it and aborting cleanup: $($file.FullName)"
            }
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
        if ($null -ne $ManagedFilesToRecord) {
            Save-InstallManifest $DestinationDirectory @($ManagedFilesToRecord)
        }
        else {
            Save-InstallManifest $DestinationDirectory @($stageManifest.Keys)
        }
    }
    catch {
        Write-Log 'Installation failed. Rolling back files changed by this run...' Red
        $rollbackFailures = New-Object 'System.Collections.Generic.List[string]'
        $reverseChanges = $changes.ToArray()
        [Array]::Reverse($reverseChanges)
        foreach ($change in $reverseChanges) {
            try {
                if ($change.Existed -and (Test-Path -LiteralPath $change.Backup -PathType Leaf)) {
                    $backupHash = (Get-FileHash -LiteralPath $change.Backup -Algorithm SHA256).Hash.ToLowerInvariant()
                    if (Test-Path -LiteralPath $change.Target -PathType Leaf) {
                        $currentHash = (Get-FileHash -LiteralPath $change.Target -Algorithm SHA256).Hash.ToLowerInvariant()
                        if ($currentHash -eq $backupHash) { continue }
                        if (-not $change.ExpectedHash -or $currentHash -ne [string]$change.ExpectedHash) {
                            $rollbackFailures.Add($change.Target)
                            Write-Log "Rollback preserved a file changed outside this operation: $($change.Target)" Yellow
                            continue
                        }
                    }
                    elseif (Test-Path -LiteralPath $change.Target) {
                        $rollbackFailures.Add($change.Target)
                        Write-Log "Rollback preserved a non-file path at: $($change.Target)" Yellow
                        continue
                    }
                    New-Item -ItemType Directory -Path (Split-Path -Parent $change.Target) -Force | Out-Null
                    Copy-Item -LiteralPath $change.Backup -Destination $change.Target -Force
                    $restoredHash = (Get-FileHash -LiteralPath $change.Target -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($restoredHash -ne $backupHash) { $rollbackFailures.Add($change.Target) }
                }
                elseif (-not $change.Existed -and (Test-Path -LiteralPath $change.Target -PathType Leaf)) {
                    $currentHash = (Get-FileHash -LiteralPath $change.Target -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($currentHash -eq [string]$change.ExpectedHash) {
                        Remove-Item -LiteralPath $change.Target -Force
                        if (Test-Path -LiteralPath $change.Target -PathType Leaf) { $rollbackFailures.Add($change.Target) }
                    }
                    else {
                        $rollbackFailures.Add($change.Target)
                        Write-Log "Rollback preserved a file changed outside this operation: $($change.Target)" Yellow
                    }
                }
                elseif ($change.Existed) { $rollbackFailures.Add($change.Target) }
            }
            catch {
                $rollbackFailures.Add($change.Target)
                Write-Log "Rollback warning for $($change.Target): $($_.Exception.Message)" Yellow
            }
        }
        try {
            if ($hadInstallManifest) {
                Set-Content -LiteralPath $installManifestPath -Value $previousInstallManifest -Encoding UTF8
            }
            elseif (Test-Path -LiteralPath $installManifestPath -PathType Leaf) {
                Remove-Item -LiteralPath $installManifestPath -Force
            }
        }
        catch { Write-Log "Rollback warning for installation manifest: $($_.Exception.Message)" Yellow }
        if ($existingExecutable -and -not (Test-AsepriteInstallation $DestinationDirectory)) {
            $rollbackFailures.Add($DestinationDirectory)
        }
        if ($rollbackFailures.Count -gt 0) {
            Write-Log "Rollback could not be fully verified for: $($rollbackFailures -join ', ')" Red
        }
        else {
            Write-Log 'Rollback file verification completed successfully.' Green
        }
        throw
    }

    if (Test-Path -LiteralPath $backupDirectory -PathType Container) {
        if ($backupFiles.Count -gt 0) {
            $script:LastBackupDirectory = $backupDirectory
            Write-Log "Verified previous installation files backed up to: $backupDirectory" Green
            Apply-BackupRetention $backupDirectory
        }
        else {
            Write-Log "Backup staging contained no files to verify and was retained without being counted as a valid backup: $backupDirectory" Yellow
        }
    }
    return $true
}

function Get-BackupInventory {
    $backupRoot = [string]$script:Config.BackupDirectory
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { return @() }
    $items = @()
    foreach ($directory in (Get-ChildItem -LiteralPath $backupRoot -Directory -Force)) {
        if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            $items += [pscustomobject]@{ Directory = $directory.FullName; Status = 'Corrupted'; Reason = 'Backup folder is a junction or symbolic link.'; Metadata = $null; Size = [long]0 }
            continue
        }
        $metadataPath = Join-Path $directory.FullName 'aiu-backup.json'
        if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) {
            $items += [pscustomobject]@{ Directory = $directory.FullName; Status = 'Incomplete'; Reason = 'Backup metadata is missing.'; Metadata = $null; Size = Get-DirectorySize $directory.FullName }
            continue
        }
        try {
            $metadata = Get-Content -LiteralPath $metadataPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $payload = Test-BackupPayload $directory.FullName $metadata
            if (-not $payload.IsValid) {
                $items += [pscustomobject]@{ Directory = $directory.FullName; Status = 'Corrupted'; Reason = $payload.Reason; Metadata = $metadata; Size = Get-DirectorySize $directory.FullName }
                continue
            }
            $hasCompletionMarker = $metadata.PSObject.Properties.Name -contains 'Complete'
            $status = if (-not $hasCompletionMarker -or $metadata.Complete) { 'Valid' } else { 'Incomplete' }
            $reason = if ($hasCompletionMarker -and -not $metadata.Complete) {
                'Backup creation did not complete.'
            }
            else { [string]$payload.Reason }
            $items += [pscustomobject]@{
                Directory = $directory.FullName
                Status = $status
                Reason = $reason
                Metadata = $metadata
                Size = Get-DirectorySize $directory.FullName
            }
        }
        catch {
            $items += [pscustomobject]@{ Directory = $directory.FullName; Status = 'Corrupted'; Reason = $_.Exception.Message; Metadata = $null; Size = Get-DirectorySize $directory.FullName }
        }
    }
    return @($items | Sort-Object Status, Directory)
}

function Get-RecognizedBackups {
    return @(Get-BackupInventory | Where-Object { $_.Status -eq 'Valid' } |
        Sort-Object { $_.Metadata.CreatedUtc } -Descending)
}

function Invoke-BackupManager {
    while ($true) {
        $inventory = @(Get-BackupInventory)
        if ($inventory.Count -eq 0) {
            Write-Log "No AIU-managed backups were found in '$($script:Config.BackupDirectory)'." Yellow
            return
        }
        Write-Host ''
        Write-Host 'Backup inventory (only Valid backups can be restored or deleted):' -ForegroundColor Cyan
        $backups = @($inventory | Where-Object { $_.Status -eq 'Valid' } |
            Sort-Object { $_.Metadata.CreatedUtc } -Descending)
        foreach ($item in ($inventory | Where-Object { $_.Status -ne 'Valid' })) {
            Write-Host ("  [{0}] {1} | {2} | {3:N1} MiB | {4}" -f
                $item.Status, $item.Directory, $item.Reason, ($item.Size / 1MB), 'retained') -ForegroundColor Yellow
        }
        for ($index = 0; $index -lt $backups.Count; $index++) {
            $backup = $backups[$index]
            $warning = [string]$backup.Reason
            Write-Host ("  [Valid {0}] {1} | {2} | {3:N1} MiB | {4} {5}" -f
                ($index + 1), $backup.Metadata.SourceRevision, $backup.Metadata.CreatedUtc,
                ($backup.Size / 1MB), $backup.Metadata.InstallationDirectory, $warning)
        }
        if ($backups.Count -eq 0) {
            Write-Log 'No complete, verified backups are available to restore or delete. Incomplete/corrupted folders were retained.' Yellow
            return
        }
        Write-Host '[R]estore  [D]elete  [Q]uit'
        switch ((Read-Host 'Choose an action').Trim().ToLowerInvariant()) {
            'r' {
                $choice = Read-Host 'Backup number to restore'
                $selectedIndex = 0
                if (-not [int]::TryParse($choice, [ref]$selectedIndex) -or $selectedIndex -lt 1 -or $selectedIndex -gt $backups.Count) {
                    Write-Log 'Invalid backup selection.' Yellow
                    continue
                }
                Restore-ManagedBackup $backups[$selectedIndex - 1]
            }
            'd' {
                $choice = Read-Host 'Backup number to delete'
                $selectedIndex = 0
                if (-not [int]::TryParse($choice, [ref]$selectedIndex) -or $selectedIndex -lt 1 -or $selectedIndex -gt $backups.Count) {
                    Write-Log 'Invalid backup selection.' Yellow
                    continue
                }
                $selected = $backups[$selectedIndex - 1]
                if (Confirm-Action "Permanently delete backup '$($selected.Directory)'?" $false) {
                    if (Remove-VerifiedBackup $selected.Directory) {
                        Write-Log "Deleted backup: $($selected.Directory)" Green
                    }
                    else {
                        Write-Log "Backup no longer verifies and was retained: $($selected.Directory)" Yellow
                    }
                }
            }
            'q' { return }
            default { Write-Log 'Choose R, D, or Q.' Yellow }
        }
    }
}

function Restore-ManagedBackup {
    param($Backup)

    $selectedPath = Get-NormalizedDirectoryPath ([string]$Backup.Directory)
    $verifiedEntry = @(Get-BackupInventory | Where-Object {
        (Get-NormalizedDirectoryPath $_.Directory).Equals(
            $selectedPath, [StringComparison]::OrdinalIgnoreCase
        )
    } | Select-Object -First 1)
    if ($verifiedEntry.Count -eq 0 -or $verifiedEntry[0].Status -ne 'Valid') {
        Stop-WithError 'The selected backup is no longer complete and verified; it cannot be restored.'
    }
    $Backup = $verifiedEntry[0]
    $metadata = $Backup.Metadata
    $payloadCheck = Test-BackupPayload $Backup.Directory $metadata
    if (-not $payloadCheck.IsValid -or
        (($metadata.PSObject.Properties.Name -contains 'Complete') -and -not $metadata.Complete)) {
        Stop-WithError "This backup is no longer complete and verified; it cannot be restored. $($payloadCheck.Reason)"
    }
    $hashes = ConvertTo-Hashtable $metadata.Hashes
    $fileTimestamps = ConvertTo-Hashtable $metadata.FileTimestampsUtc
    $directoryTimestamps = ConvertTo-Hashtable $metadata.DirectoryTimestampsUtc
    $installDirectory = [IO.Path]::GetFullPath([string]$metadata.InstallationDirectory)
    Assert-SafeInstallDirectory $installDirectory

    $managedFilesToRestore = New-Object 'System.Collections.Generic.List[string]'
    if ($metadata.PSObject.Properties.Name -notcontains 'ManagedFiles') {
        Write-Log 'This legacy backup has no AIU-managed-file list. Restored files will not be marked as AIU-managed; unknown files will be preserved and obsolete-file cleanup may be limited.' Yellow
    }
    foreach ($relativeValue in @($metadata.ManagedFiles)) {
        $relative = [string]$relativeValue
        if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or
            $relative.Split([char[]]@('\', '/')) -contains '..' -or @($metadata.Files) -notcontains $relative) {
            Stop-WithError "Backup metadata contains an unsafe managed-file path: $relative"
        }
        $managedFilesToRestore.Add($relative)
    }

    $stageDirectory = Join-Path $script:Config.TemporaryDirectory ("restore-" + [Guid]::NewGuid().ToString('N'))
    $restoreBuildDirectory = [string]$script:Config.BuildDirectory
    if (-not $restoreBuildDirectory -and $script:Config.SourceDirectory) {
        $restoreBuildDirectory = Join-Path $script:Config.SourceDirectory '.build\AsepriteMasterUpdater'
    }
    Assert-ConfiguredDirectoryLayout `
        -InstallationDirectory $installDirectory `
        -SourceDirectory ([string]$script:Config.SourceDirectory) `
        -BuildDirectory $restoreBuildDirectory `
        -StagingDirectory $stageDirectory
    if ($payloadCheck.Reason) { Write-Log $payloadCheck.Reason Yellow }
    if (-not (Confirm-Action "Restore revision $($metadata.SourceRevision) to '$installDirectory'? The current installation will be backed up first." $false)) { return }

    New-Item -ItemType Directory -Path $stageDirectory -Force | Out-Null
    $temporaryMarker = "$stageDirectory.aiu-temp.json"
    @{ ManagedBy = 'AsepriteMasterUpdater'; Type = 'backup-restore'; Complete = $false; Files = @(); Hashes = @{} } |
        ConvertTo-Json |
        Set-Content -LiteralPath $temporaryMarker -Encoding UTF8
    try {
        $restoreDirectories = @()
        if ($metadata.PSObject.Properties.Name -contains 'Directories') {
            $restoreDirectories = @($metadata.Directories)
        }
        else {
            Write-Log 'This backup predates directory metadata; empty directories and their timestamps cannot be restored.' Yellow
            foreach ($relativeFile in @($metadata.Files)) {
                $parent = Split-Path -Parent ([string]$relativeFile)
                while ($parent) {
                    if ($restoreDirectories -notcontains $parent) { $restoreDirectories += $parent }
                    $parent = Split-Path -Parent $parent
                }
            }
        }
        foreach ($relativeDirectoryValue in $restoreDirectories) {
            $relativeDirectory = [string]$relativeDirectoryValue
            if ([string]::IsNullOrWhiteSpace($relativeDirectory) -or [IO.Path]::IsPathRooted($relativeDirectory) -or
                $relativeDirectory.Split([char[]]@('\', '/')) -contains '..') {
                Stop-WithError "Backup metadata contains an unsafe directory path: $relativeDirectory"
            }
            Assert-NoReparsePointInInstallPath $installDirectory $relativeDirectory
            New-Item -ItemType Directory -Path (Join-Path $stageDirectory $relativeDirectory) -Force | Out-Null
        }
        foreach ($relativeValue in @($metadata.Files)) {
            $relative = [string]$relativeValue
            if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or
                $relative.Split([char[]]@('\', '/')) -contains '..') {
                Stop-WithError "Backup metadata contains an unsafe file path: $relative"
            }
            $source = [IO.Path]::GetFullPath((Join-Path $Backup.Directory $relative))
            if (-not $source.StartsWith((Get-NormalizedDirectoryPath $Backup.Directory) + '\', [StringComparison]::OrdinalIgnoreCase)) {
                Stop-WithError "Backup path escapes its directory: $relative"
            }
            if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
                Stop-WithError "Backup is incomplete; required file is missing: $source"
            }
            $expectedHash = [string]$hashes[$relative]
            $actualHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
            if (-not $expectedHash -or $actualHash -ne $expectedHash.ToLowerInvariant()) {
                Stop-WithError "Backup verification failed for '$relative'."
            }
            $destination = Join-Path $stageDirectory $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
            Copy-Item -LiteralPath $source -Destination $destination -Force
            if ($fileTimestamps -and $fileTimestamps.ContainsKey($relative)) {
                $fileTimes = $fileTimestamps[$relative]
                [IO.File]::SetCreationTimeUtc($destination, [DateTime]::Parse([string]$fileTimes.CreationTimeUtc).ToUniversalTime())
                [IO.File]::SetLastWriteTimeUtc($destination, [DateTime]::Parse([string]$fileTimes.LastWriteTimeUtc).ToUniversalTime())
            }
        }
        if ($directoryTimestamps) {
            foreach ($relativeDirectory in ($restoreDirectories | Sort-Object { ([string]$_).Length } -Descending)) {
                if ($directoryTimestamps.ContainsKey([string]$relativeDirectory)) {
                    $directoryTimes = $directoryTimestamps[[string]$relativeDirectory]
                    $directoryPath = Join-Path $stageDirectory ([string]$relativeDirectory)
                    [IO.Directory]::SetCreationTimeUtc($directoryPath, [DateTime]::Parse([string]$directoryTimes.CreationTimeUtc).ToUniversalTime())
                    [IO.Directory]::SetLastWriteTimeUtc($directoryPath, [DateTime]::Parse([string]$directoryTimes.LastWriteTimeUtc).ToUniversalTime())
                }
            }
        }
        if (-not (Test-AsepriteInstallation $stageDirectory)) {
            Stop-WithError 'The selected backup does not contain a valid Aseprite executable and recognizable data directory.'
        }
        $restoreManifest = Get-FileManifest $stageDirectory
        @{
            ManagedBy = 'AsepriteMasterUpdater'
            Type = 'backup-restore'
            Complete = $true
            Files = @($restoreManifest.Keys)
            Directories = @($restoreDirectories)
            Hashes = $restoreManifest
        } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temporaryMarker -Encoding UTF8
        [void](Install-StagedBuild $stageDirectory $installDirectory ([string]$metadata.SourceRevision) -ManagedFilesToRecord @($managedFilesToRestore.ToArray()))
        if (-not (Test-AsepriteInstallation $installDirectory)) {
            Stop-WithError 'The restored files failed installation validation.'
        }
        if ($fileTimestamps) {
            foreach ($relativeFile in @($metadata.Files)) {
                $relativeFile = [string]$relativeFile
                if (-not $fileTimestamps.ContainsKey($relativeFile)) { continue }
                $targetFile = Join-Path $installDirectory $relativeFile
                Assert-NoReparsePointInInstallPath $installDirectory $relativeFile
                if (Test-Path -LiteralPath $targetFile -PathType Leaf) {
                    $fileTimes = $fileTimestamps[$relativeFile]
                    [IO.File]::SetCreationTimeUtc($targetFile, [DateTime]::Parse([string]$fileTimes.CreationTimeUtc).ToUniversalTime())
                    [IO.File]::SetLastWriteTimeUtc($targetFile, [DateTime]::Parse([string]$fileTimes.LastWriteTimeUtc).ToUniversalTime())
                }
            }
        }
        foreach ($relativeDirectory in $restoreDirectories) {
            $targetDirectory = Join-Path $installDirectory ([string]$relativeDirectory)
            Assert-NoReparsePointInInstallPath $installDirectory ([string]$relativeDirectory)
            New-Item -ItemType Directory -Path $targetDirectory -Force | Out-Null
            if ($directoryTimestamps -and $directoryTimestamps.ContainsKey([string]$relativeDirectory)) {
                $directoryTimes = $directoryTimestamps[[string]$relativeDirectory]
                [IO.Directory]::SetCreationTimeUtc($targetDirectory, [DateTime]::Parse([string]$directoryTimes.CreationTimeUtc).ToUniversalTime())
                [IO.Directory]::SetLastWriteTimeUtc($targetDirectory, [DateTime]::Parse([string]$directoryTimes.LastWriteTimeUtc).ToUniversalTime())
            }
        }
        Write-Log "Restored Aseprite revision $($metadata.SourceRevision) to $installDirectory" Green
    }
    finally {
        if (Test-ValidatedRestoreTemp $stageDirectory) {
            Remove-Item -LiteralPath $stageDirectory -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $temporaryMarker -Force -ErrorAction SilentlyContinue
        }
        else {
            Write-Log "Restore staging is incomplete or changed and was retained for inspection: $stageDirectory" Yellow
        }
    }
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
    param([string]$Executable, [string]$Channel = 'main')
    $shortcutName = switch ($Channel) {
        'beta' { 'Aseprite - Beta.lnk' }
        'stable' { 'Aseprite - Stable.lnk' }
        default { 'Aseprite.lnk' }
    }
    if ($null -eq $script:Config.DesktopShortcut) {
        $script:Config.DesktopShortcut = Confirm-Action 'Create a Desktop shortcut?' $true
    }
    $desktopChoice = [bool]$script:Config.DesktopShortcut
    if ($desktopChoice) {
        $desktop = [Environment]::GetFolderPath('Desktop')
        Create-Shortcut (Join-Path $desktop $shortcutName) $Executable
        Write-Log 'Desktop shortcut created.' Green
    }
    if ($null -eq $script:Config.StartMenuShortcut) {
        $script:Config.StartMenuShortcut = Confirm-Action 'Create a Start Menu shortcut?' $true
    }
    $startMenuChoice = [bool]$script:Config.StartMenuShortcut
    if ($startMenuChoice) {
        $startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
        if (-not (Test-Path -LiteralPath $startMenu -PathType Container)) {
            New-Item -ItemType Directory -Path $startMenu -Force | Out-Null
        }
        Create-Shortcut (Join-Path $startMenu $shortcutName) $Executable
        Write-Log 'Start Menu shortcut created.' Green
    }
    Save-Config
}

function Reset-Configuration {
    $script:Config = Get-DefaultConfig
    $script:State.Remove('SourceDir')
    $script:State.Remove('InstallDir')
    Save-State
    Save-Config
    Write-Host 'Preferences reset. Installations, backups, dependency caches, build files, and logs were retained.' -ForegroundColor Green
}

function Main {
    New-Item -ItemType Directory -Path $script:StateRoot -Force | Out-Null
    $script:State = Read-State
    if ($ResetConfig) {
        Reset-Configuration
        return
    }
    else {
        $script:Config = Read-Config
    }
    Assert-ConfiguredDirectoryLayout
    $logConfigurationChanged = $false
    if (Test-Path -LiteralPath $script:Config.LogDirectory -PathType Leaf) {
        Write-Log "Configured log path is a file, not a directory: $($script:Config.LogDirectory)" Yellow
        $replacement = Select-Folder 'Select an existing log directory.' ([Environment]::GetFolderPath('MyDocuments'))
        if (-not $replacement) { Stop-WithError 'No valid log directory was selected.' }
        $script:Config.LogDirectory = [IO.Path]::GetFullPath($replacement)
        $logConfigurationChanged = $true
    }
    elseif (-not (Test-Path -LiteralPath $script:Config.LogDirectory -PathType Container)) {
        if (Confirm-Action "Create missing log directory '$($script:Config.LogDirectory)'?" $true) {
            New-Item -ItemType Directory -Path $script:Config.LogDirectory -Force | Out-Null
        }
        else {
            $replacement = Select-Folder 'Select an existing log directory.' ([Environment]::GetFolderPath('MyDocuments'))
            if (-not $replacement) { Stop-WithError 'No log directory was selected.' }
            $script:Config.LogDirectory = [IO.Path]::GetFullPath($replacement)
            $logConfigurationChanged = $true
        }
    }
    Assert-ConfiguredDirectoryLayout
    if ($logConfigurationChanged) { Save-Config }
    Set-ConfiguredLogDirectory
    if ($Configure) {
        Configure-Directories
        return
    }
    if ($ManageBackups) {
        Assert-ConfiguredDirectoryLayout
        Invoke-BackupManager
        return
    }

    if (-not $Clean) {
        while ($true) {
            Write-Host ''
            Write-Host 'Aseprite Installer Updater' -ForegroundColor Cyan
            Write-Host '[Enter] Start/update Aseprite   [C] Configure AIU   [B] Manage backups   [R] Reset configuration   [Q] Quit'
            $menuChoice = (Read-Host 'Choose an option').Trim().ToLowerInvariant()
            switch ($menuChoice) {
                '' {
                    break
                }
                'c' {
                    Configure-Directories
                    return
                }
                'b' {
                    Assert-ConfiguredDirectoryLayout
                    Invoke-BackupManager
                    return
                }
                'r' {
                    Reset-Configuration
                    return
                }
                'q' {
                    Write-Host 'No changes made.' -ForegroundColor Gray
                    return
                }
                default {
                    Write-Log 'Choose Enter, C, B, R, or Q.' Yellow
                }
            }
            if ($menuChoice -eq '') { break }
        }
    }

    Write-Host ''
    Write-Host 'Aseprite Master Updater' -ForegroundColor Cyan
    Write-Host 'Unofficial community utility. Not affiliated with Aseprite.' -ForegroundColor DarkGray
    Write-Host 'This tool builds Aseprite from the official source repository.' -ForegroundColor DarkGray

    Write-Stage '1/9' 'Load settings and check Windows'
    if ([Environment]::OSVersion.Version.Build -lt 22000) {
        Write-Log 'Aseprite currently documents Windows 11 as its supported Windows build platform. This computer appears to be running Windows 10; the build may not be supported.' Yellow
    }
    if (-not $script:State.Branch) { $script:State.Branch = $script:Config.PreferredChannel }
    if (-not $script:State.SourceDir) { $script:State.SourceDir = '' }

    $savedBranch = [string]$script:Config.PreferredChannel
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
    $script:Config.PreferredChannel = $branch
    $script:Channel = $branch

    $script:SourceDir = Select-SourceDirectory
    $script:SourceDir = [IO.Path]::GetFullPath($script:SourceDir)
    $script:Config.SourceDirectory = $script:SourceDir
    $script:InstallDir = Select-InstallDirectory
    Assert-SafeInstallDirectory $script:InstallDir
    Assert-ConfiguredDirectoryLayout `
        -InstallationDirectory $script:InstallDir `
        -SourceDirectory $script:SourceDir `
        -BuildDirectory (Get-BuildCacheDirectory) `
        -StagingDirectory (Join-Path $script:Config.TemporaryDirectory 'staging')
    $script:Config.InstallationDirectory = $script:InstallDir
    $script:Config.Installations[$branch] = $script:InstallDir
    Save-Config
    Write-Host ''
    Write-Host 'Configuration summary' -ForegroundColor Cyan
    Write-Host "  Channel:       $branch"
    Write-Host "  Source:        $script:SourceDir"
    Write-Host "  Installation:  $script:InstallDir"
    Write-Host "  Build:         $(Get-BuildCacheDirectory)"
    Write-Host "  Dependencies:  $($script:Config.DependencyCacheDirectory)"
    Write-Host "  Backups:       $($script:Config.BackupDirectory)"
    if (-not (Confirm-Action 'Continue with these settings?' $true)) { Stop-WithError 'Operation cancelled before dependencies or build files were changed.' }

    Write-Stage '2/9' 'Locate or install Git for Windows'
    Ensure-Git

    Write-Stage '3/9' 'Verify and update Aseprite source repository'
    $commit = Ensure-SourceRepository $branch
    Write-Log "Source revision: $commit" Green

    $stageDirectory = Join-Path $script:Config.TemporaryDirectory ("staging\" + $commit.Substring(0, [Math]::Min(12, $commit.Length)))
    if (-not $Clean -and $script:InstallDir -and (Test-InstalledBuildMatchesStage $stageDirectory $script:InstallDir $commit)) {
        $script:State.Branch = $branch
        $script:State.SourceDir = $script:SourceDir
        $script:State.LastBuiltCommit = $commit
        Save-State
        Save-Config
        Write-Log 'Installed Aseprite files match the verified staging for this source revision; no rebuild or dependency download is needed.' Green
        Offer-Shortcuts (Join-Path $script:InstallDir 'aseprite.exe') $branch
        Report-UnclassifiedFiles
        Write-FinalSummary $branch $commit $script:InstallDir
        if (Confirm-Action 'Launch Aseprite now?' $false) {
            Start-Process -FilePath (Join-Path $script:InstallDir 'aseprite.exe')
        }
        return
    }
    Write-Log 'Aseprite needs to be built or the installed files do not match the current source.' Cyan

    foreach ($setting in @(
        @{ Key = 'DependencyCacheDirectory'; Label = 'dependency cache' },
        @{ Key = 'TemporaryDirectory'; Label = 'temporary files' },
        @{ Key = 'BackupDirectory'; Label = 'backups' }
    )) {
        $directory = [string]$script:Config[$setting.Key]
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            if (Test-Path -LiteralPath $directory -PathType Leaf) {
                Stop-WithError "A required updater directory path is occupied by a file: $directory"
            }
            if (Confirm-Action "Create required updater $($setting.Label) directory '$directory'?" $true) {
                New-Item -ItemType Directory -Path $directory -Force | Out-Null
            }
            else {
                $replacement = Select-Folder ("Select an existing " + $setting.Label + ' directory.') ([Environment]::GetFolderPath('MyDocuments'))
                if (-not $replacement) { Stop-WithError "No valid $($setting.Label) directory was selected." }
                $script:Config[$setting.Key] = [IO.Path]::GetFullPath($replacement)
            }
        }
    }
    Assert-ConfiguredDirectoryLayout `
        -InstallationDirectory $script:InstallDir `
        -SourceDirectory $script:SourceDir `
        -BuildDirectory (Get-BuildCacheDirectory) `
        -StagingDirectory (Join-Path $script:Config.TemporaryDirectory 'staging')
    Save-Config
    Clean-AbandonedTemporaryRuns
    Invoke-DiskSpacePreflight (Get-BuildCacheDirectory) $script:InstallDir

    Write-Stage '4/9' 'Check Visual Studio and Windows SDK'
    $visualStudio = Ensure-VisualStudio
    Import-VsEnvironment $visualStudio

    $gitDirectory = Split-Path -Parent (Split-Path -Parent $script:GitPath)
    $gitBashCandidates = @(
        (Join-Path $gitDirectory 'bin\bash.exe'),
        (Join-Path $gitDirectory 'usr\bin\bash.exe'),
        (Join-Path (Split-Path -Parent $script:GitPath) '..\bin\bash.exe')
    )
    $gitBash = $gitBashCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $gitBash) { Stop-WithError 'Git Bash (bash.exe) was not found in the Git for Windows installation.' }

    Write-Stage '5/9' 'Discover and prepare required dependencies'
    $dependencies = Resolve-Dependencies $gitBash
    $cmake = $dependencies.CMake
    $ninja = $dependencies.Ninja
    # CMake's Ninja generator resolves ninja.exe through PATH unless explicitly set.
    $env:PATH = (Split-Path -Parent $ninja) + ';' + $env:PATH

    Write-Stage '6/9' 'Prepare the matching Skia dependency'
    $skia = $dependencies.Skia

    Write-Stage '7/9' 'Configure and build Aseprite'
    $buildDirectory = Get-BuildCacheDirectory
    Initialize-BuildDirectory $buildDirectory -Clean:$Clean
    Validate-BuildCache $buildDirectory $cmake $ninja $skia.Root $skia.LibraryDir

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
    Write-BuildOwnershipMarker $buildDirectory -Complete

    $builtExecutable = Join-Path $buildDirectory 'bin\aseprite.exe'
    if (-not (Test-Path -LiteralPath $builtExecutable -PathType Leaf)) {
        Stop-WithError "Build completed, but aseprite.exe was not found at the expected location: $builtExecutable"
    }

    Write-Stage '8/9' 'Stage, verify, back up, and install'
    $stageMarker = "$stageDirectory.aiu-stage.json"
    if (Test-Path -LiteralPath $stageDirectory -PathType Container) {
        if (-not (Test-Path -LiteralPath $stageMarker -PathType Leaf)) {
            Stop-WithError "Refusing to replace unclassified staging files: $stageDirectory"
        }
        $existingStageManifest = Get-ValidatedStageManifest $stageDirectory $commit
        if (-not $existingStageManifest) {
            Stop-WithError "Refusing to remove changed or unclassified staging files: $stageDirectory"
        }
        Remove-Item -LiteralPath $stageDirectory -Recurse -Force
        Remove-Item -LiteralPath $stageMarker -Force
    }
    New-Item -ItemType Directory -Path $stageDirectory -Force | Out-Null
    Copy-Item -Path (Join-Path $buildDirectory 'bin\*') -Destination $stageDirectory -Recurse -Force

    if (-not (Test-AsepriteInstallation $stageDirectory)) {
        Stop-WithError 'The build output does not contain a valid Aseprite executable and recognizable data directory.'
    }
    $stageManifest = Get-FileManifest $stageDirectory
    $stageDirectories = @(
        Get-DirectoriesWithoutReparsePoints $stageDirectory |
            ForEach-Object { $_.FullName.Substring((Get-NormalizedDirectoryPath $stageDirectory).Length).TrimStart('\', '/') }
    )
    @{
        ManagedBy = 'AsepriteMasterUpdater'
        SourceRevision = $commit
        Files = @($stageManifest.Keys)
        Directories = $stageDirectories
        Hashes = $stageManifest
    } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $stageMarker -Encoding UTF8
    $builtHash = (Get-FileHash -LiteralPath $builtExecutable -Algorithm SHA256).Hash.ToLowerInvariant()
    $stagedExecutable = Join-Path $stageDirectory 'aseprite.exe'
    $stagedHash = (Get-FileHash -LiteralPath $stagedExecutable -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($builtHash -ne $stagedHash) { Stop-WithError 'Staged executable SHA-256 does not match the freshly built executable.' }

    $didInstall = Install-StagedBuild $stageDirectory $script:InstallDir $commit

    Write-Stage '9/9' 'Save settings and finish'
    $script:State.Branch = $branch
    $script:State.SourceDir = $script:SourceDir
    $script:State.InstallDir = $script:InstallDir
    $script:State.LastBuiltCommit = $commit
    $script:State.LastSkiaTag = $skia.Tag
    $script:State.LastBuiltUtc = (Get-Date).ToUniversalTime().ToString('o')
    Save-State
    $script:Config.InstallationDirectory = $script:InstallDir
    $script:Config.Installations[$branch] = $script:InstallDir
    Save-Config

    $installedExecutable = Join-Path $script:InstallDir 'aseprite.exe'
    if (-not (Test-Path -LiteralPath $installedExecutable -PathType Leaf)) {
        Stop-WithError 'The installation step finished, but the installed aseprite.exe is missing.'
    }
    if (-not (Test-AsepriteInstallation $script:InstallDir)) {
        Stop-WithError 'The installed folder failed validation; it must contain aseprite.exe and recognizable Aseprite data.'
    }

    Offer-Shortcuts $installedExecutable $branch
    Offer-DependencyCleanup
    Report-UnclassifiedFiles
    Write-FinalSummary $branch $commit $script:InstallDir

    Write-Host ''
    if ($didInstall) { Write-Log 'Aseprite was installed/updated successfully.' Green }
    else { Write-Log 'Aseprite was already up to date.' Green }
    Write-Log "Installed executable: $installedExecutable" Green
    if (Confirm-Action 'Launch Aseprite now?' $false) {
        Start-Process -FilePath $installedExecutable
    }
}

try {
    $script:Mutex = New-Object -TypeName System.Threading.Mutex -ArgumentList @($false, 'Local\AsepriteMasterUpdater')
    $script:MutexHeld = $script:Mutex.WaitOne(0)
    if (-not $script:MutexHeld) {
        Stop-WithError 'Another Aseprite Installer Updater process is already running.'
    }
    Main
}
catch {
    $script:ExitCode = 1
    Write-Log "ERROR: $($_.Exception.Message)" Red
    Write-Host 'The updater stopped. No running Aseprite process was force-terminated.' -ForegroundColor Yellow
}
finally {
    if ($script:MutexHeld -and $script:Mutex) {
        try { $script:Mutex.ReleaseMutex() } catch { }
    }
    if ($script:Mutex) { $script:Mutex.Dispose() }
    Write-Host ''
    Write-Host "Log file: $script:LogFile" -ForegroundColor DarkGray
}

exit $script:ExitCode
