# Linux PowerShell contract tests. No Hyper-V module, Windows credentials,
# network connection, running VM or desktop may be used here.
[CmdletBinding()]
param([Parameter(Mandatory)][string] $Scratch)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Core' -or -not $IsLinux) {
    throw 'Run this harness with pwsh on Linux.'
}
$root = Join-Path (Resolve-Path -LiteralPath $Scratch).Path ([guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($root)
. "$PSScriptRoot/../src/State.ps1"
. "$PSScriptRoot/../src/HyperV.ps1"
. "$PSScriptRoot/../src/Guest.ps1"
. "$PSScriptRoot/../src/Lifecycle.ps1"
. "$PSScriptRoot/../src/Exchange.ps1"
. "$PSScriptRoot/../src/Desktop.ps1"
. "$PSScriptRoot/../src/Helper.ps1"
. "$PSScriptRoot/../src/Free.ps1"
. "$PSScriptRoot/../src/Controller.ps1"
Add-Type @'
namespace WindowsToVm {
    public static class Release { public const string Version = "1.0.0"; }
    public static class CredentialBox {
        public static string Seal(System.Security.SecureString value) { return "fixture-only"; }
        public static System.Security.SecureString Open(string value) { return new System.Security.SecureString(); }
    }
}
'@
Add-Type -Path "$PSScriptRoot/../windows/Settings.cs", "$PSScriptRoot/../windows/HostMemory.cs", "$PSScriptRoot/../windows/NewMachine.cs"

$ownerA = [guid]::NewGuid().ToString()
$ownerB = [guid]::NewGuid().ToString()
$vmObject = [pscustomobject]@{
    Id = [guid]::NewGuid()
    Name = 'Lab VM'
    Path = 'TestVolume'
    State = 'Off'
    Uptime = [TimeSpan]::FromMinutes(3)
    Generation = 2
    Heartbeat = 'OkApplicationsHealthy'
    AutomaticCheckpointsEnabled = $false
    CheckpointType = 'Production'
}
$checkpoint = [pscustomobject]@{
    Id = [guid]::NewGuid()
    Name = 'Agent'
    State = 'Off'
    VMId = $vmObject.Id
    CreationTime = [datetime]'2026-12-12 14:20'
}
$script:registered = @($vmObject)
$script:history = @($checkpoint)
$script:branch = $checkpoint
$script:nesting = $true
$script:fault = ''
$script:effects = [Collections.Generic.List[string]]::new()
$script:passed = 0
$exchange = Join-Path $root 'exchange'
$env:LOCALAPPDATA = Join-Path $root 'fake-guest'
$null = [IO.Directory]::CreateDirectory($exchange)

function Assert-True([bool] $Value, [string] $Description) {
    if (-not $Value) { throw "FAIL $Description" }
    $script:passed++
    Write-Output "ok $Description"
}
function Assert-Refused([string] $Code, [scriptblock] $Call) {
    $observed = ''
    try { $null = & $Call } catch {
        if (-not $_.Exception.Data.Contains('CvmCode')) { throw }
        $observed = $_.Exception.Data['CvmCode']
    }
    Assert-True ($Code -eq $observed) "expected $Code, observed $observed"
}

# What the user reads when something is refused.
function Get-Refusal([scriptblock] $Call) { try { $null = & $Call; '' } catch { $_.Exception.Message } }

function Get-VM { param($Name, $Id, $ErrorAction) $script:registered }
function Get-Module { param([switch] $ListAvailable,$Name) @{Path = "$PSHOME\Modules\Hyper-V\fixture"; Version = 1} }
function Import-Module { param($Name, $ErrorAction) if ($Name -ne "$PSHOME\Modules\Hyper-V\fixture") { throw 'Unexpected module' } }
function Invoke-CvmDesktop {
    param($Session, $Binding, $Action, $Leaf, $Hash)
    if ($Session -ne 'isolated session') { throw 'Unverified desktop session' }
    if ($script:fault -eq 'locked') { return 'unavailable' }
    if ($Action -eq 'desktop-check') { return 'explorer' }
    $value = if ($script:fault -eq 'failed') { 7 } else { 0 }
    Add-Member -InputObject $value -NotePropertyName PSComputerName -NotePropertyValue 'fixture-name' -PassThru
}
$wslPoint = [pscustomobject]@{Id=[guid]::NewGuid(); VMId=$checkpoint.VMId; State='Off'; Name='Agent-WSL'; CreationTime=[datetime]'2026-12-14 10:42'}
$script:wslParent = $checkpoint
function Get-VMSnapshot {
    param($VM, $ParentOf)
    if (-not $ParentOf) { return $script:history }
    if ($ParentOf.Id -eq $wslPoint.Id) { return $script:wslParent }
    # Every other checkpoint stands at the top.
    if ($ParentOf.PSObject.Properties['VMId']) { return }
    return $script:branch
}
function Get-VMProcessor { param($VM) @{ExposeVirtualizationExtensions = $script:nesting} }
function Get-VMHardDiskDrive { param($VM) @{Path = 'fixture.avhdx'} }
function Get-VMNetworkAdapter { param($VM) @{SwitchName = 'Lab'} }
function Get-VMDvdDrive { param($VM) }
function Get-VMFirmware { param($VM) @{SecureBoot = 'On'} }
function Get-VMSecurity { param($VM) @{TpmEnabled = $true} }
function Start-VM {
    param($VM, $Confirm)
    $script:effects.Add('start')
    $VM.State = 'Running'
    if ($script:fault -eq 'boot-parent-lag') { $script:branch = $null }
}
function Stop-VM {
    param($VM, [switch] $TurnOff, $Confirm)
    if ($TurnOff) { $script:effects.Add('stop') } else { $script:effects.Add('shutdown') }
    $VM.State = 'Off'
}
function Restore-VMSnapshot {
    param($VMSnapshot, $Confirm)
    if ($VMSnapshot.Id -notin @($script:history | ForEach-Object Id)) { throw 'Wrong restore target' }
    if ($script:fault -notin @('branch','delay-restore')) { $script:branch = $VMSnapshot }
    $script:effects.Add('restore')
    if ($script:fault -eq 'restore') { Stop-Cvm 'lost_reply' 'Simulated interruption' }
}
function Read-CvmCredential {
    param($User)
    $secret = [securestring]::new()
    $secret.AppendChar([char]65)
    [pscredential]::new($User, $secret)
}
function Remove-VMSavedState { param($VM) $script:effects.Add('drop-saved'); $VM.State = 'Off' }
# cmd.exe /d /s /c "chcp 65001>nul & COMMAND"
$fixtureShell = Join-Path $root 'fixture-shell'
[IO.File]::WriteAllText($fixtureShell, "#!/bin/bash`n[[ `$1 == /d && `$2 == /s && `$3 == /c && `$4 == 'chcp 65001>nul & '* ]] || exit 99`neval `"`${4#*& }`"`n")
chmod 700 $fixtureShell
$script:sessionFor = $vmObject.Id
$script:refusals = 0; $script:tries = 0; $script:drops = 0; $script:settled = ''
function New-PSSession {
    param($VMId, $Credential, $ErrorAction)
    if ($VMId -ne $script:sessionFor) { throw 'Wrong guest selected' }
    if ($script:fault -eq 'direct') { throw 'Simulated transport failure' }
    if ($script:drops -gt 0) { $script:drops--; throw 'A remote session might have ended.' }
    if ($script:refusals -gt 0) { $script:refusals--; $script:tries++; throw 'The credential is invalid.' }
    'isolated session'
}
function Remove-PSSession { param($Session) $script:effects.Add('disconnect') }
function Connect-CvmGuest($Id, $Credential, $Seconds) { $script:patience = $Seconds; New-PSSession -VMId $Id -Credential $Credential }
# helper.ps1 tests the real one. It needs a live connection.
$timed = ${function:Invoke-CvmTimed}
function Invoke-CvmTimed($Session, $Script, $Arguments, $Seconds) {
    if ($Script -eq $script:GuestSettle) { $script:settled += "first=$($Arguments[0]) resumed=$($Arguments[1]);"; if ($script:fault -eq 'settle') { throw 'Simulated failure' }; return }
    Invoke-Command -Session $Session -ScriptBlock $Script -ArgumentList $Arguments }
function Invoke-Command {
    param($Session, $ScriptBlock, $ErrorAction, $ArgumentList)
    if ($Session -eq 'isolated session' -and $ScriptBlock -eq $script:GuestShutdown) {
        $script:effects.Add('shutdown')
        if ($script:fault -eq 'shutdown-refused') { return 1 }
        $vmObject.State = 'Off'
        if ($script:fault -eq 'shutdown-disconnected') { throw 'Closed at shutdown' }
        return 0
    }
    if ($Session -eq 'isolated session' -and $ScriptBlock -eq $script:GuestFile) {
        # Use a real short-lived Linux child to test process lifetime, text
        # and the exit code. The fixture shell below reads the same line.
        function Join-Path($Path, $ChildPath) {
            if ($Path -eq $PSHOME -and $ChildPath -eq 'powershell.exe') {
                $script:effects.Add('exec')
                return (Get-Process -Id $PID).Path
            }
            if ($ChildPath -eq 'cmd.exe') { return $fixtureShell }
            Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath
        }
        if ($script:fault -eq 'lost' -and $ArgumentList[2] -eq 'exec') { return 'unknown' }
        if ($script:fault -eq 'broken' -and $ArgumentList[2] -eq 'exec') { throw [InvalidOperationException]::new('Outside', [IO.IOException]::new("The pipe`r`n  has ended.")) }
        if ($script:fault -in @('timeout','cancelled') -and $ArgumentList[2] -eq 'exec') {
            return [pscustomobject]@{ State = $script:fault; Code = 1; Output = 'half way'; Truncated = $false; File = 'check.ps1.9.txt' }
        }
        & $ScriptBlock @ArgumentList
        return
    }
    if ($Session -eq 'isolated session' -and $ScriptBlock -eq $script:GuestCancel) {
        $script:effects.Add('cancel')
        if ($script:fault -eq 'unstoppable') { return 'failed' }
        if ($script:fault -eq 'ended') { return 'none' }
        return 'stopped'
    }
    if ($Session -eq 'isolated session' -and $ScriptBlock -eq $script:GuestPart) {
        $part = & $ScriptBlock @ArgumentList
        if ($script:fault -eq 'transfer') { $part[0] = $part[0] -bxor 1 }
        return ,$part
    }
    if ($Session -eq 'isolated session' -and $ScriptBlock -eq $script:GuestArchive) {
        & $ScriptBlock $ArgumentList
        return
    }
    if ($Session -ne 'isolated session' -or $ScriptBlock -ne $script:GuestIdentity) { throw 'Unexpected script' }
    $sidValue = if ($script:fault -eq 'identity') { 'S-1-5-21-9-9-9-9' } else { 'S-1-5-21-1-1-1-1' }
    [pscustomobject]@{
        User = 'tester'; Computer = 'fixture'; Local = $true; Sid = $sidValue
        Administrator = $true; Windows11x64 = $true; ConsoleUserMatches = $true
        AutologonConfigured = $true
    }
}
function Invoke-FileFixture([string] $Action, [string] $Name, [string] $Hash) {
    $request = @{ FileName = $Name; Sha256 = $Hash }
    Invoke-CvmLocked $root { Invoke-CvmOperation $root $Action $ownerA $false $request }
}
function Invoke-Fixture([string] $Action, [switch] $Discard, [string] $Owner = $ownerA) {
    Invoke-CvmLocked $root { Invoke-CvmOperation $root $Action $Owner $Discard.IsPresent }
}

Assert-Refused 'unpaired' { Invoke-Fixture status }
Assert-Refused 'invalid_name' { Find-CvmMachine '*' }
$script:registered = @($vmObject, $vmObject)
Assert-Refused 'ambiguous_vm' { Find-CvmMachine 'Lab VM' }
$script:registered = @($vmObject)
$script:history = @()
Assert-True (Test-CvmChecks (Get-CvmHardwareChecks $vmObject)) 'hardware checks need no saved state and no start'
$script:nesting = $false
Assert-True (-not (Get-CvmHardwareChecks $vmObject).nestedVirtualization) 'missing nesting fails the hardware checks'
$script:nesting = $true
Assert-Refused 'baseline_missing' { Get-CvmCheckpoints $vmObject 'Agent' }
# Another checkpoint is named to nobody and stays.
$other = [pscustomobject]@{Id=[guid]::NewGuid(); VMId=$checkpoint.VMId; State='Off'; Name='Other'; CreationTime=[datetime]'2026-12-20 09:05'}
$script:history = @($other); $script:branch = $other
$said = Get-Refusal { Get-CvmCheckpoints $vmObject 'Agent' }
Assert-True ($said -match '^The VM "Lab VM" has no checkpoint with the name Agent\. Nothing was changed\..*select the VM and use the button "Choose checkpoint".*while Windows in the VM was shut down' -and $said -notmatch 'Other') "a VM without the chosen checkpoint is named, with the way to choose another ($said)"
$script:branch = $checkpoint
# The newest one with the name counts, wherever it stands in the list.
$newer = [pscustomobject]@{Id=[guid]::NewGuid(); VMId=$checkpoint.VMId; State='Off'; Name='Agent'; CreationTime=[datetime]'2026-12-20 09:05'}
$script:branch = $newer
foreach ($order in @($checkpoint,$newer), @($newer,$checkpoint)) { $script:history = $order; Assert-True ((Get-CvmCheckpoints $vmObject 'Agent').Baseline.Id -eq $newer.Id) 'the newest checkpoint with the chosen name counts' }
$newer.State = 'Running'
Assert-Refused 'invalid_baseline' { Get-CvmCheckpoints $vmObject 'Agent' }
$script:branch = $other; $script:history = @($checkpoint,$other)
Assert-True ((Get-CvmCheckpoints $vmObject 'Other').Baseline.Id -eq $other.Id) 'a checkpoint with any other name can be the chosen one'
Assert-Refused 'wrong_branch' { Get-CvmCheckpoints $vmObject 'Agent' }
$script:branch = $checkpoint
$checkpoint.Name = 'agent'; $script:history = @($checkpoint)
Assert-Refused 'baseline_missing' { Get-CvmCheckpoints $vmObject 'Agent' }
$checkpoint.Name = 'Agent'
$script:history = @($checkpoint)
$checkpoint.State = 'Saved'
Assert-Refused 'invalid_baseline' { Get-CvmCheckpoints $vmObject 'Agent' }
$checkpoint.State = 'Off'
$script:branch = $null
Assert-Refused 'wrong_branch' { Get-CvmCheckpoints $vmObject 'Agent' }
$script:branch = $checkpoint
Assert-True ($script:effects.Count -eq 0) 'denials never invoke power or guest operations'
# Match the executable's hosted runspace and parameter binding, including
# the gap between loading the embedded resources and invoking the command.
$source = foreach ($part in 'State','HyperV','Guest','Lifecycle','Exchange','Desktop','Helper','Free','Controller') {
    [IO.File]::ReadAllText("$PSScriptRoot/../src/$part.ps1")
}
$doubles = foreach ($functionName in 'Get-Module','Import-Module','Get-VM','Get-VMSnapshot','Get-VMProcessor',
    'Get-VMHardDiskDrive','Get-VMNetworkAdapter','Get-VMDvdDrive','Get-VMFirmware','Get-VMSecurity') {
    $definition = (Get-Command -CommandType Function -Name $functionName).Definition
    "function $functionName { $definition }"
}
$engine = [PowerShell]::Create()
try {
    $engine.Runspace.SessionStateProxy.SetVariable('registered',$script:registered)
    $engine.Runspace.SessionStateProxy.SetVariable('history',$script:history)
    $engine.Runspace.SessionStateProxy.SetVariable('wslPoint',$wslPoint)
    $engine.Runspace.SessionStateProxy.SetVariable('branch',$script:branch)
    $engine.Runspace.SessionStateProxy.SetVariable('nesting',$true)
    $null = $engine.AddScript((($source + $doubles) -join "`n")).AddStatement().AddCommand('Invoke-CvmController')
    $null = $engine.AddParameters(@{Root=$root;Action='status';Owner='';Discard=$false;Sha256='';FileName=''})
    $response = $engine.Invoke()
    Assert-True ($response.Count -eq 1 -and ($response[0] | ConvertFrom-Json).code -eq 'unpaired') 'the embedded scripts answer in a fresh hosted runspace'
} finally {
    $engine.Dispose()
}
$serviceRoot = Join-Path $root 'service'
$null = [IO.Directory]::CreateDirectory($serviceRoot)
function New-Fixture([string] $Where) {
    $vmObject.State = 'Running'
    $binding = New-CvmBinding 'Lab VM' 'tester' $exchange (Read-CvmCredential 'tester') (Get-CvmCandidate 'Lab VM' 'Agent' 'Agent-WSL')
    Save-CvmBinding $Where $binding -Create
    $vmObject.State = 'Off'
}
# The list shows every VM of the PC and what each connected one is doing.
$inventory = Join-Path $root 'inventory'
$known = Join-Path $inventory $vmObject.Id.ToString('N')
$null = [IO.Directory]::CreateDirectory($known); $null = [IO.Directory]::CreateDirectory((Join-Path $inventory ('0' * 32)))
Add-Member -InputObject $vmObject -NotePropertyName MemoryStartup -NotePropertyValue 8GB
$second = $vmObject.PSObject.Copy(); $second.Id = [guid]::NewGuid(); $second.Name = 'Another VM'
# Windows may still report Off through Get-VM after a manual start.
$script:enabled = 3
function Get-CimInstance {
    param($Namespace, $ClassName, $Filter, $ErrorAction)
    if ($ClassName -eq 'Win32_OperatingSystem') { return @{ FreePhysicalMemory = 32MB } }
    if ($Namespace -ne 'root\virtualization\v2' -or $ClassName -ne 'Msvm_ComputerSystem' -or
        $Filter -ne "Name='$($vmObject.Id)'") { throw 'Wrong power query' }
    if ($script:enabled -eq -1) { throw 'Unavailable' }
    if ($script:enabled) { [pscustomobject]@{ EnabledState = $script:enabled; Name = [string]$vmObject.Id } }
}
$plainGetVM = ${function:Get-VM}
function Get-VM { param($Name, $Id, $ErrorAction)
    $found = @($script:registered | Where-Object { (-not $Name -or $_.Name -eq $Name) -and (-not $Id -or $_.Id -eq $Id) })
    if (-not $found.Count) { throw 'Hyper-V was unable to find a virtual machine' }
    $found
}
New-Fixture $known
$script:registered = @($vmObject,$second)
$list = (Get-CvmInventory $inventory $ownerA @()) | ConvertFrom-Json
Assert-True ($list.ok -and $list.result.freeMemoryGB -eq 32 -and ($list.result.machines.vm -join ',') -eq 'Lab VM,Another VM') "the list has the connected VM first, then the others ($(($list | ConvertTo-Json -Depth 5 -Compress)))"
Assert-True ($list.result.machines[0].connected -and $list.result.machines[0].state -eq 'Off' -and -not $list.result.machines[0].reserved -and $list.result.machines[0].memoryGB -eq 8 -and -not $list.result.machines[1].connected -and $list.result.machines[1].id -eq [string]$second.Id) 'with state, memory and use'
$null = Invoke-CvmController -Root $known -Action acquire -Owner $ownerA -Agent 'Codex'
$list = (Get-CvmInventory $inventory $ownerB @($vmObject.Id.ToString('N'))) | ConvertFrom-Json
Assert-True ($list.result.machines[0].reserved -and -not $list.result.machines[0].mine -and $list.result.machines[0].agent -eq 'Codex' -and $list.result.machines[0].inProgress -and -not $list.result.machines[0].PSObject.Properties['run']) 'another session sees who uses a VM, but not its run'
$null = Invoke-CvmController -Root $known -Action release -Owner $ownerA
$script:registered = @($second)
$list = (Get-CvmInventory $inventory $ownerA @()) | ConvertFrom-Json
Assert-True ($list.ok -and $list.result.machines[0].vm -eq 'Lab VM' -and $list.result.machines[0].problemCode -eq 'vm_lookup_failed' -and $list.result.machines.Count -eq 2) 'a deleted VM is named with its problem and does not hide the others'
$script:registered = @($vmObject)
${function:Get-VM} = $plainGetVM
New-Fixture $serviceRoot
$access = Invoke-CvmController -Root $serviceRoot -Action status -Owner $ownerA | ConvertFrom-Json
Assert-True ($access.result.adapterVersion -eq [WindowsToVm.Release]::Version) 'status identifies the responding service build'
Assert-True ($access.result.adapter -eq 'Windows to VM Agent Adapter') 'status names this program'
Assert-True ($access.ok -and -not $access.result.reserved) 'service sees the durable protected enrollment'
$null = Invoke-CvmController -Root $serviceRoot -Action acquire -Owner $ownerA
Invoke-CvmLocked $serviceRoot {
    $snapshot = Invoke-CvmController -Root $serviceRoot -Action status -Owner $ownerB -InProgress $true | ConvertFrom-Json
    Assert-True ($snapshot.ok -and $snapshot.result.reserved -and $snapshot.result.inProgress -and
        -not $snapshot.result.mine -and -not $snapshot.result.PSObject.Properties['run']) 'concurrent status never blocks the journal or reveals another run ID'
    $write = Invoke-CvmController -Root $serviceRoot -Action release -Owner $ownerA | ConvertFrom-Json
    Assert-True ($write.code -eq 'lock_unavailable') 'status during a command confers no write access'
}
$null = Invoke-CvmController -Root $serviceRoot -Action restore -Discard $true -Owner $ownerA
$online = Invoke-CvmController -Root $serviceRoot -Action start -Owner $ownerA | ConvertFrom-Json
Assert-True ($online.ok -and $online.result.phase -eq 'active') 'service starts paired guest after a restore'
Assert-True ($script:settled -ceq 'first=True resumed=False;') "the first start of a run pauses updates ($script:settled)"
Assert-True ($online.result.windowsStarted -match '^\d{4}(-\d\d){2} \d\d(:\d\d){2}$' -and [math]::Abs(([datetime]::Now - [datetime]$online.result.windowsStarted).TotalSeconds - 180) -lt 30) "status says when Windows started ($($online.result.windowsStarted))"
$probe = Invoke-CvmController -Root $serviceRoot -Action desktop-check -Owner $ownerA | ConvertFrom-Json
Assert-True ($probe.ok -and $probe.result.unlocked -and $probe.result.foreground -eq 'explorer') 'probe reports a foreground category without window text'
$script:fault = 'locked'
$probe = Invoke-CvmController -Root $serviceRoot -Action desktop-check -Owner $ownerA | ConvertFrom-Json
Assert-True ($probe.code -eq 'desktop_unavailable' -and $probe.message -match 'has been on since \d{4}-.+ Wait a few seconds') 'probe refuses a locked console and says when Windows started'
$refused = Invoke-CvmController -Root $serviceRoot -Action screenshot -FileName 'safe.png' -Owner $ownerA | ConvertFrom-Json
Assert-True ($refused.code -eq 'desktop_unavailable') 'locked desktop refusal reaches the client'
$script:fault = ''
$shot = Invoke-CvmController -Root $serviceRoot -Action screenshot -FileName 'safe.png' -Owner $ownerA | ConvertFrom-Json
Assert-True ($shot.ok -and $shot.result.exitCode -eq 0) 'desktop refusal leaves the reservation usable'
$script:fault = 'failed'
$json = Invoke-CvmController -Root $serviceRoot -Action desktop -FileName 'test.ps1' -Sha256 ('a' * 64) -Owner $ownerA
$failed = $json | ConvertFrom-Json
Assert-True ($failed.code -eq 'guest_failed' -and $failed.result.exitCode -eq 7 -and
    $json -notmatch 'PSComputerName|fixture-name') 'remote process results expose only numeric exit codes'
$script:fault = ''
$null = Invoke-CvmController -Root $serviceRoot -Action shutdown -Owner $ownerA
$null = Invoke-CvmController -Root $serviceRoot -Action release -Owner $ownerA
$vmObject.State = 'Running'
New-Fixture $root
$beforePower = $script:effects.Count
$script:enabled = 2
Assert-Refused 'vm_in_use' { Invoke-Fixture acquire }
Assert-Refused 'vm_in_use' { Invoke-Fixture acquire -Discard }
$script:enabled = 0
Assert-Refused 'power_unknown' { Invoke-Fixture acquire }
$script:enabled = -1
Assert-Refused 'power_unknown' { Invoke-Fixture acquire }
Assert-True (-not (Invoke-Fixture status).reserved) 'an unconfirmed power state never grants a reservation'
$script:enabled = 3
$null = Invoke-Fixture acquire
$script:enabled = 2
Assert-Refused 'off_required' { Invoke-Fixture restore -Discard }
Assert-True (-not (Invoke-Fixture status).pending -and $script:effects.Count -eq $beforePower) 'a stale Off cannot reset a running guest or leave a pending reset'
$script:enabled = 3
$null = Invoke-Fixture release
$vmObject.State = 'Running'
Assert-Refused 'vm_in_use' { Invoke-Fixture acquire }
$taken = Invoke-Fixture acquire -Discard
Assert-True ($taken.mine -and $taken.phase -eq 'active' -and $vmObject.State -eq 'Running') 'with the consent of the user a VM that is on can be taken over'
Assert-Refused 'off_required' { Invoke-Fixture restore -Discard }
$null = Invoke-Fixture shutdown; Assert-True ($vmObject.State -eq 'Off' -and (Invoke-Fixture restore -Discard).phase -eq 'restored') 'and is shut down and reset as any run'
$null = Invoke-Fixture release; $vmObject.State = 'Saved'
Assert-Refused 'vm_in_use' { Invoke-Fixture acquire }
Assert-True ((Invoke-Fixture acquire -Discard).phase -eq 'reserved' -and $vmObject.State -eq 'Off') 'a saved VM is taken over without starting it'
$null = Invoke-Fixture release; $vmObject.State = 'Running'
$vmObject.State = 'Off'
Assert-Refused 'lock_unavailable' { Invoke-CvmLocked $root { Invoke-Fixture acquire } }
Assert-Refused 'owner_required' { Invoke-Fixture acquire -Owner 'invalid' }
Assert-Refused 'not_reserved' { Invoke-Fixture restore -Discard }
# Replace Agent between runs, preserving the VM and account. This is
# normal maintenance, not a new enrollment. A running lease stays pinned.
$initial = Read-CvmBinding $root
$before = (Get-FileHash (Join-Path $root 'binding.json')).Hash
$checkpoint.Id = [guid]::NewGuid()
$observed = Invoke-Fixture status
Assert-True ($observed.activeCheckpoint -eq 'Agent' -and -not $observed.requiresNewRun -and
    (Get-FileHash (Join-Path $root 'binding.json')).Hash -eq $before) 'idle status follows the named baseline without mutating its record'
$vmObject.State = 'Running'
Assert-Refused 'baseline_changed' { Invoke-Fixture status }
$vmObject.State = 'Off'
$script:nesting = $false
Assert-Refused 'checks_failed' { Invoke-Fixture acquire }
$script:nesting = $true
$null = Invoke-Fixture acquire
$current = Read-CvmBinding $root
Assert-True ($current.BaselineId -eq $checkpoint.Id -and $current.ProtectedPassword -eq $initial.ProtectedPassword -and
    $current.Sid -eq $initial.Sid -and $current.VMId -eq $initial.VMId) 'next reservation uses the new Agent and the same paired guest'
$null = Invoke-Fixture restore -Discard
$script:fault = 'boot-parent-lag'
function Start-Sleep {
    param($Milliseconds)
    if ($script:fault -ne 'boot-parent-lag') { throw 'Unexpected delay' }
    $script:branch = $checkpoint
}
$writes = $script:effects.Count
$null = Invoke-Fixture start
Assert-True ($script:effects.Count -eq $writes + 2 -and $script:effects[$writes] -eq 'start' -and
    $script:effects[-1] -eq 'disconnect') 'parent temporarily absent during boot leads to one start and one verified session'
$script:fault = ''
Remove-Item Function:Start-Sleep
$null = Invoke-Fixture shutdown
$null = Invoke-Fixture release
$script:history = @($checkpoint,$wslPoint)
$null = Invoke-Fixture acquire
Assert-Refused 'busy' { Invoke-Fixture restore-wsl -Owner $ownerB -Discard }
$script:wslParent = $wslPoint
Assert-Refused 'invalid_wsl_checkpoint' { Invoke-Fixture restore-wsl -Discard }
$script:wslParent = $checkpoint
$script:history = @($checkpoint,$wslPoint)
$wslPoint.State = 'Saved'
Assert-Refused 'invalid_wsl_checkpoint' { Invoke-Fixture restore-wsl -Discard }
$wslPoint.State = 'Off'
$wslPoint.Id = [guid]::NewGuid()
Assert-Refused 'invalid_wsl_checkpoint' { Invoke-Fixture restore-wsl -Discard }
$wslPoint.Id = [guid](Read-CvmBinding $root).WslBaselineId
function Start-Sleep {
    param($Milliseconds)
    if ($script:fault -eq 'delay-restore') {
        $script:reads++
        if ($script:reads -eq 1) { $script:branch = $null }
        if ($script:reads -eq 2) { $script:branch = $wslPoint }
    }
}
$script:fault = 'branch'
Assert-Refused 'wrong_branch' { Invoke-Fixture restore-wsl -Discard }
Assert-True ((Invoke-Fixture status).pending -eq 'restore-wsl') 'unconfirmed restore remains pending'
$null = Invoke-Fixture reconcile
$script:fault = 'delay-restore'
$script:reads = 0
$writes = $script:effects.Count
$switched = Invoke-Fixture restore-wsl -Discard
Assert-True ($script:reads -eq 2 -and $script:effects.Count -eq ($writes + 1)) 'delayed parent after restore retries only reads'
Remove-Item Function:Start-Sleep
$script:fault = ''
Assert-True ($switched.wslCheckpoint -and $switched.activeCheckpoint -eq 'Agent-WSL') 'explicit WSL restore changes only the paired branch'
$script:branch = $checkpoint
Assert-Refused 'wrong_branch' { Invoke-Fixture start }
$script:branch = $wslPoint
Assert-True ((Invoke-Fixture restore -Discard).activeCheckpoint -eq 'Agent') 'default restore always returns to original checkpoint'
$null = Invoke-Fixture release
# Only tests with Linux need the second checkpoint. A VM that stands on the lost one waits.
$script:history = @($checkpoint); $script:branch = $wslPoint
Assert-Refused 'wrong_branch' { Invoke-Fixture acquire }
$script:branch = $checkpoint; $script:history = @($checkpoint,$wslPoint)
$null = Invoke-Fixture acquire
$script:history = @($checkpoint)
$writes = $script:effects.Count
$said = Get-Refusal { Invoke-Fixture restore-wsl -Discard }
Assert-True ($said -match '^In the VM "Lab VM", the checkpoint Agent-WSL is missing or was replaced during this run' -and $said -match 'Nothing was changed' -and $script:effects.Count -eq $writes) "a lost Agent-WSL is named before anything happens ($said)"
Assert-Refused 'invalid_wsl_checkpoint' { Invoke-Fixture restore-wsl -Discard }
Assert-True ((Invoke-Fixture restore -Discard).activeCheckpoint -eq 'Agent') 'and tests without Linux go on'
$null = Invoke-Fixture release
$null = Invoke-Fixture acquire
$said = Get-Refusal { Invoke-Fixture restore-wsl -Discard }
Assert-True ($said -match 'no clean state with Linux.*apply Agent, start the VM.*rename the new checkpoint to Agent-WSL') "the next run says how to make it ($said)"
$null = Invoke-Fixture release
# One that the user makes again is used by the next run without another step.
$oldChild = $wslPoint.Id; $wslPoint.Id = [guid]::NewGuid(); $script:history = @($checkpoint,$wslPoint)
$null = Invoke-Fixture acquire
Assert-True ((Read-CvmBinding $root).WslBaselineId -eq [string]$wslPoint.Id -and $wslPoint.Id -ne $oldChild -and (Invoke-Fixture status).wslCheckpoint) 'a new one with the same name counts from the next run on'
$null = Invoke-Fixture release; $script:history = @($checkpoint)
$checkpoint.Id = [guid]::NewGuid()
$beforeRebuild = (Get-FileHash (Join-Path $root 'binding.json')).Hash
$observed = Invoke-Fixture status
Assert-True (-not $observed.wslCheckpoint -and (Get-FileHash (Join-Path $root 'binding.json')).Hash -eq $beforeRebuild) 'a stale WSL child cannot authorise Linux work or block inspection of a rebuilt Windows baseline'
$null = Invoke-Fixture acquire
Assert-Refused 'wsl_not_paired' { Invoke-Fixture restore-wsl -Discard }
$null = Invoke-Fixture restore -Discard
$null = Invoke-Fixture release
Assert-True (-not (Read-CvmBinding $root).PSObject.Properties['WslBaselineId']) 'new Windows reservation retires the obsolete optional child'
$script:effects.Clear()
$first = Invoke-Fixture acquire
Assert-True ($first.mine -and $first.phase -eq 'reserved') 'acquire is durable'
Assert-Refused 'busy' { Invoke-Fixture acquire -Owner $ownerB }
Assert-Refused 'busy' { Invoke-Fixture restore -Owner $ownerB -Discard }
Assert-Refused 'busy' { Invoke-Fixture release -Owner $ownerB }
Assert-Refused 'fresh_start_required' { Invoke-Fixture start }
Assert-Refused 'discard_required' { Invoke-Fixture restore }
Assert-Refused 'discard_required' { Invoke-Fixture restore-wsl }
Assert-Refused 'wsl_not_paired' { Invoke-Fixture restore-wsl -Discard }
Assert-True (-not (Invoke-Fixture status).pending) 'missing optional WSL leaves no uncertain operation'
$vmObject.Path = 'Elsewhere'
Assert-Refused 'vm_changed' { Invoke-Fixture restore -Discard }
$vmObject.Path = 'TestVolume'
$previous = $checkpoint.Id
$checkpoint.Id = [guid]::NewGuid()
Assert-Refused 'baseline_changed' { Invoke-Fixture restore -Discard }
$checkpoint.Id = $previous
Assert-True ($script:effects.Count -eq 0) 'no effects on reservation or refusal'
$null = Invoke-Fixture restore -Discard
$null = Invoke-Fixture start
Assert-Refused 'off_required' { Invoke-Fixture restore -Discard }
Assert-Refused 'off_required' { Invoke-Fixture release }
Assert-Refused 'discard_required' { Invoke-Fixture stop }
$null = Invoke-Fixture restart
$null = Invoke-Fixture shutdown
$null = Invoke-Fixture start
$null = Invoke-Fixture stop -Discard
$result = Invoke-Fixture release
Assert-True (-not $result.reserved -and $result.state -eq 'Off') 'confirmed release'
Assert-True (($script:effects -join ',') -eq 'restore,start,disconnect,shutdown,disconnect,start,disconnect,shutdown,disconnect,start,disconnect,stop') 'graceful restart checks identity and disconnects on both boots'
foreach ($leaf in @('../other','link\target','COM1.dll','nul','disk:stream','*','x.','bad.ps1"')) {
    Assert-Refused 'invalid_filename' { Assert-CvmFileRequest 'push' $leaf '' }
}
Assert-Refused 'script_hash_required' { Assert-CvmFileRequest 'exec' 'check.ps1' '' }
$run = (Invoke-Fixture acquire).run
Assert-True ($run -ne $first.run) 'reservations use distinct transfer folders'
Assert-True (-not (Invoke-Fixture status -Owner $ownerB).Contains('run')) 'another caller cannot select this run'
$null = Invoke-Fixture restore -Discard
$null = Invoke-Fixture start
$local = Join-Path $exchange $run
$remote = Join-Path (Join-Path $env:LOCALAPPDATA 'WindowsToVmAgentAdapter') $run
$scriptPath = Join-Path $local 'check.ps1'
[IO.File]::WriteAllText($scriptPath, 'exit 7')
$pushed = Invoke-FileFixture push 'check.ps1'
Assert-True ($pushed.sha256 -eq (Get-FileHash -LiteralPath (Join-Path $remote 'check.ps1')).Hash) 'pushed bytes verified in the guest fixture'
$execution = Invoke-FileFixture exec 'check.ps1' $pushed.sha256
Assert-True ($execution.exitCode -eq 7) 'nonzero guest exit code survives the adapter'
$report = Join-Path $remote 'report.txt'
[IO.File]::WriteAllText($report, 'fixture output')
$script:fault = 'transfer'
Assert-Refused 'transfer_mismatch' { Invoke-FileFixture pull 'report.txt' }
Assert-True (-not (Test-Path -LiteralPath (Join-Path $local 'report.txt'))) 'corrupt pull leaves destination absent'
$script:fault = ''
$receipt = Invoke-FileFixture pull 'report.txt'
Assert-True ($receipt.sha256 -eq (Get-FileHash -LiteralPath $report).Hash) 'retrieved report verified before publication'
Assert-Refused 'destination_exists' { Invoke-FileFixture pull 'report.txt' }
Assert-Refused 'guest_file_missing' { Invoke-FileFixture pull 'absent.txt' }
Assert-Refused 'guest_file_exists' { Invoke-FileFixture push 'check.ps1' }
Assert-True (-not (Invoke-Fixture status).pending -and -not $execution.Contains('output')) 'a refused transfer changes nothing and a silent script returns no text'
[IO.File]::WriteAllText((Join-Path $local 'talk.ps1'), "Write-Output 'ąłżźć'; Write-Output `"a``e[31m`"; throw 'the button was not found'")
$talk = Invoke-FileFixture push 'talk.ps1'
$said = Invoke-FileFixture exec 'talk.ps1' $talk.sha256
Assert-True ($said.exitCode -eq 1 -and $said.output -match 'ąłżźć' -and $said.output -match 'the button was not found' -and
    $said.output -notmatch "`e" -and -not $said.truncated -and $said.outputFile -eq 'talk.ps1.1.txt') 'a failed script returns its error text without control characters'
$null = Invoke-FileFixture pull $said.outputFile
$again = Invoke-FileFixture exec 'talk.ps1' $talk.sha256
Assert-True ($again.outputFile -eq 'talk.ps1.2.txt') 'each run keeps its own text file'
[IO.File]::WriteAllText((Join-Path $local 'long.ps1'), "'x' * 9000; 'last line'")
$long = Invoke-FileFixture push 'long.ps1'
$said = Invoke-FileFixture exec 'long.ps1' $long.sha256
Assert-True ($said.exitCode -eq 0 -and $said.truncated -and $said.output.Length -eq 4000 -and $said.output.EndsWith('last line')) 'long text keeps its end and says that it was cut'
[IO.File]::AppendAllText((Join-Path $remote 'check.ps1'), '# changed')
Assert-Refused 'script_changed' { Invoke-FileFixture exec 'check.ps1' $pushed.sha256 }
Assert-True (@($script:effects | Where-Object { $_ -eq 'exec' }).Count -eq 4) 'changed test never launched'
Assert-True (-not (Invoke-Fixture status).pending) 'pre-launch rejection does not require offline recovery'
[IO.File]::WriteAllText((Join-Path $remote 'check.ps1'), 'exit 7')
foreach ($end in @{ timeout = 'guest_timeout' }, @{ cancelled = 'cancelled' }) {
    $script:fault = @($end.Keys)[0]
    $ended = Invoke-CvmController -Root $root -Action exec -FileName 'check.ps1' -Sha256 $pushed.sha256 -Owner $ownerA | ConvertFrom-Json
    Assert-True ($ended.code -eq @($end.Values)[0] -and $ended.result.output -eq 'half way' -and
        -not (Invoke-Fixture status).pending) "a script stopped by $script:fault returns its text and frees the run for the next command"
}
$script:fault = ''
Assert-Refused 'nothing_running' { Invoke-Fixture cancel }
$script:fault = 'lost'
Assert-Refused 'uncertain_exit' { Invoke-FileFixture exec 'check.ps1' $pushed.sha256 }
$script:fault = 'unstoppable'
Assert-Refused 'busy' { Invoke-Fixture cancel -Owner $ownerB }
Assert-Refused 'cancel_failed' { Invoke-Fixture cancel }
Assert-True ((Invoke-Fixture status).pending -eq 'exec') 'a script that could not be stopped stays recorded'
Invoke-CvmLocked $root {
    $script:fault = ''
    $live = Invoke-CvmController -Root $root -Action cancel -Owner $ownerA -InProgress $true | ConvertFrom-Json
    Assert-True ($live.result.cancelled -and (Read-CvmBinding $root).Lease.Pending -eq 'exec') 'a live cancel passes the running command and leaves the result to it'
    $script:fault = 'ended'
    $live = Invoke-CvmController -Root $root -Action cancel -Owner $ownerA -InProgress $true | ConvertFrom-Json
    Assert-True ($live.code -eq 'nothing_running') 'a live cancel never claims to have stopped a finished script'
}
$settled = Invoke-Fixture cancel
Assert-True (-not $settled.cancelled -and -not (Invoke-Fixture status).pending -and (Invoke-Fixture status).phase -eq 'active') 'cancel settles an unfinished script and the run continues'
$script:fault = 'lost'
Assert-Refused 'uncertain_exit' { Invoke-FileFixture exec 'check.ps1' $pushed.sha256 }
$script:fault = ''
Assert-True ((Invoke-Fixture status).pending -eq 'exec') 'ambiguous execution outcome recorded'
Assert-Refused 'interrupted' { Invoke-FileFixture exec 'check.ps1' $pushed.sha256 }
[IO.File]::WriteAllText((Join-Path $remote 'diagnostics.txt'), 'partial evidence')
$partial = Invoke-FileFixture pull 'diagnostics.txt'
Assert-True ($partial.bytes -eq 16 -and (Invoke-Fixture status).pending -eq 'exec') 'preserve evidence without replaying interrupted work'
Assert-Refused 'interrupted' { Invoke-Fixture shutdown }
Assert-Refused 'busy' { Invoke-Fixture shutdown -Discard -Owner $ownerB }
Assert-Refused 'interrupted' { Invoke-Fixture stop }
$recovered = Invoke-Fixture shutdown -Discard
Assert-True ($recovered.state -eq 'Off' -and $recovered.pending -eq 'exec') 'explicit recovery shutdown preserves the uncertain outcome'
Assert-Refused 'interrupted' { Invoke-Fixture release }
$kept = Invoke-Fixture reconcile
Assert-True ($kept.phase -eq 'offline' -and $kept.resumable) 'recovery with the VM off keeps the files of this run'
$null = Invoke-Fixture start
Assert-True ((Invoke-FileFixture exec 'check.ps1' $pushed.sha256).exitCode -eq 7) 'the same run continues with its own files'
# The PC restarts during a test. Hyper-V leaves the VM off or saved.
foreach ($left in 'Off','Saved') {
    $vmObject.State = $left
    $stranded = Invoke-Fixture status
    Assert-True ($stranded.phase -eq 'active' -and $stranded.resumable) "status shows that a run with the VM $left can continue"
    Assert-Refused 'owned_boot_required' { Invoke-FileFixture pull 'report.txt' }
    Assert-Refused 'busy' { Invoke-Fixture start -Owner $ownerB }
    $before = $script:effects.Count; $script:settled = ''
    $resumed = Invoke-Fixture start
    Assert-True ($script:settled -ceq $(if ($left -eq 'Saved') { 'first=False resumed=True;' } else { '' })) "a run that goes on from $left keeps its updates, and only one from its memory asks for an address ($script:settled)"
    Assert-True ($resumed.phase -eq 'active' -and -not $resumed.resumable -and $script:effects.Count -eq $before + 2 -and
        $script:effects[$before] -eq 'start') "start continues that run from $left without a restore"
}
$vmObject.State = 'Saved'; $script:fault = 'settle'
Assert-True ((Invoke-Fixture start).phase -eq 'active') 'a test VM that refuses a new address is ready all the same'
$script:fault = 'lost'
Assert-Refused 'uncertain_exit' { Invoke-FileFixture exec 'check.ps1' $pushed.sha256 }
$script:fault = ''
$vmObject.State = 'Saved'
Assert-Refused 'interrupted' { Invoke-Fixture start }
Assert-True ((Invoke-Fixture reconcile).resumable -and (Invoke-Fixture start).phase -eq 'active') 'a script cut off by a PC restart does not block its run'
$script:fault = 'broken'; $said = ''
try { $null = Invoke-FileFixture exec 'check.ps1' $pushed.sha256 } catch { $said = "$($_.Exception.Data['CvmCode']) $($_.Exception.Message)" }
Assert-True ($said -cmatch '^guest_interrupted .*Reported: The pipe has ended\.$') "a broken connection names its cause in one line ($said)"
$script:fault = ''; $vmObject.State = 'Saved'
Assert-True ((Invoke-Fixture reconcile).resumable -and (Invoke-Fixture start).phase -eq 'active') 'and its run goes on after that too'
$vmObject.State = 'Off'
$moved = $checkpoint.Id
$checkpoint.Id = [guid]::NewGuid()
Assert-True (-not (Invoke-Fixture status).resumable) 'a replaced clean state is never offered as a continuation'
Assert-Refused 'baseline_changed' { Invoke-Fixture start }
$checkpoint.Id = $moved
$null = Invoke-Fixture release
. "$PSScriptRoot/free.ps1"
$script:effects.Clear()
$null = Invoke-Fixture acquire
$script:fault = 'restore'
Assert-Refused 'lost_reply' { Invoke-Fixture restore -Discard }
Assert-Refused 'interrupted' { Invoke-Fixture restore -Discard }
Assert-Refused 'interrupted' { Invoke-Fixture release }
Assert-True ((Invoke-Fixture status).pending -eq 'restore' -and $script:effects.Count -eq 1) 'lost reply does not replay restore'
$null = Invoke-Fixture reconcile
$script:fault = ''
$null = Invoke-Fixture restore -Discard
$script:fault = 'identity'
Assert-Refused 'guest_mismatch' { Invoke-Fixture start }
Assert-True ($script:effects[-1] -eq 'disconnect') 'close guest session on identity mismatch'
Assert-Refused 'guest_mismatch' { Invoke-Fixture reconcile }
$script:fault = ''
function Start-Sleep { param($Seconds, $Milliseconds) }
$script:refusals = 9; $script:tries = 0
Assert-Refused 'direct_unavailable' { Invoke-Fixture reconcile }
Assert-True ($script:tries -eq 5) 'a starting Windows that refuses the password is asked five times, so the account is not locked'
Assert-True (($script:GuestPauses | Measure-Object -Sum).Sum -ge 40) 'these tries outlast the half minute in which a starting Windows refuses the right password'
$script:drops = 20; $script:refusals = 4
$verified = Invoke-Fixture reconcile
Assert-True ($script:drops -eq 0) 'a dropped connection does not count as a wrong password'
Assert-True ($script:patience -in 299,300 -and $script:refusals -eq 0) 'a starting Windows may refuse at first, and gets five minutes'
$script:refusals = 1; $script:tries = 0
$said = ''; try { $null = Invoke-Fixture desktop-check } catch { $said = $_.Exception.Message }
Assert-True ($said -like '*Windows reported: The credential is invalid.*') 'a refused connection names the reason of Windows'
Assert-True ($script:tries -eq 1) 'a running Windows that refuses is reported at once'
$null = Invoke-Fixture desktop-check
Assert-True ($script:patience -eq 60) 'a running Windows gets one minute'
Remove-Item Function:Start-Sleep
Assert-True ($verified.phase -eq 'active' -and @($script:effects | Where-Object { $_ -eq 'start' }).Count -eq 1) 'confirm delayed boot without issuing it twice'
$script:fault = 'shutdown-refused'
Assert-Refused 'shutdown_refused' { Invoke-Fixture restart }
Assert-True ((Invoke-Fixture status).pending -eq 'restart') 'journal retains an unconfirmed restart'
Assert-Refused 'interrupted' { Invoke-Fixture restart }
Assert-Refused 'busy' { Invoke-Fixture reconcile -Owner $ownerB }
Assert-Refused 'busy' { Invoke-Fixture stop -Discard -Owner $ownerB }
Assert-Refused 'interrupted' { Invoke-Fixture stop }
$script:fault = 'identity'
Assert-Refused 'guest_mismatch' { Invoke-Fixture reconcile }
$script:fault = ''
$script:effects.Clear()
$verified = Invoke-Fixture reconcile
Assert-True ($verified.phase -eq 'active' -and $verified.reconciled -eq 'restart' -and
    ($script:effects -join ',') -eq 'disconnect') 'recover the authenticated running session without replaying a failed restart'
$script:fault = 'shutdown-disconnected'
$confirmed = Invoke-Fixture shutdown
Assert-True ($confirmed.state -eq 'Off' -and -not $confirmed.pending) 'independent power observation confirms a shutdown after remoting closed'
$script:fault = ''
$null = Invoke-Fixture start
$script:fault = 'direct'
Assert-Refused 'direct_unavailable' { Invoke-Fixture shutdown }
$unsent = Invoke-Fixture status
Assert-True ($unsent.state -eq 'Running' -and $unsent.phase -eq 'active' -and -not $unsent.pending) 'a shutdown that never reached Windows leaves nothing to settle'
$script:fault = 'shutdown-refused'
Assert-Refused 'shutdown_refused' { Invoke-Fixture shutdown }
$script:fault = 'direct'
$ended = Invoke-Fixture stop -Discard
Assert-True ($ended.state -eq 'Off' -and $ended.pending -eq 'shutdown' -and $script:effects[-1] -eq 'stop') 'the owner can switch off a VM that refused to shut down and no longer answers'
$settled = Invoke-Fixture reconcile
Assert-True ($settled.reconciled -eq 'shutdown' -and $settled.resumable) 'and its files stay for the same run'
# The PC saves the memory of a VM when it shuts down. Ending that run does not wake it first.
$script:fault = ''; $null = Invoke-Fixture start; $vmObject.State = 'Saved'; $before = $script:effects.Count
$ended = Invoke-Fixture stop -Discard
Assert-True ($ended.state -eq 'Off' -and $ended.resumable -and $script:effects.Count -eq $before + 1 -and $script:effects[-1] -in 'stop','drop-saved') "a saved VM is switched off without starting it ($($script:effects[-1]))"
$script:fault = ''
$null = Invoke-Fixture release
$public = Invoke-Fixture status | ConvertTo-Json
Assert-True ($public -notmatch 'S-1-5|tester|fixture|TestVolume' -and -not $public.Contains($ownerA)) 'status keeps identity and credentials private'
. "$PSScriptRoot/helper.ps1"
$script:history = @($checkpoint,$wslPoint)
Assert-True (Invoke-Fixture status).wslCheckpoint 'status shows a new saved state with Linux at once'
$script:history = @($checkpoint)
Assert-True (-not (Invoke-Fixture status).wslCheckpoint) 'and nothing when there is none'
[IO.File]::WriteAllText((Join-Path $root 'binding.json'), '{}')
Assert-Refused 'invalid_state' { Invoke-Fixture acquire }
. "$PSScriptRoot/prepare.ps1" -FixtureRoot $root
Write-Output "$script:passed contract checks passed"
