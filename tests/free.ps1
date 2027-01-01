# Loaded by controller.ps1. The user frees a reservation that an agent left.
function Invoke-FreeFixture([string] $Action, [string] $Run = '', [string] $Destination = '') {
    Invoke-CvmController -Root $root -Action $Action -Run $Run -Destination $Destination | ConvertFrom-Json
}
$saved = Join-Path $root 'saved.zip'
# Count the waits instead of sitting through them.
$script:waited = 0
function Start-Sleep { param($Seconds, $Milliseconds) if ($Seconds) { $script:waited += $Seconds } else { throw 'Unexpected delay' } }
Assert-True (-not (Invoke-FreeFixture 'free-check').result.reserved) 'an idle VM has nothing to free'
Assert-True ((Invoke-FreeFixture 'free' ('a' * 32)).code -eq 'run_changed') 'free never acts without the run that the user saw'
$held = Invoke-CvmController -Root $root -Action acquire -Owner $ownerA -Agent 'Claude Code' | ConvertFrom-Json
Assert-True ($held.result.agent -eq 'Claude Code' -and $held.result.since -match '^\d{4}-\d\d-\d\d \d\d:\d\d$') 'a reservation records the agent and its start time'
$refused = Invoke-CvmController -Root $root -Action acquire -Owner $ownerB | ConvertFrom-Json
Assert-True ($refused.code -eq 'busy' -and $refused.message -match 'Another Claude Code session.* since \d{4}-' -and
    $refused.message -match 'open Windows to VM Agent Adapter from the Start menu' -and -not $refused.message.Contains($ownerA)) 'the refusal says who holds the VM and what the user can do'
$seen = (Invoke-FreeFixture 'free-check').result
Assert-True ($seen.reserved -and $seen.agent -eq 'Claude Code' -and -not $seen.files) 'a run that never started has no files to save'
Assert-True (-not (Invoke-FreeFixture 'free-check').result.PSObject.Properties['owner']) 'the window never receives the session ID'
Assert-True ((Invoke-FreeFixture 'free' $seen.run).result.freed -and -not (Invoke-Fixture status).reserved) 'a run that never started is freed'

foreach ($state in 'Running','Off','Saved') {
    $script:effects.Clear()
    $null = Invoke-Fixture acquire
    $null = Invoke-Fixture restore -Discard
    $run = (Invoke-Fixture start).run
    $place = Join-Path (Join-Path $env:LOCALAPPDATA 'WindowsToVmAgentAdapter') $run
    $null = [IO.Directory]::CreateDirectory((Join-Path $place 'deep'))
    [IO.File]::WriteAllText((Join-Path $place 'result.txt'), $state)
    [IO.File]::WriteAllText((Join-Path $place 'deep/log.txt'), 'nested')
    $null = New-Item -ItemType SymbolicLink -Path (Join-Path $place 'outside') -Target $exchange
    Assert-Refused 'script_missing' { Invoke-FileFixture exec 'gone.ps1' ('a' * 64) }
    $vmObject.State = $state
    Assert-True ((Invoke-FreeFixture 'free-check').result.files) "files can be saved while the VM is $state"
    if ([IO.File]::Exists($saved)) { [IO.File]::Delete($saved) }
    $copy = Invoke-FreeFixture 'free-save' $run $saved
    $zip = [IO.Compression.ZipFile]::OpenRead($saved)
    try {
        Assert-True ($copy.ok -and $copy.result.files -eq 2 -and $copy.result.skipped -eq 1 -and
            (($zip.Entries.FullName | Sort-Object) -join ',') -eq 'deep/log.txt,result.txt') "the saved ZIP holds the files of the run and no linked folder ($state)"
    } finally { $zip.Dispose() }
    Assert-True ((Invoke-Fixture status).mine -and $vmObject.State -eq 'Running') 'saving alone does not end the run'
    if ($state -eq 'Saved') { $vmObject.State = 'Saved' }
    if ($state -eq 'Off') { $script:fault = 'direct' }
    $script:waited = 0
    Assert-True ((Invoke-FreeFixture 'free' $run).result.freed) "free ends the run from $state"
    if ($state -eq 'Off') { Assert-True ($script:waited -eq 16 -and $script:effects[-1] -eq 'stop') 'a VM that cannot be reached is switched off after 15 seconds, not a minute' }
    $script:fault = ''
    $after = Invoke-Fixture status -Owner $ownerB
    Assert-True (-not $after.reserved -and $after.state -eq 'Off') 'the VM is off and free for everyone'
    if ($state -eq 'Saved') { Assert-True ($script:effects[-1] -eq 'drop-saved') 'a saved VM is switched off without starting it' }
}
Assert-Refused 'not_reserved' { Invoke-Fixture shutdown }
# A paused VM, for example because the PC's disk is full. Windows cannot answer.
$null = Invoke-Fixture acquire; $null = Invoke-Fixture restore -Discard; $run = (Invoke-Fixture start).run
$vmObject.State = 'PausedCritical'; $script:waited = 0; $script:effects.Clear()
Assert-True ((Invoke-FreeFixture 'free' $run).result.freed -and ($script:effects -join ',') -eq 'stop' -and $script:waited -le 1 -and $vmObject.State -eq 'Off') 'a VM that Hyper-V paused is switched off at once'
# Somebody renamed or deleted the VM during the run.
$run = (Invoke-Fixture acquire).run
$vmObject.Name = 'Renamed'; Assert-True ((Invoke-FreeFixture 'free-check').result.reserved -and (Invoke-FreeFixture 'free' $run).result.freed) 'a renamed VM can be freed'; $vmObject.Name = 'Lab VM'
$run = (Invoke-Fixture acquire).run
$script:registered = @(); $seen = (Invoke-FreeFixture 'free-check').result
Assert-True ($seen.state -eq 'Missing' -and -not $seen.files -and (Invoke-FreeFixture 'free' $run).result.freed) 'a deleted VM can be freed'
$script:registered = @($vmObject)
# More than an agent may fetch at once.
$null = Invoke-Fixture acquire; $null = Invoke-Fixture restore -Discard; $run = (Invoke-Fixture start).run
$script:limit = 0; $realCopy = ${function:Copy-CvmGuestFile}
function Copy-CvmGuestFile { param($Session, $File, $Path, [long] $Limit) $script:limit = $Limit; & $realCopy $Session $File $Path $Limit }
$place = Join-Path (Join-Path $env:LOCALAPPDATA 'WindowsToVmAgentAdapter') $run
$null = [IO.Directory]::CreateDirectory($place); [IO.File]::WriteAllText((Join-Path $place 'big.txt'), 'x'); [IO.File]::Delete($saved)
Assert-True ((Invoke-FreeFixture 'free-save' $run $saved).result.files -eq 1 -and $script:limit -gt 1TB) 'saving the files of a run has no size limit'
Set-Item function:Copy-CvmGuestFile $realCopy
$null = Invoke-FreeFixture 'free' $run
$old = Read-CvmBinding $root
$old.Lease = [pscustomobject]@{ Owner = $ownerA; Run = 'b' * 32; Phase = 'active'; Pending = 'exec' }
Save-CvmBinding $root $old
$seen = (Invoke-FreeFixture 'free-check').result
Assert-True ($seen.agent -eq '' -and $seen.since -eq '' -and -not $seen.files) 'a reservation without a name or time is shown as it is'
$script:branch = $null
Assert-True ((Invoke-FreeFixture 'free' $seen.run).result.freed) 'free works when the checkpoint tree is broken'
$script:branch = $checkpoint
Remove-Item Function:Start-Sleep
