# Embedded in the window of the program. It runs after the user's administrator approval.
# "look" finds the one next step. Every step can stop and start again, because
# the next "look" reads what is really there. Nothing here asks a question.
function New-Step([string] $Next, [string] $Title, [string] $Text, [hashtable] $More = @{}) {
    $step = @{ Next = $Next; Title = $Title; Text = $Text }
    foreach ($key in $More.Keys) { $step[$key] = $More[$key] }
    return $step
}

function Get-PrepareHost {
    $os = Get-CimInstance Win32_OperatingSystem
    if ($os.ProductType -ne 1 -or [int]$os.BuildNumber -lt 22000 -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
        return New-Step 'blocked' 'This PC cannot be used' 'The adapter needs a 64-bit PC with Windows 11.'
    }
    if ([int]$os.OperatingSystemSKU -in @(98,99,100,101)) {
        return New-Step 'blocked' 'Windows 11 Pro is needed' 'This PC has Windows 11 Home, which has no Hyper-V. Change it to Windows 11 Pro in Settings, then try again.'
    }
    $vmms = Get-Service -Name vmms -ErrorAction SilentlyContinue
    $module = @(Get-Module -ListAvailable -Name Hyper-V | Where-Object { $_.Path.StartsWith("$PSHOME\Modules\Hyper-V\", [StringComparison]::OrdinalIgnoreCase) })
    if ($vmms -and $module.Count) {
        if ([string]$vmms.Status -ne 'Running') { Start-Service -Name vmms }
        Import-CvmHyperV
        return $null
    }
    $features = @(Get-WindowsOptionalFeature -Online | Where-Object FeatureName -in @('Microsoft-Hyper-V-All','Microsoft-Hyper-V-Management-PowerShell','Microsoft-Hyper-V-Hypervisor'))
    if (-not $features.Count) { return New-Step 'blocked' 'Hyper-V is not available' 'This edition of Windows has no Hyper-V. The adapter needs Windows 11 Pro, Enterprise or Education.' }
    if (@($features | Where-Object { [string]$_.State -match 'Pending' }).Count -or -not @($features | Where-Object { [string]$_.State -ne 'Enabled' }).Count) {
        return New-Step 'restart' 'Restart this PC' 'Hyper-V is switched on, but Windows must restart to finish. Save your work first. Then open this program again from the Start menu.'
    }
    $ready = (Get-CimInstance Win32_ComputerSystem).HypervisorPresent -or @(Get-CimInstance Win32_Processor | Where-Object VirtualizationFirmwareEnabled).Count
    if (-not $ready) {
        return New-Step 'blocked' 'Virtualization is off' 'Switch on virtualization in this PC''s startup settings (BIOS or UEFI). It is named Intel VT-x, AMD-V or SVM. Then try again.'
    }
    return New-Step 'enable' 'Switch on Hyper-V' 'The test VM runs in Hyper-V, a part of Windows that is off on this PC. Windows must restart afterwards.'
}

# What the adapter may correct by itself, before the clean state is saved.
$script:PrepareRepairs = 'nestedVirtualization','automaticCheckpointsOff','checkpointsEnabled','mediaEjected'
$script:PrepareAdvice = @{
    generation2 = 'It is an old Generation 1 VM. Create a new one.'
    secureBoot = 'Switch on Secure Boot.'
    virtualTpm = 'Switch on the Trusted Platform Module.'
    nestedVirtualization = 'Virtualization inside the VM is off.'
    singleVirtualDisk = 'It must have exactly one virtual disk.'
    mediaEjected = 'Its DVD drive still holds a file.'
    networkAttached = 'Connect its network adapter to a switch.'
    automaticCheckpointsOff = 'Automatic checkpoints are on.'
    checkpointsEnabled = 'Checkpoints are switched off.'
}

# A VM that the adapter began and did not finish. Windows in it may still be
# setting itself up, and a shutdown would ruin it.
function Test-PrepareBegun($VM) { $null -ne (Get-PrepareMark $VM) -and -not @(Get-VMSnapshot -VM $VM).Count }

# What the page offers: one line for each name, the newest checkpoint first. One that was
# made while Windows was on cannot start a test, so the page counts it and leaves it out.
function Get-PreparePoints($VM, $Record) {
    $history = @(Get-VMSnapshot -VM $VM)
    $points = @(); $hidden = 0
    foreach ($name in @($history | ForEach-Object { [string]$_.Name } | Select-Object -Unique)) {
        $point = Select-CvmPoint $history $name
        if (-not (Test-CvmPoint $VM $point)) { $hidden++; continue }
        $below = @(Get-CvmBelow $VM $history $point)
        $linux = @(foreach ($child in @($below | ForEach-Object { [string]$_.Name } | Select-Object -Unique)) { $one = Select-CvmPoint $below $child; @{ Name = [string]$child; Made = [datetime]$one.CreationTime } })
        $points += @{ Name = [string]$name; Made = [datetime]$point.CreationTime; Linux = @($linux | Sort-Object { $_.Made } -Descending) }
    }
    $points = @($points | Sort-Object { $_.Made } -Descending)
    $names = @($points | ForEach-Object { $_.Name })
    $held = if ($Record) { Get-CvmNames $Record } else { @{ Point = ''; Linux = $null } }
    # Nothing is chosen for the user when it is not clear which one is meant.
    $chosen = if ($held.Point -and $names -ccontains $held.Point) { $held.Point } elseif ($names -ccontains $script:CvmPoint) { $script:CvmPoint } elseif ($names.Count -eq 1) { $names[0] } else { '' }
    return @{ Points = $points; Hidden = $hidden; Point = [string]$chosen; Linux = $(if ($chosen -ceq $held.Point) { $held.Linux }) }
}

function New-PrepareNone($VM) {
    return New-Step 'blocked' 'No checkpoint can start a test' "Every checkpoint of ""$($VM.Name)"" was made while Windows in it was on. Tests need one that was made while it was shut down. The adapter changes none of yours.`n`nIn Hyper-V Manager, shut Windows in the VM down, right-click the VM and choose Checkpoint. Then try again." @{ Id = [string]$VM.Id }
}

# Only the user knows whether the work after another checkpoint still matters.
function New-PrepareElsewhere($VM, $Active, [string] $Point) {
    return New-Step 'blocked' 'The VM continues from another saved state' "The VM ""$($VM.Name)"" continues from ""$($Active.Name)"". Tests start from $Point. In Hyper-V Manager, right-click the checkpoint $Point and choose Apply, then try again. Your checkpoints stay. Changes that you made after the last checkpoint are lost." @{ Id = [string]$VM.Id }
}

function Get-PrepareActive($VM) {
    $parent = @(Get-VMSnapshot -ParentOf $VM)
    if ($parent.Count -ne 1 -or $null -eq $parent[0]) { Stop-Cvm 'wrong_branch' "Hyper-V does not name the checkpoint that ""$($VM.Name)"" continues from. Try again." }
    return $parent[0]
}

# Without an own choice for Linux, one that the user makes later is found by its name.
function Get-PrepareLinux($VM, [string] $Point, [string] $Linux) {
    if ($Linux) { return $Linux }
    $history = @(Get-VMSnapshot -VM $VM)
    $first = Select-CvmPoint $history $Point
    if ($first -and @(Get-CvmBelow $VM $history $first).Count) { return '' }
    return "$Point-WSL"
}

function Get-PrepareCandidate($VM, $Record) {
    if ([string]$VM.State -ne 'Off' -and -not (Test-PrepareBegun $VM)) {
        return New-Step 'power' 'The VM is on' "Shut down ""$($VM.Name)"" to continue. Save your work in it first." @{ Id = [string]$VM.Id }
    }
    $history = @(Get-VMSnapshot -VM $VM)
    $offer = if ($history.Count) { Get-PreparePoints $VM $Record } else { @{ Point = $script:CvmPoint } }
    if ($history.Count -and -not $offer.Points.Count) { return New-PrepareNone $VM }
    $checks = Get-CvmHardwareChecks $VM
    $failed = @($checks.Keys | Where-Object { -not $checks[$_] })
    # A VM that the adapter began and did not finish has no network yet.
    $own = $null -ne (Get-PrepareMark $VM)
    $fixed = @($failed | Where-Object { -not $history.Count -and ($_ -in $script:PrepareRepairs -or ($own -and $_ -eq 'networkAttached')) })
    $open = @($failed | Where-Object { $_ -notin $fixed })
    if ($open.Count) {
        $lines = ($open | ForEach-Object { '- ' + $script:PrepareAdvice[$_] }) -join "`n"
        $last = if ($history.Count) { 'Correct this in Hyper-V Manager. The checkpoints keep the old settings, so right-click the VM and choose Checkpoint to make a new one. Then try again and choose that one.' }
                else { 'Correct this in Hyper-V Manager, then try again.' }
        return New-Step 'blocked' 'The VM needs a change' "The VM ""$($VM.Name)"" cannot be used yet:`n$lines`n`n$last"
    }
    $text = "Enter the local administrator account name and password for ""$($VM.Name)"". Use the account name alone."
    if (-not $history.Count) { $text += ' The adapter sets up automatic sign-in for this account and saves the present state of the VM as the clean start of every test. Use it only for tests.' }
    return New-Step 'password' "Connect $($VM.Name)" $text (@{ Id = [string]$VM.Id; Name = $VM.Name; Fresh = -not $history.Count; First = $false; Fix = $fixed } + $offer)
}

function Get-PrepareUser { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }

function Get-PrepareRoom([string] $Root, [string] $Id) { Join-Path $Root ([guid]$Id).ToString('N') }

# Each VM has a folder with its own settings, lock and staging area. An agent can
# reserve the VM at any moment before this.
function Save-PrepareBinding([string] $Root, $Binding) {
    $room = Get-PrepareRoom $Root $Binding.VMId
    $Binding.ExchangeRoot = Join-Path $room 'Exchange'
    $null = [IO.Directory]::CreateDirectory($Binding.ExchangeRoot)
    if (-not (Test-Path -LiteralPath (Join-Path $room 'binding.json'))) { Save-CvmBinding $room $Binding -Create; return }
    Invoke-CvmLocked $room {
        try { $held = Read-CvmBinding $room }
        catch { if ($_.Exception.Data['CvmCode'] -ne 'invalid_state') { throw }; $held = $null }
        if ($held -and $held.Lease) { Stop-Cvm 'busy' "An agent reserved ""$($held.Name)"" during the installation. Try again later." }
        Save-CvmBinding $room $Binding
    }
}

# What one connected VM needs, or nothing. A VM that is on or in use is left alone.
function Get-PrepareRepair($VM, $Record) {
    # The binding is matched by ID. A changed name invalidates ordinary
    # operations, even when a reservation prevents automatic repair.
    if ($VM.Name -cne $Record.Name) {
        if ($Record.Lease) {
            return New-Step 'busy' 'A test VM is in use' "The test VM ""$($Record.Name)"" was renamed to ""$($VM.Name)"" while reserved. If the session is still active, restore the original name. If it has ended, free the test VM under its old name, then try again." @{ Id = [string]$VM.Id }
        }
        if ([string]$VM.State -ne 'Off') {
            return New-Step 'blocked' 'The VM needs a change' "The test VM ""$($Record.Name)"" was renamed to ""$($VM.Name)"". Save your work and shut it down before reconnecting it." @{ Id = [string]$VM.Id }
        }
    }
    if ($Record.Lease -or [string]$VM.State -ne 'Off') { return }
    try { $null = Get-CvmTarget $Record -Observe }
    catch {
        $code = $_.Exception.Data['CvmCode']
        if ($code -eq 'wrong_branch') { return New-PrepareElsewhere $VM (Get-PrepareActive $VM) (Get-CvmNames $Record).Point }
        # The chosen checkpoint is gone. Another one needs no password.
        if ($code -in 'baseline_missing','invalid_baseline' -and @(Get-VMSnapshot -VM $VM).Count) { return Get-PreparePoint $VM $Record }
        # The same VM with another name, place or settings is connected anew.
        if ($code -notin 'vm_changed','checks_failed','baseline_missing') { throw }
        return Get-PrepareCandidate $VM $Record
    }
}

# The page for another choice. The VM stays connected, so it needs no password.
function Get-PreparePoint($VM, $Record) {
    $offer = Get-PreparePoints $VM $Record
    if (-not $offer.Points.Count) { return New-PrepareNone $VM }
    return New-Step 'point' "Checkpoint of $($VM.Name)" 'Choose where its tests start. The next test uses your choice. If you later give another checkpoint the same name in Hyper-V, the newer one is used.' (@{ Id = [string]$VM.Id; Name = $VM.Name } + $offer)
}

function Get-PrepareChoice([string] $Root, [string] $Id) {
    $vm = Get-PrepareMachine $Id
    try { $record = Read-CvmBinding (Get-PrepareRoom $Root $Id) }
    catch {
        if ($_.Exception.Data['CvmCode'] -notin @('unpaired','invalid_state')) { throw }
        return Get-PrepareCandidate $vm
    }
    if ($record.Lease) { return New-Step 'busy' 'A test VM is in use' "An agent uses ""$($vm.Name)"" at this moment. Let it finish, then try again." @{ Id = $Id } }
    if ($vm.Name -cne $record.Name -or $vm.Path -ne $record.Path -or [string]$vm.State -ne 'Off' -or -not @(Get-VMSnapshot -VM $vm).Count) { return Get-PrepareCandidate $vm $record }
    return Get-PreparePoint $vm $record
}

# Keeps the choice and puts the VM on it, so that it never stays on a checkpoint that
# its tests no longer know. What the last test left is not needed anymore. Anything
# else in the VM belongs to the user.
function Save-PreparePoint([string] $Root, $Given) {
    $id = [string]$Given.Id
    $room = Get-PrepareRoom $Root $id
    Invoke-CvmLocked $room {
        $record = Read-CvmBinding $room
        $vm = Get-CvmMachine $record
        if ($record.Lease) { Stop-Cvm 'busy' "An agent reserved ""$($vm.Name)"" in the meantime. Nothing was changed. Let it finish, then try again." }
        if ([string]$vm.State -ne 'Off') { Stop-Cvm 'vm_in_use' 'The VM was switched on in the meantime. Nothing was changed. Shut it down, then try again.' }
        $history = @(Get-VMSnapshot -VM $vm)
        $point = Select-CvmPoint $history ([string]$Given.Point)
        $linux = [string]$Given['Linux']
        $child = if ($point -and $linux) { Select-CvmPoint @(Get-CvmBelow $vm $history $point) $linux }
        if (-not (Test-CvmPoint $vm $point) -or ($linux -and -not $child)) { Stop-Cvm 'vm_changed' 'The checkpoints changed in the meantime. Nothing was changed. Try again.' }
        $old = Get-CvmNames $record
        $before = Select-CvmPoint $history $old.Point
        $tests = @([string]$record.BaselineId)
        if ($record.PSObject.Properties['WslBaselineId']) { $tests += [string]$record.WslBaselineId }
        if ($before) { $tests += @(@($before) + @(Get-CvmBelow $vm $history $before | Where-Object Name -ceq $old.Linux) | ForEach-Object { [string]$_.Id }) }
        $active = Get-PrepareActive $vm
        $stays = $active.Id -eq $point.Id -or ($child -and $active.Id -eq $child.Id)
        if (-not $stays -and [string]$active.Id -notin $tests) { return New-PrepareElsewhere $vm $active $point.Name }
        $record.BaselineId = [string]$point.Id
        $record.PSObject.Properties.Remove('WslBaselineId')
        $record | Add-Member -NotePropertyName BaselineName -NotePropertyValue ([string]$point.Name) -Force
        $record | Add-Member -NotePropertyName WslName -NotePropertyValue (Get-PrepareLinux $vm $point.Name $linux) -Force
        if (-not $stays) {
            Assert-CvmOff $vm.Id 'vm_in_use'
            $null = Restore-VMSnapshot -VMSnapshot $point -Confirm:$false
            Wait-CvmRestore $record $point.Id
        }
        $checks = Get-CvmHardwareChecks (Get-PrepareMachine $id)
        $failed = @($checks.Keys | Where-Object { -not $checks[$_] })
        if ($failed.Count) {
            if (-not $stays) { $null = Restore-VMSnapshot -VMSnapshot $active -Confirm:$false }
            Stop-Cvm 'checks_failed' "The checkpoint $($point.Name) has settings that tests cannot use:`n$((@($failed | ForEach-Object { '- ' + $script:PrepareAdvice[$_] })) -join "`n")`n`nYour earlier choice stays."
        }
        Save-CvmBinding $room $record
    }
}

function Get-PrepareStep([string] $Root, [string[]] $Skip, $Repair, $ReadStatus) {
    $step = Get-PrepareHost
    if ($step) { return $step }
    $machines = @(Get-VM -ErrorAction Stop | Sort-Object Name)
    $null = $Repair.Invoke()
    if ([IO.File]::ReadAllText((Join-Path $Root 'operator.sid')).Trim() -ne (Get-PrepareUser)) {
        return New-Step 'blocked' 'Another Windows user installed this' 'Sign in as the Windows user who installed the adapter, then try again.'
    }
    foreach ($room in @([IO.Directory]::GetDirectories($Root) | Sort-Object)) {
        $key = Split-Path $room -Leaf
        if ($key -cnotmatch '\A[a-f0-9]{32}\z') { continue }
        $id = [string][guid]$key
        $record = $damage = $null
        try { $record = Read-CvmBinding $room } catch {
            if ($_.Exception.Data['CvmCode'] -eq 'unpaired') { continue }
            $damage = $_
        }
        $vm = @($machines | Where-Object { [string]$_.Id -eq $id })
        # Somebody deleted this VM. Its settings and its password go too.
        if (-not $vm.Count) { return New-Step 'gone' 'Update the adapter' '' @{ Id = $id } }
        if ($damage) {
            # Damaged settings are written again. The VM stays as it is.
            if ($damage.Exception.Data['CvmCode'] -ne 'invalid_state') { throw $damage }
            if ($id -in $Skip) { continue }
            $step = Get-PrepareCandidate $vm[0]
            $step.Several = $machines.Count -gt 1
            return $step
        }
        if ($id -in $Skip) { continue }
        $step = Get-PrepareRepair $vm[0] $record
        if ($step) {
            # One VM that needs something must not keep the user from the others.
            $step.Several = $machines.Count -gt 1
            return $step
        }
    }
    $status = $ReadStatus.Invoke() | ConvertFrom-Json
    if (-not $status.ok) { return New-Step 'blocked' 'The adapter does not answer' $status.message }
    return New-Step 'ready' '' ''
}

# The one VM that the user picked. It can be new, or connected and in need of a repair.
function Get-PrepareChosen([string] $Root, [string] $Id) {
    $vm = Get-PrepareMachine $Id
    try { $record = Read-CvmBinding (Get-PrepareRoom $Root $Id) }
    catch {
        if ($_.Exception.Data['CvmCode'] -notin @('unpaired','invalid_state')) { throw }
        return Get-PrepareCandidate $vm
    }
    $step = Get-PrepareRepair $vm $record
    if ($step) { return $step }
    if (-not $record.Lease -and [string]$vm.State -ne 'Off') { return New-Step 'power' 'The VM is on' "Shut down ""$($vm.Name)"" to continue. Save your work in it first." @{ Id = $Id } }
    return New-Step 'ready' '' ''
}

# A new connection stays only when the service can use it.
function Confirm-PrepareBinding([string] $Root, [string] $Id, [bool] $New, $ReadStatus) {
    $problem = ''
    for ($i = 0; $i -lt 30; $i++) {
        $status = $ReadStatus.Invoke() | ConvertFrom-Json
        if (-not $status.ok) { $problem = [string]$status.message }
        else {
            $seen = @($status.result.machines | Where-Object { $_.connected -and [string]$_.id -eq $Id })
            if ($seen.Count -and -not $seen[0].PSObject.Properties['problem']) { return }
            $problem = if ($seen.Count) { [string]$seen[0].problem } else { 'It does not list this VM.' }
        }
        Start-Sleep -Seconds 1
    }
    if ($New) { Remove-Item -LiteralPath (Join-Path (Get-PrepareRoom $Root $Id) 'binding.json') }
    Stop-Cvm 'not_confirmed' "The adapter on this PC cannot use ""$((Get-PrepareMachine $Id).Name)"". It answered: $problem`n`nThe other VMs are as before. When no test runs, open Details in the window of the program and repair it, then try again."
}

function Get-PrepareMachine([string] $Id) {
    $vm = @(Get-VM -Id ([guid]$Id) -ErrorAction Stop)
    if ($vm.Count -ne 1) { Stop-Cvm 'vm_changed' 'The VM changed. Try again.' }
    return $vm[0]
}

function Wait-PreparePower([string] $Id, [string] $State, [int] $Seconds) {
    for ($i = 0; $i -lt $Seconds; $i++) {
        $vm = Get-PrepareMachine $Id
        if ($State -eq 'Off' -and [string]$vm.State -eq 'Off') { return $vm }
        if ($State -eq 'Running' -and (Test-CvmHeartbeat $vm)) { return $vm }
        Start-Sleep -Seconds 1
    }
    if ($State -eq 'Off') { Stop-Cvm 'state_timeout' 'The VM did not shut down. Close the open programs in it, then try again.' }
    Stop-Cvm 'state_timeout' 'Windows in the VM did not start in time. Open the VM in Hyper-V Manager to see why, then try again.'
}

function Stop-PrepareGuest([string] $Id) {
    $vm = Get-PrepareMachine $Id
    if ([string]$vm.State -eq 'Off') { return }
    if ([string]$vm.State -eq 'Saved') { $null = Start-VM -VM $vm -Confirm:$false; $vm = Wait-PreparePower $Id 'Running' 180 }
    try { $null = Stop-VM -VM $vm -Confirm:$false -ErrorAction Stop } catch { $null = $_ }
    $null = Wait-PreparePower $Id 'Off' 120
}

# The first start of a new Windows takes minutes. A wrong password asks again
# while the VM stays on.
# After an interruption the account may not exist yet, and the password is typed
# anew. Twelve slow tries give Windows 15 minutes and never lock the account.
function Test-PrepareGuest([string] $Id, [pscredential] $Credential, $Ask, [bool] $First, [bool] $Fresh, [bool] $Begun) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $pauses = if ($Begun) { @(75) * 12 } else { $script:GuestPauses }
    $patience = if ($First -or $Begun) { 2400 } else { 90 }
    $tries = 0
    $asked = $false
    $checks = $null
    $name = (Get-PrepareMachine $Id).Name
    while ($true) {
        $wrong = $false
        try {
            $session = New-CvmSession (Get-PrepareMachine $Id) $Credential $script:GuestStart
            try { $checks = Get-CvmGuestChecks (Read-CvmIdentity $session $Credential.UserName -Setup) } finally { Remove-PSSession -Session $session }
            if (Test-CvmChecks $checks) { return $Credential }
            # A Windows that waits at its sign-in page. Set this up once, before
            # its clean state is saved.
            if ($Fresh -and -not $First -and (-not $Begun -or $timer.Elapsed.TotalSeconds -ge 600) -and $checks.windows11x64 -and $checks.administrator -and -not $checks.autologonConfigured) {
                $Fresh = $false
                Invoke-PrepareFinish $Id $Credential $true
                Stop-PrepareGuest $Id
                $null = Start-VM -VM (Get-PrepareMachine $Id) -Confirm:$false
                $null = Wait-PreparePower $Id 'Running' 240
                $checks = $null
                $timer.Restart()
                continue
            }
        } catch {
            if (-not $_.Exception.Data.Contains('CvmCode')) { throw }
            $wrong = $_.Exception.Data['CvmPassword'] -eq $true
        }
        if ($checks) {
            # The password is right. Windows may still be signing in. Nothing
            # else changes by itself.
            if (-not $checks.windows11x64 -or -not $checks.administrator -or $timer.Elapsed.TotalSeconds -ge $patience) { break }
            Start-Sleep -Seconds 2
        } elseif ($First -or ($Begun -and -not $wrong)) {
            if ($timer.Elapsed.TotalSeconds -ge 2400) { Stop-Cvm 'state_timeout' 'The new Windows did not reach its desktop in 40 minutes. Open the VM in Hyper-V Manager to see why.' }
            Start-Sleep -Seconds 2
        } elseif (-not $wrong) {
            # Windows is still starting. This says nothing about the password.
            if ($timer.Elapsed.TotalSeconds -ge $script:GuestStart) { Stop-Cvm 'state_timeout' "Windows in ""$name"" did not accept a connection in five minutes. Open the VM in Hyper-V Manager to see why, then try again." }
            Start-Sleep -Seconds 5
        } elseif ($tries -lt $pauses.Count) {
            Start-Sleep -Seconds $pauses[$tries++]
        } else {
            $again = if ($asked) { ' If you are sure about it, wait ten minutes first. Windows locks an account for that long after ten wrong tries.' } else { '' }
            if ($Begun) { $again += " $script:PrepareRuined" }
            $Credential = $Ask.Invoke("""$name"" did not accept this password for the account $($Credential.UserName). Enter the account and password of this VM.$again")
            if ($null -eq $Credential) { Stop-Cvm 'cancelled' 'Cancelled.' }
            $asked = $true; $pauses = @(5); $tries = 0
            $timer.Restart()
        }
    }
    if (-not $checks.windows11x64) { Stop-Cvm 'guest_unsuitable' """$name"" does not have 64-bit Windows 11." }
    if (-not $checks.administrator) { Stop-Cvm 'guest_unsuitable' "In ""$name"", make the account $($Credential.UserName) an administrator. Then try again." }
    Stop-Cvm 'guest_unsuitable' """$name"" must sign in as $($Credential.UserName) by itself when it starts, and the chosen checkpoint does not. Set up the automatic sign-in in Windows, shut it down, make a new checkpoint in Hyper-V Manager and choose that one. Or delete all checkpoints of this VM and try again. The adapter then sets up the sign-in and saves a new one."
}

$script:PrepareRuined = 'If Windows in the VM says that its installation failed, delete the VM in Hyper-V Manager, delete its folder and create it again.'

function Invoke-PrepareFinish([string] $Id, [pscredential] $Credential, [bool] $SignIn) {
    $session = New-CvmSession (Get-PrepareMachine $Id) $Credential $script:GuestStart
    try { $null = Invoke-Command -Session $session -ScriptBlock $script:PrepareFinish -ArgumentList $Credential.Password,$SignIn -ErrorAction Stop }
    finally { Remove-PSSession -Session $session }
}

# Only for a VM that the adapter made. One that the user brings keeps its own look.
# The answer names what Windows refused and the VM can do without.
function Set-PrepareQuiet([string] $Id, [pscredential] $Credential) {
    $session = New-CvmSession (Get-PrepareMachine $Id) $Credential $script:GuestStart
    try { return @(Invoke-Command -Session $session -ScriptBlock $script:PrepareQuiet -ArgumentList $script:PrepareSettings -ErrorAction Stop | ForEach-Object { [string]$_ }) }
    finally { Remove-PSSession -Session $session }
}

function Save-PrepareCheckpoint([string] $Id, [string] $Point) {
    $vm = Get-PrepareMachine $Id
    if (@(Get-VMSnapshot -VM $vm).Count) { Stop-Cvm 'vm_changed' 'A checkpoint appeared meanwhile. Try again.' }
    $null = Checkpoint-VM -VM $vm -SnapshotName $Point -Confirm:$false
    for ($i = 0; $i -lt 60; $i++) {
        try { $null = Get-CvmCheckpoints (Get-PrepareMachine $Id) $Point; return } catch { Start-Sleep -Milliseconds 500 }
    }
    Stop-Cvm 'checkpoint_missing' "Hyper-V did not confirm the checkpoint $Point. Try again."
}

# Checks the VM with its password, saves its clean state when that is missing
# and keeps the connection data for the service. The VM is Off afterwards.
function Invoke-PreparePair([string] $Root, $Given, [pscredential] $Credential, $Tell, $Ask, $ReadStatus) {
    $id = [string]$Given.Id
    $vm = Get-PrepareMachine $id
    $point = [string]$Given['Point']
    $refused = [WindowsToVm.NewMachine]::Checkpoint($point)
    if ($refused) { Stop-Cvm 'refused' $refused }
    $made = $null -ne (Get-PrepareMark $vm)
    $begun = $made -and $Given.Fresh -and -not $Given.First
    $Given.Notes = @()
    foreach ($name in @($Given.Fix)) {
        switch ($name) {
            'nestedVirtualization' { Set-VMProcessor -VM $vm -ExposeVirtualizationExtensions $true }
            'automaticCheckpointsOff' { Set-VM -VM $vm -AutomaticCheckpointsEnabled $false }
            'checkpointsEnabled' { Set-VM -VM $vm -CheckpointType Production }
            # A new VM gets its network after its settings, further below.
            'networkAttached' { if (-not $Given.Fresh) { Connect-PrepareNetwork $vm } }
            'mediaEjected' { Get-VMDvdDrive -VM $vm | Set-VMDvdDrive -Path $null }
        }
    }
    try {
        if ($Given.Fresh) {
            $Tell.Invoke($(if ($Given.First) { 'Windows starts for the first time. This takes some minutes' } elseif ($begun) { 'Windows finishes its setup. This can take some minutes' } else { 'Starting the test VM' }))
            if (-not $begun -or [string]$vm.State -ne 'Running') {
                # Copying Windows took a while, and other programs went on meanwhile.
                if ($made) { Assert-PrepareMemory ([int]($vm.MemoryStartup / 1GB)) }
                $null = Start-VM -VM $vm -Confirm:$false
            }
            $null = Wait-PreparePower $id 'Running' 240
            if (-not $Given.First -and -not $begun) { $Tell.Invoke('Checking Windows in the test VM') }
            $Credential = Test-PrepareGuest $id $Credential $Ask $Given.First $true $begun
            $begun = $false
            Invoke-PrepareFinish $id $Credential $false
            if ($made) { $Given.Notes = @(Set-PrepareQuiet $id $Credential) }
            $Tell.Invoke('Saving the clean state')
            Stop-PrepareGuest $id
            Connect-PrepareNetwork (Get-PrepareMachine $id)
            Save-PrepareCheckpoint $id $point
        }
        $expected = Get-CvmCandidate $vm.Name $point (Get-PrepareLinux $vm $point ([string]$Given['Linux']))
        $Tell.Invoke('Starting the test VM')
        $null = Start-VM -VM (Get-PrepareMachine $id) -Confirm:$false
        $null = Wait-PreparePower $id 'Running' 240
        $Tell.Invoke('Checking Windows in the test VM')
        $Credential = Test-PrepareGuest $id $Credential $Ask $false $false
        if ($made -and $Given.Fresh -and -not (Test-PrepareDisk $id $Credential)) { $Given.Notes += 'no encryption of its disk' }
        $exchange = Join-Path (Get-PrepareRoom $Root $id) 'Exchange'
        $null = [IO.Directory]::CreateDirectory($exchange)
        $binding = New-CvmBinding $vm.Name $Credential.UserName $exchange $Credential $expected
        $Tell.Invoke('Shutting the test VM down')
        Stop-PrepareGuest $id
    } catch {
        $problem = $_
        # Here Windows was not ready yet. It stays on, so that its setup can end or show its fault.
        if ($begun) {
            if ($problem.Exception.Data['CvmCode'] -eq 'state_timeout') { Stop-Cvm 'state_timeout' "$($problem.Exception.Message) $script:PrepareRuined" }
            throw $problem
        }
        try { Stop-PrepareGuest $id } catch { $null = $_ }
        throw $problem
    }
    $null = Get-CvmTarget $binding
    $new = -not (Test-Path -LiteralPath (Join-Path (Get-PrepareRoom $Root $id) 'binding.json'))
    Save-PrepareBinding $Root $binding
    Confirm-PrepareBinding $Root $id $new $ReadStatus
}

function Get-PrepareDrives { [IO.DriveInfo]::GetDrives() }

# The folder of the user for new VMs. Without room on its drive, the same on the
# drive with the most, and the page says so.
function Get-PrepareParent([long] $Needed, [string] $Wanted) {
    $usual = if ($Wanted) { $Wanted } else { [WindowsToVm.NewMachine]::Home([Environment]::GetFolderPath('UserProfile')) }
    $drives = @(Get-PrepareDrives | Where-Object { [string]$_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.DriveFormat -in @('NTFS','ReFS') -and $_.AvailableFreeSpace -ge $Needed } |
        Sort-Object AvailableFreeSpace -Descending)
    if (-not $drives.Count) { Stop-Cvm 'disk_full' "The test VM needs $([Math]::Round($Needed / 1GB)) GB of free disk space on one drive. Free some space, then try again." }
    $root = @($drives | Where-Object { $usual.StartsWith($_.RootDirectory.FullName, [StringComparison]::OrdinalIgnoreCase) })
    if ($root.Count) { return @{ Parent = $usual.TrimEnd('\'); Moved = '' } }
    return @{ Parent = [IO.Path]::Combine($drives[0].RootDirectory.FullName, 'Hyper-V-Machines')
              Moved = "Drive $($usual.Substring(0, 2)) with your Documents folder has less than $([Math]::Round($Needed / 1GB)) GB free, so this is a folder on another drive." }
}

function Get-PrepareCores { [Environment]::ProcessorCount }
# In bytes. A rounded number could promise memory that is not there.
function Get-PrepareFree { [long](Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB }
function Assert-PrepareMemory([int] $Start) {
    $refused = [WindowsToVm.NewMachine]::Fits((Get-PrepareFree), $Start)
    if ($refused) { Stop-Cvm 'refused' $refused }
}

function Test-PrepareKeyboard([string] $Id) { Test-Path -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\$Id" }

# How Windows in the new VM writes dates, which keyboard it has and where its clock
# stands. The language of its texts comes with the Windows file.
function Get-PrepareRegion([string] $Kind) {
    if ($Kind -ceq 'uk') { return @{ Id = 'uk'; Locale = 'en-GB'; Keyboard = '0809:00000809'; TimeZone = 'GMT Standard Time'; Custom = '' } }
    if ($Kind -cne 'pc') { Stop-Cvm 'refused' 'Choose the region of this PC or the United Kingdom.' }
    $locale = (Get-Culture).Name
    $languages = Get-WinUserLanguageList
    $keyboard = "$(@(@($languages)[0].InputMethodTips) | Select-Object -First 1)"
    # Windows setup also takes the name of a language and then uses its usual keyboard.
    if ($keyboard -notmatch '\A[0-9a-f]{4}:([0-9a-f]{8}|\{[0-9a-f-]{36}\}\{[0-9a-f-]{36}\})\z') { $keyboard = $locale }
    # Every keyboard of Windows has a number that starts with 0. Another one exists only
    # where somebody installed it. The new Windows gets the usual one of the same language.
    $custom = ''
    if ($keyboard -match '\A([0-9a-f]{4}):[1-9a-f][0-9a-f]{7}\z') {
        $custom = $keyboard
        $language = $Matches[1]
        $keyboard = if (Test-PrepareKeyboard "0000$language") { "${language}:0000$language" } else { $locale }
    }
    return @{ Id = 'pc'; Locale = $locale; Keyboard = $keyboard; TimeZone = (Get-TimeZone).Id; Custom = $custom }
}

# What the page for a new VM suggests. The user can change all of it.
function Get-PreparePlan([string[]] $Places, [string] $Into) {
    $taken = [string[]]@(Get-VM -ErrorAction Stop | ForEach-Object Name)
    $found = Get-PrepareParent 60GB $Into
    $parent = $found.Parent
    $rules = [WindowsToVm.NewMachine]
    $name = $rules::Free($taken, $parent)
    $files = [string[]]@($rules::Discs($Places))
    $networks = @(Get-PrepareNetworks)
    return New-Step 'make' 'Create new VM' 'Windows 11 goes on a new VM, which is then set up and connected. This takes about 20 minutes, and longer while other VMs work. You can go on working.' @{
        Name = $name; Parent = $parent; Instead = $parent; Moved = $found.Moved; Taken = $taken; Account = 'Agent'; Checkpoint = $script:CvmPoint
        Computer = $rules::Computer($name, 'Agent'); ComputerAuto = $true
        # With several files only the user knows which one is meant.
        File = $(if ($files.Count -eq 1) { $files[0] } else { '' }); Files = $files
        Region = 'pc'; Regions = @((Get-PrepareRegion 'pc'), (Get-PrepareRegion 'uk'))
        Switch = "$($networks | Where-Object { $_.Usual } | ForEach-Object { $_.Id })"; Networks = $networks
        Cores = $rules::Cores((Get-PrepareCores)); Present = Get-PrepareCores
        Least = $rules::Least; Start = $rules::Start; Most = $rules::Most; Free = Get-PrepareFree }
}

# The disk holds the sign-in password of the test VM. On another drive than C:
# every user of the PC could read it.
function New-PrepareFolder([string] $Path) {
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18','S-1-5-32-544','S-1-5-32-578') {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    }
    # Only the folder of the VM is private. One above it stays as the user has it.
    $null = [IO.Directory]::CreateDirectory((Split-Path $Path))
    $null = [IO.Directory]::CreateDirectory($Path, $acl)
}

# The networks of Hyper-V. Its own one, the Default Switch, gives a VM the internet
# through this PC and keeps it out of the user's network. Only this one is taken
# without a question. Its name differs between languages, its number does not.
function Get-PrepareNetworks {
    return @(Get-VMSwitch | ForEach-Object {
        @{ Id = [string]$_.Id; Name = [string]$_.Name; Kind = [string]$_.SwitchType
           Usual = [string]$_.Id -eq 'c08cb7b8-9b3c-408e-8e30-5e16a3aeb444' -and [string]$_.SwitchType -eq 'Internal' }
    } | Sort-Object { -not $_.Usual }, { $_.Name })
}

function Get-PrepareSwitch([string] $Id) {
    if (-not $Id) {
        $Id = "$(Get-PrepareNetworks | Where-Object { $_.Usual } | ForEach-Object { $_.Id })"
        if (-not $Id) { Stop-Cvm 'switch_missing' 'The Default Switch of Hyper-V is missing. Restart this PC, or choose another network for the new VM.' }
    }
    $found = @(Get-VMSwitch | Where-Object { [string]$_.Id -eq $Id })
    if ($found.Count -ne 1) { Stop-Cvm 'switch_missing' 'The network that was chosen for the new VM is not there any more. Choose another one, or connect the VM to a network in Hyper-V Manager.' }
    return $found[0]
}

# A new VM gets its network after its first desktop. With one from the start,
# Windows loads updates in the middle of its setup, and nobody can refuse them.
# The mark shows which VM still waits for it when an attempt ended early, and
# which network the user chose.
$script:PrepareMark = 'Windows to VM Agent Adapter is setting this VM up'
function Get-PrepareMark($VM) {
    if ([string]$VM.Notes -cmatch "\A$($script:PrepareMark)(?:\. Network ([0-9a-f-]{36}))?\z") { return @{ Switch = [string]$Matches[1] } }
}

function Connect-PrepareNetwork($VM) {
    $mark = Get-PrepareMark $VM
    if (-not $mark) { return }
    $open = @(Get-VMNetworkAdapter -VM $VM | Where-Object { -not $_.SwitchName })
    if ($open.Count) {
        $switch = Get-PrepareSwitch $mark.Switch
        foreach ($adapter in $open) { Connect-VMNetworkAdapter -VMNetworkAdapter $adapter -VMSwitch $switch }
        if (@(Get-VMNetworkAdapter -VM $VM | Where-Object { [string]$_.SwitchId -eq [string]$switch.Id }).Count -lt $open.Count) { Stop-Cvm 'switch_missing' "Hyper-V did not connect the new VM to ""$($switch.Name)"". Try again." }
    }
    Set-VM -VM $VM -Notes ''
}

# The editions of 64-bit Windows 11 in the file, Pro first.
function Get-PrepareImage([string] $Path) {
    $text = [WindowsToVm.NewMachine]::Editions($Path)
    if (-not $text) { return }
    $images = @(foreach ($image in ([xml]$text).SelectNodes('/WIM/IMAGE')) {
        $read = { param($path) $node = $image.SelectSingleNode($path); if ($node) { $node.InnerText } }
        if ((& $read 'WINDOWS/ARCH') -ne '9' -or (& $read 'WINDOWS/INSTALLATIONTYPE') -ne 'Client' -or [int](& $read 'WINDOWS/VERSION/BUILD') -lt 22000) { continue }
        # A file with several names counts once for each of them, but lies on the disk once.
        [pscustomobject]@{ Index = [int]$image.GetAttribute('INDEX'); Edition = & $read 'WINDOWS/EDITIONID'; Name = & $read 'NAME'; Build = [int](& $read 'WINDOWS/VERSION/BUILD'); Language = [string](& $read 'WINDOWS/LANGUAGES/DEFAULT'); Size = [long](& $read 'TOTALBYTES') - [long](& $read 'HARDLINKBYTES') }
    })
    @('Professional','Enterprise','Education' | ForEach-Object { $edition = $_; $images | Where-Object Edition -eq $edition }) + $images | Select-Object -First 1
}

# Opens the Windows file and finds the edition for the VM. A file that the user has
# open already stays open. Mine says whether closing it is our task.
function Read-PrepareFile([hashtable] $Disc) {
    if (-not $Disc.File -or -not (Test-Path -LiteralPath $Disc.File -PathType Leaf)) { Stop-Cvm 'file_refused' "This file does not exist: $($Disc.File)" }
    try {
        $there = Get-DiskImage -ImagePath $Disc.File
        if (-not $there.Attached) {
            # A stop in the middle of it passes the catch, so this comes first.
            $Disc.Mine = $true
            $there = Mount-DiskImage -ImagePath $Disc.File -Access ReadOnly -PassThru
        }
    } catch {
        $Disc.Mine = $false
        Stop-Cvm 'file_refused' 'Windows cannot open this file. Download the Windows 11 file (.iso) from Microsoft again.'
    }
    # Windows also opens a file that holds no disc. It then has no drive letter.
    $source = @($there | Get-Volume | Where-Object DriveLetter | ForEach-Object { "$($_.DriveLetter):\sources\install.wim","$($_.DriveLetter):\sources\install.esd" } | Where-Object { Test-Path -LiteralPath $_ })
    if (-not $source.Count) { Stop-Cvm 'file_refused' 'This file does not contain Windows 11. Choose the Windows 11 file (.iso) from Microsoft.' }
    $image = Get-PrepareImage $source[0]
    if (-not $image) { Stop-Cvm 'file_refused' 'This file does not contain 64-bit Windows 11. Choose the Windows 11 file (.iso) from Microsoft.' }
    $Disc.Source = $source[0]
    return $image
}

function Close-PrepareFile([hashtable] $Disc) { if ($Disc.Mine) { $null = Dismount-DiskImage -ImagePath $Disc.File -ErrorAction SilentlyContinue; $Disc.Mine = $false } }

# What Windows does before it makes the first profile: the settings for the whole
# computer, so that nothing greets or advertises at the first desktop, and the end
# of the first app updates. A command that fails must not end the setup.
function Get-PrepareCommands {
    foreach ($line in $script:PrepareSettings -split '\r?\n') {
        $path, $name, $value = $line.Split('|')
        $kind = if ($value -match '^\d+$') { 'REG_DWORD' } else { 'REG_SZ' }
        if ($path.StartsWith('HKLM:\')) { "cmd.exe /c reg.exe add ""$($path.Remove(4, 1))"" /v $name /t $kind /d ""$($value.Replace('"', '\"'))"" /f & exit /b 0" }
    }
    'powershell.exe -NoProfile -NonInteractive -Command "Get-ChildItem ''HKLM:\SOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe'' -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue; exit 0"'
}

# The taskbar of every new profile starts without programs. The one that it names
# does not exist, because Windows takes an empty list for none at all.
$script:PreparePins = '<LayoutModificationTemplate xmlns="http://schemas.microsoft.com/Start/2014/LayoutModification" xmlns:defaultlayout="http://schemas.microsoft.com/Start/2014/FullDefaultLayout" xmlns:taskbar="http://schemas.microsoft.com/Start/2014/TaskbarLayout" Version="1"><CustomTaskbarLayoutCollection PinListPlacement="Replace"><defaultlayout:TaskbarLayout><taskbar:TaskbarPinList><taskbar:DesktopApp DesktopApplicationID="TestVM.NoProgram"/></taskbar:TaskbarPinList></defaultlayout:TaskbarLayout></CustomTaskbarLayoutCollection></LayoutModificationTemplate>'

# The answers that Windows setup would ask for. The password is stored in the
# form that Windows expects and removed from the VM after the first start.
function New-PrepareAnswers([pscredential] $Credential, [string] $Locale, [string] $Keyboard, [string] $TimeZone, [string] $Computer) {
    $secret = $Credential.GetNetworkCredential().Password
    $hide = { param($name) [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($secret + $name)) }
    $xml = [xml]@'
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
 <settings pass="specialize">
  <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"><ComputerName/><TimeZone/></component>
  <component name="Microsoft-Windows-Deployment" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"><RunSynchronous/></component>
 </settings>
 <settings pass="oobeSystem">
  <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"><InputLocale/><SystemLocale/><UserLocale/></component>
  <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
   <OOBE><HideEULAPage>true</HideEULAPage><HideOnlineAccountScreens>true</HideOnlineAccountScreens><HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE><ProtectYourPC>3</ProtectYourPC></OOBE>
   <UserAccounts><LocalAccounts><LocalAccount wcm:action="add"><Name/><Group>Administrators</Group><Password><Value/><PlainText>false</PlainText></Password></LocalAccount></LocalAccounts></UserAccounts>
   <AutoLogon><Enabled>true</Enabled><LogonCount>9999</LogonCount><Username/><Password><Value/><PlainText>false</PlainText></Password></AutoLogon>
  </component>
 </settings>
</unattend>
'@
    $set = { param($path, $value) foreach ($node in $xml.SelectNodes($path)) { $node.InnerText = $value } }
    & $set "//*[local-name()='TimeZone']" $TimeZone
    & $set "//*[local-name()='ComputerName']" $Computer
    & $set "//*[local-name()='InputLocale']" $Keyboard
    & $set "//*[local-name()='SystemLocale' or local-name()='UserLocale']" $Locale
    & $set "//*[local-name()='LocalAccount']/*[local-name()='Name'] | //*[local-name()='AutoLogon']/*[local-name()='Username']" $Credential.UserName
    & $set "//*[local-name()='Password']/*[local-name()='Value']" (& $hide 'Password')
    $list = $xml.SelectSingleNode("//*[local-name()='RunSynchronous']")
    $order = 0
    foreach ($text in Get-PrepareCommands) {
        $command = $list.AppendChild($xml.CreateElement('RunSynchronousCommand', $list.NamespaceURI))
        $null = $command.SetAttribute('action', 'http://schemas.microsoft.com/WMIConfig/2002/State', 'add')
        foreach ($part in @('Order', ++$order), @('Path', $text)) { $command.AppendChild($xml.CreateElement($part[0], $list.NamespaceURI)).InnerText = $part[1] }
    }
    return $xml
}

# Runs once, before the clean state is saved. A new Windows can keep the sign-in
# password readable. This hides it, removes the answers and keeps the test
# desktop on. A Windows that already signs in by itself stays as it is.
$script:PrepareFinish = {
    param([securestring] $Password, [bool] $SignIn)
    $ErrorActionPreference = 'Stop'
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    $answers = "$env:windir\Panther\unattend.xml", "$env:windir\System32\Sysprep\unattend.xml"
    if (-not $SignIn -and $null -eq (Get-ItemProperty $key).PSObject.Properties['DefaultPassword'] -and (Test-Path $answers -PathType Leaf) -notcontains $true) { return }
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class CvmSecret {
 [StructLayout(LayoutKind.Sequential)] struct Text { public ushort Length, Maximum; public IntPtr Buffer; }
 [StructLayout(LayoutKind.Sequential)] struct Attributes { public int Length; public IntPtr Root, Name; public int Flags; public IntPtr Security, Quality; }
 [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr system, ref Attributes attributes, int access, out IntPtr policy);
 [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr policy, ref Text key, ref Text data);
 [DllImport("advapi32.dll")] static extern int LsaClose(IntPtr policy);
 static Text Make(string s) { return new Text { Length = (ushort)(s.Length * 2), Maximum = (ushort)(s.Length * 2 + 2), Buffer = Marshal.StringToHGlobalUni(s) }; }
 public static void Store(string value) {
  var a = new Attributes(); a.Length = Marshal.SizeOf(a); IntPtr policy;
  if (LsaOpenPolicy(IntPtr.Zero, ref a, 0x20, out policy) != 0) throw new InvalidOperationException("policy");
  Text key = Make("DefaultPassword"), data = Make(value);
  try { if (LsaStorePrivateData(policy, ref key, ref data) != 0) throw new InvalidOperationException("secret"); }
  finally { Marshal.ZeroFreeGlobalAllocUnicode(data.Buffer); Marshal.FreeHGlobal(key.Buffer); LsaClose(policy); }
 } }
'@
    [CvmSecret]::Store([Net.NetworkCredential]::new('', $Password).Password)
    Set-ItemProperty $key AutoAdminLogon '1'
    Set-ItemProperty $key DefaultUserName $env:USERNAME
    Set-ItemProperty $key DefaultDomainName $env:COMPUTERNAME
    Remove-ItemProperty $key DefaultPassword,AutoLogonCount -ErrorAction SilentlyContinue
    $answers | Where-Object { Test-Path $_ } | Remove-Item -Force
    # The test desktop stays on, unlocked and without tips.
    foreach ($item in 'monitor-timeout-ac','standby-timeout-ac','hibernate-timeout-ac') { $null = & powercfg.exe /change $item 0 }
    if (-not (Test-Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent')) { $null = New-Item 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' -Force }
    Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' DisableWindowsConsumerFeatures 1 -Type DWord
    if (-not (Test-Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE')) { $null = New-Item 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE' -Force }
    Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE' DisablePrivacyExperience 1 -Type DWord
    if (-not (Test-Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement')) { $null = New-Item 'HKCU:\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement' -Force }
    Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement' ScoobeSystemSettingEnabled 0 -Type DWord
}

# What a new VM gets before its clean state is saved: no updates or maintenance by
# themselves, nothing that greets, asks or advertises, no tiles in Start, an empty page
# in Edge and a plain desktop. Each line is a key, a name and a value. TaskbarDa is
# missing because Windows refuses it. The policy for Dsh hides the same button.
$script:PrepareSettings = @'
HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU|NoAutoUpdate|1
HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore|AutoDownload|2
HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching|SearchOrderConfig|0
HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent|DisableWindowsConsumerFeatures|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent|DisableSoftLanding|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent|DisableConsumerAccountStateContent|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE|DisablePrivacyExperience|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection|AllowTelemetry|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection|DoNotShowFeedbackNotifications|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection|DisableTelemetryOptInChangeNotification|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer|ConfigureStartPins|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer|ConfigureStartPinsJSON|{"pinnedList":[]}
HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer|HideRecommendedSection|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer|HideRecommendedPersonalizedSites|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR|AllowGameDVR|0
HKLM:\SOFTWARE\Policies\Microsoft\Windows\System|EnableMmx|0
HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender Security Center\Notifications|DisableEnhancedNotifications|1
HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\Maintenance|MaintenanceDisabled|1
HKLM:\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo|DisabledByGroupPolicy|1
HKLM:\SOFTWARE\Policies\Microsoft\Dsh|AllowNewsAndInterests|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|HideFirstRunExperience|1
HKLM:\SOFTWARE\Policies\Microsoft\Edge|StartupBoostEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|BrowserSignin|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|HubsSidebarEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|Microsoft365CopilotChatIconEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|CopilotPageContext|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|DefaultBrowserSettingsCampaignEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|ShowRecommendationsEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|SpotlightExperiencesAndRecommendationsEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|PersonalizationReportingEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|BackgroundModeEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|FavoritesBarEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|AutoImportAtFirstRun|4
HKLM:\SOFTWARE\Policies\Microsoft\Edge|NewTabPageContentEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\Edge|NewTabPageHideDefaultTopSites|1
HKLM:\SOFTWARE\Policies\Microsoft\Edge|NewTabPageAllowedBackgroundTypes|3
HKLM:\SOFTWARE\Policies\Microsoft\Edge|NewTabPageAppLauncherEnabled|0
HKLM:\SOFTWARE\Policies\Microsoft\EdgeUpdate|CreateDesktopShortcutDefault|0
HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search|EnableDynamicContentInWSB|0
HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System|EnableFirstLogonAnimation|0
HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer|SettingsPageVisibility|hide:home
HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization|NoLockScreen|1
HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker|PreventDeviceEncryption|1
HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced|TaskbarAl|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced|ShowTaskViewButton|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced|TaskbarMn|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced|ShowCopilotButton|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced|Start_IrisRecommendations|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced|Start_AccountNotifications|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced|ShowSyncProviderNotifications|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Search|SearchboxTaskbarMode|1
HKCU:\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement|ScoobeSystemSettingEnabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SubscribedContent-310093Enabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SubscribedContent-338388Enabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SubscribedContent-338389Enabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SubscribedContent-338393Enabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SubscribedContent-353694Enabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SubscribedContent-353696Enabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SoftLandingEnabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SystemPaneSuggestionsEnabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager|SilentInstalledAppsEnabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings\Windows.SystemToast.Suggested|Enabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings\Windows.SystemToast.BackupReminder|Enabled|0
HKCU:\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration|IsResumeAllowed|0
HKCU:\Software\Microsoft\GameBar|ShowStartupPanel|0
HKCU:\System\GameConfigStore|GameDVR_Enabled|0
HKCU:\Software\Policies\Microsoft\Windows\Explorer|DisableSearchBoxSuggestions|1
HKCU:\Software\Policies\Microsoft\Windows\CloudContent|DisableWindowsSpotlightFeatures|1
HKCU:\Software\Policies\Microsoft\Windows\CloudContent|DisableWindowsSpotlightWindowsWelcomeExperience|1
HKCU:\Software\Policies\Microsoft\Windows\CloudContent|DisableSpotlightCollectionOnDesktop|1
HKCU:\Software\Policies\Microsoft\Windows\CloudContent|DisableTailoredExperiencesWithDiagnosticData|1
HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers|BackgroundType|1
HKCU:\Control Panel\Desktop|WallPaper|
HKCU:\Control Panel\Desktop|ScreenSaveActive|0
HKCU:\Control Panel\Colors|Background|0 0 0
'@
$script:PrepareQuiet = {
    param([string] $Settings)
    $ErrorActionPreference = 'Stop'
    # What Windows refused. A later Windows can refuse any of it, and the rest still counts.
    $refused = [Collections.Generic.List[string]]::new()
    # Windows pins programs some seconds after the first sign-in, and would do it again.
    $band = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband'
    for ($i = 0; $i -lt 60 -and -not (Get-ItemProperty $band -Name Favorites -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
    foreach ($line in $Settings -split '\r?\n') {
        $path, $name, $value = $line.Split('|')
        $kind = if ($value -match '^\d+$' -and $path -notlike 'HKCU:\Control Panel\*') { 'DWord' } else { 'String' }
        try {
            if (-not (Test-Path -LiteralPath $path)) { $null = New-Item -Path $path -Force }
            $null = New-ItemProperty -LiteralPath $path -Name $name -Value $value -PropertyType $kind -Force
            if ([string](Get-ItemPropertyValue -LiteralPath $path -Name $name) -cne $value) { throw 'Windows did not keep it.' }
        } catch {
            # Only updates would spoil a test.
            if ($name -eq 'NoAutoUpdate') { throw "Windows in the new VM does not let its automatic updates be switched off. $($_.Exception.Message)" }
            $refused.Add($name)
        }
    }
    # The first hour would install Outlook and others and renew Edge. Windows notes this
    # in one list and hands it over to another, which the whole system shares, as soon as
    # its setup is done. That can be before this runs. So the first list is emptied, and
    # from the shared one only these jobs go, and only those that Windows itself starts.
    $first = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe'
    $shared = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator\UScheduler'
    $jobs = 'CrossDeviceUpdate', 'DevHomeUpdate', 'EdgeUpdate', 'IA', 'LXP', 'OutlookUpdate', 'TFLUpdate', 'MS_AutoSuperRes'
    foreach ($list in $first, $shared) {
        try { $names = @((Get-Item -LiteralPath $list).GetSubKeyNames()) }
        catch [Management.Automation.ItemNotFoundException] { continue }
        catch { $refused.Add("the list $(Split-Path $list -Leaf)"); continue }
        foreach ($job in $names) {
            if ($list -eq $shared -and $job -notin $jobs) { continue }
            try {
                if ($list -eq $shared -and [string](Get-Item -LiteralPath "$list\$job").GetValue('cmdLine') -ne "$env:SystemRoot\System32\usoclient.exe") { continue }
                Remove-Item -LiteralPath "$list\$job" -Recurse -Force
            }
            catch [Management.Automation.ItemNotFoundException] { continue }
            catch { $refused.Add("the app update $job") }
        }
    }
    # OneDrive asks for an account.
    Get-Process OneDriveSetup, OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Remove-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' OneDriveSetup, OneDrive -ErrorAction SilentlyContinue
    # The updater of Edge would renew it in every test, because each one begins with the
    # same old Edge, and install Copilot as well. An update from the menu of Edge works.
    try {
        Get-ScheduledTask -TaskName 'MicrosoftEdgeUpdateTaskMachine*' -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null
        if (Get-Service edgeupdate -ErrorAction SilentlyContinue) { Set-Service edgeupdate -StartupType Manual }
    } catch { $refused.Add('the updater of Edge') }
    Get-Process MicrosoftEdgeUpdate -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    # Edge opens empty instead of with its news and their consent. The policies for that
    # count only on the PC of a company, and this file for every new profile of Edge.
    try {
        $edge = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application"
        if (Test-Path $edge) { [IO.File]::WriteAllText("$edge\initial_preferences", '{"homepage":"about:blank","homepage_is_newtabpage":false,"session":{"restore_on_startup":4,"startup_urls":["about:blank"]},"first_run_tabs":["about:blank"]}') }
    } catch { $refused.Add('the first page of Edge') }
    Remove-Item "$env:PUBLIC\Desktop\Microsoft Edge.lnk" -ErrorAction SilentlyContinue
    # After 42 days Windows would ask for a new password instead of signing in.
    try { Set-LocalUser -Name $env:USERNAME -PasswordNeverExpires $true } catch { $refused.Add('a password without an end') }
    # The question whether other computers may see this one.
    if (-not (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff')) { $null = New-Item 'HKLM:\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff' -Force }
    # No pinned programs.
    if (-not (Test-Path $band)) { $null = New-Item $band -Force }
    Set-ItemProperty $band Favorites ([byte[]](0xFF)) -Type Binary
    Remove-ItemProperty $band FavoritesResolve -ErrorAction SilentlyContinue
    Remove-Item "$env:APPDATA\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar\*.lnk" -ErrorAction SilentlyContinue
    return $refused.ToArray()
}

# Windows would encrypt its disk by itself after the first sign-in, and begin again in
# every test. This only looks, after a restart, whether the disk is as it should be.
$script:PrepareDisk = {
    $ErrorActionPreference = 'Stop'
    $volume = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='$env:SystemDrive'"
    $state = Invoke-CimMethod -InputObject $volume -MethodName GetConversionStatus
    return [string]$state.ReturnValue -eq '0' -and [string]$state.ConversionStatus -eq '0'
}
function Test-PrepareDisk([string] $Id, [pscredential] $Credential) {
    $session = New-CvmSession (Get-PrepareMachine $Id) $Credential $script:GuestStart
    try { return [bool](Invoke-Command -Session $session -ScriptBlock $script:PrepareDisk -ErrorAction Stop) } catch { return $false }
    finally { Remove-PSSession -Session $session }
}

# The page checked this too. Another VM or folder can have appeared since then.
function Get-PrepareProblem([string] $Name, [string] $Parent, [string] $Account, [string] $Computer) {
    $rules = [WindowsToVm.NewMachine]
    foreach ($text in $rules::Name($Name, [string[]]@(Get-VM | ForEach-Object Name)), $rules::Folder($Parent, $Name), $rules::NewAccount($Account), $rules::ComputerName($Computer, $Account)) { if ($text) { return $text } }
}

function Set-PrepareBoot([string] $Windows, [string] $System) {
    $null = & "$env:windir\System32\bcdboot.exe" "$Windows\Windows" /s $System /f UEFI
    if ($LASTEXITCODE -ne 0) { Stop-Cvm 'copy_failed' 'Windows could not be prepared to start in the new VM. Try again.' }
}

function Start-PrepareCopy([string] $File, [int] $Index, [string] $Drive) {
    $start = New-Object Diagnostics.ProcessStartInfo "$env:windir\System32\Dism.exe", "/English /Apply-Image /ImageFile:`"$File`" /Index:$Index /ApplyDir:$Drive\"
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    return [Diagnostics.Process]::Start($start)
}

function Get-PrepareUsed([string] $Drive) { $volume = New-Object IO.DriveInfo $Drive; return $volume.TotalSize - $volume.TotalFreeSpace }

# Copies Windows in a process of its own. Expand-WindowsImage does not end when the
# user stops: it lets go of the script, but its copy stays in this program, holds the
# disk of the VM and keeps the program from ending. A process can be ended.
function Copy-PrepareWindows([string] $File, $Image, [string] $Drive, $Tell) {
    $text = "Copying $($Image.Name) to the new VM"
    $before = Get-PrepareUsed $Drive
    $shown = 0
    $Tell.Invoke("$text, 0 %")
    $copy = Start-PrepareCopy $File $Image.Index $Drive
    try {
        # A stop takes effect between two commands, so none of them waits long.
        while (-not $copy.WaitForExit(1000)) {
            if ($Image.Size -le 0) { continue }
            $done = [int][Math]::Min(99, [Math]::Floor(100 * ((Get-PrepareUsed $Drive) - $before) / $Image.Size))
            if ($done -gt $shown) { $shown = $done; $Tell.Invoke("$text, $done %") }
        }
        if ($copy.ExitCode -ne 0) { Stop-Cvm 'copy_failed' "Windows could not be copied to the new VM. Windows reported: $((New-Object ComponentModel.Win32Exception $copy.ExitCode).Message)" }
    } finally {
        if (-not $copy.HasExited) { try { $copy.Kill() } catch { }; $copy.WaitForExit() }
        $copy.Dispose()
    }
}

# Takes back a VM that the adapter began. Hyper-V lets go of its disks later.
function Remove-PrepareMachine([string] $Id, [string] $Folder) {
    $vm = if ($Id) { Get-VM -Id ([guid]$Id) -ErrorAction SilentlyContinue }
    if ($vm) {
        if ([string]$vm.State -ne 'Off') { Stop-VM -VM $vm -TurnOff -Force -Confirm:$false }
        Remove-VM -VM $vm -Force
    }
    for ($i = 0; $i -lt 60; $i++) {
        Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $Folder)) { return }
        Start-Sleep -Seconds 2
    }
}

# Puts Windows from the chosen file directly on a new virtual disk. Nobody has
# to press a key in the VM, and no setup screen can wait for an answer.
function New-PrepareMachine($Given, [pscredential] $Credential, $Tell) {
    $Given.Remove('Id')
    $Given.Remove('Folder')
    $disc = @{ File = [string]$Given.File; Mine = $false }
    $name = [string]$Given.Name
    $parent = [string]$Given.Parent
    $least, $start, $most = [int]$Given.Least, [int]$Given.Start, [int]$Given.Most
    $rules = [WindowsToVm.NewMachine]
    # A name that the user typed is used or refused, and never replaced in silence.
    $computer = if ($Given['ComputerAuto'] -or $null -eq $Given['Computer']) { $rules::Computer($name, $Credential.UserName) } else { [string]$Given.Computer }
    foreach ($refused in (Get-PrepareProblem $name $parent $Credential.UserName $computer), $rules::Secret($Credential.Password.Length), $rules::Memory($least, $start, $most), $rules::Processors([int]$Given.Cores, (Get-PrepareCores)), $rules::Checkpoint([string]$Given['Checkpoint'])) { if ($refused) { Stop-Cvm 'refused' $refused } }
    $region = Get-PrepareRegion $(if ($Given['Region']) { [string]$Given.Region } else { 'pc' })
    # What would stop the VM later is said now, before the long part.
    $network = [string](Get-PrepareSwitch ([string]$Given['Switch'])).Id
    Assert-PrepareMemory $start
    $folder = Join-Path $parent $name
    $disk = Join-Path $folder 'Windows.vhdx'
    $vm = $null
    $done = $false
    try {
        $Tell.Invoke('Reading the Windows 11 file')
        $image = Read-PrepareFile $disc
        # Another program can have made it meanwhile. What lies in it is not ours.
        if (Test-Path -LiteralPath $folder) { Stop-Cvm 'refused' "This folder exists already: $folder. Choose another name." }
        New-PrepareFolder $folder
        # From here on it belongs to this run, so a stop may remove it.
        $Given.Folder = $folder

        $Tell.Invoke("Copying $($image.Name) to the new VM")
        $null = New-VHD -Path $disk -SizeBytes 127GB -Dynamic
        $volume = (Mount-VHD -Path $disk -NoDriveLetter -PassThru | Get-Disk).Number
        try {
            $null = Initialize-Disk -Number $volume -PartitionStyle GPT
            Get-Partition -DiskNumber $volume -ErrorAction SilentlyContinue | Remove-Partition -Confirm:$false
            $boot = New-Partition -DiskNumber $volume -Size 260MB -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
            $null = $boot | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'System' -Confirm:$false
            $null = New-Partition -DiskNumber $volume -Size 16MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
            $main = New-Partition -DiskNumber $volume -UseMaximumSize
            $null = $main | Format-Volume -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false
            $boot | Add-PartitionAccessPath -AssignDriveLetter
            $main | Add-PartitionAccessPath -AssignDriveLetter
            $s = (Get-Partition -DiskNumber $volume -PartitionNumber $boot.PartitionNumber).DriveLetter
            $w = (Get-Partition -DiskNumber $volume -PartitionNumber $main.PartitionNumber).DriveLetter
            Copy-PrepareWindows $disc.Source $image "${w}:" $Tell
            Set-PrepareBoot "${w}:" "${s}:"
            $panther = New-Item -ItemType Directory -Path "${w}:\Windows\Panther" -Force
            (New-PrepareAnswers $Credential $region.Locale $region.Keyboard $region.TimeZone $computer).Save((Join-Path $panther.FullName 'unattend.xml'))
            $shell = New-Item -ItemType Directory -Path "${w}:\Users\Default\AppData\Local\Microsoft\Windows\Shell" -Force
            [IO.File]::WriteAllText((Join-Path $shell.FullName 'LayoutModification.xml'), $script:PreparePins)
        } finally { Dismount-VHD -Path $disk }

        $Tell.Invoke('Creating the new VM')
        if (@(Get-VM | Where-Object Name -eq $name).Count) { Stop-Cvm 'refused' "Hyper-V already has a VM with the name $name. Choose another name." }
        # Windows gives a VM more memory when its work needs it and takes back what
        # is idle, so several fit on one PC side by side.
        $vm = New-VM -Name $name -Path $parent -Generation 2 -MemoryStartupBytes ($start * 1GB) -VHDPath $disk
        $Given.Id = [string]$vm.Id
        Set-VM -VM $vm -AutomaticCheckpointsEnabled $false -AutomaticStartAction Nothing -CheckpointType Production -Notes "$($script:PrepareMark). Network $network"
        Set-VMMemory -VM $vm -DynamicMemoryEnabled $true -StartupBytes ($start * 1GB) -MinimumBytes ($least * 1GB) -MaximumBytes ($most * 1GB)
        Set-VMProcessor -VM $vm -Count ([int]$Given.Cores) -ExposeVirtualizationExtensions $true
        Set-VMKeyProtector -VM $vm -NewLocalKeyProtector
        Enable-VMTPM -VM $vm
        Set-VMFirmware -VM $vm -EnableSecureBoot On -SecureBootTemplate MicrosoftWindows
        $done = $true
    } finally {
        Close-PrepareFile $disc
        # A half-made VM would stop the next attempt.
        if (-not $done -and $Given['Folder']) { Remove-PrepareMachine $(if ($vm) { [string]$vm.Id }) $folder }
    }
    return [string]$vm.Id
}

function Invoke-CvmPrepare($Root, [string] $Step, [hashtable] $Given, [pscredential] $Credential, $Tell, $Ask, $Repair, $ReadStatus) {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $WarningPreference = 'SilentlyContinue'
    $id = $null
    $notes = @()
    try {
        if ($Step -notin 'enable', 'look', 'plan', 'file') { Import-CvmHyperV }
        switch ($Step) {
            'look' { return Get-PrepareStep $Root @($Given['Skip']) $Repair $ReadStatus }
            'enable' {
                $null = Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart
                return New-Step 'restart' 'Restart this PC' 'Hyper-V is switched on. Windows must restart to finish. Save your work first. Then open this program again from the Start menu.'
            }
            'plan' {
                $missing = Get-PrepareHost
                if ($missing) { return $missing }
                return Get-PreparePlan $(if ($Given) { $Given['Places'] }) $(if ($Given) { $Given['Into'] })
            }
            # Only for a file that the user chose. A look at it takes some seconds.
            'file' {
                $disc = @{ File = [string]$Given.File; Mine = $false }
                try { $image = Read-PrepareFile $disc } finally { Close-PrepareFile $disc }
                return New-Step 'image' $image.Name '' @{ Build = $image.Build; Language = $image.Language }
            }
            'power' { Stop-PrepareGuest $Given.Id }
            'chosen' { return Get-PrepareChosen $Root $Given.Id }
            'choice' { return Get-PrepareChoice $Root $Given.Id }
            'point' { $wait = Save-PreparePoint $Root $Given; if ($wait) { return $wait } }
            'create' {
                # A failure keeps a finished VM. Only a stop by the user passes the catch.
                $stopped = $true
                try {
                    $id = New-PrepareMachine $Given $Credential $Tell
                    $pair = @{ Id = $id; Fresh = $true; First = $true; Fix = @(); Point = [string]$Given.Checkpoint }
                    Invoke-PreparePair $Root $pair $Credential $Tell $Ask $ReadStatus
                    $notes = $pair.Notes
                    $stopped = $false
                } catch { $stopped = $false; throw }
                finally { if ($stopped -and $Given['Folder']) { Remove-PrepareMachine $Given['Id'] $Given['Folder'] } }
            }
            'pair' {
                # Connecting starts the VM, so it must stand on the chosen checkpoint.
                if (-not $Given.Fresh) {
                    $vm = Get-PrepareMachine $Given.Id
                    $active = Get-PrepareActive $vm
                    $point = Select-CvmPoint @(Get-VMSnapshot -VM $vm) ([string]$Given['Point'])
                    if ($point -and $active.Id -ne $point.Id) { return New-PrepareElsewhere $vm $active $point.Name }
                }
                Invoke-PreparePair $Root $Given $Credential $Tell $Ask $ReadStatus
                $notes = $Given.Notes
            }
            default { Stop-Cvm 'unsupported' 'Unknown step.' }
        }
        return New-Step 'done' '' '' @{ Refused = [string[]]@($notes) }
    } catch {
        # PowerShell wraps an error from the program's own code.
        $cause = $_.Exception.GetBaseException()
        $text = $cause.Message
        $code = 'failed'
        foreach ($one in $_.Exception, $cause) { if ($one.Data.Contains('CvmCode')) { $code = [string]$one.Data['CvmCode'] } }
        if ($code -eq 'damaged') { return New-Step 'damaged' 'The adapter is damaged' $text }
        if ($code -eq 'failed') { $text = "Windows reported: $text`n(line $($_.InvocationInfo.ScriptLineNumber))" }
        # A VM that was made stays, and the next attempt goes on with it.
        return New-Step 'failed' 'This step did not finish' $text @{ Code = $code; Made = $null -ne $id }
    }
}
