# A reservation has no restored state before its first start.
function Get-CvmLeaseValue($Lease, [string] $Name) {
    if ($Lease.PSObject.Properties[$Name]) { return [string]$Lease.$Name }
    return ''
}

function Get-CvmSince($Lease) {
    $value = Get-CvmLeaseValue $Lease 'Since'
    if (-not $value) { return '' }
    return [DateTimeOffset]::FromUnixTimeSeconds([long]$value).LocalDateTime.ToString(
        'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

# True when the VM is off but this run's files are still on its disk, for
# example after a restart of the PC. The owner can continue with start.
function Test-CvmResumable($Target, $Lease) {
    return $null -ne $Lease -and -not $Lease.Pending -and (
        ($Lease.Phase -in @('active','offline') -and [string]$Target.VM.State -eq 'Off') -or
        ($Lease.Phase -eq 'active' -and [string]$Target.VM.State -eq 'Saved'))
}

# When Windows in the VM started last. A caller sees a restart that it did not ask for.
function Get-CvmStarted($VM) {
    if ([string]$VM.State -ne 'Running') { return '' }
    return ([datetime]::Now - $VM.Uptime).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
}

function Stop-CvmDesktop($VM, [string] $Next) {
    $started = Get-CvmStarted $VM
    if ($started) { $started = " Windows in it has been on since $started." }
    Stop-Cvm 'desktop_unavailable' "The Windows desktop in the test VM is locked or not ready.$started $Next"
}

function Get-CvmStatus($Target, $Binding, [string] $Owner) {
    $Lease = $Binding.Lease
    $result = [ordered]@{
        vm = $Binding.Name
        activeCheckpoint = $Target.Active.Name
        wslCheckpoint = $null -ne $Target.WslBaseline
        state = [string]$Target.VM.State
        windowsStarted = Get-CvmStarted $Target.VM
        heartbeatHealthy = Test-CvmHeartbeat $Target.VM
        reserved = $null -ne $Lease
        mine = $false
        phase = $null
        pending = $null
        requiresNewRun = $null -ne $Lease -and $Target.Baseline.Id -ne [guid]$Binding.BaselineId
    }
    $result.resumable = -not $result.requiresNewRun -and (Test-CvmResumable $Target $Lease)
    if ($null -ne $Lease) {
        $result.mine = $Lease.Owner -eq $Owner
        if ($result.mine) { $result.run = $Lease.Run }
        $result.phase = $Lease.Phase
        $result.pending = $Lease.Pending
        $result.agent = Get-CvmLeaseValue $Lease 'Agent'
        $result.session = $Lease.Owner
        $result.since = Get-CvmSince $Lease
    }
    return $result
}

function Assert-CvmOwner([string] $Owner, $Lease) {
    if ($Owner -notmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -or [guid]$Owner -eq [guid]::Empty) {
        Stop-Cvm 'owner_required' 'No session ID was found. An agent that names no session, and a plain terminal, set CVM_OWNER to a new UUID first.'
    }
    if ($null -ne $Lease -and $Lease.Owner -ne $Owner) {
        $agent = Get-CvmLeaseValue $Lease 'Agent'
        $since = Get-CvmSince $Lease
        $who = if ($agent) { "Another $agent session" } else { 'Another session' }
        $when = if ($since) { " since $since" } else { '' }
        Stop-Cvm 'busy' "$who has reserved the test VM$when. Wait for it to finish. If that session is gone, ask the user to open Windows to VM Agent Adapter from the Start menu, select the VM and choose End test."

    }
}

function Assert-CvmTransition($Lease, [string] $Action, [string] $State, [bool] $Discard) {
    if ($Action -eq 'acquire') {
        if ($null -ne $Lease) { Stop-Cvm 'already_reserved' 'This session already holds the test VM. Check status and continue that run.' }
        # Only the user can say whether the work in it may go.
        if ($State -ne 'Off' -and -not ($Discard -and $State -in @('Running','Saved'))) { Stop-Cvm 'vm_in_use' 'The VM is on, but no session reserved it. The user may be working in it. Ask the user. If they agree, use acquire -Discard, then shutdown.' }
        return
    }
    if ($null -eq $Lease) { Stop-Cvm 'not_reserved' 'This session does not hold the test VM. Run acquire first.' }
    if ($Action -eq 'reconcile') {
        if (-not $Lease.Pending) { Stop-Cvm 'no_interruption' 'No command was cut off. Continue the run.' }
        if ($Lease.Pending -in @('start','shutdown','restart','stop') -and $State -eq 'Running') { return }
        if ($State -notin @('Off','Saved')) {
            Stop-Cvm 'inspect_first' "The test VM is still on after an unfinished $($Lease.Pending). Run cancel to stop it."
        }
        return
    }
    $pendingTest = $Lease.Pending -in @('exec','desktop','screenshot')
    if ($Action -eq 'cancel') {
        if (-not $pendingTest) { Stop-Cvm 'nothing_running' 'No script is running in this run. Nothing was stopped.' }
        if ($State -ne 'Running') { Stop-Cvm 'owned_boot_required' 'The test VM is off, so the script has stopped. Run reconcile, then start.' }
        return
    }
    $recovery = $pendingTest -and ($Action -eq 'pull' -or ($Action -eq 'shutdown' -and $Discard))
    # Switching off needs no answer from Windows, so it is always possible in
    # the owner's own run. It is the way out when Windows hangs. The record of
    # an unfinished command stays until reconcile.
    if ($Action -eq 'stop' -and $Discard -and $State -in @('Running','Saved') -and ($Lease.Pending -or $Lease.Phase -eq 'active')) { return }
    if ($Lease.Pending -and -not $recovery) {
        $next = if ($pendingTest -and $State -eq 'Running') { 'Run cancel to stop it. The files stay in the test VM.' }
                else { 'Run reconcile, then check status.' }
        Stop-Cvm 'interrupted' "The last $($Lease.Pending) did not report how it ended. $next"
    }
    if ($Action -in @('restore','restore-wsl','stop') -and -not $Discard) {
        Stop-Cvm 'discard_required' 'This deletes work in the test VM. Pull the files you need, then repeat the command with -Discard.'
    }
    if ($Action -in @('restore','restore-wsl','release','start')) {
        # The PC can save the VM when it shuts down. Its owner resumes it.
        $saved = $Action -eq 'start' -and $State -eq 'Saved' -and $Lease.Phase -eq 'active'
        if ($State -ne 'Off' -and -not $saved) { Stop-Cvm 'off_required' "The test VM is on. Run shutdown before $Action." }
        # Active while Off means that the VM stopped outside the adapter, for
        # example when the PC restarted. The disk still holds this run.
        if ($Action -eq 'start' -and $Lease.Phase -notin @('restored','offline','active')) {
            Stop-Cvm 'fresh_start_required' 'Run restore -Discard before the first start of a run.'
        }
    } elseif ($Lease.Phase -ne 'active' -or $State -ne 'Running') {
        $next = if ($Lease.Phase -in @('active','offline')) { 'Run start to continue this run with its files.' }
                elseif ($Lease.Phase -eq 'restored') { 'Run start first.' }
                else { 'Run restore -Discard, then start.' }
        Stop-Cvm 'owned_boot_required' "The test VM is not running for this session. $next"
    }
}

function Wait-CvmPower($Binding, [string] $Expected, [int] $TimeoutSeconds = 120) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            $target = Get-CvmTarget $Binding
        } catch {
            # Hyper-V can briefly omit the parent while power changes. Read
            # again within the same deadline. Never resend the power command.
            if ($_.Exception.Data['CvmCode'] -ne 'wrong_branch' -or
                $timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw }
            Start-Sleep -Milliseconds 200
            continue
        }
        if ($Expected -eq 'Off' -and [string]$target.VM.State -eq 'Off') { return $target }
        if ($Expected -eq 'Running' -and (Test-CvmHeartbeat $target.VM)) { return $target }
        Start-Sleep -Milliseconds 200
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    Stop-Cvm 'state_timeout' 'The test VM did not start or stop in time. Check status, then run reconcile.'
}

# Runs in the test VM right after its start, before anybody works in it.
$script:GuestSettle = {
    param([bool] $First, [bool] $Resumed)
    if ($Resumed) {
        # The network of the PC can have other addresses now. This asks for a new one.
        # A fixed address stays as it is.
        $renew = Start-Process ipconfig.exe '/renew' -WindowStyle Hidden -PassThru
        $null = $renew.WaitForExit(30000)
    }
    # An update would take the processor and restart Windows in the middle of the test.
    # Windows itself allows a pause. A test of its updates can end it in Settings, and
    # the next start of the same run leaves that alone.
    $software = 'HKEY_LOCAL_MACHINE\SOFTWARE'
    if (-not $First -or [Microsoft.Win32.Registry]::GetValue("$software\Policies\Microsoft\Windows\WindowsUpdate\AU", 'NoAutoUpdate', 0) -eq 1) { return }
    $now = [datetime]::UtcNow
    $until = $now.AddDays(7)
    foreach ($kind in 'Updates','FeatureUpdates','QualityUpdates') {
        $last = if ($kind -eq 'Updates') { 'ExpiryTime' } else { 'EndTime' }
        [Microsoft.Win32.Registry]::SetValue("$software\Microsoft\WindowsUpdate\UX\Settings", "Pause${kind}StartTime", $now.ToString('yyyy-MM-ddTHH:mm:ssZ'))
        [Microsoft.Win32.Registry]::SetValue("$software\Microsoft\WindowsUpdate\UX\Settings", "Pause$kind$last", $until.ToString('yyyy-MM-ddTHH:mm:ssZ'))
    }
    [Microsoft.Win32.Registry]::SetValue("$software\Microsoft\Windows\CurrentVersion\WindowsStore\WindowsUpdate", 'AutoDownload', 2, 'DWord')
}

function Start-CvmGuest($Binding, [bool] $First = $false) {
    $target = Get-CvmTarget $Binding
    if ([string]$target.VM.State -notin @('Off','Saved') -or -not (Test-CvmChecks (Get-CvmHardwareChecks $target.VM))) {
        Stop-Cvm 'preflight_required' 'Check the powered-off VM settings before booting.'
    }
    $resumed = [string]$target.VM.State -eq 'Saved'
    if (-not $resumed) { Assert-CvmOff $target.VM.Id 'off_required' }
    try { $null = Start-VM -VM $target.VM -Confirm:$false }
    catch {
        # Hyper-V gives the reason only in the language of Windows, so look at the figures.
        $problem = $_
        $needs = [Math]::Round($target.VM.MemoryStartup / 1GB, 1)
        $free = Get-CvmFreeMemory
        if ($resumed -or -not $free -or $free -ge $needs + 0.5) { throw }
        Assert-CvmOff $target.VM.Id 'state_changed'
        try { Stop-Cvm 'not_enough_memory' "The PC has $free GB of free memory, and this VM needs $needs GB to start. Ask the user to close large programs or to shut down another VM. A VM that needs less may start now." }
        catch {
            # It never started, so nothing has to be settled.
            $_.Exception.Data['CvmUnsent'] = $true
            throw
        }
    }
    # Windows needs some seconds to start. Use them for what the connection needs here.
    try { $null = Open-CvmSpace } catch { $null = $_ }
    $booted = Wait-CvmPower $Binding 'Running'
    $session = Open-CvmVerifiedSession $booted $Binding $script:GuestStart
    if ($First -or $resumed) {
        # The test VM is ready without this too.
        try { $null = Invoke-CvmTimed $session $script:GuestSettle @($First,$resumed) 60 }
        catch { Clear-CvmKept }
    }
    Close-CvmSession $session
}

function Request-CvmShutdown($Binding, $Target) {
    # Ask the authenticated guest for a normal, immediate shutdown. Windows
    # then closes every app, also one that refuses because of unsaved work.
    # No second request or automatic power-off on failure.
    try { $session = Open-CvmVerifiedSession $Target $Binding }
    catch {
        # Windows was not asked yet, so nothing has to be settled later.
        $_.Exception.Data['CvmUnsent'] = $true
        throw
    }
    $open = $true
    try {
        try {
            $code = Invoke-CvmTimed $session $script:GuestShutdown @() 60
        } catch {
            # A connection that does not answer is closing already.
            $open = $_.Exception.Data['CvmCode'] -ne 'step_uncertain'
            # PowerShell Direct may close before the process can return.
            # Only a subsequently observed Off state confirms shutdown.
            return
        }
        if ($code -isnot [int] -or $code -ne 0) {
            Stop-Cvm 'shutdown_refused' 'Windows in the test VM refused to shut down. Run reconcile, then take a picture to see why. To switch it off without saving, use stop -Discard.'
        }
    } finally {
        # Windows is going down, so this connection ends for good.
        Clear-CvmKept
        if ($open) { Remove-PSSession -Session $session -ErrorAction SilentlyContinue }
    }
}

$script:GuestShutdown = {
    $ErrorActionPreference = 'Stop'
    $null = & (Join-Path ([Environment]::SystemDirectory) 'shutdown.exe') /s /t 0
    return [int]$LASTEXITCODE
}

# A synchronous Restore-VMSnapshot can return while the old parent is
# still visible. Retry only the inventory reads, never the restore itself.
function Wait-CvmRestore($Binding, [guid] $ExpectedId) {
    for ($attempt = 0; $attempt -lt 150; $attempt++) {
        if ($attempt) { Start-Sleep -Milliseconds 200 }
        try {
            $observed = Get-CvmTarget $Binding
        } catch {
            if ($_.Exception.Data['CvmCode'] -eq 'wrong_branch') { continue }
            throw
        }
        if ([string]$observed.VM.State -eq 'Off' -and [guid]$observed.Active.Id -eq $ExpectedId) { return }
    }
    Stop-Cvm 'wrong_branch' 'Hyper-V did not confirm the reset. Check status, then run reconcile.'
}

function Invoke-CvmPower($Binding, [string] $Action) {
    $target = Get-CvmTarget $Binding
    switch ($Action) {
        { $_ -in @('restore','restore-wsl') } {
            try {
                if ([string]$target.VM.State -ne 'Off') { Stop-Cvm 'off_required' 'The test VM was switched on in the meantime. Nothing was reset. Check status.' }
                Assert-CvmOff $target.VM.Id 'off_required'
            } catch {
                $_.Exception.Data['CvmUnsent'] = $true
                throw
            }
            $point = if ($Action -eq 'restore-wsl') { $target.WslBaseline } else { $target.Baseline }
            $null = Restore-VMSnapshot -VMSnapshot $point -Confirm:$false
            Wait-CvmRestore $Binding $point.Id
            $Binding.Lease | Add-Member -NotePropertyName RestoredId -NotePropertyValue ([string]$point.Id) -Force
            return 'restored'
        }
        'start' {
            Start-CvmGuest $Binding ($Binding.Lease.Phase -eq 'restored')
            return 'active'
        }
        { $_ -in @('restart','shutdown','stop') } {
            # The PC saves the VM when it shuts down. Its owner can give that state up.
            $saved = $Action -eq 'stop' -and [string]$target.VM.State -eq 'Saved'
            if (-not $saved -and [string]$target.VM.State -ne 'Running') { Stop-Cvm 'state_changed' 'The test VM was switched off in the meantime. Check status.' }
            if ($saved) {
                $null = Remove-VMSavedState -VM $target.VM
            } elseif ($Action -eq 'stop') {
                $null = Stop-VM -VM $target.VM -TurnOff -Confirm:$false
            } else {
                Request-CvmShutdown $Binding $target
            }
            $null = Wait-CvmPower $Binding 'Off'
            if ($Action -eq 'restart') {
                Start-CvmGuest $Binding
                return 'active'
            }
            return 'offline'
        }
        default { Stop-Cvm 'unsupported' 'Unknown command.' }
    }
}

function Invoke-CvmOperation([string] $Root, [string] $Action, [string] $Owner, [bool] $Discard, $Request, [bool] $Live = $false) {
    $binding = Read-CvmBinding $Root
    $observe = $Action -in @('status','acquire','reconcile','release')
    $target = Get-CvmTarget $binding -Observe:$observe
    if ($Action -eq 'status') { return Get-CvmStatus $target $binding $Owner }
    Assert-CvmOwner $Owner $binding.Lease
    Assert-CvmTransition $binding.Lease ($Action -replace '-check$') ([string]$target.VM.State) $Discard
    if ($Action -eq 'restore-wsl' -and -not $target.WslBaseline) {
        if ($target.WslProblem) { Stop-Cvm 'invalid_wsl_checkpoint' $target.WslProblem }
        $names = Get-CvmNames $binding
        if (-not $names.Linux) { $names.Linux = "$($names.Point)-WSL" }
        Stop-Cvm 'wsl_not_paired' "The VM ""$($binding.Name)"" has no clean state with Linux. Nothing was changed. $(Get-CvmAdvice $names.Point $names.Linux) Only the user can do this. Tests without Linux work."
    }
    if ($binding.Lease -and $binding.Lease.PSObject.Properties['RestoredId'] -and
        $binding.Lease.RestoredId -ne [string]$target.Active.Id -and
        $Action -notin @('restore','restore-wsl','release','reconcile')) {
        Stop-Cvm 'wrong_branch' 'Somebody applied another checkpoint during this run. Ask the user to look at it in Hyper-V Manager on the PC.'
    }

    # A power change or a new run never reuses the open connection.
    if ($Action -in @('acquire','restore','restore-wsl','start','stop','release','reconcile')) { Clear-CvmKept }

    switch ($Action) {
        # The service asks before it accepts any bytes. The answer names the
        # run whose staging folder it may use.
        { $_ -in @('push-check','pull-check') } { return @{ run = $binding.Lease.Run } }
        'cancel' { return Stop-CvmScript $Root $binding $target $Live }
        'desktop-check' {
            # No test, input or capture is submitted by this read-only probe.
            $session = Open-CvmVerifiedSession $target $binding
            try {
                $foreground = Invoke-CvmDesktop $session $binding $Action 'probe' ''
                if ($foreground -isnot [string] -and $foreground.State -eq 'refused') { Stop-Cvm $foreground.Code $foreground.Text }
                if ($foreground -isnot [string] -or $foreground -cnotin @('explorer','setup','other','none')) {
                    Stop-CvmDesktop $target.VM 'Wait a few seconds and try again. If it stays locked, run restart.'
                }
                return @{ unlocked = $true; foreground = [string]$foreground.PSObject.BaseObject }
            } finally { Close-CvmSession $session }
        }
        'acquire' {
            # Read-only status never rewrites the binding. Pin the observed checkpoint
            # under the operation lock and recheck it before saving the lease.
            # The same for the one with Linux, which a rebuilt checkpoint no longer has.
            $binding.PSObject.Properties.Remove('WslBaselineId')
            if ($target.WslBaseline) { $binding | Add-Member -NotePropertyName WslBaselineId -NotePropertyValue ([string]$target.WslBaseline.Id) }
            $binding.BaselineId = [string]$target.Baseline.Id
            $target = Get-CvmTarget $binding
            if ($Discard -and [string]$target.VM.State -eq 'Saved') { $null = Remove-VMSavedState -VM $target.VM; $target = Get-CvmTarget $binding }
            $on = [string]$target.VM.State -eq 'Running'
            if ([string]$target.VM.State -ne 'Off' -and -not ($Discard -and $on)) { Stop-Cvm 'vm_in_use' 'The test VM was switched on in the meantime. Nothing was reserved. Check status.' }
            if (-not $on) { Assert-CvmOff $target.VM.Id 'vm_in_use' }
            $binding.Lease = [pscustomobject]@{
                Owner = $Owner
                Run = [guid]::NewGuid().ToString('N')
                Phase = if ($on) { 'active' } else { 'reserved' }
                Pending = ''
                Agent = if ($Request) { [string]$Request.Agent } else { '' }
                Since = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            }
            if ($binding.ExchangeRoot) { $null = Get-CvmRunDirectory $binding }
        }
        { $_ -in @('push','pull','exec','desktop','screenshot') } { return Invoke-CvmFile $Root $binding $target $Action $Request }
        'release' { $binding.Lease = $null }
        'reconcile' {
            # Re-establish ownership of the observed power state. Do not
            # replay a transition or mark a disputed restart as successful.
            $interrupted = $binding.Lease.Pending
            if ([string]$target.VM.State -eq 'Running') {
                $seconds = if ($interrupted -in @('start','restart')) { $script:GuestStart } else { 60 }
                Close-CvmSession (Open-CvmVerifiedSession $target $binding $seconds)
                $target = Get-CvmTarget $binding
                if (-not (Test-CvmHeartbeat $target.VM)) {
                    Stop-Cvm 'state_changed' 'The test VM switched off during the check. Run reconcile again.'
                }
                $binding.Lease.Phase = 'active'
            } elseif ([string]$target.VM.State -eq 'Saved') {
                $binding.Lease.Phase = 'active'
            } elseif ($interrupted -notin @('restore','restore-wsl') -and
                      (Get-CvmLeaseValue $binding.Lease 'RestoredId') -eq [string]$target.Active.Id) {
                # The disk still belongs to this run. Keep its files usable.
                $binding.Lease.Phase = 'offline'
            } else {
                $binding.Lease.Phase = 'reserved'
            }
            $binding.Lease.Pending = ''
        }
        default {
            # An acknowledged recovery power-off must not turn a missing
            # process receipt into a completed operation. Keep its journal
            # entry until the owner reconciles against the powered-off VM.
            if ($Action -in @('shutdown','stop') -and $binding.Lease.Pending) {
                $null = Invoke-CvmPower $binding $Action
                return Get-CvmStatus (Get-CvmTarget $binding) $binding $Owner
            }
            $binding.Lease.Pending = $Action
            Save-CvmBinding $Root $binding
            try { $binding.Lease.Phase = Invoke-CvmPower $binding $Action }
            catch {
                if ($_.Exception.Data['CvmUnsent']) {
                    $binding.Lease.Pending = ''
                    Save-CvmBinding $Root $binding
                }
                throw
            }
            $binding.Lease.Pending = ''
            $target = Get-CvmTarget $binding
            if ($Action -in @('restore','restore-wsl') -and
                ($target.VM.State -ne 'Off' -or $binding.Lease.RestoredId -ne [string]$target.Active.Id)) {
                Stop-Cvm 'wrong_branch' 'The test VM changed right after the reset. Check status, then run reconcile.'
            }
        }
    }
    Save-CvmBinding $Root $binding
    $status = Get-CvmStatus $target $binding $Owner
    if ($Action -eq 'reconcile') { $status.reconciled = $interrupted }
    return $status
}
