# Local administrator actions behind "Free the test VM". The pipe refuses
# every name in this file, so no agent request can reach them.

# Copies one run's files into a single ZIP beside its folder in the guest.
$script:GuestArchive = {
    param($Run)
    $ErrorActionPreference = 'Stop'
    $base = Join-Path $env:LOCALAPPDATA 'WindowsToVmAgentAdapter'
    $folder = Join-Path $base $Run
    $path = Join-Path $base ($Run + '.zip')
    $files = 0
    $skipped = 0
    if (Test-Path -LiteralPath $folder -PathType Container) {
        Add-Type -AssemblyName System.IO.Compression
        $stream = [IO.File]::Open($path, 'Create', 'ReadWrite', 'None')
        $archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create)
        try {
            $pending = [Collections.Generic.Stack[string]]::new()
            $pending.Push($folder)
            while ($pending.Count) {
                foreach ($item in Get-ChildItem -LiteralPath $pending.Pop() -Force) {
                    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { $skipped++; continue }
                    if ($item.PSIsContainer) { $pending.Push($item.FullName); continue }
                    # An open file is normal while a test is still running.
                    try { $source = [IO.File]::Open($item.FullName, 'Open', 'Read', 'ReadWrite, Delete') }
                    catch { $skipped++; continue }
                    try {
                        $entry = $archive.CreateEntry($item.FullName.Substring($folder.Length + 1).Replace('\', '/'))
                        $target = $entry.Open()
                        try { $source.CopyTo($target); $files++ } finally { $target.Dispose() }
                    } finally { $source.Dispose() }
                }
            }
        } finally {
            $archive.Dispose()
            $stream.Dispose()
        }
    }
    if (-not $files) { return [pscustomobject]@{ Files = 0; Skipped = $skipped; Path = ''; Hash = ''; Length = 0 } }
    return [pscustomobject]@{
        Files = $files; Skipped = $skipped; Path = $path
        Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        Length = (Get-Item -LiteralPath $path).Length
    }
}

function Test-CvmRunFiles($Binding, $VM) {
    # The files exist only on the disk that belongs to this run's restore.
    if ($Binding.Lease.Phase -notin @('active','offline') -and $Binding.Lease.Pending -ne 'start') { return $false }
    $restored = Get-CvmLeaseValue $Binding.Lease 'RestoredId'
    $parent = @(Get-VMSnapshot -ParentOf $VM)
    return $parent.Count -eq 1 -and $null -ne $parent[0] -and $restored -eq [string]$parent[0].Id
}

# The VM's own ID decides. A renamed or moved VM is still the same one, and
# $null means that somebody deleted it. A run cannot go on without its VM.
function Get-CvmFreeMachine($Binding) {
    $found = @(Get-VM -ErrorAction Stop | Where-Object { [string]$_.Id -eq [string]$Binding.VMId })
    if ($found.Count) { return $found[0] }
    return $null
}

function Wait-CvmFreeState($Binding, [string] $State, [int] $Seconds) {
    for ($look = 0; $look -le $Seconds; $look++) {
        $vm = Get-CvmFreeMachine $Binding
        if (-not $vm) { return $null }
        if ($State -eq 'Off' -and [string]$vm.State -eq 'Off') { return $vm }
        if ($State -eq 'Running' -and (Test-CvmHeartbeat $vm)) { return $vm }
        Start-Sleep -Seconds 1
    }
    return $null
}

function Save-CvmRunFiles([string] $Root, $Binding, [string] $Destination) {
    $vm = Get-CvmFreeMachine $Binding
    if (-not $vm -or -not (Test-CvmRunFiles $Binding $vm)) { return @{ files = 0; skipped = 0 } }
    if ([string]$vm.State -in @('Off','Saved')) {
        $null = Start-VM -VM $vm -Confirm:$false
        # The owner can continue this run if the user stops here.
        $Binding.Lease.Phase = 'active'
        Save-CvmBinding $Root $Binding
    }
    $vm = Wait-CvmFreeState $Binding 'Running' 120
    if (-not $vm) { Stop-Cvm 'state_timeout' 'The test VM did not start in two minutes.' }
    $session = Open-CvmVerifiedSession ([pscustomobject]@{ VM = $vm }) $Binding $script:GuestStart
    try {
        $file = Invoke-Command -Session $session -ScriptBlock $script:GuestArchive -ArgumentList $Binding.Lease.Run
        if ($file.Files) { $null = Copy-CvmGuestFile $session $file $Destination ([long]::MaxValue) }
        return @{ files = [int]$file.Files; skipped = [int]$file.Skipped }
    } finally {
        Remove-PSSession -Session $session
    }
}

function Clear-CvmReservation([string] $Root, $Binding) {
    $vm = Get-CvmFreeMachine $Binding
    if ($vm) {
        # A paused VM waits for the user or for free space on the PC's disk.
        # In every other state it may be going down already.
        $seconds = if ([string]$vm.State -like 'Paused*') { 0 } else { 15 }
        if ([string]$vm.State -eq 'Saved') { $null = Remove-VMSavedState -VM $vm }
        elseif ([string]$vm.State -eq 'Running') {
            # Ask Windows first. The user has already accepted that open programs
            # close, so a guest that refuses or cannot answer is switched off.
            try { Request-CvmShutdown $Binding ([pscustomobject]@{ VM = $vm }); $seconds = 60 } catch {
                # Any other failure means that Windows never received the request.
                if ($_.Exception.Data['CvmCode'] -eq 'shutdown_refused') { $seconds = 60 }
            }
        }
        if (-not (Wait-CvmFreeState $Binding 'Off' $seconds)) {
            $vm = Get-CvmFreeMachine $Binding
            if ($vm -and [string]$vm.State -ne 'Off') { $null = Stop-VM -VM $vm -TurnOff -Confirm:$false }
        }
        if ((Get-CvmFreeMachine $Binding) -and -not (Wait-CvmFreeState $Binding 'Off' 60)) {
            Stop-Cvm 'state_timeout' 'The test VM did not switch off. It is still reserved.'
        }
    }
    $Binding.Lease = $null
    Save-CvmBinding $Root $Binding
    return @{ freed = $true }
}

function Invoke-CvmFree([string] $Root, [string] $Action, [string] $Run, [string] $Destination) {
    $binding = Read-CvmBinding $Root
    if ($Action -eq 'free-check') {
        $vm = Get-CvmFreeMachine $binding
        $result = [ordered]@{ reserved = $null -ne $binding.Lease; state = if ($vm) { [string]$vm.State } else { 'Missing' } }
        if ($binding.Lease) {
            $result.run = $binding.Lease.Run
            $result.agent = Get-CvmLeaseValue $binding.Lease 'Agent'
            $result.since = Get-CvmSince $binding.Lease
            $result.files = $null -ne $vm -and (Test-CvmRunFiles $binding $vm)
        }
        return $result
    }
    # The window can stay open for a long time. Act only on the run it showed.
    if (-not $binding.Lease -or $binding.Lease.Run -cne $Run) {
        Stop-Cvm 'run_changed' 'Someone else started using the test VM in the meantime.'
    }
    if ($Action -eq 'free-save') { return Save-CvmRunFiles $Root $binding $Destination }
    return Clear-CvmReservation $Root $binding
}
