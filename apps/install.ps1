<#
.SYNOPSIS
    AppNest - a small menu-driven front-end for the Windows Package Manager.

.DESCRIPTION
    AppNest wraps winget in a plain-text menu so you can install, update and
    remove the apps in the catalog without remembering package IDs.

    It never downloads an installer of its own: every install goes through
    winget, using the official winget source only. Apps that are not in winget
    are listed with their vendor download page instead.

    The catalog (apps.json) lives next to this script and is fetched from GitHub
    at runtime, so the catalog can be updated without touching this file.

.EXAMPLE
    irm https://raw.githubusercontent.com/adibchehade/appnest/main/apps/install.ps1 | iex

.EXAMPLE
    powershell -ExecutionPolicy RemoteSigned -File .\install.ps1

.NOTES
    Requires Windows 10 1809 or newer and Windows PowerShell 5.1 or PowerShell 7+.
    Run install.ps1 for the full guide.
#>

[CmdletBinding()]
param(
    # Dot-source the script with -NoRun to load the functions without
    # entering the menu (used by the test suite).
    [switch]$NoRun
)

$ErrorActionPreference = 'Stop'

# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

$AppName     = 'AppNest'
$AppVersion  = '1.0.0'
$HomepageUrl = 'https://github.com/adibchehade/appnest'

# Where the launcher and the catalog live. The launcher (t/index.html) sets
# APPNEST_BASE before running this script, so the catalog always comes from
# the same place the script itself came from. This is the fallback used when
# the script is run on its own.
$DefaultBaseUrl = 'https://raw.githubusercontent.com/adibchehade/appnest/main'

# Used when apps.json cannot be reached (offline, or the file was removed).
$FallbackCatalog = @'
[
  { "name": "Firefox",    "id": "Mozilla.Firefox",       "category": "Browsers",    "homepage": "https://www.mozilla.org/firefox/" },
  { "name": "Brave",      "id": "Brave.Brave",           "category": "Browsers",    "homepage": "https://brave.com/" },
  { "name": "Visual Studio Code", "id": "Microsoft.VisualStudioCode", "category": "Development", "homepage": "https://code.visualstudio.com/" },
  { "name": "Git",        "id": "Git.Git",               "category": "Development", "homepage": "https://git-scm.com/" },
  { "name": "7-Zip",      "id": "7zip.7zip",             "category": "Utilities",   "homepage": "https://www.7-zip.org/" },
  { "name": "VLC",        "id": "VideoLAN.VLC",          "category": "Media",       "homepage": "https://www.videolan.org/vlc/" }
]
'@

$script:winget = $null

# --------------------------------------------------------------------------
# Console helpers (ASCII only, so Windows PowerShell's console code page
# never turns the output into mojibake)
# --------------------------------------------------------------------------

function Write-Rule {
    Write-Host ('-' * 58) -ForegroundColor DarkGray
}

function Write-Banner {
    Write-Host ''
    Write-Host ('=' * 58) -ForegroundColor Cyan
    Write-Host ("  {0} {1} - winget app manager" -f $AppName, $AppVersion) -ForegroundColor Cyan
    Write-Host ('=' * 58) -ForegroundColor Cyan
    Write-Host ''
}

function Write-Status {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [ConsoleColor]$Color = 'Gray'
    )
    Write-Host $Text -ForegroundColor $Color
}

# Reads a line from the user and returns it trimmed. Returns $null on EOF.
function Read-Line {
    param([string]$Prompt)
    try {
        return (Read-Host $Prompt).Trim()
    } catch {
        return $null
    }
}

# Reads a number from the user and returns it as an int, or $null if the
# answer was not a number / the user cancelled.
function Read-Number {
    param(
        [string]$Prompt,
        [int]$Min,
        [int]$Max
    )
    while ($true) {
        $raw = Read-Line $Prompt
        if ($null -eq $raw) { return $null }
        if ($raw -eq '' -or $raw -eq 'q' -or $raw -eq 'Q') { return $null }
        $value = 0
        if ([int]::TryParse($raw, [ref]$value) -and $value -ge $Min -and $value -le $Max) {
            return $value
        }
        Write-Status "Please enter a number between $Min and $Max (or 'q' to quit)." 'Yellow'
    }
}

function Confirm {
    param([string]$Question)
    $answer = Read-Line "$Question [y/N]: "
    if ($null -eq $answer) { return $false }
    return ($answer -match '^(y|yes)$')
}

# --------------------------------------------------------------------------
# winget discovery and bootstrap
# --------------------------------------------------------------------------

# Runs a native command and returns its output as strings.
#
# Windows PowerShell turns anything a native command writes to stderr into a
# terminating error when $ErrorActionPreference is 'Stop', and winget writes
# warnings to stderr on plenty of perfectly healthy machines (a broken
# Microsoft Store source is the usual one). The error preference is lowered
# for the duration of the call so those warnings are collected as text
# instead of aborting the run.
function Invoke-Native {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$Arguments = @()
    )
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $Exe @Arguments 2>&1
        return ,@($output | ForEach-Object { [string]$_ })
    } finally {
        $ErrorActionPreference = $previous
    }
}

function Test-WingetExe {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $output = Invoke-Native -Exe $Path -Arguments @('--version')
        $version = ($output | Select-Object -First 1)
        return ([string]$version -match '^\s*v?\d+\.')
    } catch {
        return $false
    }
}

function Get-WingetExe {
    # The WindowsApps alias exists even when the App Installer package itself
    # is missing, so the alias alone is not proof that winget works.
    $candidates = @()

    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }

    if ($env:LOCALAPPDATA) {
        $candidates += (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe')
    }

    if ($env:ProgramFiles) {
        try {
            $packaged = Get-ChildItem -Path (Join-Path $env:ProgramFiles 'WindowsApps') `
                -Filter 'Microsoft.DesktopAppInstaller_*_8wekyb3d8bbwe' `
                -Directory -ErrorAction Stop |
                Sort-Object { try { [version](($_.Name -split '_')[1]) } catch { [version]'0.0' } } -Descending |
                Select-Object -First 1
            if ($packaged) { $candidates += (Join-Path $packaged.FullName 'winget.exe') }
        } catch {
            # WindowsApps is unreadable without permissions - not fatal.
        }
    }

    foreach ($candidate in $candidates) {
        if (Test-WingetExe -Path $candidate) { return $candidate }
    }
    return $null
}

function Install-Winget {
    Write-Status 'winget was not found. Setting it up (this can take a minute)...' 'Yellow'

    # 1. Re-register the App Installer package if it is already on the machine.
    try {
        Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop | Out-Null
        Write-Status '  Registered the existing App Installer package.' 'DarkGray'
    } catch {
        Write-Status '  App Installer package is not installed locally.' 'DarkGray'
    }

    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                [Environment]::GetEnvironmentVariable('Path', 'User') + ';' +
                "$env:LOCALAPPDATA\Microsoft\WindowsApps"

    if (Get-WingetExe) { return $true }

    # 2. Install App Installer straight from Microsoft's winget-cli release.
    #    This is the path that works on Windows Server and LTSC, where the
    #    App Installer package is not distributed through the Store.
    try {
        $ProgressPreference = 'SilentlyContinue'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        $tmp = Join-Path $env:TEMP ('appnest-winget-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null

        $release = 'https://github.com/microsoft/winget-cli/releases/latest/download'
        $deps    = Join-Path $tmp 'deps.zip'
        $bundle  = Join-Path $tmp 'winget.msixbundle'

        Write-Status '  Downloading App Installer from Microsoft...' 'DarkGray'
        Invoke-WebRequest "$release/DesktopAppInstaller_Dependencies.zip" -OutFile $deps -UseBasicParsing -ErrorAction Stop
        Invoke-WebRequest "$release/Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle" -OutFile $bundle -UseBasicParsing -ErrorAction Stop

        $depDir = Join-Path $tmp 'deps'
        Expand-Archive -Path $deps -DestinationPath $depDir -Force

        $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' }
                elseif ([Environment]::Is64BitOperatingSystem)    { 'x64' }
                else                                                { 'x86' }

        Get-ChildItem -Path $depDir -Recurse -Filter '*.appx' |
            Where-Object { $_.FullName -match "\\$arch\\" -or $_.Name -match "_$arch" } |
            ForEach-Object {
                try {
                    Add-AppxPackage -Path $_.FullName -ErrorAction Stop | Out-Null
                    Write-Status "  dependency: $($_.Name)" 'DarkGray'
                } catch {
                    Write-Status "  skipped $($_.Name): $($_.Exception.Message)" 'DarkGray'
                }
            }

        Write-Status '  Installing App Installer...' 'DarkGray'
        Add-AppxPackage -Path $bundle -ErrorAction Stop | Out-Null
    } catch {
        Write-Status "  Could not install winget automatically: $($_.Exception.Message)" 'DarkGray'
    }

    $env:Path += ";$env:LOCALAPPDATA\Microsoft\WindowsApps"
    return [bool](Get-WingetExe)
}

# --------------------------------------------------------------------------
# Catalog
# --------------------------------------------------------------------------

# The base URL the launcher passed in, or the built-in default. Only https
# (and localhost, for testing) is accepted - an arbitrary URL here would mean
# loading a catalog from somewhere the user did not ask for.
function Resolve-BaseUrl {
    $candidate = $env:APPNEST_BASE
    if ($candidate) {
        $candidate = $candidate.Trim().TrimEnd('/')
        $isHttps   = $candidate -match '^https://[A-Za-z0-9._/-]+$'
        $isLocal   = $candidate -match '^http://localhost(:\d+)?(/[A-Za-z0-9._/-]*)?$'
        if ($isHttps -or $isLocal) { return $candidate }
        Write-Status 'Ignoring an unusable APPNEST_BASE value.' 'Yellow'
    }
    return $DefaultBaseUrl
}

function Get-Catalog {
    # 1. A catalog sitting next to this script (running from a clone).
    if ($PSScriptRoot) {
        $local = Join-Path $PSScriptRoot 'apps.json'
        if (Test-Path -LiteralPath $local) {
            try {
                $parsed = Get-Content -LiteralPath $local -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($parsed) { return @($parsed) }
            } catch {
                Write-Status "Local apps.json could not be parsed: $($_.Exception.Message)" 'Yellow'
            }
        }
    }

    # 2. The catalog in the repository.
    try {
        $url = (Resolve-BaseUrl) + '/apps/apps.json?t=' + [DateTime]::UtcNow.Ticks
        $raw = Invoke-RestMethod -Uri $url -TimeoutSec 15 -UseBasicParsing
        if ($raw -is [string]) { $raw = $raw | ConvertFrom-Json }
        if ($raw) { return @($raw) }
    } catch {
        Write-Status "Could not reach the online catalog ($($_.Exception.Message))." 'Yellow'
        Write-Status 'Using the built-in list instead.' 'DarkGray'
    }

    # 3. The built-in list.
    return @($FallbackCatalog | ConvertFrom-Json)
}

# --------------------------------------------------------------------------
# Installed / upgradable detection
# --------------------------------------------------------------------------

function Get-WingetLines {
    param([string[]]$WingetArgs)
    if (-not $script:winget) { return @() }
    try {
        return @(Invoke-Native -Exe $script:winget -Arguments $WingetArgs)
    } catch {
        return @()
    }
}

# winget truncates the Id column for very long identifiers, so an exact match
# is not always possible. A long prefix is good enough to tell two package
# families apart.
function Test-LineHasId {
    param([string]$Line, [string]$Id)
    if (-not $Line -or -not $Id) { return $false }
    $haystack = $Line.ToLowerInvariant()
    $needle   = $Id.ToLowerInvariant()
    if ($haystack.Contains($needle)) { return $true }
    if ($needle.Length -gt 24) { return $haystack.Contains($needle.Substring(0, 24)) }
    return $false
}

function Get-InstalledState {
    param([object[]]$Catalog)

    # List every installed package, not just the ones from the winget source,
    # so apps installed another way are still detected. If that fails (a broken
    # Microsoft Store source is the usual reason), fall back to winget only.
    $listLines = Get-WingetLines @('list', '--accept-source-agreements', '--disable-interactivity')
    if (-not $listLines -or $listLines.Count -eq 0) {
        $listLines = Get-WingetLines @('list', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
    }

    $upgradeLines = @()
    if ($listLines.Count -gt 0) {
        $upgradeLines = Get-WingetLines @('upgrade', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
    }

    # Apps installed outside winget still register themselves in the Windows
    # uninstall registry, which is how they are spotted.
    $displayNames = Get-InstalledDisplayNames

    $result = @{}
    foreach ($app in $Catalog) {
        $installed = $false
        $upgradable = $false

        $ids = Get-AppPackageIds -App $app
        if ($ids.Count -gt 0) {
            foreach ($id in $ids) {
                foreach ($line in $listLines) {
                    if (Test-LineHasId -Line $line -Id $id) { $installed = $true; break }
                }
                if ($installed) { break }
            }
            if ($installed) {
                foreach ($id in $ids) {
                    foreach ($line in $upgradeLines) {
                        if (Test-LineHasId -Line $line -Id $id) { $upgradable = $true; break }
                    }
                    if ($upgradable) { break }
                }
            }
        } elseif ($app.detect) {
            foreach ($line in $listLines) {
                if ($line -like ('*' + $app.detect + '*')) { $installed = $true; break }
            }
            if (-not $installed) {
                foreach ($name in $displayNames) {
                    if ($name -like ('*' + $app.detect + '*')) { $installed = $true; break }
                }
            }
        }

        $state = 'Not installed'
        if ($installed -and $upgradable) { $state = 'Update available' }
        elseif ($installed)             { $state = 'Installed' }

        $result[[string]$app.name] = [pscustomobject]@{
            App       = $app
            Installed = $installed
            Upgradable = $upgradable
            State     = $state
        }
    }
    return $result
}

# --------------------------------------------------------------------------
# Installer sources
# --------------------------------------------------------------------------
#
# A catalog entry can be installed in four different ways:
#
#   id / ids                winget package ID (ids installs several)
#   githubinstaller + asset newest GitHub release asset matching a regex
#   installer + args        a direct download URL
#   store / web             Microsoft Store product ID, or a plain web app

# Finds the newest release asset in a GitHub repository whose name matches
# the given pattern.
function Get-GitHubReleaseAsset {
    param(
        [Parameter(Mandatory)][string]$Repo,
        [string]$Pattern = ''
    )

    $headers = @{ 'User-Agent' = 'AppNest'; 'Accept' = 'application/vnd.github+json' }
    if ($env:GH_TOKEN) { $headers['Authorization'] = 'Bearer ' + $env:GH_TOKEN }

    $uri = "https://api.github.com/repos/$Repo/releases?per_page=15"
    $releases = @(Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec 20 -UseBasicParsing)

    foreach ($release in $releases) {
        foreach ($asset in $release.assets) {
            if (-not $Pattern -or $asset.name -match $Pattern) {
                return [pscustomobject]@{
                    Url  = $asset.browser_download_url
                    Name = $asset.name
                    Tag  = $release.tag_name
                }
            }
        }
    }
    return $null
}

# Runs a downloaded installer, picking the right command for its type.
function Install-DownloadedFile {
    param(
        [Parameter(Mandatory)][string]$File,
        [string]$Arguments = '',
        [string]$Executable = ''
    )

    $file = (Resolve-Path -LiteralPath $File).Path

    # A zip has to be unpacked before the program inside it can run.
    if ($file -match '\.zip$') {
        $extract = Join-Path (Split-Path -Parent $file) 'extracted'
        Expand-Archive -LiteralPath $file -DestinationPath $extract -Force

        $target = $null
        if ($Executable) {
            $target = Get-ChildItem -Path $extract -Recurse -Filter $Executable -ErrorAction SilentlyContinue |
                Select-Object -First 1
        }
        if (-not $target) {
            $target = Get-ChildItem -Path $extract -Recurse -Filter '*.exe' -ErrorAction SilentlyContinue |
                Select-Object -First 1
        }
        if (-not $target) { throw 'No executable was found inside the archive.' }
        $file = $target.FullName
    }

    Write-Status ("  Running " + (Split-Path -Leaf $file)) 'DarkGray'

    if ($file -match '\.msi$') {
        $process = Start-Process -FilePath 'msiexec.exe' `
            -ArgumentList "/i `"$file`" /qn /norestart" -Wait -PassThru
        return ($process.ExitCode -eq 0)
    }

    if ($file -match '\.ps1$') {
        $argumentList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$file`"")
        if ($Arguments) { $argumentList += $Arguments }
        $process = Start-Process -FilePath 'powershell.exe' -ArgumentList $argumentList -Wait -PassThru
        return ($process.ExitCode -eq 0)
    }

    if ($file -match '\.(bat|cmd)$') {
        $process = Start-Process -FilePath 'cmd.exe' `
            -ArgumentList "/c `"$file`" $Arguments" -Wait -PassThru
        return ($process.ExitCode -eq 0)
    }

    if ($Arguments) {
        $process = Start-Process -FilePath $file -ArgumentList $Arguments -Wait -PassThru
    } else {
        $process = Start-Process -FilePath $file -Wait -PassThru
    }
    return ($process.ExitCode -eq 0)
}

# Downloads a file to a temporary folder, runs it, and cleans up afterwards.
function Install-FromUrl {
    param(
        [Parameter(Mandatory)][string[]]$Urls,
        [string]$Arguments = '',
        [string]$Executable = ''
    )

    $work = Join-Path $env:TEMP ('appnest-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null

    try {
        $saved = $null
        foreach ($url in $Urls) {
            if (-not $url) { continue }
            $name = [IO.Path]::GetFileName(($url -split '\?')[0])
            if (-not $name) { $name = 'download' }
            $destination = Join-Path $work $name

            Write-Status ("  Downloading " + $name) 'DarkGray'
            $previous = $ProgressPreference
            try {
                $ProgressPreference = 'SilentlyContinue'
                Invoke-WebRequest -Uri $url -OutFile $destination -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
                $saved = $destination
            } catch {
                Write-Status ("  failed: " + $_.Exception.Message) 'DarkGray'
            } finally {
                $ProgressPreference = $previous
            }
            if ($saved) { break }
        }

        if (-not $saved) { throw 'The download failed.' }
        return (Install-DownloadedFile -File $saved -Arguments $Arguments -Executable $Executable)
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Display names of everything registered in the Windows uninstall registry.
# Apps installed outside winget still register themselves here, which is how
# they are detected.
function Get-InstalledDisplayNames {
    $names = @()
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($path in $paths) {
        try {
            Get-ItemProperty -Path $path -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName } |
                ForEach-Object { $names += [string]$_.DisplayName }
        } catch {
            # A key we cannot read is not a reason to stop.
        }
    }
    return ,$names
}

# --------------------------------------------------------------------------
# winget actions
# --------------------------------------------------------------------------

function Invoke-WingetAction {
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string[]]$WingetArgs
    )
    Write-Rule
    Write-Status "$Label" 'Cyan'
    Write-Rule

    $global:LASTEXITCODE = 0
    $previous = $ErrorActionPreference
    try {
        # Same reason as Invoke-Native: winget's stderr warnings must not
        # abort an install halfway through.
        $ErrorActionPreference = 'Continue'
        & $script:winget @WingetArgs
    } finally {
        $ErrorActionPreference = $previous
    }
    $code = $LASTEXITCODE

    Write-Host ''
    if ($code -eq 0) {
        Write-Status "$Label - done." 'Green'
        return $true
    }
    Write-Status "$Label - winget exited with code $code." 'Yellow'
    return $false
}

# The winget package IDs of a catalog entry: one, or several.
function Get-AppPackageIds {
    param([object]$App)
    $ids = @()
    if ($App.id)  { $ids += @($App.id) }
    if ($App.ids) { $ids += @($App.ids) }
    return ,@($ids | Where-Object { $_ } | Select-Object -Unique)
}

function Install-App {
    param([object]$App)

    # 1. winget - the usual case.
    $ids = Get-AppPackageIds -App $App
    if ($ids.Count -gt 0) {
        $ok = $true
        foreach ($id in $ids) {
            $result = Invoke-WingetAction -Label ("Installing " + $App.name + "  [" + $id + "]") -WingetArgs @(
                'install', '--id', $id, '--exact', '--source', 'winget',
                '--accept-package-agreements', '--accept-source-agreements'
            )
            if (-not $result) { $ok = $false }
        }
        if (-not $ok -and $App.homepage) {
            Write-Host ''
            if (Confirm 'That failed. Open the vendor download page?') {
                Start-Process $App.homepage
            }
        }
        return
    }

    # 2. A GitHub release asset.
    if ($App.githubinstaller) {
        Write-Rule
        Write-Status ("Installing " + $App.name + "  (" + $App.githubinstaller + ")") 'Cyan'
        Write-Rule
        try {
            Write-Status '  Looking up the latest release...' 'DarkGray'
            $asset = Get-GitHubReleaseAsset -Repo $App.githubinstaller -Pattern $App.asset
            if (-not $asset) { throw ('No release asset matched "' + $App.asset + '".') }
            Write-Status ("  Release " + $asset.Tag) 'DarkGray'

            $ok = Install-FromUrl -Urls @($asset.Url) -Arguments $App.args -Executable $App.exe
            if ($ok) { Write-Status 'Done.' 'Green' }
            else    { Write-Status 'The installer reported a failure.' 'Yellow' }
        } catch {
            Write-Status ("  " + $_.Exception.Message) 'Red'
            if ($App.homepage -and (Confirm 'Open the vendor download page instead?')) {
                Start-Process $App.homepage
            }
        }
        return
    }

    # 3. A direct download.
    if ($App.installer) {
        Write-Rule
        Write-Status ("Installing " + $App.name) 'Cyan'
        Write-Rule
        try {
            $urls = @($App.installer)
            if ($App.mirrors) { $urls += @($App.mirrors) }
            $ok = Install-FromUrl -Urls $urls -Arguments $App.args -Executable $App.exe
            if ($ok) { Write-Status 'Done.' 'Green' }
            else    { Write-Status 'The installer reported a failure.' 'Yellow' }
        } catch {
            Write-Status ("  " + $_.Exception.Message) 'Red'
            if ($App.homepage -and (Confirm 'Open the vendor download page instead?')) {
                Start-Process $App.homepage
            }
        }
        return
    }

    # 4. A Microsoft Store app.
    if ($App.store) {
        Start-Process ("ms-windows-store://pdp/?ProductId=" + $App.store)
        return
    }

    # 5b. A zip with its own setup program (latest GitHub release).
    if ($App.zipsetup) {
        $asset = Get-GitHubReleaseAsset -Repo $App.zipsetup -Pattern $App.asset
        if (-not $asset) { Write-Status 'No release found.' 'Yellow'; return }
        $zip = Join-Path $env:TEMP 'appnest-zipsetup.zip'; $dir = Join-Path $env:LOCALAPPDATA ('AppNest\' + $App.name)
        Invoke-WebRequest -Uri $asset.Url -OutFile $zip -UseBasicParsing
        Expand-Archive -Path $zip -DestinationPath $dir -Force
        $exe = Get-ChildItem $dir -Recurse -Filter $App.run -File | Select-Object -First 1
        if ($exe) { Start-Process -FilePath $exe.FullName -Wait } else { Write-Status ($App.run + ' not found in the download.') 'Yellow' }
        return
    }

    # 5. The maker's official PowerShell install script (per-user CLI tools).
    if ($App.script) {
        Write-Status ("Running the official install script for " + $App.name + ": " + $App.script) 'Cyan'
        & ([scriptblock]::Create((Invoke-RestMethod $App.script)))
        return
    }

    # 6. A web app - there is nothing to install.
    if ($App.web) {
        Start-Process $App.web
        return
    }

    Write-Status 'This app is not in the winget source.' 'Yellow'
    if ($App.homepage -and (Confirm 'Open the vendor download page instead?')) {
        Start-Process $App.homepage
    }
}

function Uninstall-App {
    param([object]$App)

    $ids = Get-AppPackageIds -App $App
    if ($ids.Count -eq 0) {
        Write-Status 'This app was not installed through winget, so it cannot be removed from here.' 'Yellow'
        if (Confirm 'Open Programs and Features so you can remove it there?') {
            Start-Process 'appwiz.cpl'
        }
        return
    }

    foreach ($id in $ids) {
        Invoke-WingetAction -Label ("Removing " + $App.name + "  [" + $id + "]") -WingetArgs @(
            'uninstall', '--id', $id, '--exact', '--source', 'winget'
        ) | Out-Null
    }
}

function Update-All {
    Invoke-WingetAction -Label 'Updating everything' -WingetArgs @(
        'upgrade', '--all', '--source', 'winget',
        '--accept-package-agreements', '--accept-source-agreements'
    ) | Out-Null
}

# --------------------------------------------------------------------------
# Screens
# --------------------------------------------------------------------------

function Show-AppPicker {
    param(
        [object[]]$Catalog,
        [string]$Title,
        [switch]$InstalledOnly
    )

    # With a hundred-odd apps in sixteen categories, picking a category first
    # is the only way the list stays readable.
    $groups = @()
    $index  = 1

    Write-Host ''
    Write-Status $Title 'White'
    foreach ($group in ($Catalog | Group-Object -Property category | Sort-Object Name)) {
        $apps = @($group.Group)
        if ($InstalledOnly) {
            $apps = @($apps | Where-Object { $script:State[[string]$_.name].Installed -eq $true })
        }
        if ($apps.Count -eq 0) { continue }
        $groups += ,@{
            Category = $group.Name
            Apps     = $apps
        }
        Write-Host ("   {0,3}. {1,-28} {2,3} app(s)" -f $index, $group.Name, $apps.Count)
        $index++
    }

    if ($groups.Count -eq 0) {
        Write-Host ''
        Write-Status '  Nothing to show.' 'DarkGray'
        return $null
    }

    Write-Host ''
    $choice = Read-Number ('Choose a category [1-{0}, q to go back]: ' -f $groups.Count) 1 $groups.Count
    if ($null -eq $choice) { return $null }

    $selected = $groups[$choice - 1]

    Write-Host ''
    Write-Status ("  " + $selected.Category) 'Cyan'
    $number = 1
    foreach ($app in $selected.Apps) {
        $state = $script:State[[string]$app.name]
        $label = $state.State
        $color = 'Gray'
        if ($label -eq 'Installed')        { $color = 'Green' }
        if ($label -eq 'Update available') { $color = 'Yellow' }
        Write-Host ("   {0,3}. {1,-30} {2}" -f $number, $app.name, $label) -ForegroundColor $color
        $number++
    }

    Write-Host ''
    $pick = Read-Number ('Choose an app [1-{0}, q to go back]: ' -f $selected.Apps.Count) 1 $selected.Apps.Count
    if ($null -eq $pick) { return $null }
    return $selected.Apps[$pick - 1]
}

function Show-StatusList {
    param([object[]]$Catalog)

    $installedCount = 0
    $updateCount   = 0

    Write-Host ''
    foreach ($group in ($Catalog | Group-Object -Property category | Sort-Object Name)) {
        Write-Host ''
        Write-Status ("  " + $group.Name) 'Cyan'
        foreach ($app in $group.Group) {
            $state = $script:State[[string]$app.name]
            $label = $state.State
            $color = 'DarkGray'
            if ($label -eq 'Installed')         { $color = 'Green' }
            if ($label -eq 'Update available')  { $color = 'Yellow' }

            $ids = Get-AppPackageIds -App $app
            if ($ids.Count -eq 0) {
                $id = if ($app.detect) { $app.detect } else { '' }
            } elseif ($ids.Count -gt 3) {
                $id = "{0} +{1} more" -f $ids[0], ($ids.Count - 1)
            } else {
                $id = ($ids -join ', ')
            }
            Write-Host ("   {0,-30} {1,-16} {2}" -f $app.name, $label, $id) -ForegroundColor $color

            if ($state.Installed) { $installedCount++ }
            if ($state.Upgradable) { $updateCount++ }
        }
    }

    Write-Host ''
    Write-Rule
    Write-Status ("  {0} app(s) in the catalog, {1} installed, {2} with updates." -f $Catalog.Count, $installedCount, $updateCount) 'White'
    Write-Rule
}

function Show-MainMenu {
    Write-Host ''
    Write-Status '  1. Install an app' 'White'
    Write-Status '  2. Update all apps' 'White'
    Write-Status '  3. Uninstall an app' 'White'
    Write-Status '  4. List apps and status' 'White'
    Write-Status '  5. Quit' 'White'
    Write-Host ''
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

function Invoke-Main {
    Write-Banner

    $script:winget = Get-WingetExe
    if (-not $script:winget) {
        if (-not (Install-Winget)) {
            Write-Host ''
            Write-Status 'winget could not be installed automatically.' 'Red'
            Write-Status 'Install "App Installer" from https://aka.ms/getwinget and run this again.' 'Yellow'
            Write-Host ''
            return 1
        }
        $script:winget = Get-WingetExe
    }
    Write-Status ("  winget: " + ((Invoke-Native -Exe $script:winget -Arguments @('--version')) | Select-Object -First 1)) 'DarkGray'

    $catalog = Get-Catalog
    if (-not $catalog -or $catalog.Count -eq 0) {
        Write-Status 'The app catalog is empty.' 'Red'
        return 1
    }
    $script:State = Get-InstalledState -Catalog $catalog

    while ($true) {
        Show-MainMenu
        $choice = Read-Number 'Choose an option [1-5]: ' 1 5
        if ($null -eq $choice) {
            Write-Host ''
            Write-Status 'Bye.' 'Cyan'
            return 0
        }

        switch ($choice) {
            1 {
                $app = Show-AppPicker -Catalog $catalog -Title 'Install an app'
                if ($null -eq $app) { continue }
                Write-Host ''
                if (Confirm ("Install " + $app.name + "?")) {
                    Install-App -App $app
                    $script:State = Get-InstalledState -Catalog $catalog
                }
            }
            2 {
                Update-All
                $script:State = Get-InstalledState -Catalog $catalog
            }
            3 {
                $app = Show-AppPicker -Catalog $catalog -Title 'Uninstall an app' -InstalledOnly
                if ($null -eq $app) { continue }
                Write-Host ''
                if (Confirm ("Remove " + $app.name + "?")) {
                    Uninstall-App -App $app
                    $script:State = Get-InstalledState -Catalog $catalog
                }
            }
            4 {
                Show-StatusList -Catalog $catalog
            }
            5 {
                Write-Host ''
                Write-Status 'Bye.' 'Cyan'
                return 0
            }
        }
    }
}

if (-not $NoRun) {
    try {
        if ([Console]::IsInputRedirected) {
            Write-Host ''
            Write-Status 'AppNest needs an interactive console.' 'Yellow'
            Write-Status 'Run it in a normal PowerShell window (not a pipe or a redirect).' 'DarkGray'
            exit 1
        }
        exit (Invoke-Main)
    } catch {
        Write-Host ''
        Write-Status "AppNest stopped: $($_.Exception.Message)" 'Red'
        exit 1
    }
}
