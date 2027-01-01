# Opens the pages of the setup package in Windows Installer itself, presses their buttons and
# compares what comes next. Every walk uses a copy that has lost the steps that install, on a
# desktop that nobody sees. Nothing on this PC is changed.
param([Parameter(Mandatory)] [string] $Build)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Build = (Resolve-Path -LiteralPath $Build).ProviderPath
$private = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('walk-' + [guid]::NewGuid().ToString('N')))).FullName
$script:count = 0
try {
    $package = Join-Path $private 'package.msi'
    Copy-Item -LiteralPath (Join-Path $Build 'WindowsToVmAgentAdapter.msi') $package
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Walk.cs') $private
    $walk = Join-Path $private 'Walk.exe'
    & "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /platform:x64 /warnaserror+ "/out:$walk" (Join-Path $private 'Walk.cs')
    if ($LASTEXITCODE) { throw 'FAIL Walk.cs does not compile' }
    $name = 'Windows to VM Agent Adapter'
    $version = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $Build 'cvm.exe')).ProductVersion
    # These pages need an installed version, so the walk begins there without one.
    $begin = { param($Page) "DELETE FROM InstallUISequence WHERE Action='Install';DELETE FROM InstallUISequence WHERE Action='$Page';INSERT INTO InstallUISequence (Action, Sequence) VALUES ('$Page', 1211)" }
    $during = { param($Page) "INSERT INTO InstallUISequence (Action, Sequence) VALUES ('$Page', 1300)" }
    $walks = @(
        @('leave', '', 'Cancel', "Install $name $version | closed"),
        @('install', '', 'Install;Close', "Install $name $version | $name is installed | closed"),
        @('update', (& $begin 'Update'), 'Update;Close', "Update to version $version`? | Version $version is installed | closed"),
        @('update-leave', (& $begin 'Update'), 'Cancel', "Update to version $version`? | closed"),
        @('open', (& $begin 'There'), 'Open', "Version $version is already installed | closed"),
        @('close', (& $begin 'There'), 'Close', "Version $version is already installed | closed"),
        @('repair', (& $begin 'There'), 'Repair;Close', "Version $version is already installed | $name is repaired | closed"),
        @('uninstall', (& $begin 'There'), "Uninstall$([char]0x2026);Uninstall;Close", "Version $version is already installed | Uninstall $name`? | $name is uninstalled | closed"),
        @('uninstall-leave', (& $begin 'There'), "Uninstall$([char]0x2026);Cancel", "Version $version is already installed | Uninstall $name`? | closed"),
        @('still-open', (& $during 'FilesInUse'), 'Install;Go on;Close', "Install $name $version | Installing + $name is still open | $name is installed | closed"),
        @('stop', (& $during 'Stop'), 'Install;Stop;Close', "Install $name $version | Installing + Stop now? | You stopped it | closed"),
        @('refused', "DELETE FROM LaunchCondition;INSERT INTO LaunchCondition (Condition, Description) VALUES ('NEVER', 'This PC cannot be used.')", 'OK', 'This PC cannot be used. | This did not finish')
    )
    # The package is for Windows 11 and refuses Windows Server. There one walk sees the refusal, and the others go without it.
    if ((Get-CimInstance Win32_OperatingSystem).ProductType -ne 1) {
        foreach ($one in $walks) { if ($one[1] -notmatch 'LaunchCondition') { $one[1] = (@('DELETE FROM LaunchCondition', $one[1]) | Where-Object { $_ }) -join ';' } }
        $walks += , @('server', '', 'OK', 'This PC cannot be used. The adapter needs a 64-bit PC with Windows 11. | This did not finish')
    }
    # They wait most of the time, so they go side by side.
    $running = @($walks | ForEach-Object { Start-Process -FilePath $walk -ArgumentList ('{0} "{1}" "{2}" "{3}" "{4}"' -f $_[0], $package, $_[1], $_[2], $_[3]) -PassThru })
    $running | Wait-Process -Timeout 260
    $wrong = @()
    foreach ($one in $walks) {
        $file = Join-Path $private "$($one[0]).txt"
        $way = if (Test-Path -LiteralPath $file) { [IO.File]::ReadAllText($file) } else { 'no answer' }
        # Windows notes in its log what is wrong with a page, also when the page still opens. A
        # page that Windows misses a part of stops the person who needs it, at a real error.
        $log = Join-Path $private "$($one[0]).msi.log"
        $flaws = @(if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log | Where-Object { $_ -match 'DEBUG: Error 2[78]\d\d' } | Select-Object -Unique -First 2 } else { 'no log' })
        if ($flaws.Count) { $way += " ($($flaws -join ' '))" }
        if ($way -ceq $one[3]) { $script:count++; "ok $($one[0]): $way" } else { $wrong += $one[0]; "WRONG $($one[0]): $way"; "      expected: $($one[3])"; if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 6 | ForEach-Object { "      log: $_" } } }
    }
    if ($wrong.Count) { throw "FAIL $($wrong -join ', ')" }
    "All $script:count walks passed."
} finally {
    for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $private); $i++) { try { Remove-Item -LiteralPath $private -Recurse -Force } catch { Start-Sleep -Milliseconds 250 } }
}
