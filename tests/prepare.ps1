# Loaded after the controller fixtures. No real Hyper-V, Windows features,
# passwords or VMs. Each case checks the one next step that the window shows.
param($FixtureRoot)
. "$PSScriptRoot/../windows/Prepare.ps1"
$env:PROCESSOR_ARCHITECTURE = 'AMD64'
$script:pc = @{ Build = 26100; Sku = 48; Features = 'Disabled'; Virtual = $true; Vmms = $true; Accept = 'right'; Drive = $true; Free = 16GB / 1KB }
function Get-CimInstance {
    param($ClassName, $Namespace, $Filter, $ErrorAction)
    switch ($ClassName) {
        'Msvm_ComputerSystem' { @{ Name = [string]$vmObject.Id; EnabledState = $(if ($vmObject.State -eq 'Off') { 3 } else { 2 }) } }
        'Win32_OperatingSystem' { @{ ProductType = 1; BuildNumber = $script:pc.Build; OperatingSystemSKU = $script:pc.Sku; FreePhysicalMemory = $script:pc.Free } }
        'Win32_ComputerSystem' { @{ HypervisorPresent = $false; TotalPhysicalMemory = 32GB } }
        'Win32_Processor' { @{ VirtualizationFirmwareEnabled = $script:pc.Virtual } }
    }
}
function Get-Service {
    param($Name, $ErrorAction)
    if ($Name -eq 'vmms') { if ($script:pc.Vmms) { return @{ Status = 'Running' } }; return }
    throw "Nothing else is asked about $Name"
}
function Get-WindowsOptionalFeature { param([switch] $Online) foreach ($name in 'Microsoft-Hyper-V-All','Microsoft-Hyper-V-Hypervisor','TFTP') { [pscustomobject]@{ FeatureName = $name; State = $script:pc.Features } } }
function Enable-WindowsOptionalFeature { param([switch] $Online, $FeatureName, [switch] $All, [switch] $NoRestart) $script:effects.Add("enable $FeatureName $All $NoRestart") }
function Get-VM { param($Name, $Id, $ErrorAction) $script:registered | Where-Object { (-not $Name -or $_.Name -eq $Name) -and (-not $Id -or $_.Id -eq $Id) } }
function Get-PrepareUser { 'operator' }
function Set-VMProcessor { param($VM, $Count, $ExposeVirtualizationExtensions) $script:nesting = $ExposeVirtualizationExtensions; $script:effects.Add($(if ($null -ne $Count) { "cores $Count" } else { 'nesting' })) }
function Get-PrepareCores { 12 }
function Checkpoint-VM { param($VM, $SnapshotName, $Confirm) $checkpoint.Name = $SnapshotName; $script:history = @($checkpoint); $script:effects.Add("checkpoint $SnapshotName") }
function Start-Sleep { $script:waits++ }
# Windows in the VM knows one password. Everything else stays as it was.
$realSession = ${function:New-PSSession}
$script:dropped = 0
$script:waits = 0
$script:plain = $true
function New-PSSession {
    param($VMId, $Credential, $ErrorAction)
    if ($script:dropped -gt 0) { $script:dropped--; throw 'A remote session might have ended.' }
    if ($Credential.GetNetworkCredential().Password -ne $script:pc.Accept) { $script:refused++; throw 'The credential is invalid.' }
    & $realSession -VMId $VMId -Credential $Credential
}
$realCommand = ${function:Invoke-Command}
function Invoke-Command {
    param($Session, $ScriptBlock, $ErrorAction, $ArgumentList)
    if ($ScriptBlock -eq $script:PrepareFinish) { $script:effects.Add('finish'); return }
    if ($ScriptBlock -eq $script:PrepareDisk) { Note 'disk'; if ($null -eq $script:plain) { throw 'Windows does not say it' }; return $script:plain }
    if ($ScriptBlock -eq $script:PrepareQuiet) { if ([string]$ArgumentList -cne $script:PrepareSettings) { throw 'Wrong settings' }; Note "settings, network '$($script:made.Switch)'"; return }
    & $realCommand -Session $Session -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList
}
# Time passes only while the program waits for the VM.
function Get-Secret([string] $Text) { $secret = [securestring]::new(); foreach ($c in $Text.ToCharArray()) { $secret.AppendChar($c) }; [pscredential]::new('tester', $secret) }

$script:said = [Collections.Generic.List[string]]::new()
$script:again = [Collections.Generic.Queue[object]]::new()
$home1 = Join-Path $FixtureRoot 'prepare/State'
$room = Join-Path $home1 $vmObject.Id.ToString('N')
$script:repair = [Action]{}
$script:answers = $true
$script:asked = 0
$script:unread = ''
$script:unreadFor = 0
function Step([string] $Name = 'look', $Given = @{}, $Credential = $null) {
    $tell = [Action[string]]{ param($text) $script:said.Add($text) }
    $ask = [Func[string,pscredential]]{ param($reason) $script:said.Add("ask $reason"); return $script:again.Dequeue() }
    # The service that runs names every VM whose settings it can use.
    $status = [Func[string]]{
        $script:asked++
        if (-not $script:answers) { return '{"ok":false,"code":"controller_error","message":"The service said no."}' }
        $seen = @(foreach ($folder in [IO.Directory]::GetDirectories($home1)) {
            if (-not (Test-Path (Join-Path $folder 'binding.json'))) { continue }
            $one = @{ id = [string][guid](Split-Path $folder -Leaf); connected = $true }
            if ($one.id -eq $script:unread -and $script:unreadFor-- -gt 0) { $one.problem = 'The saved settings are damaged.' }
            $one
        })
        return (@{ ok = $true; code = 'ok'; message = ''; result = @{ machines = $seen } } | ConvertTo-Json -Depth 5 -Compress)
    }
    Invoke-CvmPrepare $home1 $Name $Given $Credential $tell $ask $script:repair $status
}
function Expect([string] $Next, [string] $Description, [string] $Text = '') {
    $step = Step
    Assert-True ($step.Next -eq $Next -and $step.Title -is [string] -and ($step.Title + $step.Text) -match $Text) "$Description ($($step.Next): $($step.Title)$(if ($step.Next -eq 'failed') { $step.Text }))"
    if ($Next -eq 'password') {
        Assert-True (-not $step.ContainsKey('User') -and -not $step.ContainsKey('Password')) 'no credentials suggested for an existing VM'
    }
    $script:step = $step
}
# The user picked this VM in the list.
function Expect-Chosen([string] $Next, [string] $Description, [string] $Text) {
    $script:step = Step 'chosen' @{ Id = [string]$vmObject.Id }
    Assert-True ($script:step.Next -eq $Next -and ($script:step.Title + $script:step.Text) -match $Text) "$Description ($($script:step.Next): $($script:step.Title) $($script:step.Text))"
}
function Reset-Pc { $checkpoint.Name = 'AgentWork'; $checkpoint.State = 'Off'; $script:registered = @($vmObject); $script:history = @($checkpoint); $script:branch = $checkpoint; $script:nesting = $true; $vmObject.State = 'Off'; $vmObject.Name = 'Lab VM'; $vmObject | Add-Member Notes '' -Force; $script:effects.Clear(); $script:said.Clear() }

Reset-Pc
# A new computer.
$script:pc.Build = 19045; Expect 'blocked' 'Windows 10 is refused' 'Windows 11'; $script:pc.Build = 26100
$script:pc.Sku = 101; Expect 'blocked' 'Windows 11 Home is refused with the way out' 'Pro'; $script:pc.Sku = 48
$script:pc.Vmms = $false
$script:pc.Virtual = $false; Expect 'blocked' 'switched-off virtualization is named' 'BIOS'; $script:pc.Virtual = $true
Expect 'enable' 'missing Hyper-V offers to switch it on'
Assert-True ((Step 'enable').Next -eq 'restart' -and ($script:effects -join ',') -eq 'enable Microsoft-Hyper-V-All True True') 'switching Hyper-V on never restarts the PC by itself'
$script:pc.Features = 'EnablePending'; Expect 'restart' 'a pending restart is not repeated work'
$script:pc.Vmms = $true

# An existing VM without the adapter.
$null = [IO.Directory]::CreateDirectory($home1); [IO.File]::WriteAllText((Join-Path $home1 'operator.sid'), "operator`n")
$script:registered = @(); Expect 'ready' 'the program needs no VM to be ready'
Reset-Pc; $script:effects.Clear(); Expect 'ready' 'and never takes one without a question'
Expect-Chosen 'password' 'a prepared VM asks for its own account and password' ''
Assert-True (-not $script:step.Fresh -and $script:step.Fix.Count -eq 0 -and $script:effects.Count -eq 0) 'looking changes nothing'
$vmObject.State = 'Running'; Expect-Chosen 'power' 'a running VM is shut down first' ''; $vmObject.State = 'Off'
$script:nesting = $false; Expect-Chosen 'blocked' 'a saved state with old settings names the way out' 'The checkpoints keep the old settings.*choose Checkpoint to make a new one'
$script:history = @()
$script:step = Step 'chosen' @{ Id = [string]$vmObject.Id }
Assert-True ($script:step.Next -eq 'password') 'a chosen VM without a saved state is prepared'
Assert-True ($script:step.Point -ceq 'AgentWork' -and -not $script:step.ContainsKey('Points')) 'its first checkpoint gets a name that the user can change'
Assert-True ($script:step.Fresh -and ($script:step.Fix -join ',') -eq 'nestedVirtualization') 'the adapter corrects what it can before it saves the clean state'
# The checkpoints that the page offers. Each name stands once, with the newest one.
function New-Point([string] $Name, [string] $Made, [string] $State = 'Off') { [pscustomobject]@{ Name = $Name; Id = [guid]::NewGuid(); VMId = $vmObject.Id; State = $State; CreationTime = [datetime]$Made } }
function Show-Points($Step) { @($Step.Points | ForEach-Object { "$($_.Name) $($_.Made.ToString('dd HH:mm'))$(if ($_.Linux.Count) { " [$(@($_.Linux | ForEach-Object { $_.Name }) -join ',')]" })" }) -join ', ' }
Reset-Pc
$codex = New-Point 'CleanWork' '2026-12-12 14:20'; $before = New-Point 'Before the update' '2026-12-03 09:05'; $running = New-Point 'Just now' '2026-12-20 10:00' 'Running'
$script:history = @($before,$codex,$running); $script:branch = $codex
Expect-Chosen 'password' 'a VM can start its tests from a checkpoint with any name' ''
Assert-True ((Show-Points $script:step) -ceq 'CleanWork 12 14:20, Before the update 03 09:05' -and $script:step.Hidden -eq 1 -and $script:step.Point -ceq '') "the newest stands first, one that was made while Windows was on is only counted, and nothing is chosen ($(Show-Points $script:step))"
$script:history = @($codex,$running); Assert-True ((Step 'chosen' @{ Id = [string]$vmObject.Id }).Point -ceq 'CleanWork') 'the only usable one is chosen'
$wslPoint.Name = 'AgentWork-WSL'; $script:history = @($codex,$checkpoint,$wslPoint); $chosen = Step 'chosen' @{ Id = [string]$vmObject.Id }
Assert-True ($chosen.Point -ceq 'AgentWork' -and (Show-Points $chosen) -match 'AgentWork 12 14:20 \[AgentWork-WSL\]' -and (Show-Points $chosen) -match 'CleanWork 12 14:20(,|$)') "AgentWork is chosen when it is there, and only its own checkpoint for Linux stands below it ($(Show-Points $chosen))"
$newest = New-Point 'CleanWork' '2026-12-18 08:00'; $script:history = @($newest,$codex); $script:branch = $newest
Assert-True ((Show-Points (Step 'chosen' @{ Id = [string]$vmObject.Id })) -ceq 'CleanWork 18 08:00') 'of two with the same name only the newer one is offered'
$script:history = @($codex,(New-Point 'CleanWork' '2026-12-19 08:00' 'Running')); Expect-Chosen 'blocked' 'a newer one that was made while Windows was on hides the older one, as it would for a test' 'No checkpoint can start a test.*The adapter changes none of yours'
Assert-True ($script:effects.Count -eq 0) 'looking at checkpoints changes nothing'
# Connecting with a name of the user.
$script:history = @($before,$codex); $script:branch = $codex
$own = @{ Id = [string]$vmObject.Id; Fresh = $false; First = $false; Fix = @(); Point = 'Before the update'; Linux = '' }
$null = [IO.Directory]::CreateDirectory($home1)
$result = Step 'pair' $own (Get-Secret 'right')
Assert-True ($result.Next -eq 'blocked' -and $result.Text -match 'continues from "CleanWork"\. Tests start from Before the update.*Apply' -and -not $script:effects.Count -and -not (Test-Path (Join-Path $room 'binding.json'))) "work after another checkpoint is never thrown away in silence ($($result.Text))"
$own.Point = 'CleanWork'; $result = Step 'pair' $own (Get-Secret 'right'); $record = Read-CvmBinding $room
Assert-True ($result.Next -eq 'done' -and $record.BaselineName -ceq 'CleanWork' -and $record.BaselineId -eq [string]$codex.Id -and $record.WslName -ceq 'CleanWork-WSL') "the choice is stored with the connection ($($result.Text))"
Assert-True ((Step 'chosen' @{ Id = [string]$vmObject.Id }).Next -eq 'ready') 'and the VM is ready with it'
# Another choice later, without a password.
$script:effects.Clear(); $script:step = Step 'choice' @{ Id = [string]$vmObject.Id }
Assert-True ($script:step.Next -eq 'point' -and $script:step.Point -ceq 'CleanWork' -and $script:step.Linux -ceq 'CleanWork-WSL' -and -not $script:effects.Count) "the page shows the present choice ($($script:step.Next): $($script:step.Text))"
$vmObject.State = 'Running'; Assert-True ((Step 'choice' @{ Id = [string]$vmObject.Id }).Next -eq 'power') 'a VM that is on is shut down first'; $vmObject.State = 'Off'
$script:step.Point = 'Before the update'; $script:step.Linux = ''
$result = Step 'point' $script:step; $record = Read-CvmBinding $room
Assert-True ($result.Next -eq 'done' -and $record.BaselineName -ceq 'Before the update' -and $record.BaselineId -eq [string]$before.Id -and $script:branch.Id -eq $before.Id -and @($script:effects | Where-Object { $_ -match 'restore' }).Count -eq 1) "the next test starts from the other one ($($result.Text); $($script:effects -join ','))"
Assert-True ($record.User -eq 'tester' -and $record.ProtectedPassword -and $script:effects -notcontains 'start') 'the account and the password stay, and the VM is not started'
$script:effects.Clear(); $script:step.Point = 'Before the update'; $null = Step 'point' $script:step; Assert-True (-not @($script:effects | Where-Object { $_ -match 'restore' }).Count) 'the same choice again resets nothing'
# What belongs to the user, a test that began, and a checkpoint that went meanwhile.
$script:branch = $codex; $kept = [IO.File]::ReadAllText((Join-Path $room 'binding.json'))
$third = New-Point 'Third' '2026-12-01 08:00'; $script:history = @($before,$codex,$third); $script:step.Point = 'Third'; $script:effects.Clear()
Assert-True ((Step 'point' $script:step).Next -eq 'blocked' -and -not $script:effects.Count) 'a VM that the user put on another checkpoint is not reset'
$script:branch = $before; $script:step.Point = 'Gone'; Assert-True ((Step 'point' $script:step).Code -eq 'vm_changed') 'a checkpoint that went meanwhile is refused'
$script:step.Point = 'CleanWork'; $script:step.Linux = 'CleanWork-WSL'; Assert-True ((Step 'point' $script:step).Code -eq 'vm_changed') 'and one for Linux that is not below the other'; $script:step.Linux = ''
$script:nesting = $false; $result = Step 'point' $script:step; $script:nesting = $true
Assert-True ($result.Code -eq 'checks_failed' -and $result.Text -match '(?s)Virtualization inside the VM is off.*earlier choice stays' -and $script:branch.Id -eq $before.Id) "a checkpoint with other settings is refused and the VM goes back ($($result.Text))"
$record = Read-CvmBinding $room; $record.Lease = [pscustomobject]@{ Owner = $ownerA; Run = [guid]::NewGuid().ToString('N'); Phase = 'reserved'; Pending = ''; Agent = 'Codex' }; Save-CvmBinding $room $record; $script:effects.Clear()
Assert-True ((Step 'choice' @{ Id = [string]$vmObject.Id }).Next -eq 'busy' -and (Step 'point' $script:step).Code -eq 'busy' -and -not $script:effects.Count) 'nobody changes the checkpoint of a running test'
$record.Lease = $null; Save-CvmBinding $room $record
Assert-True ([IO.File]::ReadAllText((Join-Path $room 'binding.json')) -ceq $kept) 'and none of this touches the stored choice'
# The chosen one was deleted or renamed. The page asks again and needs no password.
$script:history = @($codex); $script:branch = $codex; Expect 'point' 'a missing checkpoint leads to the choice' 'Choose where its tests start'
Assert-True ($script:step.Point -ceq 'CleanWork' -and (Step 'point' $script:step).Next -eq 'done') 'and the remaining one settles it'
Expect 'ready' 'so the VM is ready again'
# The user can also say that no test uses Linux.
$checkpoint.Name = 'CleanWork'; $script:history = @($checkpoint,$wslPoint); $script:branch = $checkpoint; $wslPoint.Name = 'With Linux'
$script:step = Step 'choice' @{ Id = [string]$vmObject.Id }; $script:step.Linux = ''; $null = Step 'point' $script:step
Assert-True ((Read-CvmBinding $room).WslName -ceq '' -and -not (Get-CvmTarget (Read-CvmBinding $room)).WslBaseline) 'None is kept as a choice'
$script:step.Linux = 'With Linux'; $null = Step 'point' $script:step
Assert-True ((Read-CvmBinding $room).WslName -ceq 'With Linux' -and (Get-CvmTarget (Read-CvmBinding $room)).WslBaseline.Id -eq $wslPoint.Id) 'and one with any name can be chosen for Linux'
$wslPoint.Name = 'AgentWork-WSL'
Remove-Item (Join-Path $room 'binding.json')
Reset-Pc
$twin = $vmObject.PSObject.Copy(); $twin.Id = [guid]::NewGuid(); $twin.Name = 'Second'
$script:registered = @($vmObject,$twin)
$chosen = Step 'chosen' @{ Id = [string]$vmObject.Id; User = 'ignored' }
Assert-True ($chosen.Next -eq 'password' -and -not $chosen.ContainsKey('User') -and -not $chosen.ContainsKey('Password')) 'selection never carries credentials into another VM'
Reset-Pc

# Pairing.
$null = [IO.Directory]::CreateDirectory($home1)
$given = @{ Id = [string]$vmObject.Id; Fresh = $true; First = $false; Fix = @('nestedVirtualization'); Point = 'AgentWork' }
$script:history = @(); $script:nesting = $false
$script:refused = 0; $script:dropped = 12
$script:again.Enqueue((Get-Secret 'wrong again')); $script:again.Enqueue((Get-Secret 'right'))
$result = Step 'pair' $given (Get-Secret 'wrong')
Assert-True ($result.Next -eq 'done' -and $vmObject.State -eq 'Off') "a wrong password asks again and the VM stays on ($($result.Text))"
Assert-True (@($script:said | Where-Object { $_ -like 'ask*' }).Count -eq 2) 'each wrong password gets one question'
Assert-True ($script:refused -le 7) "two wrong passwords stay below the ten tries that lock an account ($($script:refused))"
Assert-True (@($script:said | Where-Object { $_ -match 'ten minutes' }).Count -eq 1) 'the second question explains the lock'
$order = @($script:effects | Where-Object { $_ -ne 'disconnect' }) -join ','
Assert-True ($order -eq 'nesting,start,finish,shutdown,checkpoint AgentWork,start,shutdown') "the clean state is saved once, between two starts ($order)"
$record = Read-CvmBinding $room
Assert-True ($record.VMId -eq [string]$vmObject.Id -and $record.User -eq 'tester' -and -not $record.Lease) 'the connection is stored for the service'
Remove-Item (Join-Path $room 'binding.json')
Reset-Pc; $script:again.Enqueue($null); $given.Fresh = $false; $given.Fix = @()
$result = Step 'pair' $given (Get-Secret 'wrong')
Assert-True ($result.Next -eq 'failed' -and $result.Code -eq 'cancelled' -and $vmObject.State -eq 'Off' -and -not (Test-Path (Join-Path $room 'binding.json'))) 'cancel shuts the VM down and stores no connection'
Reset-Pc
$script:history = @(); $given.Fresh = $true; $given.Point = ' '; Assert-True ((Step 'pair' $given (Get-Secret 'right')).Text -match 'Enter a name for the checkpoint' -and -not $script:effects.Count) 'a checkpoint without a name is refused before anything starts'
$given.Point = 'Clean state'; $null = Step 'pair' $given (Get-Secret 'right')
Assert-True ($script:effects -contains 'checkpoint Clean state' -and (Read-CvmBinding $room).BaselineName -ceq 'Clean state') 'the first checkpoint gets the name that the user typed'
Remove-Item (Join-Path $room 'binding.json'); $given.Fresh = $false; $given.Point = 'AgentWork'; Reset-Pc
$result = Step 'pair' $given (Get-Secret 'right')
Assert-True ($result.Next -eq 'done' -and ($script:effects -notcontains 'finish') -and -not @($script:effects | Where-Object { $_ -like 'checkpoint*' })) 'an existing clean state is used as it is'

Reset-Pc; $given.Fresh = $true; $given.First = $true; $script:waits = 0
$realIdentity = ${function:Read-CvmIdentity}
function Read-CvmIdentity { [pscustomobject]@{ Windows11x64 = $true; Administrator = $false; ConsoleUserMatches = $true; AutologonConfigured = $true } }
$result = Step 'pair' $given (Get-Secret 'right')
${function:Read-CvmIdentity} = $realIdentity
Assert-True ($result.Next -eq 'failed' -and $result.Text -match 'an administrator' -and $script:waits -lt 10) "an account without rights stops the first start at once ($($script:waits) waits: $($result.Text))"
Reset-Pc; $given.Fresh = $false; $given.First = $false

# A VM is connected.
Expect 'ready' 'a complete installation needs nothing'
$vmObject.Name = 'Renamed'; Expect 'password' 'a renamed VM is connected again'; $vmObject.Name = 'Lab VM'
$vmObject.State = 'Running'; Expect 'ready' 'a connected VM that the user has on is left alone'; $vmObject.State = 'Off'
$record = Read-CvmBinding $room; $record.Lease = [pscustomobject]@{ Owner = $ownerA; Run = [guid]::NewGuid().ToString('N'); Phase = 'reserved'; Pending = ''; Agent = 'Codex' }; Save-CvmBinding $room $record
Expect 'ready' 'a test in progress does not disturb a complete installation'
Assert-True ((Step 'pair' $given (Get-Secret 'right')).Code -eq 'busy') 'a reservation made in between wins'
$vmObject.Name = 'Renamed'
Expect 'busy' 'a renamed, reserved VM offers recovery instead of claiming readiness' 'Lab VM.*Renamed.*end its test'
Assert-True ((Read-CvmBinding $room).Lease.Run -eq $record.Lease.Run) 'diagnosis preserves the run'
$vmObject.State = 'Running'
Expect 'busy' 'a renamed active VM keeps its reservation' 'restore the original name'
Assert-True ($script:step.Id -eq [string]$vmObject.Id -and -not $script:step.Several) 'with one VM on the PC there is nothing to go on with'
$twin.Name = 'Second'; $script:registered = @($vmObject,$twin)
Expect 'busy' 'a renamed VM is named also beside another one'
Assert-True ($script:step.Several) 'and can be left out'
$script:step = Step 'look' @{ Skip = @([string]$vmObject.Id) }
Assert-True ($script:step.Next -eq 'ready') 'so that the setup goes on'
$script:registered = @($vmObject)
$record.Lease = $null; Save-CvmBinding $room $record
Expect 'blocked' 'a running renamed VM must be shut down by its user' 'Renamed'
$vmObject.State = 'Off'
Expect 'password' 'the renamed VM can be reconnected once free'
$vmObject.Name = 'Lab VM'
$record.Lease = [pscustomobject]@{ Owner = $ownerA; Run = [guid]::NewGuid().ToString('N'); Phase = 'reserved'; Pending = ''; Agent = 'Codex' }; Save-CvmBinding $room $record
$twin.Name = 'Second'; $script:registered = @($twin); Expect 'gone' 'a reservation of a deleted VM does not block the PC'
Assert-True ($script:step.Id -eq [string]$vmObject.Id) 'and its settings go'
$record.Lease = $null; Save-CvmBinding $room $record
Move-Item $room "$home1.kept"; $script:registered = @(); Expect 'ready' 'a PC without any VM can make one again'
$script:registered = @($twin); $checkpoint.VMId = $twin.Id; Assert-True ((Step 'chosen' @{ Id = [string]$twin.Id }).Next -eq 'password') 'another VM can take the place of a deleted one'; $checkpoint.VMId = $vmObject.Id; Move-Item "$home1.kept" $room
Reset-Pc
# A second VM beside the first one.
$script:registered = @($vmObject,$twin); Expect 'ready' 'a second VM on the PC does not disturb the first'
$given.Id = [string]$twin.Id; $checkpoint.VMId = $twin.Id; $pointed = $script:sessionFor; $script:sessionFor = $twin.Id
$result = Step 'pair' $given (Get-Secret 'right'); $script:sessionFor = $pointed; $checkpoint.VMId = $vmObject.Id; $given.Id = [string]$vmObject.Id
$other = Join-Path $home1 $twin.Id.ToString('N')
Assert-True ($result.Next -eq 'done' -and (Read-CvmBinding $other).Name -eq 'Second' -and (Read-CvmBinding $room).Name -eq 'Lab VM') "both VMs are connected, each with its own settings ($($result.Text))"
Assert-True ((Read-CvmBinding $other).ExchangeRoot -eq (Join-Path $other 'Exchange') -and (Test-Path (Join-Path $other 'Exchange'))) 'and each has its own staging area'
Remove-Item -Recurse $other
# The same while an agent uses the first VM.
$record = Read-CvmBinding $room; $record.Lease = [pscustomobject]@{ Owner = $ownerA; Run = [guid]::NewGuid().ToString('N'); Phase = 'active'; Pending = 'exec'; Agent = 'Codex' }; Save-CvmBinding $room $record
$before = [IO.File]::ReadAllText((Join-Path $room 'binding.json')); $vmObject.State = 'Running'
$gate = [IO.File]::Open((Join-Path $room 'operation.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
function Add-Second {
    $given.Id = [string]$twin.Id; $checkpoint.VMId = $twin.Id; $pointed = $script:sessionFor; $script:sessionFor = $twin.Id; $script:effects.Clear()
    try { Step 'pair' $given (Get-Secret 'right') } finally { $script:sessionFor = $pointed; $checkpoint.VMId = $vmObject.Id; $given.Id = [string]$vmObject.Id }
}
try {
    Expect 'ready' 'a running test keeps nobody from the program'
    $checkpoint.VMId = $twin.Id; $chosen = Step 'chosen' @{ Id = [string]$twin.Id }; $checkpoint.VMId = $vmObject.Id
    Assert-True ($chosen.Next -eq 'password') 'and the new VM can be connected meanwhile'
    $script:asked = 0; $result = Add-Second
    Assert-True ($result.Next -eq 'done' -and (Read-CvmBinding $other).Name -eq 'Second' -and $script:asked -gt 0) "the new VM is connected and the running service confirms it ($($result.Text))"
    Assert-True ([IO.File]::ReadAllText((Join-Path $room 'binding.json')) -ceq $before -and $vmObject.State -eq 'Running') 'the running test keeps its VM, its lock and its settings'
    # The fixture has one saved state. Only the free VM is inspected now.
    $checkpoint.VMId = $twin.Id; Expect 'ready' 'the program still works'; $checkpoint.VMId = $vmObject.Id
    Assert-True ((Test-Path (Join-Path $other 'binding.json')) -and (Test-Path (Join-Path $room 'binding.json'))) 'and both VMs are connected'
    Remove-Item -Recurse $other
    $script:unread = [string]$twin.Id; $script:unreadFor = 2
    Assert-True ((Add-Second).Next -eq 'done') 'a service that needs a moment is asked again'
    Remove-Item -Recurse $other
    $script:unreadFor = 1000000; $result = Add-Second
    Assert-True ($result.Next -eq 'failed' -and $result.Text -match 'Second.*damaged' -and -not (Test-Path (Join-Path $other 'binding.json')) -and $twin.State -eq 'Off') "settings that the installed version cannot use do not stay ($($result.Text))"
    Assert-True ([IO.File]::ReadAllText((Join-Path $room 'binding.json')) -ceq $before) 'and the other VM is as before'
} finally { $gate.Dispose() }
$script:unread = ''; $script:unreadFor = 0; $vmObject.State = 'Off'
$record.Lease = $null; Save-CvmBinding $room $record
if (Test-Path $other) { Remove-Item -Recurse $other }
$result = Add-Second
$script:step = Step 'look' @{ Skip = @([string]$twin.Id) }
Assert-True ($script:step.Next -eq 'ready') 'a VM that was left out does not stop the others'
Remove-Item -Recurse $other
Reset-Pc
# The one VM that the user picked in the main window.
$picked = @{ Id = [string]$vmObject.Id }
Assert-True ((Step 'chosen' $picked).Next -eq 'ready') 'a connected VM in good order needs nothing'
$vmObject.Name = 'Renamed'; Assert-True ((Step 'chosen' $picked).Next -eq 'password') 'a renamed one is connected again'; $vmObject.Name = 'Lab VM'
$script:history = @($checkpoint,$wslPoint); Assert-True ((Step 'chosen' $picked).Next -eq 'ready') 'its new saved state with Linux needs no step'; $script:history = @($checkpoint)
$record = Read-CvmBinding $room; $record.Lease = [pscustomobject]@{ Owner = $ownerA; Run = [guid]::NewGuid().ToString('N'); Phase = 'active'; Pending = ''; Agent = 'Codex' }; Save-CvmBinding $room $record
$vmObject.State = 'Running'; $script:effects.Clear()
Assert-True ((Step 'chosen' $picked).Next -eq 'ready' -and -not $script:effects.Count) 'a test that began meanwhile goes on'
$record.Lease = $null; Save-CvmBinding $room $record
Assert-True ((Step 'chosen' $picked).Next -eq 'power') 'a VM that its user has on is shut down first'; $vmObject.State = 'Off'
$kept = [IO.File]::ReadAllText((Join-Path $room 'binding.json')); [IO.File]::WriteAllText((Join-Path $room 'binding.json'), '{"Schema":1,"VMId":')
Assert-True ((Step 'chosen' $picked).Next -eq 'password') 'one with damaged settings gets new ones'; [IO.File]::WriteAllText((Join-Path $room 'binding.json'), $kept)
Reset-Pc
$script:history = @($checkpoint,$wslPoint); Expect 'ready' 'a second saved state with Linux is used as it is'
$script:branch = $wslPoint; Expect 'ready' 'the VM may stay on it'; $script:branch = $checkpoint
$script:history = @($checkpoint); Expect 'ready' 'and a deleted one does not block the PC'
$own = [pscustomobject]@{ Id = [guid]::NewGuid(); VMId = $checkpoint.VMId; State = 'Off'; Name = 'Mine'; CreationTime = [datetime]'2026-12-20 09:05' }
$script:history = @($checkpoint,$own); Expect 'ready' 'a checkpoint with another name is left alone'
$script:branch = $own; Expect 'blocked' 'a VM that continues from another checkpoint names the one action' 'from "Mine".*Apply'; $script:branch = $checkpoint
$script:history = @($checkpoint,$wslPoint); $wslPoint.State = 'Saved'; Expect 'ready' 'one for Linux that was made while Windows was on does not count'; $wslPoint.State = 'Off'
$script:effects.Clear(); $null = Step; Assert-True ($script:effects.Count -eq 0) 'none of this changes the VM'
Reset-Pc
Expect 'ready' 'and the adapter works without it'
Reset-Pc
$script:repair = [Action]{ $e = [InvalidOperationException]::new('Its Windows service does not start.'); $e.Data['CvmCode'] = 'damaged'; throw $e }
Expect 'damaged' 'a damaged program is named' 'damaged.*service does not start'
$script:repair = [Action]{ throw [InvalidOperationException]::new('Something else.') }; Expect 'failed' 'another fault in the repair is shown as it is' 'Something else'
$script:repair = [Action]{}
[IO.File]::WriteAllText((Join-Path $room 'binding.json'), '{"Schema":1,"VMId":'); Expect 'password' 'damaged settings are written again with the same VM'
$given.Id = [string]$vmObject.Id; Assert-True ((Step 'pair' $given (Get-Secret 'right')).Next -eq 'done') 'the VM is connected again'
Expect 'ready' 'and the adapter is ready'
Reset-Pc
# A new VM. The page gets a free name and the folder for new VMs of the user who started
# the program. Another one can have given the approval.
function New-Drive([string] $Path, [double] $Free, [string] $Kind = 'Fixed', [string] $Format = 'NTFS') { [pscustomobject]@{ RootDirectory = [pscustomobject]@{ FullName = $Path }; AvailableFreeSpace = $Free; DriveType = $Kind; IsReady = $true; DriveFormat = $Format } }
$documents = [WindowsToVm.NewMachine]::Home('C:/People/me')
Assert-True ($documents.Replace('\', '/') -ceq 'C:/People/me/Documents/Hyper-V-Machines' -and [WindowsToVm.NewMachine]::Home('') -ceq '') "new VMs lie in the Documents folder ($documents)"
function Get-PrepareDrives { (New-Drive 'C:/' 60GB), (New-Drive 'D:/' 900GB) }
$found = Get-PrepareParent 60GB $documents
Assert-True ($found.Parent -ceq $documents -and $found.Moved -ceq '') 'a drive with exactly enough room keeps the usual folder, also beside a larger one'
function Get-PrepareDrives { (New-Drive 'C:/' (60GB - 1)), (New-Drive 'D:/' 100GB), (New-Drive 'E:/' 200GB), (New-Drive 'F:/' 900GB 'Removable'), (New-Drive 'G:/' 900GB 'Fixed' 'exFAT'), (New-Drive 'H:/' 900GB 'Network') }
$found = Get-PrepareParent 60GB $documents
Assert-True ($found.Parent -ceq 'E:/Hyper-V-Machines' -and $found.Moved -match '^Drive C: with your Documents folder has less than 60 GB free') "without room the page shows a folder on the local drive with the most ($($found.Parent): $($found.Moved))"
function Get-PrepareDrives { (New-Drive 'C:/' 10GB), (New-Drive 'F:/' 900GB 'Removable') }
$found = try { Get-PrepareParent 60GB $documents } catch { $_.Exception.Message }
Assert-True ("$found" -match 'needs 60 GB of free disk space on one drive') 'without any such drive the user learns it before the page'
$rules = [WindowsToVm.NewMachine]
Assert-True ((@('D:/VMs/Lab', 'D:/VMs/lab/', 'D:/VMs', 'D:/', 'D:/Lab' | ForEach-Object { $rules::Parent($_, 'Lab') }) -join '|') -ceq 'D:/VMs|D:/VMs|D:/VMs|D:/|D:/Lab') 'a folder that has the name of the VM already does not get it twice'
$machines = Join-Path $FixtureRoot 'machines'
$null = [IO.Directory]::CreateDirectory((Join-Path $machines 'WORK-VM-2'))
function Get-PrepareParent { param($Needed, $Wanted) $script:wantedFolder = $Wanted; @{ Parent = $machines; Moved = $script:movedFolder } }
$script:movedFolder = ''
$vmObject.Name = 'work-vm'
$script:tips = @('0415:00010415')
function Get-WinUserLanguageList { , @(@{ InputMethodTips = $script:tips }) }
function Get-TimeZone { @{ Id = 'Central European Standard Time' } }
function Get-Culture { @{ Name = 'pl-PL' } }
# The Default Switch has another name on a PC in another language. A network of the
# same name that the user made is not it.
$ownNetwork = [pscustomobject]@{ Id = 'c08cb7b8-9b3c-408e-8e30-5e16a3aeb444'; Name = 'Standardswitch'; SwitchType = 'Internal' }
$office = [pscustomobject]@{ Id = '11111111-2222-3333-4444-555555555555'; Name = 'Default Switch'; SwitchType = 'External' }
$script:switches = @($office, $ownNetwork)
function Get-VMSwitch { $script:switches }
# Windows files as they lie on a disk: only a name and a size.
function New-Disc([string] $Path, [double] $Size = 4GB) { $null = [IO.Directory]::CreateDirectory((Split-Path $Path)); $file = [IO.File]::Create($Path); $file.SetLength([long]$Size); $file.Dispose() }
$top = Join-Path $FixtureRoot 'discs'; $home2 = Join-Path $top 'Downloads'; $named = Join-Path $FixtureRoot 'named'
$null = [IO.Directory]::CreateDirectory($home2); $null = [IO.Directory]::CreateDirectory($named)
$look = { @([WindowsToVm.NewMachine]::Discs([WindowsToVm.NewMachine]::Places($top, $named)) | ForEach-Object { [IO.Path]::GetRelativePath($FixtureRoot, $_) }) -join ',' }
Assert-True ((& $look) -eq '') 'without a Windows file nothing is suggested'
New-Disc (Join-Path $home2 'iso/Win11_Later.iso'); Assert-True ((& $look) -eq 'discs/Downloads/iso/Win11_Later.iso') 'the folder iso in Downloads is looked at last'
New-Disc (Join-Path $home2 'windows-11.iso'); Assert-True ((& $look) -eq 'discs/Downloads/windows-11.iso') 'Downloads comes before it'
New-Disc (Join-Path $named 'custom_en-GB_x64.iso'); Assert-True ((& $look) -eq 'named/custom_en-GB_x64.iso') 'the folder of HYPERV_ISO_DIR comes before both'
New-Disc (Join-Path $home2 'Win11_Small.iso') 3GB; New-Disc (Join-Path $home2 'Win10.iso'); New-Disc (Join-Path $home2 'ubuntu.iso'); New-Disc (Join-Path $home2 'Win11.txt')
Assert-True ((& $look) -eq 'named/custom_en-GB_x64.iso') 'a small file, another system and another kind of file do not count'
New-Disc (Join-Path $home2 'Win11_B.iso'); New-Disc (Join-Path $home2 'Windows 11 A.iso')
[IO.File]::Delete((Join-Path $named 'custom_en-GB_x64.iso')); [IO.File]::Delete((Join-Path $home2 'windows-11.iso'))
Assert-True ((& $look) -eq 'discs/Downloads/Win11_B.iso,discs/Downloads/Windows 11 A.iso') "the first folder with a file gives everything in it ($(& $look))"
Assert-True (@([WindowsToVm.NewMachine]::Discs(@("$top/none", "bad`0path", (Join-Path $home2 'iso')))).Count -eq 1 -and @([WindowsToVm.NewMachine]::Discs($null)).Count -eq 0) 'a folder that is missing or has no valid name does not end the search'
New-Disc (Join-Path $named 'custom_en-GB_x64.iso')
$places = [string[]]@($home2, $named)
$script:movedFolder = 'Another drive.'; $plan = Step 'plan' @{ Places = $places; Into = 'C:/People/me/Documents/Hyper-V-Machines' }; $script:movedFolder = ''
Assert-True ($script:wantedFolder -ceq 'C:/People/me/Documents/Hyper-V-Machines' -and $plan.Parent -ceq $machines -and $plan.Instead -ceq $machines -and $plan.Moved -ceq 'Another drive.') 'the folder of the user who started it reaches the page, and the page says when it is another one'
Assert-True ($plan.File -eq '' -and $plan.Files.Count -eq 2 -and -not $script:effects.Count) 'with several Windows files the user chooses, and none is opened'
$plan = Step 'plan' @{ Places = [string[]]@($named) }
Assert-True ($plan.File -eq (Join-Path $named 'custom_en-GB_x64.iso') -and -not $script:effects.Count) 'one file is suggested and not opened'
Assert-True ($plan.Switch -eq $ownNetwork.Id -and $plan.Networks.Count -eq 2 -and $plan.Networks[0].Name -eq 'Standardswitch' -and $plan.Networks[0].Usual -and -not $plan.Networks[1].Usual -and $plan.Networks[1].Kind -eq 'External') 'the Default Switch is found by its number, and the others stand behind it'
$script:switches = @($office); $plan = Step 'plan'
Assert-True ($plan.Next -eq 'make' -and $plan.Switch -ceq '' -and $plan.Networks.Count -eq 1) "without it no other network is chosen for the user"
$script:switches = @(); Assert-True ((Step 'plan').Networks.Count -eq 0) 'a PC without any network still shows the page'; $script:switches = @($office, $ownNetwork)
$show = { param($one) "$($one.Id) $($one.Locale) $($one.Keyboard) $($one.TimeZone)" }
Assert-True ($plan.Region -ceq 'pc' -and (& $show $plan.Regions[0]) -ceq 'pc pl-PL 0415:00010415 Central European Standard Time' -and (& $show $plan.Regions[1]) -ceq 'uk en-GB 0809:00000809 GMT Standard Time') 'the region of this PC is usual, and the United Kingdom can be chosen'
foreach ($tip in @('0411:{03B5835F-F03C-411B-9CE2-AA23E1171E36}{A76C93D9-5523-4E90-AAFA-4DB112F9AC76}'), @(), @('odd"<x>')) {
    $script:tips = $tip; $want = if ($tip.Count -and $tip[0] -like '0411*') { $tip[0] } else { 'pl-PL' }
    Assert-True ((Get-PrepareRegion 'pc').Keyboard -ceq $want) "a keyboard that Windows setup would not know is replaced by the usual one ($want)"
}
# A keyboard that the user made is not in Windows. The time and the dates stay.
function Get-Culture { @{ Name = 'en-GB' } }
function Test-PrepareKeyboard { param($Id) $Id -in '00000809', '00000409' }
foreach ($case in @('0809:A0000809','0809:00000809','0809:A0000809'), @('0409:d0010409','0409:00000409','0409:d0010409'), @('2000:A0000409','en-GB','2000:A0000409'), @('0809:00000809','0809:00000809',''), @('0809:00060408','0809:00060408','')) {
    $script:tips = @($case[0]); $one = Get-PrepareRegion 'pc'
    Assert-True ("$($one.Keyboard)|$($one.Custom)|$($one.Locale)|$($one.TimeZone)" -ceq "$($case[1])|$($case[2])|en-GB|Central European Standard Time") "the keyboard $($case[0]) becomes $($case[1]) ($($one.Keyboard), $($one.Custom))"
}
Assert-True ((Get-PrepareRegion 'uk').TimeZone -ceq 'GMT Standard Time') 'the United Kingdom has its own time'
function Get-Culture { @{ Name = 'pl-PL' } }
$script:tips = @('0415:00010415')
Assert-True ($plan.Computer -ceq 'WORK-VM-3' -and $plan.ComputerAuto) 'the computer gets the name of the VM'
[IO.File]::WriteAllText((Join-Path $machines 'WORK-VM-3'), 'x'); Assert-True ((Step 'plan').Name -ceq 'WORK-VM-4') 'a file with the name is passed over like a folder'; Remove-Item (Join-Path $machines 'WORK-VM-3')
$script:pc.Free = 16GB / 1KB - 1; Assert-True ((Step 'plan').Free -eq 16GB - 1KB) 'the free memory is exact'; $script:pc.Free = 16GB / 1KB
Assert-True ($plan.Next -eq 'make' -and $plan.Name -ceq 'WORK-VM-3' -and $plan.Parent -eq $machines -and $plan.Account -ceq 'Agent' -and $plan.Checkpoint -ceq 'AgentWork' -and "$($plan.Least) $($plan.Start) $($plan.Most) $($plan.Free)" -eq '2 4 8 17179869184' -and "$($plan.Cores) of $($plan.Present)" -eq '4 of 12' -and $plan.Taken -contains 'work-vm') "the page suggests the next name that neither a VM nor a folder has, the account, the memory and the cores ($($plan.Name))"

$script:pc.Vmms = $false; $script:pc.Features = 'Disabled'; Assert-True ((Step 'plan').Next -eq 'enable') 'a PC without Hyper-V switches it on before the page'
$script:pc.Vmms = $true; $script:pc.Sku = 101; Assert-True ((Step 'plan').Next -eq 'blocked') 'and Windows 11 Home learns it before the long part'; $script:pc.Sku = 48

# Every Hyper-V and disk command of the way, in the order in which it runs.
$drives = @{ X = 'iso'; S = 'boot'; W = 'windows' }
foreach ($letter in $drives.Keys) {
    $where = Join-Path $FixtureRoot "drive-$($drives[$letter])"; $null = [IO.Directory]::CreateDirectory((Join-Path $where 'sources'))
    $null = New-PSDrive -Name $letter -PSProvider FileSystem -Root $where -Scope Script
}
[IO.File]::WriteAllText((Join-Path $FixtureRoot 'drive-iso/sources/install.wim'), 'x')
$script:made = $null
$script:breaks = ''
$script:stops = ''
# The user stops the work here. As in PowerShell itself, no catch sees that.
function Note([string] $What) { $script:effects.Add($What); if ($script:stops -and $What -like "$($script:stops)*") { break stopped }; if ($script:breaks -and $What -like "$($script:breaks)*") { throw "$What said no" } }
function New-PrepareFolder { param($Path) $null = [IO.Directory]::CreateDirectory($Path) }
$realProblem = ${function:Get-PrepareProblem}
function Get-PrepareProblem { param($Name, $Parent, $Account, $Computer) $script:asks = "$Name|$Parent|$Account|$Computer" }
$script:attached = $false; $script:broken = $false
function Get-DiskImage { param($ImagePath) [pscustomobject]@{ Attached = $script:attached } }
function Mount-DiskImage { param($ImagePath, $Access, [switch] $PassThru) if ($script:broken) { throw 'The disc image file is corrupted.' }; Note 'open file'; 'image' }
function Dismount-DiskImage { param($ImagePath, $ErrorAction) $script:effects.Add('close file') }
$script:unreadable = $false
function Get-Volume { param([Parameter(ValueFromPipeline)] $Image) process { if (-not $script:unreadable) { [pscustomobject]@{ DriveLetter = [char]'X' } } } }
$realImage = ${function:Get-PrepareImage}
function Get-PrepareImage { param($Path) if ($script:image) { [pscustomobject]@{ Index = 6; Edition = 'Professional'; Name = 'Windows 11 Pro'; Size = 1000; Build = 26300; Language = 'en-GB' } } }
function New-VHD { param($Path, $SizeBytes, [switch] $Dynamic) [IO.File]::WriteAllText($Path, 'disk') }
function Mount-VHD { param($Path, [switch] $NoDriveLetter, [switch] $PassThru) 'disk' }
function Dismount-VHD { param($Path) $script:effects.Add('close disk') }
function Get-Disk { param([Parameter(ValueFromPipeline)] $Disk) process { @{ Number = 7 } } }
function Initialize-Disk { param($Number, $PartitionStyle) }
function Get-Partition { param($DiskNumber, $PartitionNumber, $ErrorAction) if ($PartitionNumber) { @{ DriveLetter = $(if ($PartitionNumber -eq 1) { 'S' } else { 'W' }) } } }
function Remove-Partition { param([Parameter(ValueFromPipeline)] $Partition, $Confirm) process { } }
function New-Partition { param($DiskNumber, $Size, $GptType, [switch] $UseMaximumSize) [pscustomobject]@{ PartitionNumber = $(if ($UseMaximumSize) { 3 } else { 1 }) } }
function Format-Volume { param([Parameter(ValueFromPipeline)] $Partition, $FileSystem, $NewFileSystemLabel, $Confirm) process { } }
function Add-PartitionAccessPath { param([Parameter(ValueFromPipeline)] $Partition, [switch] $AssignDriveLetter) process { } }
# The process that copies Windows. It writes a part each time that the step looks.
$script:copyCode = 0
function Start-PrepareCopy {
    param($File, $Index, $Drive)
    Note "copy $Index"
    $script:used = 500; $script:looks = 0
    $copy = [pscustomobject]@{ HasExited = $false; ExitCode = 0 }
    $copy | Add-Member ScriptMethod WaitForExit { param($Time) if ($script:looks -ge 3) { $this.HasExited = $true; $this.ExitCode = $script:copyCode }; $this.HasExited }
    $copy | Add-Member ScriptMethod Kill { $script:effects.Add('copy ended'); $this.HasExited = $true }
    $copy | Add-Member ScriptMethod Dispose { }
    return $copy
}
function Get-PrepareUsed {
    param($Drive)
    if (-not ($script:effects -match '^copy')) { return 500 }
    $script:looks++; $script:used += 300
    if ($script:looks -eq 2) { Note 'half copied' }
    return $script:used
}
function Set-PrepareBoot { param($Windows, $System) Note "boot $Windows $System" }
function New-VM {
    param($Name, $Path, $Generation, $MemoryStartupBytes, $VHDPath, $SwitchName)
    Note "make $Name in $(Split-Path $Path -Leaf) with $($MemoryStartupBytes / 1GB) GB and network '$SwitchName'"
    $script:made = [pscustomobject]@{ Id = [guid]::NewGuid(); Name = $Name; Path = $Path; State = 'Off'; Generation = 2; Heartbeat = 'OkApplicationsHealthy'; MemoryStartup = $MemoryStartupBytes
                                      AutomaticCheckpointsEnabled = $true; CheckpointType = 'Production'; Notes = ''; Switch = $SwitchName; SwitchId = '' }
    $script:registered = @($script:registered) + $script:made
    return $script:made
}
$realSet = ${function:Set-VM}
function Set-VM { param($VM, $AutomaticCheckpointsEnabled, $AutomaticStartAction, $CheckpointType, $Notes) if ($null -ne $AutomaticCheckpointsEnabled) { $VM.AutomaticCheckpointsEnabled = $AutomaticCheckpointsEnabled }; if ($null -ne $Notes) { $VM.Notes = $Notes } }
function Set-VMMemory { param($VM, $DynamicMemoryEnabled, $StartupBytes, $MinimumBytes, $MaximumBytes) Note "memory $DynamicMemoryEnabled $($MinimumBytes / 1GB) to $($MaximumBytes / 1GB)" }
function Set-VMKeyProtector { param($VM, [switch] $NewLocalKeyProtector) }
function Enable-VMTPM { param($VM) Note 'tpm' }
function Set-VMFirmware { param($VM, $EnableSecureBoot, $SecureBootTemplate) }
function Remove-VM { param($VM, [switch] $Force) $script:effects.Add("remove $($VM.Name)"); $script:registered = @($script:registered | Where-Object Id -ne $VM.Id) }
$realAdapter = ${function:Get-VMNetworkAdapter}
function Get-VMNetworkAdapter { param($VM) if ($VM.PSObject.Properties['Switch']) { [pscustomobject]@{ SwitchName = $VM.Switch; SwitchId = $VM.SwitchId; Of = $VM } } else { & $realAdapter -VM $VM } }
$script:deaf = $false
function Connect-VMNetworkAdapter { param($VMNetworkAdapter, $VMSwitch) $script:effects.Add("network $($VMSwitch.Name)"); if (-not $script:deaf) { $VMNetworkAdapter.Of.Switch = $VMSwitch.Name; $VMNetworkAdapter.Of.SwitchId = $VMSwitch.Id } }
$script:switches = @($ownNetwork)
function New-One([hashtable] $More = @{}) {
    $script:effects.Clear(); $script:said.Clear(); $script:registered = @($vmObject); $script:made = $null
    $wanted = @{ Checkpoint = 'AgentWork'; File = $windowsFile; Name = 'Test bench'; Parent = $machines; Least = 2; Start = 4; Most = 8; Cores = 4 }
    foreach ($key in $More.Keys) { $wanted[$key] = $More[$key] }
    # What the run before made. A folder of the user has another content.
    if (Test-Path (Join-Path $machines 'Test bench/Windows.vhdx')) { Remove-Item -Recurse (Join-Path $machines 'Test bench') }
    return Step 'create' $wanted (Get-Secret 'right')
}
$bench = Join-Path $machines 'Test bench'
$windowsFile = Join-Path $FixtureRoot 'windows.iso'; [IO.File]::WriteAllText($windowsFile, 'x')
# A look at the file that the user chose, before anything else.
$script:image = $true; $script:effects.Clear()
$seen = Step 'file' @{ File = $windowsFile }
Assert-True ($seen.Next -eq 'image' -and $seen.Title -ceq 'Windows 11 Pro' -and $seen.Build -eq 26300 -and $seen.Language -ceq 'en-GB' -and ($script:effects -join ',') -eq 'open file,close file') 'a chosen file names its edition, build and language and is closed again'
$script:attached = $true; $script:effects.Clear(); $seen = Step 'file' @{ File = $windowsFile }
Assert-True ($seen.Next -eq 'image' -and -not $script:effects.Count) 'a file that the user has open stays open'
$script:attached = $false; $script:broken = $true; $seen = Step 'file' @{ File = $windowsFile }; $script:broken = $false
Assert-True ($seen.Code -eq 'file_refused' -and $seen.Text -match 'cannot open' -and -not $script:effects.Count) 'a damaged file is refused and nothing is closed'
Assert-True ((Step 'file' @{ File = "$windowsFile.gone" }).Text -match 'does not exist: .*gone') 'a missing file is named'

$script:image = $false
$result = New-One
Assert-True ($result.Next -eq 'failed' -and $result.Code -eq 'file_refused' -and $result.Made -eq $false -and ($script:effects -join ',') -eq 'open file,close file' -and -not (Test-Path $bench)) "a file without Windows is refused and leaves nothing ($($result.Text))"
Assert-True ($script:asks -ceq "Test bench|$machines|tester|TEST-BENCH") 'the step checks the name, the folder, the account and the computer again'
$script:unreadable = $true; $result = New-One; $script:unreadable = $false
Assert-True ($result.Code -eq 'file_refused' -and $result.Text -match 'does not contain Windows 11' -and ($script:effects -join ',') -eq 'open file,close file' -and -not (Test-Path $bench)) "a file that Windows opens but cannot read is refused in plain words ($($result.Text))"
$script:image = $true
$script:switches = @(); $result = New-One
Assert-True ($result.Code -eq 'switch_missing' -and -not $script:effects.Count -and -not (Test-Path $bench)) 'a missing switch is named before the long part'
$script:switches = @($office); $result = New-One
Assert-True ($result.Code -eq 'switch_missing' -and $result.Text -match 'choose another network' -and -not $script:effects.Count) 'a network that reaches outside is never taken unasked'
$result = New-One @{ Switch = [string][guid]::NewGuid() }
Assert-True ($result.Code -eq 'switch_missing' -and $result.Text -match 'not there any more') 'a chosen network that is gone is named'
# What a changed plan could bring past the page.
foreach ($bad in @(@{ Computer = '123'; ComputerAuto = $false }, 'computer'), @(@{ Region = 'de-DE' }, 'region')) {
    ${function:Get-PrepareProblem} = $realProblem
    $script:switches = @($ownNetwork); $result = New-One $bad[0]
    Assert-True ($result.Next -eq 'failed' -and -not $script:effects.Count -and -not (Test-Path $bench)) "a wrong $($bad[1]) is refused before anything is made ($($result.Text))"
}
function Get-PrepareProblem { param($Name, $Parent, $Account, $Computer) $script:asks = "$Name|$Parent|$Account|$Computer" }
$result = Step 'create' @{ File = $windowsFile; Name = 'Test bench'; Parent = $machines; Least = 2; Start = 4; Most = 8; Cores = 4 } (Get-Secret ('x' * 128))
Assert-True ($result.Code -eq 'refused' -and $result.Text -match '127' -and -not $script:effects.Count) 'a password that Windows could not sign in with is refused' 
$script:switches = @($ownNetwork)
$script:pc.Free = 3GB / 1KB; $result = New-One
Assert-True ($result.Code -eq 'refused' -and $result.Text -match '3 GB of free memory' -and -not $script:effects.Count) 'too little free memory is named before the long part too'
$script:pc.Free = 16GB / 1KB
$result = New-One @{ Start = 10 }
Assert-True ($result.Code -eq 'refused' -and $result.Text -match 'between' -and -not $script:effects.Count) 'the step checks the memory again'
$script:pc.Free = 5GB / 1KB - 1; $result = New-One; $script:pc.Free = 16GB / 1KB
Assert-True ($result.Code -eq 'refused' -and $result.Text -match '4\.9 GB of free memory.*needs 5 GB' -and -not $script:effects.Count) "a missing kilobyte is not rounded away ($($result.Text))"
foreach ($count in 1, 13) { $result = New-One @{ Cores = $count }; Assert-True ($result.Code -eq 'refused' -and $result.Text -match 'from 2 to 12' -and -not $script:effects.Count) "a VM with $count cores is refused ($($result.Text))" }
foreach ($point in 'copy', 'boot', 'tpm') {
    $script:breaks = $point; $result = New-One; $script:breaks = ''
    Assert-True ($result.Next -eq 'failed' -and $result.Made -eq $false -and -not (Test-Path $bench) -and $script:registered.Count -eq 1 -and $script:effects -contains 'close file') "a fault at '$point' leaves no VM, no folder and no open file ($($script:effects -join ','))"
}
# The connection part has tests of its own above. Here it is the order that counts.
$realPair = ${function:Test-PrepareGuest}; $pointed = $script:sessionFor
function Test-PrepareGuest { param($Id, $Credential, $Ask, $First, $Fresh) $script:sessionFor = [guid]$Id; Note "desktop $First, network '$(($script:registered | Where-Object { [string]$_.Id -eq $Id }).Switch)'"; $Credential }
$realBinding = ${function:New-CvmBinding}
function New-CvmBinding { throw 'end of this part' }
function Get-CvmCandidate { @{} }
$realCheckpoint = ${function:Save-PrepareCheckpoint}
function Save-PrepareCheckpoint { param($Id, $Point) if ($Point -cne 'AgentWork') { throw "Wrong name: $Point" }; Note "checkpoint with network '$($script:made.Switch)'" }
$result = New-One
$order = @($script:effects | Where-Object { $_ -match '^(make|memory|copy|desktop|settings|network|checkpoint|disk)' }) -join '; '
Assert-True ($order -ceq "copy 6; make Test bench in machines with 4 GB and network ''; memory True 2 to 8; desktop True, network ''; settings, network ''; network Standardswitch; checkpoint with network 'Standardswitch'; desktop False, network 'Standardswitch'; disk") "Windows is set up offline, gets its settings before the network, and its clean state has both ($order; $($result.Text))"
Assert-True ($script:effects -contains 'cores 4') 'the new VM gets its cores'
# After the restart the program looks at the disk of the new VM and says when it is encrypted.
$realTarget = ${function:Get-CvmTarget}; $realSave = ${function:Save-PrepareBinding}; $realConfirm = ${function:Confirm-PrepareBinding}; $endHere = ${function:New-CvmBinding}
function New-CvmBinding { @{} }; function Get-CvmTarget { @{} }; function Save-PrepareBinding { }; function Confirm-PrepareBinding { }
foreach ($plain in $true, $false, $null) {
    $script:plain = $plain; $result = New-One; $want = if ($plain) { '' } else { 'no encryption of its disk' }
    Assert-True ($result.Next -eq 'done' -and ($result.Refused -join ',') -ceq $want) "a disk that Windows calls plain: '$plain' leads to '$want' ($($result.Next), $($result.Refused -join ','), $($result.Text))"
}
$script:plain = $true
${function:Get-CvmTarget} = $realTarget; ${function:Save-PrepareBinding} = $realSave; ${function:Confirm-PrepareBinding} = $realConfirm; ${function:New-CvmBinding} = $endHere
foreach ($case in @(0, 0, $true), @(0, 1, $false), @(0, 2, $false), @(5, 0, $false)) {
    $seen = & { param($case) function Get-CimInstance { param($Namespace, $ClassName, $Filter) if ($ClassName -ne 'Win32_EncryptableVolume') { throw $ClassName }; 'volume' }
                function Invoke-CimMethod { param($InputObject, $MethodName) @{ ReturnValue = $case[0]; ConversionStatus = $case[1] } }; & $script:PrepareDisk } $case
    Assert-True ($seen -eq $case[2]) "answer $($case[0]) with state $($case[1]) means a plain disk: $($case[2])"
}
Assert-True (@($script:PrepareSettings -split '\r?\n') -ccontains 'HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker|PreventDeviceEncryption|1') 'a new VM learns before its first start that Windows must not encrypt its disk'
$result = New-One @{ Least = 4; Start = 6; Most = 10; Cores = 9 }
Assert-True ($script:effects -contains 'cores 9') "the new VM gets the cores of the slider ($($result.Text))"
Assert-True (@($script:effects | Where-Object { $_ -match '^(make|memory)' }) -join '; ' -ceq "make Test bench in machines with 6 GB and network ''; memory True 4 to 10") "the VM gets the memory of the three sliders ($($script:effects -join '; '))"
$result = New-One
$copied = @($script:said | Where-Object { $_ -like 'Copying *' }) -join '; '
Assert-True ($copied -ceq 'Copying Windows 11 Pro to the new VM; Copying Windows 11 Pro to the new VM, 0 %; Copying Windows 11 Pro to the new VM, 30 %; Copying Windows 11 Pro to the new VM, 60 %; Copying Windows 11 Pro to the new VM, 90 %') "the copy says what it copies and how far it is ($copied)"
$script:copyCode = 112; $result = New-One; $script:copyCode = 0
Assert-True ($result.Code -eq 'copy_failed' -and $result.Made -eq $false -and -not (Test-Path $bench) -and $result.Text -match 'could not be copied.*Windows reported: .') "a copy that Windows refuses leaves nothing and says why ($($result.Text))"
$result = New-One
$panther = [xml][IO.File]::ReadAllText((Join-Path $FixtureRoot 'drive-windows/Windows/Panther/unattend.xml'))
Assert-True ($panther.SelectSingleNode("//*[local-name()='ComputerName']").InnerText -ceq 'TEST-BENCH') 'Windows in the VM has the name of the VM'
$pins = [xml][IO.File]::ReadAllText((Join-Path (Join-Path $FixtureRoot 'drive-windows/Users') 'Default/AppData/Local/Microsoft/Windows/Shell/LayoutModification.xml'))
Assert-True ($pins.SelectSingleNode("//*[local-name()='CustomTaskbarLayoutCollection']/@PinListPlacement").Value -ceq 'Replace' -and $pins.SelectNodes("//*[local-name()='DesktopApp']").Count -eq 1) 'a new profile starts with a taskbar without programs'
# Three names, another region and another network, as the user typed and chose them.
$script:switches = @($office, $ownNetwork)
$result = New-One @{ Computer = 'LAB-WIN-02'; ComputerAuto = $false; Region = 'uk'; Switch = $office.Id }
$panther = [xml][IO.File]::ReadAllText((Join-Path $FixtureRoot 'drive-windows/Windows/Panther/unattend.xml'))
$values = @('ComputerName', 'TimeZone', 'InputLocale', 'UserLocale', 'Username' | ForEach-Object { $panther.SelectSingleNode("//*[local-name()='$_']").InnerText }) -join '|'
Assert-True ($values -ceq 'LAB-WIN-02|GMT Standard Time|0809:00000809|en-GB|tester' -and $script:asks -clike '*|LAB-WIN-02') "a typed computer name, the region and the account reach Windows ($values)"
Assert-True ($script:effects -contains 'network Default Switch' -and $script:made.SwitchId -eq $office.Id) 'the chosen network is connected by its number'
$result = New-One @{ Computer = 'WORK-VM'; ComputerAuto = $true }; $panther = [xml][IO.File]::ReadAllText((Join-Path $FixtureRoot 'drive-windows/Windows/Panther/unattend.xml'))
Assert-True ($panther.SelectSingleNode("//*[local-name()='ComputerName']").InnerText -ceq 'TEST-BENCH') 'an automatic name follows the VM'
$script:deaf = $true; $result = New-One; $script:deaf = $false
Assert-True ($result.Code -eq 'switch_missing' -and $result.Made -and $script:made.Notes -clike "$($script:PrepareMark). Network *") 'a network that Hyper-V did not connect is noticed, and the VM keeps its mark'
$script:attached = $true; $result = New-One; $script:attached = $false
Assert-True ($result.Made -and $script:effects -notcontains 'open file' -and $script:effects -notcontains 'close file') 'making a VM leaves the disc open that the user had open'
# Another program fills the folder while the Windows file is read, or makes the VM during the copy.
$realRead = ${function:Read-PrepareFile}
function Read-PrepareFile { param($Disc) $null = [IO.Directory]::CreateDirectory($bench); [IO.File]::WriteAllText((Join-Path $bench 'mine.txt'), 'x'); & $realRead $Disc }
$result = New-One; ${function:Read-PrepareFile} = $realRead
Assert-True ($result.Code -eq 'refused' -and $result.Text -match 'exists already' -and (Test-Path (Join-Path $bench 'mine.txt')) -and $script:effects -contains 'close file') 'a folder that appeared meanwhile keeps its files'
Remove-Item -Recurse $bench
$realBoot = ${function:Set-PrepareBoot}; $twin.Name = 'test bench'
function Set-PrepareBoot { $script:registered = @($script:registered) + $twin }
$result = New-One; ${function:Set-PrepareBoot} = $realBoot
Assert-True ($result.Code -eq 'refused' -and -not (Test-Path $bench) -and $script:registered -contains $twin -and $script:effects -notcontains 'remove test bench') 'a VM that appeared meanwhile with this name stays'
# The memory can be gone after the long copy. The VM stays for the next attempt.
function Set-PrepareBoot { $script:pc.Free = 1GB / 1KB }
$result = New-One; ${function:Set-PrepareBoot} = $realBoot; $script:pc.Free = 16GB / 1KB
Assert-True ($result.Code -eq 'refused' -and $result.Made -and $result.Text -match '1 GB of free memory' -and $script:effects -notcontains 'start') 'too little memory after the copy is named before the first start'
$result = New-One
Assert-True ($result.Made -eq $true -and $script:registered.Count -eq 2 -and (Test-Path (Join-Path $bench 'Windows.vhdx')) -and $script:made.Notes -eq '') 'a VM whose connection fails stays, and the page learns it'
# Stop, at each kind of moment. The user gets back what was there before.
function Stop-VM { param($VM, [switch] $TurnOff, [switch] $Force, $Confirm) $script:effects.Add("off $TurnOff"); $VM.State = 'Off' }
Remove-Item -Recurse $bench; $null = [IO.Directory]::CreateDirectory($bench); [IO.File]::WriteAllText((Join-Path $bench 'mine.txt'), 'x')
$realFree = ${function:Get-PrepareSwitch}; function Get-PrepareSwitch { Note 'early' }
$script:stops = 'early'; :stopped while ($true) { $null = New-One; break }; $script:stops = ''; ${function:Get-PrepareSwitch} = $realFree
Assert-True ($script:effects -contains 'early' -and (Test-Path (Join-Path $bench 'mine.txt'))) 'a stop before the folder is made removes nothing of the user'
Remove-Item -Recurse $bench
$script:stops = 'open file'; :stopped while ($true) { $null = New-One; break }; $script:stops = ''
Assert-True ($script:effects -contains 'close file' -and -not (Test-Path $bench)) 'a stop while the file is opened closes it'
foreach ($point in 'copy', 'half copied', 'tpm', 'desktop True', 'settings', 'checkpoint', 'desktop False') {
    $script:stops = $point; $ended = $true
    :stopped while ($true) { $null = New-One; $ended = $false; break }
    $script:stops = ''
    Assert-True ($ended) "a stop at '$point' ends the step"
    Assert-True (-not (Test-Path $bench) -and $script:registered.Count -eq 1 -and $script:effects -contains 'close file') "a stop at '$point' removes the VM and its files ($($script:effects -join ','))"
    if ($point -eq 'half copied') { Assert-True ([array]::IndexOf([string[]]$script:effects, 'copy ended') -in 0..([array]::IndexOf([string[]]$script:effects, 'close disk') - 1)) 'the copy ends before its disk is taken away' }
}
# The same with a process that really runs, and the stop that the window sends.
$shell = [powershell]::Create()
$null = $shell.AddScript('param($Code, $Seen) . ([scriptblock]::Create($Code)); function Start-PrepareCopy { $Seen.Copy = [Diagnostics.Process]::Start("sleep", "120"); $Seen.Id = $Seen.Copy.Id; $Seen.Copy }; function Get-PrepareUsed { 0 }; Copy-PrepareWindows "x" @{ Name = "Windows"; Index = 1; Size = 1000 } "W:" ([Action[string]]{ }); $Seen.End = $true').AddArgument("function Copy-PrepareWindows { ${function:Copy-PrepareWindows} }").AddArgument(($seen = [hashtable]::Synchronized(@{ Id = 0; End = $false })))
$running = $shell.BeginInvoke()
# Start-Sleep is a stand-in here.
for ($i = 0; $i -lt 100 -and -not $seen.Id; $i++) { [Threading.Thread]::Sleep(100) }
$alive = [IO.Directory]::Exists("/proc/$($seen.Id)")
$null = $shell.BeginStop($null, $null)
$ended = $running.AsyncWaitHandle.WaitOne(10000)
Assert-True ($alive -and $ended -and -not $seen.End -and [string]$shell.InvocationStateInfo.State -eq 'Stopped' -and -not [IO.Directory]::Exists("/proc/$($seen.Id)")) "a stop ends the copy and the step ($alive, $ended, $($shell.InvocationStateInfo.State))"
$shell.Dispose()
$script:breaks = 'desktop'; $result = New-One; $script:breaks = ''
${function:Test-PrepareGuest} = $realPair; $script:sessionFor = $pointed; ${function:New-CvmBinding} = $realBinding; ${function:Save-PrepareCheckpoint} = $realCheckpoint
Assert-True ($script:made.Notes -ceq "$($script:PrepareMark). Network $($ownNetwork.Id)" -and -not $script:made.Switch) 'a VM that ended before its first desktop keeps its mark and the chosen network'
$script:history = @(); $again = Get-PrepareCandidate $script:made
Assert-True ($again.Next -eq 'password' -and $again.Fix -contains 'networkAttached') 'the next attempt gives it its network'
# The next attempt has only the VM itself to go by.
$script:made.Notes = "$($script:PrepareMark). Network $($office.Id)"; $script:effects.Clear(); Connect-PrepareNetwork $script:made
Assert-True (($script:effects -join ',') -eq 'network Default Switch' -and $script:made.Notes -eq '') 'the next attempt uses the network that was chosen for the first'
$script:made.Switch = ''; $script:made.Notes = $script:PrepareMark; $script:effects.Clear(); Connect-PrepareNetwork $script:made
Assert-True (($script:effects -join ',') -eq 'network Standardswitch') 'a mark without a network means the Default Switch'
$script:made.Switch = ''; $script:made.Notes = $script:PrepareMark; $script:switches = @($office); $script:effects.Clear()
try { Connect-PrepareNetwork $script:made; $ended = '' } catch { $ended = $_.Exception.Message }; $script:switches = @($office, $ownNetwork)
Assert-True ($ended -match 'Default Switch' -and -not $script:effects.Count -and $script:made.Notes) 'and no other one in silence'
$script:made.Notes = 'my own'; Assert-True ((Get-PrepareCandidate $script:made).Next -eq 'blocked') 'a VM that its user keeps offline is not connected to a network'

# The PC or the program stopped while Windows in a new VM was being set up. A shutdown
# at that point ruins that Windows, and its account does not exist yet.
Remove-Item (Join-Path $room 'binding.json')
foreach ($state in 'Running','Saved','Paused','Off') {
    Reset-Pc; $script:history = @(); $vmObject.Notes = $script:PrepareMark; $vmObject.State = $state
    $begun = Step 'chosen' @{ Id = [string]$vmObject.Id }
    Assert-True ($begun.Next -eq 'password' -and $begun.Fresh -and -not $script:effects.Count) "an unfinished VM that is $state goes on without a shutdown ($($begun.Next))"
}
$vmObject.Notes = 'my own'; $vmObject.State = 'Running'
Assert-True ((Step 'chosen' @{ Id = [string]$vmObject.Id }).Next -eq 'power') 'a VM of the user is still shut down first'
& {
function Assert-PrepareMemory { Note 'memory' }; function New-CvmBinding { @{} }; function Get-CvmTarget { @{} }; function Save-PrepareBinding { }; function Confirm-PrepareBinding { }
function Start-Sleep { param($Seconds, $Milliseconds) $script:slept += [int]$Seconds; if ($script:slept -ge 400) { $script:pc.Accept = 'right' } }
foreach ($state in 'Running','Off') {
    Reset-Pc; $script:history = @(); $script:nesting = $true; $vmObject.Notes = $script:PrepareMark; $vmObject.State = $state
    $script:slept = 0; $script:refused = 0; $script:pc.Accept = 'not yet'
    $begun = Step 'chosen' @{ Id = [string]$vmObject.Id }
    $result = Step 'pair' $begun (Get-Secret 'right')
    $order = @($script:effects | Where-Object { $_ -in 'memory','start','finish','off False','checkpoint AgentWork' }) -join ','
    Assert-True ($result.Next -eq 'done' -and $order -eq "$(if ($state -eq 'Off') { 'memory,start,' })finish,off False,checkpoint AgentWork,start,off False") "the setup of Windows ends before the first shutdown ($state, $order, $($result.Text))"
    Assert-True (-not @($script:said | Where-Object { $_ -like 'ask*' }).Count -and $script:refused -gt 1 -and $script:refused -le 9) "and the right password is not called wrong meanwhile ($($script:refused))"
}
function Start-Sleep { param($Seconds, $Milliseconds) $script:slept += [int]$Seconds }
Reset-Pc; $script:history = @(); $vmObject.Notes = $script:PrepareMark; $vmObject.State = 'Running'; $script:slept = 0; $script:refused = 0
$script:again = [Collections.Generic.Queue[object]]::new(); $script:again.Enqueue((Get-Secret 'right'))
$result = Step 'pair' (Step 'chosen' @{ Id = [string]$vmObject.Id }) (Get-Secret 'wrong')
$asks = @($script:said | Where-Object { $_ -like 'ask*' })
Assert-True ($result.Next -eq 'done' -and $asks.Count -eq 1 -and $asks[0] -match 'installation failed.*delete') 'a wrong password is asked for again, and the page says what to do with a Windows that failed'
Assert-True ($script:slept -ge 600 -and $script:refused * 600 / $script:slept -lt 10) "without locking the account ($($script:refused) tries in $($script:slept) s)"
# Windows never answers. The VM stays on with what it shows, and the page names the way out.
function Wait-PreparePower { Stop-Cvm 'state_timeout' 'Too late.' }
Reset-Pc; $script:history = @(); $vmObject.Notes = $script:PrepareMark; $vmObject.State = 'Running'
$result = Step 'pair' (Step 'chosen' @{ Id = [string]$vmObject.Id }) (Get-Secret 'right')
Assert-True ($result.Next -eq 'failed' -and $result.Text -match 'Too late.*installation failed.*delete its folder' -and $vmObject.State -eq 'Running') "a setup that does not end says what to do ($($result.Text))"
}
Reset-Pc
${function:Get-PrepareImage} = $realImage; ${function:Get-PrepareProblem} = $realProblem; ${function:Set-VM} = $realSet; ${function:Get-VMNetworkAdapter} = $realAdapter

# The settings of a new VM, written into a stand-in for the registry of Windows.
# Its two queues of app updates hold keys that can be listed, read, denied and removed.
$requests = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe'
$dispatched = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator\UScheduler'
$env:SystemRoot = 'C:\Windows'
$usual = 'C:\WINDOWS\system32\UsoClient.exe'
function Quiet([hashtable] $Queues = @{}, [string[]] $Denied = @(), [string] $Refuse = '', [string] $Forget = '', [switch] $Browser) {
    $script:queues = $Queues; $script:denied = $Denied; $script:refuse = $Refuse; $script:forget = $Forget
    $script:written = [ordered]@{}; $script:removed = @(); $script:kept = @{}
    function Open-Key([string] $Path) {
        if ($Path -in $script:denied) { throw [Security.SecurityException]::new('Requested registry access is not allowed.') }
        if (-not $script:queues.ContainsKey($Path)) { throw [Management.Automation.ItemNotFoundException]::new("Cannot find path '$Path'.") }
        $key = [pscustomobject]@{ PSPath = $Path; PSChildName = $Path.Substring($Path.LastIndexOf('\') + 1); Values = $script:queues[$Path] }
        $key | Add-Member ScriptMethod GetValue { param($Name) $this.Values[$Name] }
        $key | Add-Member ScriptMethod GetSubKeyNames { $top = $this.PSPath + '\'; $script:queues.Keys | Where-Object { $_.StartsWith($top) } | ForEach-Object { $_.Substring($top.Length) } | Sort-Object }
        return $key
    }
    function Get-Item { param($LiteralPath) Open-Key $LiteralPath }
    function Get-ChildItem { param($Path, $LiteralPath, $ErrorAction) $at = "$Path$LiteralPath"; if ($script:queues.ContainsKey($at)) { foreach ($name in (Open-Key $at).GetSubKeyNames()) { Open-Key "$at\$name" } } }
    function Remove-Item {
        param([Parameter(ValueFromPipeline)] $InputObject, $Path, $LiteralPath, [switch] $Recurse, [switch] $Force)
        process {
            $at = if ($InputObject) { $InputObject.PSPath } else { $LiteralPath }
            if (-not $at) { return }
            $null = Open-Key $at
            foreach ($one in @($script:queues.Keys | Where-Object { $_ -eq $at -or $_.StartsWith("$at\") })) { $script:queues.Remove($one) }
        }
    }
    function Get-ItemProperty { param($Path, $LiteralPath, $Name, $ErrorAction) $true }
    function Get-ItemPropertyValue { param($LiteralPath, $Name) $script:kept["$LiteralPath|$Name"] }
    function Test-Path { param($Path, $LiteralPath) $Browser -and $Path -like '*\Edge\Application' }
    function New-Item { param($Path, [switch] $Force) $script:written["$Path"] = 'key' }
    function New-ItemProperty { param($LiteralPath, $Name, $Value, $PropertyType, [switch] $Force) if ($Name -eq $script:refuse) { throw 'Attempted to perform an unauthorized operation.' }; $script:written["$LiteralPath|$Name"] = "$PropertyType $Value"; if ($Name -ne $script:forget) { $script:kept["$LiteralPath|$Name"] = $Value } }
    function Set-ItemProperty { param($Path, $Name, $Value, $Type) $script:written["$Path|$Name"] = "$Type $Value" }
    function Remove-ItemProperty { param($Path, $Name, $ErrorAction) $script:removed += $Name }
    function Get-Process { param($Name, $ErrorAction) }
    function Stop-Process { param([Parameter(ValueFromPipeline)] $InputObject, [switch] $Force) }
    function Get-ScheduledTask { param($TaskName, $ErrorAction) 'MicrosoftEdgeUpdateTaskMachineCore{1}', 'MicrosoftEdgeUpdateTaskMachineUA{2}', 'Other' | Where-Object { $_ -like $TaskName } }
    function Disable-ScheduledTask { param([Parameter(ValueFromPipeline)] $InputObject) process { $script:written["task $InputObject"] = 'off' } }
    function Get-Service { param($Name, $ErrorAction) $Name }
    function Set-Service { param($Name, $StartupType, $ErrorAction) $script:written["service $Name"] = "$StartupType" }
    function Set-LocalUser { param($Name, $PasswordNeverExpires) $script:written["password of $Name"] = "$PasswordNeverExpires" }
    & $script:PrepareQuiet $script:PrepareSettings
}
function Left([string] $Queue) { @($script:queues.Keys | Where-Object { $_.StartsWith("$Queue\") } | ForEach-Object { $_.Substring($Queue.Length + 1) } | Sort-Object) -join ',' }

# Windows had handed the update of Edge over before the first sign-in was prepared.
# The first queue was empty by then, and Edge, Teams and Outlook came 12 minutes later.
$null = Quiet @{ $requests = @{}; $dispatched = @{}; "$dispatched\EdgeUpdate" = @{ cmdLine = $usual; startArg = 'StartWork' } }
Assert-True ((Left $dispatched) -eq '') "an update that Windows already handed over is taken back ($(Left $dispatched))"

$refusals = @(Quiet @{} -Refuse 'TaskbarAl')
$values = $script:written; $gone = $script:removed
try { $null = Quiet @{} -Refuse 'NoAutoUpdate' } catch { $script:ended = $_.Exception.Message }
$lines = @($script:PrepareSettings -split '\r?\n')
Assert-True (@($lines | Where-Object { $_ -notmatch '^HK(LM|CU):\\[^|]+\|[^|]+\|[^|]*$' }).Count -eq 0 -and @($lines | ForEach-Object { $_.Substring(0, $_.LastIndexOf('|')) } | Sort-Object -Unique).Count -eq $lines.Count) 'every setting has a key, a name and a value, and stands there once'
$at = { param($Name) @($values.Keys | Where-Object { $_ -like "*|$Name" } | ForEach-Object { $values[$_] }) -join ',' }
$seen = @('NoAutoUpdate', 'AutoDownload', 'SearchboxTaskbarMode', 'WallPaper', 'Background', 'ScreenSaveActive', 'Favorites', 'TaskbarAl' | ForEach-Object { "$_=$(& $at $_)" }) -join '; '
Assert-True ($seen -ceq 'NoAutoUpdate=DWord 1; AutoDownload=DWord 2; SearchboxTaskbarMode=DWord 1; WallPaper=String ; Background=String 0 0 0; ScreenSaveActive=String 0; Favorites=Binary 255; TaskbarAl=' -and $values.Contains('HKLM:\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff') -and $gone -contains 'OneDriveSetup') "updates off, black, no pins, and one refused setting stops nothing ($seen)"
$tasks = @($values.Keys | Where-Object { $_ -like 'task *' }) -join ','
Assert-True ($tasks -ceq 'task MicrosoftEdgeUpdateTaskMachineCore{1},task MicrosoftEdgeUpdateTaskMachineUA{2}' -and $values['service edgeupdate'] -ceq 'Manual') "the updater of Edge does not start by itself ($tasks)"
Assert-True ($script:ended -match 'automatic updates.*unauthorized') 'a VM that keeps its updates is not finished'
try { $null = Quiet @{} -Forget 'NoAutoUpdate'; $ended = '' } catch { $ended = $_.Exception.Message }
Assert-True ($ended -match 'automatic updates.*did not keep') 'neither is one where Windows only seemed to accept it'
Assert-True (($refusals -join ',') -ceq 'TaskbarAl' -and (@(Quiet @{} -Forget 'NoLockScreen') -join ',') -ceq 'NoLockScreen' -and @(Quiet @{}).Count -eq 0) "what Windows refused is named, and only that ($($refusals -join ','))"
Assert-True ($values["password of $env:USERNAME"] -eq 'True') 'the password does not expire'
$seen = @('ConfigureStartPins', 'ConfigureStartPinsJSON', 'HideRecommendedSection', 'DisableTelemetryOptInChangeNotification', 'SettingsPageVisibility' | ForEach-Object { "$_=$(& $at $_)" }) -join '; '
Assert-True ($seen -ceq 'ConfigureStartPins=DWord 1; ConfigureStartPinsJSON=String {"pinnedList":[]}; HideRecommendedSection=DWord 1; DisableTelemetryOptInChangeNotification=DWord 1; SettingsPageVisibility=String hide:home') "Start, Settings and the notes of Windows advertise nothing ($seen)"
# The file with which Edge begins. A PC without Edge stays as it is.
$program86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)'); $box = Join-Path $FixtureRoot 'programs';
[Environment]::SetEnvironmentVariable('ProgramFiles(x86)', $box); $null = Quiet @{} -Browser; [Environment]::SetEnvironmentVariable('ProgramFiles(x86)', $program86)
$first = [IO.Directory]::GetFiles($FixtureRoot, '*initial_preferences', 'AllDirectories')
Assert-True ($first.Count -eq 1 -and ([IO.File]::ReadAllText($first[0]) | ConvertFrom-Json).session.startup_urls -ceq 'about:blank') "Edge begins with an empty page ($($first.Count))"

# The two lists of app updates. Only what Windows starts itself and only these eight go.
$eight = 'CrossDeviceUpdate', 'DevHomeUpdate', 'EdgeUpdate', 'IA', 'LXP', 'OutlookUpdate', 'TFLUpdate', 'MS_AutoSuperRes'
function Full { $all = @{ $requests = @{}; $dispatched = @{} }; foreach ($name in $eight) { $all["$requests\$name"] = @{}; $all["$dispatched\$name"] = @{ cmdLine = $usual } }; $all["$requests\New*One"] = @{}; $all }
$answer = @(Quiet (Full))
Assert-True ((Left $requests) -eq '' -and (Left $dispatched) -eq '' -and $script:queues.ContainsKey($requests) -and $script:queues.ContainsKey($dispatched) -and -not $answer.Count) "both lists are emptied and stay ($(Left $requests) $(Left $dispatched))"
$answer = @(Quiet $script:queues); Assert-True (-not $answer.Count -and $script:queues.Count -eq 2) 'a second run finds nothing to do'
$mixed = Full
$mixed["$dispatched\Schedule Scan"] = @{ cmdLine = $usual }; $mixed["$dispatched\EdgeUpdate2"] = @{ cmdLine = $usual }; $mixed["$dispatched\Schedule Scan\Part"] = @{}
$mixed["$dispatched\IA"] = @{ cmdLine = 'C:\Windows\System32\other.exe' }; $mixed["$dispatched\LXP"] = @{}; $mixed["$dispatched\TFLUpdate"] = @{ cmdLine = "$usual StartWork" }
$answer = @(Quiet $mixed -Denied "$dispatched\DevHomeUpdate")
Assert-True ((Left $dispatched) -ceq 'DevHomeUpdate,EdgeUpdate2,IA,LXP,Schedule Scan,Schedule Scan\Part,TFLUpdate') "other jobs, other programs and jobs without a program stay ($(Left $dispatched))"
Assert-True (($answer -join ',') -ceq 'the app update DevHomeUpdate' -and (Left $requests) -eq '') "one job that cannot be read is named and stops no other ($($answer -join ','))"
$answer = @(Quiet (Full) -Denied $requests)
Assert-True (($answer -join ',') -ceq 'the list UScheduler_Oobe' -and (Left $dispatched) -eq '') 'a list that Windows denies is named, and the other one is still emptied'
$answer = @(Quiet (Full) -Denied $dispatched); Assert-True (($answer -join ',') -ceq 'the list UScheduler' -and (Left $requests) -eq '') 'the same for the shared list'
Assert-True (@(Quiet @{}).Count -eq 0) 'a Windows without these lists has nothing to name' 

# The rules for a name, an account and a computer, the same for page and step.
$rules = [WindowsToVm.NewMachine]
$taken = [string[]]@('WORK-VM')
foreach ($name in 'Test bench', 'WORK-VM-2', 'VM ąż', 'a.b_c') { Assert-True ($rules::Name($name, $taken) -eq '') "the VM name $name is accepted" }
foreach ($name in '', 'work-vm', 'a/b', 'a[1]', 'a`b', '-a', 'a.', 'CON', 'com1.x', 'a"b', ('x' * 65)) { Assert-True ($rules::Name($name, $taken) -ne '') "the VM name '$name' is refused" }
foreach ($name in 'Agent', 'Tester', 'a.b-c_d') { Assert-True ($rules::Account($name) -eq '' -and $rules::NewAccount($name) -eq '') "the account $name is accepted" }
foreach ($name in 'Default', 'public', 'DefaultUser0', 'CON', 'nul.txt', 'com1', 'Lpt9.a.b', 'ends.') { Assert-True ($rules::Account($name) -eq '' -and $rules::NewAccount($name) -ne '') "a new account cannot be $name, and an existing one may have any name that Windows has" }
foreach ($name in '', 'PC\me', 'me@example.com', 'a:b', '...', 'Test User', ('x' * 21)) { Assert-True ($rules::Account($name) -ne '' -and $rules::NewAccount($name) -ne '') "the account '$name' is refused" }
Assert-True ($rules::Account('Administrator') -eq '' -and $rules::NewAccount('administrator') -ne '') 'an existing administrator can connect, and a new account cannot take that name'
$names = @(foreach ($pair in @('WORK-VM-2','Agent'), @('Build Lab 02','Test_8'), @('agent','Agent'), @('123','x'), @('ąż','x'), @('A very long name for a VM','x'), @('fourteen chars-x','x'), @('123','test-vm'), @('Test.VM','TEST-VM'), @('work vm','Work-VM')) { $rules::Computer($pair[0], $pair[1]) }) -join ','
Assert-True ($names -ceq 'WORK-VM-2,BUILD-LAB-02,TEST-VM,TEST-VM,TEST-VM,A-VERY-LONG-NAM,FOURTEEN-CHARS,WORK-VM,WORK-VM,TEST-VM') "the computer has a name that Windows allows and never that of the account ($names)"
foreach ($name in 'LAB-WIN-02', 'a', '1a', 'x--y', ('a' * 15)) { Assert-True ($rules::ComputerName($name, 'Test_8') -eq '') "the computer name $name is accepted" }
foreach ($name in '', '-a', 'a-', '123', 'a b', 'a_b', 'a.b', 'ż', "a`n", ('a' * 16)) { Assert-True ($rules::ComputerName($name, 'Test_8') -ne '') "the computer name '$name' is refused" }
Assert-True ($rules::ComputerName('aGENT', 'Agent') -match 'different names') 'a typed computer name that is also the account is refused and not replaced'
Assert-True ($rules::Secret(0) -ne '' -and $rules::Secret(1) -eq '' -and $rules::Secret(127) -eq '' -and $rules::Secret(128) -ne '') 'a password has 1 to 127 characters'
foreach ($path in '', 'VMs', '\\server\share', 'D:', 'D:\a<b', 'D:\CON\x', ('D:\' + 'x' * 160)) { Assert-True ($rules::Folder($path, 'A') -ne '') "the folder '$(if ($path.Length -gt 20) { 'too long' } else { $path })' is refused" }

foreach ($one in @(2,4,8), @(2,4,4), @(10,10,10), @(4,6,10)) { Assert-True ($rules::Memory($one[0], $one[1], $one[2]) -eq '') "memory $one is accepted" }
foreach ($one in @(2,2,2), @(2,2,8), @(4,2,8), @(2,8,4), @(2,5,8), @(0,4,8), @(2,4,12)) { Assert-True ($rules::Memory($one[0], $one[1], $one[2]) -ne '') "memory $one is refused" }
Assert-True ("$($rules::Cores(2)) $($rules::Cores(4)) $($rules::Cores(20))" -eq '2 4 4' -and $rules::Processors(2, 2) -eq '' -and $rules::Processors(20, 20) -eq '' -and $rules::Processors(1, 20) -ne '' -and $rules::Processors(21, 20) -ne '') 'a VM gets four cores, or what the PC has, and never fewer than two'
Assert-True ($rules::Fits(5GB, 4) -eq '' -and $rules::Fits(5GB - 1, 4) -match '4\.9 GB of free memory.*needs 5 GB' -and $rules::Fits(3GB, 2) -eq '' -and $rules::Gigabytes(16GB) -ceq '16 GB') 'the PC keeps one GB for itself when the VM starts'

# The editions stand in the Windows file. Pro is taken, also when it is not the first.
function New-Wim([string] $Text, [string] $Start = 'MSWIM') {
    $path = Join-Path $FixtureRoot 'fixture.wim'
    $data = [byte[]](0xFF,0xFE) + [Text.Encoding]::Unicode.GetBytes($Text)
    $head = [byte[]]::new(300)
    [Text.Encoding]::ASCII.GetBytes($Start).CopyTo($head, 0)
    [BitConverter]::GetBytes([long]$data.Length -bor (2L -shl 56)).CopyTo($head, 72); [BitConverter]::GetBytes([long]300).CopyTo($head, 80)
    [IO.File]::WriteAllBytes($path, $head + $data)
    return $path
}
function Edition($Index, $Id, $Name, $Arch = 9, $Kind = 'Client', $Build = 26300) { "<IMAGE INDEX=""$Index""><NAME>$Name</NAME><WINDOWS><ARCH>$Arch</ARCH><EDITIONID>$Id</EDITIONID><INSTALLATIONTYPE>$Kind</INSTALLATIONTYPE><VERSION><MAJOR>10</MAJOR><BUILD>$Build</BUILD></VERSION></WINDOWS><TOTALBYTES>1000</TOTALBYTES><HARDLINKBYTES>300</HARDLINKBYTES></IMAGE>" }
$image = Get-PrepareImage (New-Wim "<WIM><TOTALBYTES>1</TOTALBYTES>$(Edition 1 Core 'Windows 11 Home')$(Edition 2 Education 'Windows 11 Education')$(Edition 3 Professional 'Windows 11 Pro ARM' 12)$(Edition 4 Professional 'Windows 11 Pro')</WIM>")
Assert-True ($image.Index -eq 4 -and $image.Name -ceq 'Windows 11 Pro' -and $image.Size -eq 700) 'Pro for a 64-bit PC is found in the list of editions, with the size that it needs on the disk'
Assert-True ((Get-PrepareImage (New-Wim "<WIM>$(Edition 1 CoreSingleLanguage 'Windows 11 Home SL')</WIM>")).Index -eq 1) 'without Pro the edition that is there is taken'
Assert-True ($null -eq (Get-PrepareImage (New-Wim "<WIM>$(Edition 1 WindowsPE PE 9 WindowsPE)$(Edition 2 Professional Ten 9 Client 19045)<IMAGE INDEX=""3""/></WIM>"))) 'Windows 10, a setup image and an entry without facts are not Windows 11'
Assert-True ($null -eq (Get-PrepareImage (New-Wim '<WIM/>' 'OTHER'))) 'another file has no editions'
Reset-Pc
function Get-VM { throw 'Hyper-V said no' }
Assert-True ((Step).Next -eq 'failed' -and (Step).Text -match 'Hyper-V said no') 'an unexpected Windows error is shown, not hidden'

# The answers for Windows setup.
$answers = New-PrepareAnswers (Get-Secret 'a<b&"c') 'pl-PL' '0415:00010415' 'Central European Standard Time' 'TEST-VM'
$value = $answers.SelectSingleNode("//*[local-name()='AutoLogon']//*[local-name()='Value']").InnerText
Assert-True ([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($value)) -ceq 'a<b&"cPassword' -and $answers.OuterXml -notmatch 'a&lt;b') 'the password is stored in the form that Windows expects'
$computer = $answers.SelectSingleNode("//*[local-name()='ComputerName']").InnerText
Assert-True ($computer -match '^[A-Z][A-Z-]{1,14}$' -and $computer -ne 'Agent') "Windows can tell the computer from the account ($computer)"
Assert-True ($answers.OuterXml -match '<UserLocale>pl-PL</UserLocale>' -and $answers.OuterXml -match '<TimeZone>Central European Standard Time</TimeZone>' -and $answers.SelectNodes("//*[local-name()='Name' and text()='tester']").Count -eq 1) 'the VM gets the language, clock and account of this PC'

# What runs before the first profile.
$runs = @($answers.SelectNodes("//*[local-name()='settings' and @pass='specialize']//*[local-name()='RunSynchronousCommand']") | ForEach-Object { @{ Order = $_.SelectSingleNode("*[local-name()='Order']").InnerText; Path = $_.SelectSingleNode("*[local-name()='Path']").InnerText; Action = $_.GetAttribute('action', 'http://schemas.microsoft.com/WMIConfig/2002/State') } })
$longest = ($runs | ForEach-Object { $_.Path.Length } | Measure-Object -Maximum).Maximum
Assert-True ($runs.Count -gt 10 -and $longest -le 259 -and ($runs.Order -join ',') -eq ((1..$runs.Count) -join ',') -and @($runs | Where-Object { $_.Action -cne 'add' }).Count -eq 0) "the commands stand in order, and Windows takes each one ($($runs.Count) commands, up to $longest characters)"
$computerWide = @($lines | Where-Object { $_ -like 'HKLM:*' })
Assert-True (@($computerWide | Where-Object { $key, $name, $value = $_.Split('|'); -not @($runs | Where-Object { $_.Path -ceq "cmd.exe /c reg.exe add ""$($key.Replace('HKLM:', 'HKLM'))"" /v $name /t $(if ($value -match '^\d+$') { 'REG_DWORD' } else { 'REG_SZ' }) /d ""$($value.Replace('"', '\"'))"" /f & exit /b 0" }).Count }).Count -eq 0 -and $computerWide.Count -eq $runs.Count - 1 -and $runs[0].Path -match 'NoAutoUpdate') 'every setting for the whole computer is there before the first profile, updates first'
Assert-True ($runs[-1].Path -match [regex]::Escape("'$requests'") -and $runs[-1].Path -notmatch 'CurrentVersion') 'the last one empties the first list of app updates and leaves the shared one alone'
