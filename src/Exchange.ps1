# The operator supplies a private existing directory at pairing. Workloads
# select a flat filename only. They never supply a host path or command line.
function Resolve-CvmExchange([string] $Directory) {
    if (-not $Directory) { return '' }
    $item = Get-Item -LiteralPath $Directory -Force
    if ($item.PSProvider.Name -ne 'FileSystem' -or -not $item.PSIsContainer -or $null -eq $item.Parent) {
        Stop-Cvm 'invalid_exchange' 'The transfer folder of the adapter is missing or is a link. Open Windows to VM Agent Adapter from the Start menu and connect the VM again.'
    }
    for ($cursor = $item; $null -ne $cursor; $cursor = $cursor.Parent) {
        if ($cursor.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            Stop-Cvm 'invalid_exchange' 'The path of the transfer folder contains a link. Remove the link, then try again.'
        }
    }
    return $item.FullName
}

function Assert-CvmFileRequest([string] $Action, [string] $FileName, [string] $Sha256) {
    if ($FileName -notmatch '\A[a-z0-9][a-z0-9._-]{0,119}\z' -or $FileName.EndsWith('.') -or
        $FileName -match '^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\.|$)') {
        Stop-Cvm 'invalid_filename' 'Provide one short filename using letters, digits, dot, underscore or hyphen.'
    }
    if ($Action -eq 'screenshot' -and $FileName -notmatch '\.png$') {
        Stop-Cvm 'invalid_filename' 'Choose a PNG filename for screen capture.'
    }
    if ($Action -in @('exec','desktop') -and ($FileName -notmatch '\.ps1$' -or $Sha256 -notmatch '\A[a-f0-9]{64}\z')) {
        Stop-Cvm 'script_hash_required' 'Identify the reviewed guest PowerShell file with -FileName and -Sha256.'
    }
}

# Stops the recorded script and the programs it started. The start time
# protects an unrelated process that Windows gave the same number.
$script:GuestStop = {
    param($Job)
    if (-not (Test-Path -LiteralPath $Job -PathType Leaf)) { return 'none' }
    # A cut of the power can leave a damaged record. Nothing of that script runs any more.
    $record = [IO.File]::ReadAllText($Job)
    if ($record -notmatch '\A[0-9]{1,9} [0-9]+\z') { return 'none' }
    $id, $started = $record.Split(' ')
    $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    if (-not $process -or [string]$process.StartTime.ToUniversalTime().Ticks -ne $started) { return 'none' }
    $ErrorActionPreference = 'Continue'
    $null = & (Join-Path ([Environment]::SystemDirectory) 'taskkill.exe') /PID $process.Id /T /F 2>$null
    if ($process.WaitForExit(15000)) { return 'stopped' }
    return 'failed'
}

# Returns the end of a script's text without its control characters.
$script:GuestText = {
    param($File)
    $stream = [IO.File]::Open($File, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        $size = [int][Math]::Min($stream.Length, 16384)
        $cut = $stream.Length -gt $size
        $null = $stream.Seek(-$size, 'End')
        $bytes = [byte[]]::new($size)
        $count = 0
        while ($count -lt $size) {
            $read = $stream.Read($bytes, $count, $size - $count)
            if ($read -le 0) { break }
            $count += $read
        }
    } finally { $stream.Dispose() }
    $text = [Text.Encoding]::UTF8.GetString($bytes, 0, $count).Replace("`r`n", "`n")
    $text = ($text -replace '[\p{Cc}\p{Cf}-[\n\t]]', '').Trim()
    if ($text.Length -gt 4000) {
        $cut = $true
        $text = $text.Substring($text.Length - 4000)
        if ([char]::IsLowSurrogate($text[0])) { $text = $text.Substring(1) }
    }
    [pscustomobject]@{ Text = $text; Truncated = $cut }
}

# The mark tells the waiting command why its script ended.
$script:GuestCancel = {
    param($Run, $Stop, $Live)
    $ErrorActionPreference = 'Stop'
    $folder = Join-Path (Join-Path $env:LOCALAPPDATA 'WindowsToVmAgentAdapter') $Run
    [IO.File]::WriteAllText("$folder.cancel", '')
    $answer = & ([scriptblock]::Create($Stop)) "$folder.job"
    if ($answer -ne 'stopped' -or -not $Live) { [IO.File]::Delete("$folder.cancel") }
    if (-not $Live -and $answer -ne 'failed') {
        [IO.File]::Delete("$folder.job")
    }
    return $answer
}

# This block is sent by value to Windows through a verified session. The
# guest never selects the host destination. A transfer has a 1 GiB limit.
$script:GuestFile = {
    param($Run, $Leaf, $Mode, $Expected, $Stage, $Stop, $Read)
    $ErrorActionPreference = 'Stop'
    $folder = Join-Path (Join-Path $env:LOCALAPPDATA 'WindowsToVmAgentAdapter') $Run
    if ($Mode -eq 'prepare') { $null = [IO.Directory]::CreateDirectory($folder) }
    # No accepted filename starts with an exclamation mark.
    elseif (-not (Test-Path -LiteralPath $folder)) { return '!missing' }
    $directory = Get-Item -LiteralPath $folder -Force
    if (-not $directory.PSIsContainer -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Invalid run folder'
    }
    $path = Join-Path $folder $Leaf
    if ($Mode -eq 'prepare') {
        if (Test-Path -LiteralPath $path) { return '!exists' }
        return (Join-Path $folder $Stage)
    }
    $source = if ($Mode -eq 'commit') { Join-Path $folder $Stage } else { $path }
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { return '!missing' }
    $file = Get-Item -LiteralPath $source -Force
    if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid guest file' }
    if ($file.Length -gt 1GB) { return '!large' }
    $open = [IO.File]::Open($source, 'Open', 'Read', 'Read')
    try { $digest = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($open)).Replace('-', '') } finally { $open.Dispose() }
    if ($Mode -eq 'inspect') { return [pscustomobject]@{ Path = $path; Hash = $digest; Length = $file.Length } }
    if ($digest -ne $Expected) {
        if ($Mode -eq 'exec') { return 'hash_mismatch' }
        throw 'Guest hash mismatch'
    }
    if ($Mode -eq 'commit') {
        [IO.File]::Move($source, $path)
        # A test may cut the power at any moment. Without this Windows would keep the name and
        # the length for some seconds before the content is on the disk. The file has arrived
        # in any case, so another program that holds it for longer changes nothing.
        for ($try = 0; $try -lt 20; $try++) {
            try {
                $kept = [IO.File]::Open($path, 'Open', 'Write', 'ReadWrite, Delete')
                try { $kept.Flush($true) } finally { $kept.Dispose() }
                break
            } catch [IO.IOException] { [Threading.Thread]::Sleep(50) } catch [UnauthorizedAccessException] { break }
        }
        return $digest
    }
    if ($Mode -ne 'exec') { throw 'Invalid file operation' }

    # The child has no console input. Its text goes to a numbered file next to
    # the script. The caller gets the end of it. UTF-8 keeps every language.
    $number = 1
    while ([IO.File]::Exists("$path.$number.txt")) { $number++ }
    $log = "$path.$number.txt"
    $arguments = '/d /s /c "chcp 65001>nul & "' + (Join-Path $PSHOME 'powershell.exe') +
        '" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "' + $path + '" >"' + $log + '" 2>&1"'
    $job = "$folder.job"
    $child = [Diagnostics.Process]::new()
    try {
        # Nothing runs before this has succeeded, so its error is a plain refusal.
        try {
            [IO.File]::Delete("$folder.cancel")
            # Keep the process handle from creation to exit. Windows PowerShell 5.1
            # Start-Process -PassThru can lose the exit code of a short-lived child.
            $start = [Diagnostics.ProcessStartInfo]::new((Join-Path ([Environment]::SystemDirectory) 'cmd.exe'), $arguments)
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.WorkingDirectory = $folder
            $child.StartInfo = $start
            $null = $child.Start()
        } catch { return "launch_failed $($_.Exception.Message)" }
        # A script that has already ended needs no record.
        try { [IO.File]::WriteAllText($job, "$($child.Id) $($child.StartTime.ToUniversalTime().Ticks)") }
        catch [InvalidOperationException] { $null = $_ }
        $state = 'done'
        if (-not $child.WaitForExit(300000)) {
            $null = & ([scriptblock]::Create($Stop)) $job
            if (-not $child.WaitForExit(1000)) { return 'unknown' }
            $state = 'timeout'
        }
        if ([IO.File]::Exists("$folder.cancel")) { $state = 'cancelled'; [IO.File]::Delete("$folder.cancel") }
        $exitCode = $child.ExitCode
        if ($null -eq $exitCode) { return 'unknown' }
        $text = & ([scriptblock]::Create($Read)) $log
        if (-not $text.Text -and -not $text.Truncated) { [IO.File]::Delete($log); $log = '' }
        return [pscustomobject]@{
            State = $state; Code = [int]$exitCode; Output = $text.Text; Truncated = $text.Truncated
            File = if ($log) { [IO.Path]::GetFileName($log) } else { '' }
        }
    } finally {
        [IO.File]::Delete($job)
        $child.Dispose()
    }
}

function Get-CvmRunDirectory($Binding) {
    if (-not $Binding.ExchangeRoot) { Stop-Cvm 'exchange_disabled' 'The adapter has no transfer folder. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC.' }
    if ($Binding.Lease.Run -cnotmatch '\A[a-f0-9]{32}\z') { Stop-Cvm 'invalid_state' 'The record of this run is damaged. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC.' }
    $base = Resolve-CvmExchange $Binding.ExchangeRoot
    $folder = Join-Path $base $Binding.Lease.Run
    $null = [IO.Directory]::CreateDirectory($folder)
    return Resolve-CvmExchange $folder
}

# The VM's end of the direct channel. Windows there listens for this PC only, and the
# first answer on the line is the word "ready". Channel.cs is the other end.
$script:GuestChannel = {
    param($Path, [long] $Length, [guid] $Service, [byte[]] $Secret, [bool] $Take, [guid] $Peer)
    $ErrorActionPreference = 'Stop'
    class CvmPlace : Net.EndPoint {
        [guid] $Vm; [guid] $Service
        CvmPlace([guid] $vm, [guid] $service) { $this.Vm = $vm; $this.Service = $service }
        [Net.Sockets.AddressFamily] get_AddressFamily() { return [Net.Sockets.AddressFamily]34 }
        [Net.EndPoint] Create([Net.SocketAddress] $address) { return $this }
        [Net.SocketAddress] Serialize() {
            $address = [Net.SocketAddress]::new([Net.Sockets.AddressFamily]34, 36)
            $bytes = $this.Vm.ToByteArray() + $this.Service.ToByteArray()
            for ($i = 0; $i -lt 32; $i++) { $address[4 + $i] = $bytes[$i] }
            return $address
        }
    }
    $listener = [Net.Sockets.Socket]::new([Net.Sockets.AddressFamily]34, 1, 1)
    $line = $file = $null
    try {
        $listener.Bind([CvmPlace]::new($Peer, $Service))
        $listener.Listen(1)
        $going = $listener.BeginAccept($null, $null)
        'ready'
        if (-not $going.AsyncWaitHandle.WaitOne(10000)) { throw 'Nobody connected' }
        $line = $listener.EndAccept($going)
        $line.SendTimeout = $line.ReceiveTimeout = 30000
        $null = $line.Send($Secret, 0, 32, 0)
        $block = [byte[]]::new(1MB)
        for ($got = 0; $got -lt 32; $got += $read) { $read = $line.Receive($block, $got, 32 - $got, 0); if ($read -le 0) { throw 'The line ended' } }
        for ($i = 0; $i -lt 32; $i++) { if ($block[$i] -ne $Secret[32 + $i]) { throw 'Wrong word' } }
        $file = if ($Take) { [IO.File]::Open($Path, 'CreateNew', 'Write', 'None') } else { [IO.File]::Open($Path, 'Open', 'Read', 'Read') }
        $left = $Length
        while ($left -gt 0) {
            $size = [int][Math]::Min($left, $block.Length)
            if ($Take) {
                $size = $line.Receive($block, 0, $size, 0)
                if ($size -le 0) { throw 'The line ended' }
                $file.Write($block, 0, $size)
            } else {
                $size = $file.Read($block, 0, $size)
                if ($size -le 0) { throw 'The file changed' }
                for ($sent = 0; $sent -lt $size; $sent += $more) { $more = $line.Send($block, $sent, $size - $sent, 0) }
            }
            $left -= $size
        }
        $file.Dispose(); $file = $null
        if ($Take) { $null = $line.Send([byte[]]::new(1)) }
        else {
            $line.Shutdown('Send')
            $null = $line.Receive($block, 0, 1, 0)
        }
        'done'
    } finally {
        if ($file) { $file.Dispose() }
        if ($line) { $line.Close() }
        $listener.Close()
    }
}

# One part of a file through the session itself. It is the way for small files, and for
# every file when the direct channel does not open.
$script:GuestPart = {
    param($Path, [long] $Start, [int] $Size, [byte[]] $Bytes)
    $ErrorActionPreference = 'Stop'
    $take = $null -ne $Bytes
    $file = if ($take) { [IO.File]::Open($Path, $(if ($Start) { 'Open' } else { 'CreateNew' }), 'Write', 'None') } else { [IO.File]::Open($Path, 'Open', 'Read', 'Read') }
    try {
        $null = $file.Seek($Start, 'Begin')
        if ($take) { $file.Write($Bytes, 0, $Bytes.Length); return $Bytes.Length }
        $part = [byte[]]::new($Size)
        for ($got = 0; $got -lt $Size; $got += $read) { $read = $file.Read($part, $got, $Size - $got); if ($read -le 0) { throw 'The file changed' } }
        return ,$part
    } finally { $file.Dispose() }
}
$script:PartSize = 2MB

# Copies over the direct channel. False means that it did not work here. Nothing is lost
# then, because the other way starts the file again.
function Copy-CvmChannel($Session, [string] $Local, [string] $Remote, [long] $Length, [bool] $Send) {
    $shell = $null
    $good = $false
    try {
        $service = [guid]::NewGuid()
        $secret = [WindowsToVm.Channel]::Secret()
        $shell = [powershell]::Create()
        $shell.Runspace = $Session.Runspace
        $null = $shell.AddScript($script:GuestChannel.ToString(), $true).AddArgument($Remote).AddArgument($Length).AddArgument($service)
        # Only the PC that carries this VM can reach the listener.
        $null = $shell.AddArgument($secret).AddArgument($Send).AddArgument([guid]'a42e7cda-d03f-480c-9cc2-a4de20abb878')
        $said = [Management.Automation.PSDataCollection[psobject]]::new()
        $none = [Management.Automation.PSDataCollection[psobject]]::new()
        $none.Complete()
        $going = $shell.BeginInvoke($none, $said)
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (-not $said.Count) {
            if ($going.IsCompleted -or $timer.Elapsed.TotalSeconds -gt 20) { return $false }
            Start-Sleep -Milliseconds 5
        }
        [WindowsToVm.Channel]::Copy([guid]$Session.VMId, $service, $secret, $Local, $Length, $Send)
        if (-not $going.AsyncWaitHandle.WaitOne(30000)) { return $false }
        $null = $shell.EndInvoke($going)
        $good = $said.Count -eq 2 -and [string]$said[1] -ceq 'done'
        return $good
    } catch { return $false } finally {
        if ($shell) {
            # The listener gives up by itself after ten seconds. The session is free again
            # when it has ended.
            if (-not $good -and $going) {
                $null = $going.AsyncWaitHandle.WaitOne(15000)
                if (-not $going.IsCompleted) { $null = $shell.BeginStop($null, $null); $Session.Runspace.CloseAsync(); $global:CvmKept = $null }
            }
            if (-not $going -or $going.IsCompleted) { $shell.Dispose() }
        }
    }
}

# Both directions. The caller checks the SHA-256 of the result.
function Copy-CvmBytes($Session, [string] $Local, [string] $Remote, [long] $Length, [bool] $Send) {
    $closed = Get-Variable -Name CvmNoChannel -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($Length -gt $script:PartSize -and $closed -ne [string]$Session.VMId) {
        if (Copy-CvmChannel $Session $Local $Remote $Length $Send) { return }
        # Ask for it once in each connection, not for every file.
        $global:CvmNoChannel = [string]$Session.VMId
        if ($Send) { $null = Invoke-CvmTimed $Session { param($Path) [IO.File]::Delete($Path) } @($Remote) 60 } else { [IO.File]::Delete($Local) }
    }
    $file = if ($Send) { [IO.File]::Open($Local, 'Open', 'Read', 'Read') } else { [IO.File]::Open($Local, 'CreateNew', 'Write', 'None') }
    try {
        $start = [long]0
        do {
            $size = [int][Math]::Min($Length - $start, $script:PartSize)
            if ($Send) {
                $part = [byte[]]::new($size)
                for ($got = 0; $got -lt $size; $got += $read) { $read = $file.Read($part, $got, $size - $got); if ($read -le 0) { throw 'The file changed' } }
                $null = Invoke-CvmTimed $Session $script:GuestPart @($Remote, $start, $size, $part) 120
            } elseif ($size) {
                $part = [byte[]]@(Invoke-CvmTimed $Session $script:GuestPart @($Remote, $start, $size, $null) 120)[0].PSObject.BaseObject
                $file.Write($part, 0, $part.Length)
            }
            $start += $size
        } while ($start -lt $Length)
    } finally { $file.Dispose() }
}

function Send-CvmFile($Session, $Run, $Path, $Leaf) {
    $source = Get-Item -LiteralPath $Path -Force
    if ($source.PSIsContainer -or ($source.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $source.Length -gt 1GB) {
        Stop-Cvm 'invalid_source' 'Choose one ordinary file of up to 1 GB.'
    }
    $digest = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    $stage = [guid]::NewGuid().ToString('N') + '.partial'
    $remote = Invoke-CvmTimed $Session $script:GuestFile @($Run,$Leaf,'prepare',$null,$stage) 60
    if ($remote -ceq '!exists') {
        Stop-Cvm 'guest_file_exists' "$Leaf is already in the test VM for this run. Send the file under a new name."
    }
    Copy-CvmBytes $Session $Path ([string]$remote) $source.Length $true
    $receipt = Invoke-CvmTimed $Session $script:GuestFile @($Run,$Leaf,'commit',$digest,$stage) 300
    if ($receipt -ne $digest) { Stop-Cvm 'transfer_mismatch' 'The file did not arrive whole in the test VM. Send it again under a new name.' }
    return @{ sha256 = $digest; bytes = $source.Length }
}

function Receive-CvmFile($Session, $Run, $Path, $Leaf) {
    if (Test-Path -LiteralPath $Path) { Stop-Cvm 'destination_exists' 'Move the previous result aside before collecting this file.' }
    $file = Invoke-CvmTimed $Session $script:GuestFile @($Run,$Leaf,'inspect') 300 | Select-Object -First 1
    if ($file -is [string] -and $file -ceq '!missing') {
        Stop-Cvm 'guest_file_missing' "$Leaf is not in this run's folder in the test VM. Check the name and that the script created it."
    }
    if ($file -is [string] -and $file -ceq '!large') { Stop-Cvm 'file_too_large' "$Leaf is larger than 1 GB. Split it in the test VM first." }
    return Copy-CvmGuestFile $Session $file $Path
}

function Copy-CvmGuestFile($Session, $File, $Path, [long] $Limit = 1GB) {
    $stage = Join-Path ([IO.Path]::GetDirectoryName($Path)) ([guid]::NewGuid().ToString('N') + '.partial')
    if ($file.Length -lt 0 -or $file.Length -gt $Limit -or $file.Hash -notmatch '\A[a-f0-9]{64}\z') {
        Stop-Cvm 'invalid_result' 'The test VM gave no usable answer about this file. Nothing was saved. Try again.'
    }
    try {
        Copy-CvmBytes $Session $stage ([string]$file.Path) $file.Length $false
        $digest = (Get-FileHash -LiteralPath $stage -Algorithm SHA256).Hash
        if ($file.Hash -ne $digest -or $file.Length -ne (Get-Item -LiteralPath $stage).Length) {
            Stop-Cvm 'transfer_mismatch' 'The file did not arrive whole. Nothing was saved. Try again.'
        }
        [IO.File]::Move($stage, $Path)
    } finally {
        if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) }
    }
    return @{ sha256 = $digest; bytes = $file.Length }
}

function Invoke-CvmFile($Root, $Binding, $Target, $Action, $Request) {
    $leaf = $Request.FileName
    Assert-CvmFileRequest $Action $leaf $Request.Sha256
    $folder = Get-CvmRunDirectory $Binding
    $path = Join-Path $folder $leaf
    $run = $Binding.Lease.Run
    $session = Open-CvmVerifiedSession $Target $Binding
    try {
        switch ($Action) {
            'push' { return Send-CvmFile $session $run $path $leaf }
            'pull' { return Receive-CvmFile $session $run $path $leaf }
            { $_ -in @('exec','desktop','screenshot') } {
                $Binding.Lease.Pending = $Action
                Save-CvmBinding $Root $Binding
                try {
                    $code = if ($Action -eq 'exec') {
                        # The script itself may take five minutes.
                        Invoke-CvmTimed $session $script:GuestFile @($run,$leaf,'exec',$Request.Sha256,$null,$script:GuestStop.ToString(),$script:GuestText.ToString()) 420
                    } else {
                        Invoke-CvmDesktop $session $Binding $Action $leaf $Request.Sha256
                    }
                } catch {
                    # Here nothing has reached the test VM.
                    if ($_.Exception.Data['CvmCode'] -in 'helper_removed','helper_unavailable') {
                        $Binding.Lease.Pending = ''
                        Save-CvmBinding $Root $Binding
                        throw
                    }
                    Stop-Cvm 'guest_interrupted' "The script did not report how it ended. It may still be running. Run cancel to stop it. The files stay in the test VM. Reported: $(Get-CvmReason $_.Exception)"
                }
                if ($code -is [string] -and ($code -in @('unavailable','!missing','!large') -or $code -clike 'launch_failed*')) {
                    $Binding.Lease.Pending = ''
                    Save-CvmBinding $Root $Binding
                    if ($code -eq '!missing') { Stop-Cvm 'script_missing' "$leaf is not in the test VM. Push it first." }
                    if ($code -eq '!large') { Stop-Cvm 'file_too_large' "$leaf is larger than 1 GB." }
                    if ($code -clike 'launch_failed*') { Stop-Cvm 'launch_failed' "Windows in the test VM could not start the script. Nothing ran. Run restart, then try again. Windows reported: $($code.Substring(13).Trim())" }
                    Stop-CvmDesktop $Target.VM 'Wait a few seconds and run desktop-check. If it stays locked, run restart.'
                }
                if ($code -is [string] -and $code -eq 'hash_mismatch') {
                    $Binding.Lease.Pending = ''
                    Save-CvmBinding $Root $Binding
                    Stop-Cvm 'script_changed' 'The script in the test VM has another SHA-256 than the one you gave. It was not started. Push the right file under a new name.'
                }
                # A capture returns a number. A script returns its text too.
                $done = if ($code -is [int]) { @{ State = 'done'; Code = $code; Output = ''; File = ''; Truncated = $false } } else { $code }
                if ($null -eq $done -or $done -is [string] -or $done -is [array]) {
                    Stop-Cvm 'uncertain_exit' 'The test VM did not say how the script ended. It may still be running. Run cancel to stop it. The files stay in the test VM.'
                }
                $Binding.Lease.Pending = ''
                Save-CvmBinding $Root $Binding
                if ($done.State -eq 'refused') { Stop-Cvm $done.Code $done.Text }
                # Windows PowerShell decorates remote values with host and
                # runspace properties. Emit the plain values, even on failure.
                $result = [ordered]@{ exitCode = $done.Code.PSObject.BaseObject }
                if ($done.Output) {
                    $result.output = $done.Output.PSObject.BaseObject
                    $result.outputFile = $done.File.PSObject.BaseObject
                    $result.truncated = [bool]$done.Truncated
                }
                if ($done.State -eq 'timeout') {
                    Stop-Cvm 'guest_timeout' 'The script was still running after five minutes, so it was stopped. A program that it opened separately may still be running.' $result
                }
                if ($done.State -eq 'cancelled') { Stop-Cvm 'cancelled' 'The script was stopped by cancel.' $result }
                return $result
            }
        }
    } finally {
        Close-CvmSession $session
    }
}

# Live means that the script's own command is still waiting. That command then
# reports the result. Otherwise this call settles the unfinished operation.
function Stop-CvmScript([string] $Root, $Binding, $Target, [bool] $Live) {
    $session = Open-CvmVerifiedSession $Target $Binding
    try {
        $answer = Invoke-CvmTimed $session $script:GuestCancel @($Binding.Lease.Run,$script:GuestStop.ToString(),$Live) 60
    } finally {
        Close-CvmSession $session
    }
    if ($answer -cnotin @('stopped','none')) {
        Stop-Cvm 'cancel_failed' 'Windows could not stop the script. Run shutdown -Discard, reconcile and start. The files stay in the test VM.'
    }
    if ($Live -and $answer -cne 'stopped') {
        Stop-Cvm 'nothing_running' 'The script has not started yet or has just ended. Check status.'
    }
    if (-not $Live) {
        $Binding.Lease.Pending = ''
        Save-CvmBinding $Root $Binding
    }
    return @{ cancelled = $answer -ceq 'stopped' }
}
