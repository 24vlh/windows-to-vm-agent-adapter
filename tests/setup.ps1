# Checks the setup package without installing it: what it holds, what it runs and what it
# writes. Windows unpacks it and carries out its steps in a private folder. Nothing else on
# this PC is changed.
param([Parameter(Mandatory)] [string] $Build)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Build = (Resolve-Path -LiteralPath $Build).ProviderPath
$private = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('setup-' + [guid]::NewGuid().ToString('N')))).FullName
$script:count = 0
$installer = $database = $null
function Assert($Value, [string] $Description) { if (-not $Value) { throw "FAIL $Description" }; $script:count++; "ok $Description" }
# COM refuses the wrapper that PowerShell puts around a value.
function Call($Target, [string] $Name, [object[]] $With = @()) { $With = [object[]]@($With | ForEach-Object { $_.PSObject.BaseObject }); $Target.GetType().InvokeMember($Name, 'InvokeMethod', $null, $Target, $With) }
function Close-Package { $script:database = $script:installer = $null; [GC]::Collect(); [GC]::WaitForPendingFinalizers() }
try {
    # Windows Installer reads a package only on a drive of this PC.
    $package = Join-Path $private 'WindowsToVmAgentAdapter.msi'
    Copy-Item -LiteralPath (Join-Path $Build 'WindowsToVmAgentAdapter.msi') $package
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $database = Call $installer 'OpenDatabase' @($package, 0)
    function Read-Table([string] $Query, [int] $Columns) {
        $view = Call $database 'OpenView' @($Query); [void](Call $view 'Execute')
        while ($record = Call $view 'Fetch') { , @(1..$Columns | ForEach-Object { $record.GetType().InvokeMember('StringData', 'GetProperty', $null, $record, [object[]]@([int]$_)) }) }
        [void](Call $view 'Close')
    }
    $property = @{}; foreach ($row in Read-Table 'SELECT `Property`, `Value` FROM `Property`' 2) { $property[$row[0]] = $row[1] }
    $program = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $Build 'cvm.exe'))
    Assert ($property.ProductName -ceq 'Windows to VM Agent Adapter' -and $property.ProductVersion -ceq $program.ProductVersion -and $property.ALLUSERS -eq '1') "the package has the version of its programs ($($property.ProductVersion))"

    # An antivirus took the setup for a harmful program when it wrote a start entry, copied
    # itself and replaced its own files. Windows does all of that now, and nothing starts by itself.
    $tables = @(Read-Table 'SELECT `Name` FROM `_Tables`' 1 | ForEach-Object { $_[0] })
    Assert (-not @($tables | Where-Object { $_ -in 'Registry', 'RemoveRegistry', 'Binary', 'IniFile', 'Environment', 'SelfReg' }).Count) 'it writes no registry entry of its own and carries no other program'
    $files = @(Read-Table 'SELECT `File`, `FileName` FROM `File`' 2 | ForEach-Object { $_[1] -replace '^.*\|', '' } | Sort-Object)
    Assert (($files -join ',') -ceq 'cvm.exe,WindowsToVmAgentAdapter.exe') 'it installs two programs'
    $service = @(Read-Table 'SELECT `Name`, `StartType`, `Dependencies`, `StartName`, `Arguments` FROM `ServiceInstall`' 5)
    Assert ($service.Count -eq 1 -and ($service[0] -join ' ') -ceq 'WindowsToVmAgentAdapter 2 vmms[~][~] NT SERVICE\WindowsToVmAgentAdapter service') 'the service starts with Windows after Hyper-V, with an account of its own'
    $entry = @(Read-Table 'SELECT `Directory_`, `Target` FROM `Shortcut`' 2)
    Assert ($entry.Count -eq 1 -and ($entry[0] -join ' ') -ceq 'ProgramMenuFolder [#Window]') 'the Start menu opens the window in the program folder'

    # Each of its own steps starts an installed program with words that the program knows.
    $image = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $Build 'WindowsToVmAgentAdapter.exe')))
    $hidden = [Reflection.BindingFlags]'Instance,Static,NonPublic,Public'
    $steps = @{}; foreach ($row in Read-Table 'SELECT `Action`, `Type`, `Source`, `Target` FROM `CustomAction`' 4) { $steps[$row[0]] = $row }
    $own = @($steps.Values | Where-Object { ([int]$_[1] -band 63) -eq 18 } | ForEach-Object { "$($_[2]) $($_[3])" } | Sort-Object -Unique)
    Assert (($own -join '; ') -ceq 'Program rights give [UserSID]; Program rights own [UserSID]; Program rights take; Program rights undo; Window --first; Window --leave-linux [UILevel]') "these steps belong to the programs ($($own -join '; '))"
    foreach ($name in 'Own', 'Give', 'Take') { Assert (([int]$steps[$name][1] -band 3072) -eq 3072) "$name runs as the system, after the approval" }
    Assert (([int]$steps.LeaveLinux[1] -band 3072) -eq 1024) 'the tools in Linux go as the user to whom they belong'
    $order = @{}; foreach ($row in Read-Table 'SELECT `Action`, `Sequence`, `Condition` FROM `InstallExecuteSequence`' 3) { $order[$row[0]] = $row }
    $at = { param($Name) [int]$order[$Name][1] }
    Assert ((& $at 'StopServices') -lt (& $at 'LeaveLinux') -and (& $at 'RemoveShortcuts') -lt (& $at 'Take') -and (& $at 'Take') -lt (& $at 'RemoveFiles')) 'the removal waits for the service, and the saved passwords go last'
    Assert ($order.Take[2] -ceq $order.LeaveLinux[2] -and $order.Take[2] -match 'NOT UPGRADINGPRODUCTCODE') 'an update keeps every connection'
    Assert ($order.StartServices[2] -match 'HYPERV') 'without Hyper-V the service does not try to start'
    $family = $image.GetType('WindowsToVm.Product', $true).GetField('Family', $hidden).GetRawConstantValue()
    Assert ($property.UpgradeCode -ceq $family -and @(Read-Table 'SELECT `UpgradeCode` FROM `Upgrade`' 1 | Where-Object { $_[0] -cne $family }).Count -eq 0) 'the program finds the package that installed it'
    # Two pages open above the page with the progress, and that one has to stay (16).
    $style = @{}; foreach ($row in Read-Table 'SELECT `Dialog`, `Attributes` FROM `Dialog`' 2) { $style[$row[0]] = [int]$row[1] }
    foreach ($name in 'Stop', 'FilesInUse') { Assert ($style[$name] -band 16) "the progress is still there after the page $name" }
    # Whoever leaves the first page is done. Only a stop in the middle gets a page.
    $ending = @(Read-Table "SELECT ``Condition`` FROM ``InstallUISequence`` WHERE ``Action`` = 'Stopped'" 1)
    Assert ($ending.Count -eq 1 -and $ending[0][0] -ceq 'NOT LEFT') 'the page "You stopped it" comes only when something had begun'
    $presses = @(Read-Table 'SELECT `Dialog_`, `Control_`, `Event`, `Argument` FROM `ControlEvent`' 4)
    foreach ($name in 'Install', 'Update', 'There', 'Uninstall') {
        $leaving = @($presses | Where-Object { $_[0] -ceq $name -and $_[2] -ceq 'EndDialog' -and $_[3] -ceq 'Exit' } | ForEach-Object { $_[1] })
        $quiet = @($presses | Where-Object { $_[0] -ceq $name -and $_[2] -ceq '[LEFT]' } | ForEach-Object { $_[1] })
        Assert ($leaving.Count -and -not @($leaving | Where-Object { $_ -notin $quiet }).Count) "leaving the page $name just closes it ($($leaving -join ', '))"
    }
    Close-Package

    # Windows unpacks the same programs as the build made.
    $target = Join-Path $private 'unpacked'
    $unpack = Start-Process "$env:SystemRoot\System32\msiexec.exe" -ArgumentList "/a `"$package`" /qn TARGETDIR=`"$target`"" -Wait -PassThru -WindowStyle Hidden
    Assert ($unpack.ExitCode -eq 0) "Windows unpacks it ($($unpack.ExitCode))"
    foreach ($file in $files) {
        $there = @(Get-ChildItem -LiteralPath $target -Recurse -File -Filter $file)
        Assert ($there.Count -eq 1 -and (Get-FileHash $there[0].FullName).Hash -eq (Get-FileHash (Join-Path $Build $file)).Hash) "$file arrives whole"
    }

    # Windows Installer really carries out the sequence, in a private folder. What would reach
    # further is taken out of the copy first: the service, the entry in Windows and the rights.
    # The shortcut goes into the same folder instead of the Start menu. So it needs no approval and Windows knows of no installation afterwards.
    $far = 'StopServices', 'DeleteServices', 'InstallServices', 'StartServices', 'RemoveShortcuts', 'ProcessComponents', 'RegisterUser', 'RegisterProduct', 'PublishFeatures', 'PublishProduct', 'UnpublishFeatures', 'RemoveExistingProducts', 'Give', 'Undo', 'Take', 'GiveBack', 'LeaveLinux'
    # The package refuses Windows Server, as tests\walk.ps1 shows there. Its steps work there too.
    $anywhere = @(if ((Get-CimInstance Win32_OperatingSystem).ProductType -ne 1) { 'DELETE FROM LaunchCondition' })
    $code = [guid]::NewGuid().ToString('B').ToUpperInvariant()
    function Edit-Copy([string] $Path, [string[]] $Queries) {
        $writer = New-Object -ComObject WindowsInstaller.Installer
        $copy = Call $writer 'OpenDatabase' @($Path, 1)
        foreach ($query in $Queries) { $view = Call $copy 'OpenView' @($query); [void](Call $view 'Execute'); [void](Call $view 'Close') }
        # Number 15 says with an 8 that no approval is needed.
        $summary = $copy.GetType().InvokeMember('SummaryInformation', 'GetProperty', $null, $copy, [object[]]@(2))
        $kind = $summary.GetType().InvokeMember('Property', 'GetProperty', $null, $summary, [object[]]@(15))
        [void]$summary.GetType().InvokeMember('Property', 'SetProperty', $null, $summary, [object[]]@(15, ([int]$kind -bor 8)))
        # Windows knows a package by number 9. With the same one it would take the installed version.
        [void]$summary.GetType().InvokeMember('Property', 'SetProperty', $null, $summary, [object[]]@(9, [guid]::NewGuid().ToString('B').ToUpperInvariant()))
        [void](Call $summary 'Persist'); [void](Call $copy 'Commit')
        $view = $summary = $copy = $writer = $null; [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    }
    function Install-Copy([string] $Case, [string] $Step, [bool] $Before, [bool] $Open) {
        $folder = [IO.Directory]::CreateDirectory((Join-Path $private $Case)).FullName; $place = Join-Path $folder 'place'
        # A second download has such a name.
        $copy = Join-Path $folder 'WindowsToVmAgentAdapter (1).msi'; $kept = Join-Path $place 'Setup\WindowsToVmAgentAdapter (1).msi'
        Copy-Item -LiteralPath $package $copy
        Edit-Copy $copy (@($far | ForEach-Object { "DELETE FROM InstallExecuteSequence WHERE Action='$_'" }) + "UPDATE CustomAction SET Target='$Step' WHERE Action='Own'" + "UPDATE Shortcut SET Directory_='HOME'" + $anywhere + "DELETE FROM Property WHERE Property='ALLUSERS'" + "UPDATE Property SET Value='$code' WHERE Property='ProductCode'")
        if ($Before) { [void][IO.Directory]::CreateDirectory((Split-Path $kept)); foreach ($old in $kept, (Join-Path $place 'cvm.exe')) { [IO.File]::WriteAllText($old, 'the version before') } }
        $session = $answer = $null
        try {
        if ($Open) {
            # An agent session from before this update, and one from an earlier update.
            foreach ($old in 'cvm.exe', 'cvm.before-0.9.0.exe') { Copy-Item -LiteralPath (Join-Path $Build 'cvm.exe') (Join-Path $place $old) }
            $session = @(foreach ($old in 'cvm.exe', 'cvm.before-0.9.0.exe') {
                $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $place $old), 'tools')
                $start.UseShellExecute = $false; $start.CreateNoWindow = $start.RedirectStandardInput = $start.RedirectStandardOutput = $true
                [Diagnostics.Process]::Start($start)
            })
            foreach ($one in $session) { [void](Ask-Session $one) }
        }
        # Windows carries out one installation at a time and says 1618 to the next.
        for ($turn = 0; $turn -lt 60; $turn++) {
            $run = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList "/i `"$copy`" /qn HOME=`"$place`" /l*v! `"$folder\log.txt`"" -PassThru -Wait
            if ($run.ExitCode -ne 1618) { break }
            Start-Sleep -Seconds 1
        }
        if ($Open) { $answer = @($session | ForEach-Object { Ask-Session $_ }) }
        } finally { foreach ($one in $session) { if ($one) { if (-not $one.HasExited) { $one.Kill(); $one.WaitForExit() }; $one.Dispose() } } }
        $there = @(Get-ChildItem -LiteralPath $place -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object)
        $why = @(Get-Content -LiteralPath "$folder\log.txt" | Where-Object { $_ -match 'Error \d{4}\.|Return value 3' } | Select-Object -First 2) -join ' '
        $searched = [bool]@(Get-Content -LiteralPath "$folder\log.txt" | Where-Object { $_ -match 'being held in use' }).Count
        @{ Answer = $answer; Searched = $searched; Exit = $run.ExitCode; There = $there -join ','; Kept = (Test-Path -LiteralPath $kept) -and (Get-FileHash -LiteralPath $kept).Hash -eq (Get-FileHash -LiteralPath $copy).Hash; Why = $why
            Old = (Test-Path -LiteralPath $kept) -and [IO.File]::ReadAllText($kept) -ceq 'the version before' -and [IO.File]::ReadAllText((Join-Path $place 'cvm.exe')) -ceq 'the version before' }
    }
    function Ask-Session($Session) {
        $Session.StandardInput.WriteLine('{"jsonrpc":"2.0","id":1,"method":"ping"}'); $Session.StandardInput.Flush()
        $line = $Session.StandardOutput.ReadLineAsync()
        $line.Wait(20000) -and $line.Result -match '"id":1,"result"'
    }
    $all = 'cvm.exe,Windows to VM Agent Adapter.lnk,WindowsToVmAgentAdapter (1).msi,WindowsToVmAgentAdapter.exe'
    $done = Install-Copy 'first' 'version' $false
    Assert ($done.Exit -eq 0 -and $done.There -ceq $all -and $done.Kept) "Windows installs the programs with their shortcut and keeps the package for a repair ($($done.Exit) $($done.Why))"
    $aside = "cvm.before-$($property.ProductVersion).exe"
    $done = Install-Copy 'second' 'version' $true
    Assert ($done.Exit -eq 0 -and $done.There -ceq "$aside,$all" -and $done.Kept -and -not $done.Old) "the new package takes the place of the one before ($($done.Exit) $($done.Why))"
    $done = Install-Copy 'open' 'version' $true $true
    Assert ($done.Exit -eq 0 -and $done.There -ceq "$aside,$all" -and $done.Answer.Count -eq 2 -and $done.Answer -notcontains $false) "agent sessions that are open go on through an update ($($done.Exit) $($done.There) $($done.Answer))"
    Assert (-not $done.Searched) 'and Windows does not search the whole PC for them'
    $done = Install-Copy 'broken' 'rights' $false
    Assert ($done.Exit -eq 1603 -and $done.There -ceq '') "when a step fails, nothing stays ($($done.Exit) $($done.There))"
    $done = Install-Copy 'back' 'rights' $true
    Assert ($done.Exit -eq 1603 -and $done.Old -and $done.There -ceq 'cvm.exe,WindowsToVmAgentAdapter (1).msi') "or everything from before comes back ($($done.Exit) $($done.There))"
    $asked = New-Object -ComObject WindowsInstaller.Installer
    Assert ($asked.GetType().InvokeMember('ProductState', 'GetProperty', $null, $asked, [object[]]@($code)) -eq -1) 'and Windows knows of no installation'
    $asked = $null

    # What those steps do, in a private folder.
    $rights = $image.GetType('WindowsToVm.Rights', $true)
    # The account is counted from the name of the service, before Windows knows the service.
    $known = [Security.Principal.NTAccount]::new('NT SERVICE\TrustedInstaller').Translate([Security.Principal.SecurityIdentifier]).Value
    Assert ($known -ceq 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464' -and $rights.GetMethod('Account', $hidden).Invoke($null, @('TrustedInstaller')).Value -ceq $known) 'the account of a service is the one that Windows gives it'
    $room = Join-Path $private 'State'; $elsewhere = Join-Path $private 'elsewhere'; $one = Join-Path $room ('a' * 32)
    foreach ($folder in $elsewhere, "$one\Exchange\$('b' * 32)", "$room\Somebody") { [void][IO.Directory]::CreateDirectory($folder) }
    foreach ($file in "$room\operator.sid", "$one\binding.json", "$one\Exchange\$('b' * 32)\a.txt", "$room\Somebody\keep.txt", "$elsewhere\keep.txt") { [IO.File]::WriteAllText($file, 'x') }
    [void](New-Item -ItemType Junction -Path "$room\$('c' * 32)" -Target $elsewhere)
    $rights.GetMethod('Clear', $hidden).Invoke($null, [object[]]@([string]$room))
    Assert (-not (Test-Path $one) -and -not (Test-Path "$room\operator.sid")) 'the removal takes every connection with its password'
    Assert ((Test-Path "$room\Somebody\keep.txt") -and (Test-Path "$elsewhere\keep.txt")) 'and never a folder of somebody else, nor what a link leads to'
    [IO.Directory]::Delete("$room\$('c' * 32)"); Remove-Item -Recurse "$room\Somebody"
    $rights.GetMethod('Clear', $hidden).Invoke($null, [object[]]@([string]$room)); Assert (-not (Test-Path $room)) 'then the folder goes too'
    foreach ($words in @('rights'), @('rights', 'own'), @('rights', 'take', 'x'), @('rights', 'all')) {
        Assert ($rights.GetMethod('Run', $hidden).Invoke($null, [object[]]@(, [string[]]$words)) -eq 2) "$($words -join ' ') is no step"
    }
    foreach ($user in 'S-1-5-18', 'S-1-5-32-544', 'S-1-1-0', '') {
        $refused = try { $rights.GetMethod('Give', $hidden).Invoke($null, [object[]]@([string]$user, $true)); $false } catch { $_.Exception.GetBaseException() -is [ArgumentException] }
        Assert $refused "the service never answers '$user'"
    }
    "All $script:count checks of the setup passed."
} finally {
    # An open package cannot be deleted, and its own message would hide the real one.
    Close-Package
    Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction Continue
}
