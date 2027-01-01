# The executable embeds these functions at build time.
function Get-CvmCandidate([string] $Name, [string] $Point, [string] $Linux = '') {
    $vm = Find-CvmMachine $Name
    $baseline = (Get-CvmCheckpoints $vm $Point $Linux).Baseline
    $checks = Get-CvmHardwareChecks $vm
    if (-not (Test-CvmChecks $checks)) {
        $failed = @($checks.Keys | Where-Object { -not $checks[$_] })
        Stop-Cvm 'checks_failed' ('The VM needs other settings: ' + ($failed -join ', '))
    }
    return [pscustomobject]@{
        VMId = [string]$vm.Id
        Name = $vm.Name
        Path = $vm.Path
        State = [string]$vm.State
        BaselineId = [string]$baseline.Id
        BaselineName = $Point
        WslName = $Linux
    }
}

function Import-CvmHyperV {
    if (Get-Module -Name Hyper-V) { return }
    $module = Get-Module -ListAvailable -Name Hyper-V |
        Where-Object { $_.Path.StartsWith("$PSHOME\Modules\Hyper-V\", [StringComparison]::OrdinalIgnoreCase) } |
        Sort-Object Version -Descending | Select-Object -First 1
    if (-not $module) { Stop-Cvm 'hyperv_unavailable' 'Hyper-V is not switched on, or its PowerShell tools are missing. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC.' }
    Import-Module -Name $module.Path -ErrorAction Stop
}

# A known refusal keeps its text. Anything else names only its kind.
function Get-CvmFailure($Problem, [string] $Action) {
    $code = 'operation_failed'
    # Name the kind of failure and its place, never its private details.
    $line = if ($Problem.InvocationInfo) { $Problem.InvocationInfo.ScriptLineNumber } else { 0 }
    $message = "The $Action command stopped unexpectedly ($($Problem.Exception.GetType().Name), line $line). Check status before you repeat it."
    $details = $null
    if ($Problem.Exception.Data.Contains('CvmCode')) {
        $code = $Problem.Exception.Data['CvmCode']
        $message = $Problem.Exception.Message
        if ($Problem.Exception.Data.Contains('CvmResult')) { $details = $Problem.Exception.Data['CvmResult'] }
    }
    $reply = [ordered]@{ ok = $false; code = $code; message = $message }
    if ($details) { $reply.result = $details }
    return ($reply | ConvertTo-Json -Depth 6 -Compress)
}

function Invoke-CvmController {
    param($Root, $Action, $Owner, $FileName, $Sha256, [bool] $Discard = $false,
          [bool] $InProgress = $false, $Agent = '', $Run = '', $Destination = '')
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $WarningPreference = 'SilentlyContinue'
    $ProgressPreference = 'SilentlyContinue'
    try {
        Import-CvmHyperV
        $result = switch ($Action) {
            'status' {
                # Read only one committed version. A snapshot grants no right
                # to act. Every mutation still rechecks under the file lock.
                $snapshot = Invoke-CvmOperation $Root 'status' $Owner $false
                $snapshot.adapter = 'Windows to VM Agent Adapter'
                $snapshot.adapterVersion = [WindowsToVm.Release]::Version
                $snapshot.inProgress = $InProgress
                $snapshot
            }
            # The local window holds the operation lock while it calls these.
            { $_ -in @('free-check','free-save','free') } { Invoke-CvmFree $Root $Action $Run $Destination }
            'removalCheck' { Invoke-CvmOperation $Root 'status' '' $false }
            default {
                $request = @{ FileName = $FileName; Sha256 = $Sha256; Agent = $Agent }
                # The running script's own command holds the lock and records
                # the result. A live cancel only stops the script.
                if ($Action -eq 'cancel' -and $InProgress) {
                    return (@{ ok = $true; code = 'ok'; result = (Invoke-CvmOperation $Root $Action $Owner $Discard $request $true) } | ConvertTo-Json -Compress)
                }
                Invoke-CvmLocked $Root { Invoke-CvmOperation $Root $Action $Owner $Discard $request }
            }
        }
        if ($Action -in @('exec','desktop','screenshot') -and $result.exitCode -ne 0) {
            return (@{ ok = $false; code = 'guest_failed'; result = $result } | ConvertTo-Json -Compress)
        }
        return (@{ ok = $true; code = 'ok'; result = $result } | ConvertTo-Json -Depth 6 -Compress)
    } catch {
        return Get-CvmFailure $_ $Action
    }
}

# Every VM on this PC. The connected ones show who uses them. The others only
# have a name, so that the user can be asked to connect one.
function Get-CvmInventory($Data, $Owner, [string[]] $Busy) {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $WarningPreference = 'SilentlyContinue'
    $ProgressPreference = 'SilentlyContinue'
    try {
        Import-CvmHyperV
        $present = @{}
        foreach ($vm in @(Get-VM -ErrorAction Stop)) { $present[([guid]$vm.Id).ToString('N')] = $vm }
        $connected = @()
        $machines = @(foreach ($folder in @([IO.Directory]::GetDirectories($Data) | Sort-Object)) {
            $key = Split-Path $folder -Leaf
            if ($key -cnotmatch '\A[a-f0-9]{32}\z') { continue }
            $binding = $damage = $null
            try { $binding = Read-CvmBinding $folder } catch {
                if ($_.Exception.Data['CvmCode'] -eq 'unpaired') { continue }
                $damage = $_
            }
            $connected += $key
            $item = [ordered]@{ vm = ''; id = [string][guid]$key; connected = $true }
            if ($present[$key]) {
                $item.vm = [string]$present[$key].Name
                $item.state = [string]$present[$key].State
                $item.memoryGB = [Math]::Round($present[$key].MemoryStartup / 1GB, 1)
            }
            try {
                if ($damage) { throw $damage }
                $item.vm = $binding.Name
                $status = Invoke-CvmOperation $folder 'status' $Owner $false
                foreach ($name in $status.Keys) { $item[$name] = $status[$name] }
            } catch {
                $problem = Get-CvmFailure $_ 'list' | ConvertFrom-Json
                $item.problem = $problem.message
                $item.problemCode = $problem.code
            }
            $item.inProgress = $key -in $Busy
            $item
        })
        $machines += @(foreach ($key in $present.Keys) {
            if ($key -in $connected) { continue }
            [ordered]@{ vm = [string]$present[$key].Name; id = [string][guid]$key; connected = $false; state = [string]$present[$key].State
                        memoryGB = [Math]::Round($present[$key].MemoryStartup / 1GB, 1) }
        })
        $result = [ordered]@{ adapter = 'Windows to VM Agent Adapter'; adapterVersion = [WindowsToVm.Release]::Version; freeMemoryGB = Get-CvmFreeMemory
                              machines = @($machines | Sort-Object { -not $_.connected }, { $_.vm }) }
        return (@{ ok = $true; code = 'ok'; result = $result } | ConvertTo-Json -Depth 6 -Compress)
    } catch {
        return Get-CvmFailure $_ 'list'
    }
}

# The native tools use this short path. It returns the helper's own answer.
function Invoke-CvmAsk {
    param($Root, $Owner, [byte[]] $Body)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $WarningPreference = 'SilentlyContinue'
    $ProgressPreference = 'SilentlyContinue'
    try {
        Import-CvmHyperV
        Assert-CvmOwner $Owner (Read-CvmBinding $Root).Lease
        return Invoke-CvmLocked $Root { Invoke-CvmHelper $Root $Owner $Body }
    } catch {
        return @{ Text = [string](Get-CvmFailure $_ 'test VM'); Picture = $null }
    }
}
