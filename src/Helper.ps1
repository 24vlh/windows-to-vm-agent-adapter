# One verified connection stays open during a run. Opening one takes about
# four seconds, so every command of the service shares it.
function Get-CvmKept($Binding) {
    $kept = Get-Variable -Name CvmKept -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $kept -and $null -ne $Binding.Lease -and $kept.Run -ceq $Binding.Lease.Run -and
        [string]$kept.Session.State -eq 'Opened') { return $kept }
}

# Only the service keeps a connection. Setup and the window close theirs.
function Set-CvmKept($Binding, $Session) {
    if (-not (Get-Variable -Name CvmKeep -Scope Global -ValueOnly -ErrorAction SilentlyContinue)) { return }
    Clear-CvmKept
    $global:CvmKept = @{ Run = $Binding.Lease.Run; Session = $Session; Helper = $false }
}

function Clear-CvmKept {
    $kept = Get-Variable -Name CvmKept -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $kept) {
        $global:CvmKept = $null
        Remove-PSSession -Session $kept.Session -ErrorAction SilentlyContinue
    }
}

function Close-CvmSession($Session) {
    $kept = Get-Variable -Name CvmKept -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $kept -and $kept.Session.InstanceId -eq $Session.InstanceId -and [string]$Session.State -eq 'Opened') { return }
    Remove-PSSession -Session $Session -ErrorAction SilentlyContinue
}

# Starts the helper in the signed-in console, or finds the one that this run
# already has. The helper ends with the test VM.
$script:GuestHelperStart = {
    param($Run, $Sid, $Image, $Removed)
    $ErrorActionPreference = 'Stop'
    # The registry and COM answer at once in a Windows that has just started. CIM and the
    # commands for tasks need seconds there.
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $model = [Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\HARDWARE\DESCRIPTION\System\BIOS', 'SystemProductName', '')
    if ($id.User.Value -ne $Sid -or $model -ne 'Virtual Machine') { return 'unavailable' }
    # The desktop accepts apps only after the shell of this account has started. The
    # helper itself checks that the desktop is in front and unlocked.
    if (-not @(Get-Process -Name explorer -IncludeUserName -ErrorAction SilentlyContinue | Where-Object UserName -eq $id.Name)) { return 'unavailable' }
    $folder = Join-Path (Join-Path $env:LOCALAPPDATA 'WindowsToVmAgentAdapter') $Run
    $null = [IO.Directory]::CreateDirectory($folder)
    if ((Get-Item -LiteralPath $folder).Attributes -band [IO.FileAttributes]::ReparsePoint) { return 'unavailable' }
    function Connect-Helper($Name, $Wait) {
        $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', "VmAgentHelper-$Name", [IO.Pipes.PipeDirection]::InOut)
        try { $pipe.Connect($Wait); $global:CvmPipe = $pipe; return $true }
        catch { $pipe.Dispose(); return $false }
    }
    $record = "$folder.helper"
    if ([IO.File]::Exists($record)) {
        $name, $process = [IO.File]::ReadAllText($record).Split(' ')
        $old = Get-Process -Id ([int]$process) -ErrorAction SilentlyContinue | Where-Object ProcessName -eq $name
        if ($old) {
            # It can still be busy with a step from before.
            if (Connect-Helper $name 25000) { return 'ready' }
            # It does not answer any more. End it, so that it does nothing later.
            Stop-Process -InputObject $old -Force
        }
    }
    $name = [guid]::NewGuid().ToString('N')
    $program = Join-Path (Split-Path $folder) "$name.exe"
    $since = (Get-Date).AddSeconds(-5)
    [IO.File]::WriteAllBytes($program, [Convert]::FromBase64String($Image))
    # Administrator rights let it use the windows of installers too. The apps
    # that it starts get normal rights unless the test asks for more.
    $tasks = New-Object -ComObject Schedule.Service
    $tasks.Connect()
    $task = $tasks.NewTask(0)
    $task.Principal.UserId = $Sid
    $task.Principal.LogonType = 3  # The signed-in desktop.
    $task.Principal.RunLevel = 1   # Highest.
    $task.Settings.Priority = 4
    $task.Settings.ExecutionTimeLimit = 'PT0S'
    $task.Settings.DisallowStartIfOnBatteries = $false
    $task.Settings.StopIfGoingOnBatteries = $false
    $action = $task.Actions.Create(0)
    $action.Path = $program
    $action.Arguments = "$name `"$folder`""
    $action.WorkingDirectory = $folder
    $null = $tasks.GetFolder('\').RegisterTaskDefinition("VmAgentHelper-$name", $task, 2, $null, $null, 3).Run($null)
    if (-not (Connect-Helper $name 20000)) {
        if ([IO.File]::Exists($program)) { return 'unavailable' }
        return 'removed ' + (& ([scriptblock]::Create($Removed)) $name $since)
    }
    [IO.File]::WriteAllText($record, "$name $((Get-Process -Name $name).Id)")
    return 'ready'
}

$script:GuestHelperCall = {
    param([byte[]] $Body)
    $ErrorActionPreference = 'Stop'
    $pipe = $global:CvmPipe
    if ($null -eq $pipe -or -not $pipe.IsConnected) { return 'closed' }
    $pipe.Write([BitConverter]::GetBytes($Body.Length), 0, 4)
    $pipe.Write($Body, 0, $Body.Length)
    $pipe.Flush()
    $read = {
        param($Count)
        $data = [byte[]]::new($Count)
        $done = 0
        while ($done -lt $Count) {
            $n = $pipe.Read($data, $done, $Count - $done)
            if ($n -le 0) { throw [IO.EndOfStreamException]::new() }
            $done += $n
        }
        return ,$data
    }
    $sizes = & $read 8
    $text = & $read ([BitConverter]::ToInt32($sizes, 0))
    $length = [BitConverter]::ToInt32($sizes, 4)
    # Keep the type. An untyped empty value does not survive the connection.
    [byte[]] $picture = @()
    if ($length) { $picture = & $read $length }
    return @{ Text = [Text.Encoding]::UTF8.GetString($text); Picture = $picture }
}

# Runs a script in the test VM with a time limit. Windows there can stop
# answering for good. The service must stay usable then.
function Invoke-CvmTimed($Session, [scriptblock] $Script, [object[]] $Arguments, [int] $Seconds) {
    $shell = [powershell]::Create()
    $shell.Runspace = $Session.Runspace
    # Every script has its own scope. In a shared one a typed name of one script, such as
    # [long] $Start, changes what the next one may keep under that name.
    $null = $shell.AddScript($Script.ToString(), $true)
    foreach ($argument in $Arguments) { $null = $shell.AddArgument($argument) }
    $going = $shell.BeginInvoke()
    if (-not $going.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds($Seconds))) {
        # Both can wait for the test VM too, so do not wait for them.
        $null = $shell.BeginStop($null, $null)
        $Session.Runspace.CloseAsync()
        $global:CvmKept = $null
        Stop-Cvm 'step_uncertain' "The test VM did not answer for $Seconds seconds. The step may have taken effect. Use see. If Windows still does not answer, use end and begin again."
    }
    try {
        $answer = $shell.EndInvoke($going)
        if ($shell.Streams.Error.Count) { throw $shell.Streams.Error[0].Exception }
        return $answer
    } finally { $shell.Dispose() }
}

# Runs one request in the helper. A request that was sent is never repeated.
function Invoke-CvmHelper([string] $Root, [string] $Owner, [byte[]] $Body) {
    $binding = Read-CvmBinding $Root
    $kept = Get-CvmKept $binding
    if ($null -eq $kept) {
        $target = Get-CvmTarget $binding
        Assert-CvmTransition $binding.Lease 'desktop-check' ([string]$target.VM.State) $false
        $null = Open-CvmVerifiedSession $target $binding
        $kept = Get-CvmKept $binding
        if ($null -eq $kept) { Stop-Cvm 'helper_unavailable' 'The connection to the test VM did not stay open. Nothing was done in the test VM. Try again.' }
    } else {
        # The open connection belongs to this run's VM. Check only the owner.
        Assert-CvmTransition $binding.Lease 'desktop-check' 'Running' $false
    }
    return Send-CvmHelper $kept $binding $Body
}

# Starts the helper when it is not there yet, and gives it one request.
function Send-CvmHelper($Kept, $Binding, [byte[]] $Body) {
    for ($try = 0; $try -lt 2; $try++) {
        if (-not $kept.Helper) {
            try {
                $state = Invoke-CvmTimed $kept.Session $script:GuestHelperStart @($binding.Lease.Run,$binding.Sid,
                    [WindowsToVm.GuestImage]::Base64('Helper.exe'),$script:GuestRemoved.ToString()) 60
            } catch {
                Clear-CvmKept
                Stop-Cvm 'helper_unavailable' 'The connection to the test VM ended before this step. Nothing was done in the test VM. Try again. If this stays, use end, then begin.'
            }
            if ($state -clike 'removed *') {
                Stop-Cvm 'helper_removed' "Something in the test VM removed the helper of the tools, so nothing was done. $($state.Substring(8)) exec, push and pull of the cvm command do not need it."
            }
            if ($state -cne 'ready') {
                Stop-Cvm 'desktop_unavailable' 'The Windows desktop in the test VM is locked or not ready. Wait a few seconds and try again.'
            }
            $kept.Helper = $true
        }
        try {
            $answer = Invoke-CvmTimed $kept.Session $script:GuestHelperCall @(,$Body) 110
            if ($answer -isnot [string]) { return @{ Text = [string]$answer.Text; Picture = [byte[]]$answer.Picture } }
        } catch {
            if ($_.Exception.Data['CvmCode']) { throw }
            Clear-CvmKept
            Stop-Cvm 'step_uncertain' 'The connection to the test VM ended during this step. It may have taken effect. Use see before you repeat it.'
        }
        # The helper has ended and did not get this request.
        $kept.Helper = $false
    }
    Stop-Cvm 'helper_unavailable' 'The helper in the test VM does not stay open. Use begin to continue this run.'
}
