# These probes run only on a PowerShell Direct session selected by VM ID.
$script:GuestIdentity = {
    param([bool] $Setup)
    $ErrorActionPreference = 'Stop'
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($id)
    $windows = 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $read = { param($Key, $Name) [string][Microsoft.Win32.Registry]::GetValue($Key, $Name, '') }
    # Only the setup asks who is signed in. CIM needs seconds in a Windows that has just started.
    $console = if ($Setup) { (Get-CimInstance -ClassName Win32_ComputerSystem).UserName } else { '' }
    [pscustomobject]@{
        Computer = $env:COMPUTERNAME
        User = $env:USERNAME
        Sid = $id.User.Value
        Local = $id.Name -eq "$env:COMPUTERNAME\$env:USERNAME"
        Administrator = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        Windows11x64 = ((& $read $windows 'InstallationType') -eq 'Client' -and [int](& $read $windows 'CurrentBuildNumber') -ge 22000 -and
            $env:PROCESSOR_ARCHITECTURE -eq 'AMD64')
        ConsoleUserMatches = $id.Name -eq $console
        AutologonConfigured = ((& $read "$windows\Winlogon" 'AutoAdminLogon') -eq '1' -and
            (& $read "$windows\Winlogon" 'DefaultUserName') -eq $env:USERNAME)
    }
}

# Windows in the VM can take a connection and never answer. This waits only for
# its time limit. The connection lives in a PowerShell space of its own, which
# must stay open as long as the connection.
$script:GuestSilent = 'No answer in time'
function Open-CvmSpace {
    $space = Get-Variable -Name CvmSpace -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $space -and [string]$space.RunspaceStateInfo.State -eq 'Opened') { return $space }
    $space = [runspacefactory]::CreateRunspace()
    try {
        $space.Open()
        # Take the Hyper-V module that this service has checked. Loading it takes seconds.
        $module = Get-Module -Name Hyper-V
        if ($module) {
            $shell = [powershell]::Create()
            $shell.Runspace = $space
            try { $null = $shell.AddCommand('Import-Module').AddParameter('Name', $module.Path).AddParameter('ErrorAction', 'Stop').Invoke() } finally { $shell.Dispose() }
        }
    } catch {
        $space.Dispose()
        throw
    }
    $global:CvmSpace = $space
    return $space
}

function Connect-CvmGuest([guid] $Id, [pscredential] $Credential, [int] $Seconds) {
    $shell = [powershell]::Create()
    $shell.Runspace = Open-CvmSpace
    $null = $shell.AddScript('param($Id, $Credential) $ErrorActionPreference = "Stop"; New-PSSession -VMId $Id -Credential $Credential')
    $null = $shell.AddArgument($Id).AddArgument($Credential)
    $going = $shell.BeginInvoke()
    if (-not $going.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds($Seconds))) {
        $null = $shell.BeginStop($null, $null)
        $global:CvmSpace = $null
        throw $script:GuestSilent
    }
    try { return $shell.EndInvoke($going) } finally { $shell.Dispose() }
}

# What went wrong first, and its text in one short line.
function Get-CvmCause($Problem) {
    while ($Problem.InnerException) { $Problem = $Problem.InnerException }
    if ($Problem -is [Management.Automation.RuntimeException] -and $Problem.ErrorRecord) { $Problem = $Problem.ErrorRecord.Exception }
    return $Problem
}

function Get-CvmReason($Problem) {
    $text = ((Get-CvmCause $Problem).Message -replace '[\s\p{C}]+', ' ').Trim()
    if ($text.Length -gt 300) { $text = $text.Substring(0, 299).TrimEnd() + [char]0x2026 }
    return $text
}

# While Windows starts, a connection waits until Windows is ready for it. That
# can take minutes on a slow PC.
$script:GuestStart = 300

# In some starts Windows drops the first connection. Then it refuses every new
# one for up to half a minute, sometimes with "The credential is invalid" for
# the right password. Ten wrong passwords lock the account for ten minutes, so
# these tries are few and spread out.
$script:GuestPauses = 5, 10, 14, 14

function New-CvmSession($VM, [pscredential] $Credential, [int] $Seconds = 60) {
    if (-not (Test-CvmHeartbeat $VM)) {
        Stop-Cvm 'heartbeat_unavailable' 'Windows in the test VM has not finished starting. Wait a few seconds, then try again.'
    }
    try {
        return Connect-CvmGuest $VM.Id $Credential $Seconds
    } catch {
        $cause = Get-CvmCause $_.Exception
        $text = Get-CvmReason $cause
        $password = $cause.GetType().Name -eq 'PSDirectException' -or $text -like '*credential is invalid*'
        $said = if ($text -ne $script:GuestSilent) { " Windows reported: $text" } else { '' }
        Stop-Cvm 'direct_unavailable' -Password $password ("Windows in the test VM does not accept the connection.$said" + ' Wait a few seconds, then try again. If this stays, Windows in the VM hangs or its password changed. Go back to the clean state: use end, then begin. With cvm, use stop -Discard, then restore -Discard.')
    }
}

# The connection to a Windows that is still starting.
function Wait-CvmSession($VM, [pscredential] $Credential, [int] $Seconds) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $failed = 0
    $wrong = 0
    while ($true) {
        try { return New-CvmSession $VM $Credential ([Math]::Max(1, $Seconds - [int]$timer.Elapsed.TotalSeconds)) } catch {
            if ($_.Exception.Data['CvmCode'] -ne 'direct_unavailable') { throw }
            if ($_.Exception.Data['CvmPassword']) { $wrong++ }
            $pause = $script:GuestPauses[[Math]::Min($failed++, $script:GuestPauses.Count - 1)]
            if ($wrong -gt $script:GuestPauses.Count -or $timer.Elapsed.TotalSeconds + $pause -ge $Seconds) { throw }
        }
        Start-Sleep -Seconds $pause
    }
}

function Read-CvmIdentity($Session, [string] $User, [switch] $Setup) {
    try {
        $result = @(Invoke-CvmTimed $Session $script:GuestIdentity @([bool]$Setup) 60)
    } catch {
        Stop-Cvm 'guest_probe_failed' 'Windows in the test VM did not answer. Wait a few seconds, then try again.'
    }
    if ($result.Count -ne 1 -or $result[0].Local -ne $true -or $result[0].User -ne $User -or
        [string]::IsNullOrWhiteSpace($result[0].Computer) -or $result[0].Sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$') {
        Stop-Cvm 'guest_mismatch' 'The account in the VM is not the expected local account.'
    }
    return $result[0]
}

function Get-CvmGuestChecks($Identity) {
    [ordered]@{
        windows11x64 = $Identity.Windows11x64 -eq $true
        administrator = $Identity.Administrator -eq $true
        consoleUserMatches = $Identity.ConsoleUserMatches -eq $true
        autologonConfigured = $Identity.AutologonConfigured -eq $true
    }
}
