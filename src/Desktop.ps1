# Says that Microsoft Defender removed a file or a task with this name, and when.
$script:GuestRemoved = {
    param($Name, $Since)
    foreach ($one in @(Get-MpThreatDetection -ErrorAction SilentlyContinue | Sort-Object InitialDetectionTime -Descending)) {
        if ($one.InitialDetectionTime -lt $Since -or ($one.Resources -join ' ') -notlike "*$Name*") { continue }
        $threat = Get-MpThreat -ThreatID $one.ThreatID -ErrorAction SilentlyContinue
        return "Microsoft Defender in the test VM removed it at $($one.InitialDetectionTime.ToString('HH:mm:ss')) as $(if ($threat) { $threat.ThreatName } else { $one.ThreatID })."
    }
    return 'Microsoft Defender in the test VM reports nothing about it.'
}

# One step on the desktop of the test VM: which program is in front, a picture or a
# script. The helper that the tools already use does it, so nothing else starts there.
# A refusal comes back as it is. An error means that nobody knows what has happened.
function Invoke-CvmDesktop($Session, $Binding, $Action, $Leaf, $Hash) {
    $kept = Get-CvmKept $Binding
    if ($null -eq $kept) { $kept = @{ Run = $Binding.Lease.Run; Session = $Session; Helper = $false } }
    $ask = {
        param($Request)
        $answer = Send-CvmHelper $kept $Binding ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $Request -Compress)))
        return ConvertFrom-Json $answer.Text
    }
    $first = switch ($Action) {
        'desktop-check' { @{ op = 'front' } }
        'screenshot' { @{ op = 'save'; file = $Leaf } }
        'desktop' { @{ op = 'run'; file = $Leaf; sha256 = $Hash; ms = 20000 } }
    }
    try { $answer = & $ask $first }
    catch { if ($_.Exception.Data['CvmCode'] -eq 'desktop_unavailable') { return 'unavailable' }; throw }
    if (-not $answer.ok) {
        if ($answer.code -in 'locked','desktop_unavailable') { return 'unavailable' }
        return [pscustomobject]@{ State = 'refused'; Code = [string]$answer.code; Text = [string]$answer.message }
    }
    if ($Action -eq 'desktop-check') { return [string]$answer.result.front }
    if ($Action -eq 'screenshot') { return 0 }
    # The script runs now. It gets five minutes, and the helper says when it ends.
    $watch = [Diagnostics.Stopwatch]::StartNew(); $late = $false
    while ($answer.result.state -eq 'running') {
        if ($late) { throw 'The script did not stop.' }
        $late = $watch.Elapsed.TotalSeconds -ge 300
        try { $answer = & $ask @{ op = 'job'; job = $answer.result.job; ms = $(if ($late) { 0 } else { 15000 }); stop = $late } }
        catch { throw 'The connection ended while the script was running.' }
        if (-not $answer.ok) { throw 'The helper does not know the script any more.' }
    }
    $done = $answer.result
    return [pscustomobject]@{
        State = $(if ($done.state -eq 'cancelled') { 'cancelled' } elseif ($late) { 'timeout' } else { 'done' })
        Code = [int]$done.exitCode
        Output = $(if ($done.PSObject.Properties['output']) { [string]$done.output } else { '' })
        File = $(if ($done.PSObject.Properties['outputFile']) { [string]$done.outputFile } else { '' })
        Truncated = $null -ne $done.PSObject.Properties['truncated']
    }
}
