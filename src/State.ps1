# The Windows entry point chooses a fixed, protected state directory. Nothing
# in a guest, request or project can choose a binding or credential path.
function Stop-Cvm([string] $Code, [string] $Message, $Result, [bool] $Password) {
    $exception = [InvalidOperationException]::new($Message)
    if ($Result) { $exception.Data['CvmResult'] = $Result }
    $exception.Data['CvmCode'] = $Code
    if ($Password) { $exception.Data['CvmPassword'] = $true }
    throw $exception
}

function Invoke-CvmLocked([string] $Root, [scriptblock] $Operation) {
    try {
        $lock = [IO.File]::Open((Join-Path $Root 'operation.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        Stop-Cvm 'lock_unavailable' 'Another command is still using the test VM. Nothing was changed. Wait for it to finish, then check status.'
    }
    try {
        & $Operation
    } finally {
        $lock.Dispose()
    }
}

function Read-CvmBinding([string] $Root) {
    $path = Join-Path $Root 'binding.json'
    try {
        $text = [WindowsToVm.Settings]::Read($path)
    } catch {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            Stop-Cvm 'unpaired' 'The adapter does not know the test VM yet. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC.'
        }
        Stop-Cvm 'settings_locked' 'Another program holds the settings of the test VM. Nothing was changed. Try again.'
    }
    try {
        $state = $text | ConvertFrom-Json
        $valid = $state.Schema -eq 1 -and [guid]$state.VMId -ne [guid]::Empty -and
            [guid]$state.BaselineId -ne [guid]::Empty -and $state.Path -and $state.Name -and
            $state.ExchangeRoot -is [string] -and $state.User -and $state.Computer -and
            $state.Sid -and $state.ProtectedPassword -and
            ($null -eq $state.Lease -or ([guid]$state.Lease.Owner -ne [guid]::Empty -and
            $state.Lease.Run -cmatch '\A[a-f0-9]{32}\z' -and
            $state.Lease.Phase -in @('reserved','restored','active','offline') -and
            $state.Lease.Pending -in @('','start','shutdown','stop','restore','restore-wsl','restart','exec','desktop','screenshot'))) -and
            (-not $state.PSObject.Properties['WslBaselineId'] -or [guid]$state.WslBaselineId -ne [guid]::Empty) -and
            $state.BaselineName -is [string] -and $state.BaselineName -and $state.WslName -is [string]
    } catch {
        $valid = $false
    }
    if (-not $valid) { Stop-Cvm 'invalid_state' 'The saved settings of the adapter are damaged. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC.' }
    return $state
}

function Save-CvmBinding([string] $Root, $Binding, [switch] $Create) {
    $path = Join-Path $Root 'binding.json'
    $temp = Join-Path $Root ([guid]::NewGuid().ToString('N') + '.pending')
    try {
        $data = [Text.Encoding]::UTF8.GetBytes(($Binding | ConvertTo-Json -Depth 5 -Compress))
        $stream = [IO.File]::Open($temp, 'CreateNew', 'Write', 'None')
        try {
            $stream.Write($data, 0, $data.Length)
            $stream.Flush($true)
        } finally {
            $stream.Dispose()
        }
        if ($Create) {
            [IO.File]::Move($temp, $path)
        } else {
            [IO.File]::Replace($temp, $path, [NullString]::Value)
        }
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

# Verify the complete candidate before making it the active pairing.
function New-CvmBinding([string] $Name, [string] $User, [string] $ExchangeRoot,
                        [pscredential] $Credential, $Expected) {
    $exchange = Resolve-CvmExchange $ExchangeRoot
    $vm = Find-CvmMachine $Name
    $baseline = (Get-CvmCheckpoints $vm $Expected.BaselineName $Expected.WslName).Baseline
    if (-not (Test-CvmChecks (Get-CvmHardwareChecks $vm)) -or -not (Test-CvmHeartbeat $vm)) {
        Stop-Cvm 'preflight_required' 'The VM is not ready. Try again.'
    }
    if ($vm.Id -ne [guid]$Expected.VMId -or $baseline.Id -ne [guid]$Expected.BaselineId -or $vm.Path -ne $Expected.Path) {
        Stop-Cvm 'vm_changed' 'The VM or its saved state changed meanwhile. Try again.'
    }
    $session = New-CvmSession $vm $Credential $script:GuestStart
    try {
        $identity = Read-CvmIdentity $session $User -Setup
        if (-not (Test-CvmChecks (Get-CvmGuestChecks $identity))) {
            Stop-Cvm 'guest_not_ready' 'Windows in the VM is not ready. Try again.'
        }
    } finally {
        Remove-PSSession -Session $session
    }
    $state = [pscustomobject]@{
        Schema = 1
        VMId = [string]$vm.Id
        Name = $vm.Name
        Path = $vm.Path
        BaselineId = [string]$baseline.Id
        BaselineName = [string]$Expected.BaselineName
        WslName = [string]$Expected.WslName
        ExchangeRoot = $exchange
        User = $identity.User
        Sid = $identity.Sid
        Computer = $identity.Computer
        Protection = 'service'
        ProtectedPassword = [WindowsToVm.CredentialBox]::Seal($Credential.Password)
        Lease = $null
    }
    $null = Get-CvmTarget $state
    return $state
}

function Open-CvmVerifiedSession($Target, $Binding, [int] $Seconds = 60) {
    $kept = Get-CvmKept $Binding
    if ($null -ne $kept) { return $kept.Session }
    try {
        if ($Binding.Protection -ne 'service') { throw 'Unknown credential format' }
        $password = [WindowsToVm.CredentialBox]::Open($Binding.ProtectedPassword)
        $credential = [pscredential]::new($Binding.User, $password)
    } catch {
        Stop-Cvm 'credential_unavailable' 'The saved password of the test VM cannot be read on this PC. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC, disconnect the VM and connect it again.'
    }
    $session = if ($Seconds -gt 60) { Wait-CvmSession $Target.VM $credential $Seconds } else { New-CvmSession $Target.VM $credential $Seconds }
    try {
        $identity = Read-CvmIdentity $session $Binding.User
        if ($identity.Computer -ne $Binding.Computer -or $identity.Sid -ne $Binding.Sid -or
            -not $identity.Windows11x64 -or -not $identity.Administrator) {
            Stop-Cvm 'guest_mismatch' 'The Windows or the account in the test VM is not the one that was connected. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC, disconnect the VM and connect it again.'
        }
        if ($null -ne $Binding.Lease) { Set-CvmKept $Binding $session }
        return $session
    } catch {
        Remove-PSSession -Session $session
        throw
    }
}
