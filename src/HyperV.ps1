# All Hyper-V lookups are local. Only an approved step accepts a name.
function Find-CvmMachine([string] $Name) {
    if ([string]::IsNullOrWhiteSpace($Name) -or
        [WildcardPattern]::ContainsWildcardCharacters($Name) -or $Name.Contains('`')) {
        Stop-Cvm 'invalid_name' 'The name of the VM has characters that cannot be used: * ? [ ] or `. Rename the VM in Hyper-V Manager.'
    }
    try {
        $items = @(Get-VM -Name $Name -ErrorAction Stop)
    } catch {
        Stop-Cvm 'vm_lookup_failed' 'Hyper-V did not find the VM. Open Windows to VM Agent Adapter from the Start menu to see what is there.'
    }
    if ($items.Count -ne 1 -or $items[0].Name -ne $Name) {
        Stop-Cvm 'ambiguous_vm' 'Two VMs have the same name. Rename one of them in Hyper-V Manager.'
    }
    return $items[0]
}

# Tests start from the checkpoint that the user chose for this VM, and tests with Linux
# from a second one directly below it. Only the user makes, renames or applies one. The
# first one of a VM without any is the only exception.
$script:CvmPoint = 'AgentWork'

# What the user chose.
function Get-CvmNames($Binding) {
    return @{ Point = [string]$Binding.BaselineName; Linux = [string]$Binding.WslName }
}

function Get-CvmAdvice([string] $Point, [string] $Linux = '') {
    if (-not $Linux) {
        return 'The user chooses the checkpoint: open Windows to VM Agent Adapter from the Start menu on the PC, select the VM and use the button "Choose checkpoint". It must be made while Windows in the VM was shut down.'
    }
    return "Tests with Linux start from a second checkpoint, directly below $Point and made while Windows in the VM was shut down. To make it in Hyper-V Manager: apply $Point, start the VM, set Linux up, shut Windows down, right-click the VM, choose Checkpoint, then rename the new checkpoint to $Linux. Another name can be chosen in Windows to VM Agent Adapter from the Start menu on the PC, with Choose checkpoint."
}

# The newest one with a name counts, so a new clean state needs no further step.
function Select-CvmPoint($History, [string] $Name) {
    $last = $null
    foreach ($one in $History) {
        if ($one.Name -ceq $Name -and ($null -eq $last -or $one.CreationTime -ge $last.CreationTime)) { $last = $one }
    }
    return $last
}

function Test-CvmPoint($VM, $Point) {
    return $null -ne $Point -and [string]$Point.State -eq 'Off' -and [guid]$Point.Id -ne [guid]::Empty -and [guid]$Point.VMId -eq [guid]$VM.Id
}

# The checkpoints for Linux below one: made while Windows was off and directly below it.
function Get-CvmBelow($VM, $History, $Point) {
    foreach ($one in $History) {
        if (-not (Test-CvmPoint $VM $one) -or $one.Id -eq $Point.Id) { continue }
        $origin = @(Get-VMSnapshot -ParentOf $one)
        if ($origin.Count -eq 1 -and $null -ne $origin[0] -and $origin[0].Id -eq $Point.Id) { $one }
    }
}

function Get-CvmCheckpoints($VM, [string] $Point, [string] $Linux = '') {
    $history = @(Get-VMSnapshot -VM $VM)
    $snapshot = Select-CvmPoint $history $Point
    if ($null -eq $snapshot) {
        Stop-Cvm 'baseline_missing' "The VM ""$($VM.Name)"" has no checkpoint with the name $Point. Nothing was changed. $(Get-CvmAdvice $Point) Only the user can do this."
    }
    if (-not (Test-CvmPoint $VM $snapshot)) {
        Stop-Cvm 'invalid_baseline' "The newest checkpoint $Point of the VM ""$($VM.Name)"" was made while Windows was on, or belongs to another VM. Nothing was changed. $(Get-CvmAdvice $Point) Only the user can do this."
    }
    $child = if ($Linux) { Select-CvmPoint @(Get-CvmBelow $VM @($history | Where-Object Name -ceq $Linux) $snapshot) $Linux }
    $parent = @(Get-VMSnapshot -ParentOf $VM)
    if ($parent.Count -ne 1 -or $null -eq $parent[0]) {
        Stop-Cvm 'wrong_branch' "The VM is $($VM.State) and Hyper-V does not name its checkpoint yet. Wait a few seconds, then check status. Do not repeat the last command."
    }
    if ($parent[0].Id -ne $snapshot.Id -and ($null -eq $child -or $parent[0].Id -ne $child.Id)) {
        Stop-Cvm 'wrong_branch' "The VM is $($VM.State) and continues from the checkpoint ""$($parent[0].Name)"", not from $Point. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC. Change nothing until then."
    }
    return [pscustomobject]@{ VM = $VM; Baseline = $snapshot; WslBaseline = $child; Active = $parent[0]; WslProblem = '' }
}

function Get-CvmMachine($Binding) {
    try {
        $machines = @(Get-VM -Id ([guid]$Binding.VMId) -ErrorAction Stop)
    } catch {
        Stop-Cvm 'vm_lookup_failed' 'The test VM is not on this PC anymore. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC.'
    }
    if ($machines.Count -ne 1 -or [string]::IsNullOrWhiteSpace($Binding.Path) -or
        $machines[0].Id -ne [guid]$Binding.VMId -or $machines[0].Name -cne $Binding.Name -or
        $machines[0].Path -ne $Binding.Path) {
        Stop-Cvm 'vm_changed' 'The test VM was renamed or moved. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC.'
    }
    return $machines[0]
}

# Immediately after a manual start, the service can still see Off through
# Get-VM. Confirm that specific machine with the Hyper-V provider before
# granting a reservation, starting it or applying a checkpoint.
function Assert-CvmOff([guid] $Id, [string] $Code) {
    try {
        $current = @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_ComputerSystem -Filter "Name='$Id'" -ErrorAction Stop)
    } catch { $current = @() }
    if ($current.Count -ne 1 -or $current[0].Name -ne [string]$Id -or $null -eq $current[0].EnabledState) {
        Stop-Cvm 'power_unknown' 'Hyper-V did not confirm the power state of this test VM. Check it in Hyper-V Manager.'
    }
    # EnabledState 3 is Disabled (powered off). A transition is not Off.
    if ($current[0].EnabledState -ne 3) {
        Stop-Cvm $Code 'Hyper-V does not confirm that the test VM is off. It may be starting. Check status and leave it alone if someone is using it.'
    }
}

# In GB. 0 when Windows does not say it.
function Get-CvmFreeMemory {
    try { return [Math]::Round((Get-CimInstance -ClassName Win32_OperatingSystem).FreePhysicalMemory / 1MB, 1) } catch { return 0 }
}

function Get-CvmTarget($Binding, [switch] $Observe) {
    $machine = Get-CvmMachine $Binding
    $names = Get-CvmNames $Binding
    $target = Get-CvmCheckpoints $machine $names.Point $names.Linux
    # A test keeps the one with Linux that it began with. Without it the VM still works.
    $held = if ($null -ne $Binding.Lease -and $Binding.PSObject.Properties['WslBaselineId']) { [guid]$Binding.WslBaselineId } else { $null }
    if ($held -and ($null -eq $target.WslBaseline -or $target.WslBaseline.Id -ne $held)) {
        $target.WslBaseline = $null
        $target.WslProblem = "In the VM ""$($Binding.Name)"", the checkpoint $($names.Linux) is missing or was replaced during this run. Nothing was changed. Shut the VM down, run release, then start a new run. Tests without Linux go on."
    }
    # The name is the choice of the user. The Hyper-V ID of the checkpoint is
    # pinned for enrollment and each reservation, not the life of the VM.
    # Only offline inspection and handover may observe a newer baseline.
    if ($target.Baseline.Id -ne [guid]$Binding.BaselineId) {
        if (-not $Observe -or [string]$target.VM.State -ne 'Off') {
            Stop-Cvm 'baseline_changed' "The checkpoint $($names.Point) was replaced during this run. Shut the VM down, run release, then start a new run."
        }
        if (-not (Test-CvmChecks (Get-CvmHardwareChecks $target.VM))) {
            Stop-Cvm 'checks_failed' 'The VM settings changed. Open Windows to VM Agent Adapter from the Start menu on the PC. It names what to correct.'
        }
    }
    return $target
}

function Test-CvmHeartbeat($VM) {
    return ([string]$VM.State -eq 'Running' -and
        [string]$VM.Heartbeat -in @('OkApplicationsHealthy','OkApplicationsUnknown'))
}

function Get-CvmHardwareChecks($VM) {
    $cpu = Get-VMProcessor -VM $VM
    $disks = @(Get-VMHardDiskDrive -VM $VM)
    $dvds = @(Get-VMDvdDrive -VM $VM | Where-Object { $_.Path })
    $nics = @(Get-VMNetworkAdapter -VM $VM)
    $gen2 = $VM.Generation -eq 2
    [ordered]@{
        generation2 = $gen2
        secureBoot = $gen2 -and [string](Get-VMFirmware -VM $VM).SecureBoot -eq 'On'
        virtualTpm = $gen2 -and (Get-VMSecurity -VM $VM).TpmEnabled -eq $true
        nestedVirtualization = $cpu.ExposeVirtualizationExtensions -eq $true
        singleVirtualDisk = $disks.Count -eq 1 -and $disks[0].Path -match '\.(a?vhdx)$'
        mediaEjected = $dvds.Count -eq 0
        networkAttached = $nics.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($nics[0].SwitchName)
        automaticCheckpointsOff = $VM.AutomaticCheckpointsEnabled -eq $false
        checkpointsEnabled = [string]$VM.CheckpointType -ne 'Disabled'
    }
}

function Test-CvmChecks($Checks) {
    foreach ($value in $Checks.Values) {
        if ($value -isnot [bool] -or -not $value) { return $false }
    }
    return $Checks.Count -gt 0
}
