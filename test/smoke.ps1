<#
.SYNOPSIS
    Smoke test for AppNest.

.DESCRIPTION
    Loads install.ps1 without entering the menu and exercises the parts that
    can be checked without touching the machine: catalog loading, winget
    discovery, and installed / upgradable detection.

    It never installs, updates or removes anything.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\test\smoke.ps1
#>

[CmdletBinding()]
param(
    [string]$Installer
)

$ErrorActionPreference = 'Stop'
$failures = 0

# $PSScriptRoot is not reliably available in a param default under Windows
# PowerShell 5.1, so resolve the path here instead.
if (-not $Installer) {
    $Installer = Join-Path $PSScriptRoot '..\apps\install.ps1'
}
$Installer = (Resolve-Path -LiteralPath $Installer).Path

function Test-Case {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } else {
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
        $script:failures++
    }
}

Write-Host ''
Write-Host 'AppNest smoke test' -ForegroundColor Cyan
Write-Host ''

# --- load ------------------------------------------------------------------
. $Installer -NoRun
Write-Host '  PASS  install.ps1 loads without errors' -ForegroundColor Green

# --- catalog ---------------------------------------------------------------
$catalog = Get-Catalog
Test-Case -Name 'catalog loads' -Condition ($catalog -and $catalog.Count -gt 0) `
    -Detail "($($catalog.Count) entries)"

$missingName    = @($catalog | Where-Object { -not $_.name })
$missingCat     = @($catalog | Where-Object { -not $_.category })
$duplicateNames = @($catalog | Group-Object name | Where-Object { $_.Count -gt 1 })
Test-Case -Name 'every entry has a name'    -Condition ($missingName.Count -eq 0)
Test-Case -Name 'every entry has a category' -Condition ($missingCat.Count -eq 0)
Test-Case -Name 'no duplicate names'         -Condition ($duplicateNames.Count -eq 0)

$noHomepage = @($catalog | Where-Object { -not $_.homepage })
Write-Host "  info  $($noHomepage.Count) entries have no homepage" -ForegroundColor DarkGray

# Every entry needs at least one way to install it.
function Test-HasSource {
    param($App)
    return ([bool]$App.id -or [bool]$App.ids -or [bool]$App.githubinstaller -or
            [bool]$App.installer -or [bool]$App.store -or [bool]$App.web)
}
$sourceless = @($catalog | Where-Object { -not (Test-HasSource $_) })
Test-Case -Name 'every entry has an install source' -Condition ($sourceless.Count -eq 0) `
    -Detail "($($sourceless.Count) without one)"

# A GitHub installer without an asset pattern would never match anything.
$noAsset = @($catalog | Where-Object { $_.githubinstaller -and -not $_.asset })
Test-Case -Name 'every GitHub installer has an asset pattern' -Condition ($noAsset.Count -eq 0) `
    -Detail "($($noAsset.Count) without one)"

# An entry that has no winget ID needs a way to be detected instead - unless
# it is a web app, which is never installed locally.
$noDetect = @($catalog | Where-Object {
    -not $_.id -and -not $_.ids -and -not $_.detect -and -not $_.web
})
Test-Case -Name 'every locally installed entry has a detect string' -Condition ($noDetect.Count -eq 0) `
    -Detail "($($noDetect.Count) without one)"

# The ids array form has to survive the JSON round trip.
$multi = @($catalog | Where-Object { $_.ids -and @($_.ids).Count -gt 1 })
Test-Case -Name 'multi-package entries keep their id list' -Condition ($multi.Count -gt 0)
foreach ($entry in $multi) {
    $resolved = Get-AppPackageIds -App $entry
    if (@($resolved).Count -ne @($entry.ids).Count) {
        Test-Case -Name ("id list survives for " + $entry.name) -Condition $false
    }
}

$categories = @($catalog | Group-Object -Property category)
Write-Host "  info  $($categories.Count) categories" -ForegroundColor DarkGray
foreach ($group in ($categories | Sort-Object Name)) {
    Write-Host ("        {0,-24} {1}" -f $group.Name, $group.Count) -ForegroundColor DarkGray
}

# --- native command handling ----------------------------------------------
# winget writes warnings to stderr on machines with a broken Store source.
# Under $ErrorActionPreference = 'Stop' that used to abort the whole run, so
# it is worth proving the native helper copes.
$nativeOutput = $null
try {
    $nativeOutput = Invoke-Native -Exe $env:ComSpec -Arguments @('/c', 'echo apptest-warning 1>&2')
    Test-Case -Name 'stderr from a native command does not abort' `
        -Condition ($nativeOutput -join '' -like '*apptest-warning*')
} catch {
    Write-Host "  FAIL  stderr from a native command aborted: $($_.Exception.Message)" -ForegroundColor Red
    $failures++
}

# --- winget ----------------------------------------------------------------
$winget = Get-WingetExe
Test-Case -Name 'winget is discoverable' -Condition ([bool]$winget) -Detail "(not found)"

if ($winget) {
    $script:winget = $winget
    $wingetVersion = & $script:winget --version | Select-Object -First 1
    Write-Host "  info  winget $wingetVersion" -ForegroundColor DarkGray

    $listLines = Get-WingetLines @('list', '--accept-source-agreements', '--disable-interactivity')
    Test-Case -Name 'winget list returns output' -Condition ($listLines.Count -gt 0)

    $upgradeLines = Get-WingetLines @('upgrade', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
    Test-Case -Name 'winget upgrade listing works' -Condition ($null -ne $upgradeLines)

    # --- detection ----------------------------------------------------------
    $state = Get-InstalledState -Catalog $catalog
    Test-Case -Name 'detection returns a state for every app' `
        -Condition ($state.Count -eq $catalog.Count) -Detail "($($state.Count) of $($catalog.Count))"

    $installed = @($state.Values | Where-Object { $_.Installed })
    Write-Host "  info  $($installed.Count) catalog app(s) detected as installed" -ForegroundColor DarkGray
    foreach ($entry in ($installed | Sort-Object { $_.App.name })) {
        Write-Host ("        {0,-24} {1}" -f $entry.App.name, $entry.State) -ForegroundColor DarkGray
    }

    # A package that is definitely installed on any machine with winget.
    $known = $catalog | Where-Object { $_.id -eq 'Microsoft.AppInstaller' }
    if ($known) {
        $knownState = $state[[string]$known.name]
        Write-Host "  info  App Installer shows as '$($knownState.State)'" -ForegroundColor DarkGray
    }

    # The App Installer package itself is nearly always up to date on a
    # machine that has just installed winget, which makes it a good probe for
    # the "update available" path.
    $probe = @([pscustomobject]@{
        name     = 'App Installer'
        id       = 'Microsoft.AppInstaller'
        category = 'Probe'
        homepage = 'https://aka.ms/getwinget'
    })
    $probeState = (Get-InstalledState -Catalog $probe)['App Installer']
    Write-Host "  info  probe package shows as '$($probeState.State)'" -ForegroundColor DarkGray
    Test-Case -Name 'probe package is detected as installed' -Condition $probeState.Installed

    $upgradePending = @($upgradeLines | Where-Object { $_ -like '*Microsoft.AppInstaller*' }).Count -gt 0
    if ($upgradePending) {
        Test-Case -Name 'probe package is detected as upgradable' -Condition $probeState.Upgradable
    } else {
        Write-Host '  info  no pending upgrade to probe' -ForegroundColor DarkGray
    }
}

# --- interactive flow ------------------------------------------------------
# The menu reads every answer through Read-Line, so replacing that function
# lets the whole flow run without a human at the keyboard.
if ($winget) {
    $script:Answers = @()

    function Read-Line {
        param([string]$Prompt)
        if ($script:Answers.Count -eq 0) { return 'q' }
        $next = $script:Answers[0]
        $script:Answers = @($script:Answers | Select-Object -Skip 1)
        return $next
    }

    # 4 = list apps and status, 5 = quit
    $script:Answers = @('4', '5')
    $result = $null
    try {
        $result = Invoke-Main
    } catch {
        Write-Host "  FAIL  menu raised: $($_.Exception.Message)" -ForegroundColor Red
        $failures++
    }
    Test-Case -Name 'menu: list-and-quit returns cleanly' -Condition ($result -eq 0) -Detail "(got '$result')"

    # 1 = install an app, pick a category, pick the first app, decline, 5 = quit
    $script:Answers = @('1', '1', '1', 'n', '5')
    try {
        $result = Invoke-Main
        Test-Case -Name 'menu: install flow returns cleanly' -Condition ($result -eq 0) -Detail "(got '$result')"
    } catch {
        Write-Host "  FAIL  install flow raised: $($_.Exception.Message)" -ForegroundColor Red
        $failures++
    }

    # 3 = uninstall an app, pick a category, pick the first app, decline, 5 = quit
    $script:Answers = @('3', '1', '1', 'n', '5')
    try {
        $result = Invoke-Main
        Test-Case -Name 'menu: uninstall flow returns cleanly' -Condition ($result -eq 0) -Detail "(got '$result')"
    } catch {
        Write-Host "  FAIL  uninstall flow raised: $($_.Exception.Message)" -ForegroundColor Red
        $failures++
    }

    # Backing out of the category list must return to the main menu.
    $script:Answers = @('1', 'q', '5')
    try {
        $result = Invoke-Main
        Test-Case -Name 'menu: backing out of the picker returns cleanly' -Condition ($result -eq 0) -Detail "(got '$result')"
    } catch {
        Write-Host "  FAIL  picker back-out raised: $($_.Exception.Message)" -ForegroundColor Red
        $failures++
    }

    # A non-numeric answer must be rejected, not crash the menu.
    $script:Answers = @('nonsense', '4', '5')
    try {
        $result = Invoke-Main
        Test-Case -Name 'menu: invalid input is rejected' -Condition ($result -eq 0) -Detail "(got '$result')"
    } catch {
        Write-Host "  FAIL  invalid input raised: $($_.Exception.Message)" -ForegroundColor Red
        $failures++
    }
}

Write-Host ''
if ($failures -eq 0) {
    Write-Host 'All checks passed.' -ForegroundColor Green
    exit 0
}
Write-Host "$failures check(s) failed." -ForegroundColor Red
exit 1
