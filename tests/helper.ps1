# The connection that stays open during a run, and the helper behind it.
# Dot-sourced by controller.ps1 while nobody holds the VM.
& {
    $script:sessions = [Collections.Generic.List[object]]::new()
    $script:sent = [Collections.Generic.List[string]]::new()
    $script:line = ''
    $script:answers = [Collections.Generic.Queue[string]]::new()
    # Most answers of the helper have no picture.
    $script:picture = 0
    function New-PSSession {
        param($VMId, $Credential, $ErrorAction)
        $made = [pscustomobject]@{ InstanceId = [guid]::NewGuid(); State = 'Opened' }
        $script:sessions.Add($made)
        $made
    }
    function Remove-PSSession { param($Session, $ErrorAction) $Session.State = 'Closed' }
    function Invoke-Command {
        param($Session, $ScriptBlock, $ErrorAction, $ArgumentList)
        if ($Session.State -ne 'Opened') { throw 'Used a closed connection' }
        if ($ScriptBlock -eq $script:GuestIdentity) {
            return [pscustomobject]@{ User = 'tester'; Computer = 'fixture'; Local = $true; Sid = 'S-1-5-21-1-1-1-1'
                Administrator = $true; Windows11x64 = $true; ConsoleUserMatches = $true; AutologonConfigured = $true }
        }
        if ($ScriptBlock -eq $script:GuestShutdown) { $vmObject.State = 'Off'; return 0 }
        if ($ScriptBlock -eq $script:GuestHelperStart) {
            $script:sent.Add('helper')
            if ($script:line -eq 'locked') { return 'unavailable' }
            if ($script:line -eq 'removed') { return 'removed Microsoft Defender says so.' }
            return 'ready'
        }
        if ($ScriptBlock -eq $script:GuestHelperCall) {
            if ($script:line -eq 'closed') { $script:line = ''; return 'closed' }
            $script:sent.Add([Text.Encoding]::UTF8.GetString([byte[]]$ArgumentList[0]))
            if ($script:line -eq 'cut') { $Session.State = 'Broken'; throw 'The connection ended' }
            # Run the real reader, and pack its answer as the connection does.
            $reply = if ($script:answers.Count) { $script:answers.Dequeue() } else { '{"ok":true,"code":"ok","result":{}}' }
            $global:CvmPipe = [WindowsToVm.Line]::new($reply, $script:picture)
            $packed = [Management.Automation.PSSerializer]::Serialize((& $ScriptBlock ([byte[]]$ArgumentList[0])))
            return [Management.Automation.PSSerializer]::Deserialize($packed)
        }
        throw 'Unexpected script'
    }
    Add-Type @'
namespace WindowsToVm { public static class GuestImage {
    public static string Base64(string name) { return name; }
}
// Stands for the helper's pipe with one answer in it.
public class Line {
    readonly System.IO.MemoryStream answer = new System.IO.MemoryStream();
    public Line(string text, int picture) {
        byte[] body = System.Text.Encoding.UTF8.GetBytes(text);
        answer.Write(System.BitConverter.GetBytes(body.Length), 0, 4);
        answer.Write(System.BitConverter.GetBytes(picture), 0, 4);
        answer.Write(body, 0, body.Length);
        answer.Write(new byte[picture], 0, picture);
        answer.Position = 0;
    }
    public bool IsConnected { get { return true; } }
    public void Write(byte[] data, int from, int count) { }
    public void Flush() { }
    public int Read(byte[] data, int from, int count) { return answer.Read(data, from, count); }
    // The service reads both values as they are, without PowerShell's wrapping.
    public static bool Plain(System.Collections.Hashtable reply) {
        return reply["Text"] is string && (reply["Picture"] == null || reply["Picture"] is byte[]);
    }
} }
'@
    function Send-Ask([string] $Text, [string] $Owner = $ownerA) { Invoke-CvmAsk -Root $root -Owner $Owner -Body ([Text.Encoding]::UTF8.GetBytes($Text)) }

    # The time limit, with a connection to this computer.
    $here = [runspacefactory]::CreateRunspace()
    $here.Open()
    $line = [pscustomobject]@{ Runspace = $here }
    $given = & $timed $line { param([byte[]] $Body, $Word) @{ Text = "$($Body.Count) $Word"; Picture = [byte[]]@() } } @([byte[]](1,2,3),'bytes') 20
    Assert-True ($given.Text -eq '3 bytes' -and @($given.Picture).Count -eq 0) 'a script gets its arguments and gives its answer'
    $failure = try { & $timed $line { throw 'Broken in the VM' } @() 20 } catch { $_.Exception.Message }
    Assert-True ($failure -match 'Broken in the VM') 'an error in the test VM is not taken for an answer'
    # Copying a part of a file and then starting a script did this in one connection.
    $null = & $timed $line { param([long] $Start) $Start } @(5) 20
    $given = try { & $timed $line { $start = [Diagnostics.ProcessStartInfo]::new('a'); "$($start.FileName) $(Test-Path variable:Body)" } @() 20 } catch { $_.Exception.Message }
    Assert-True ($given -ceq 'a False') "a script finds nothing of the one before it ($given)"
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $global:CvmKept = @{ Session = $line }
    $failure = try { & $timed $line { Start-Sleep 60 } @() 1 } catch { $_.Exception.Data['CvmCode'] }
    Assert-True ($failure -eq 'step_uncertain' -and $watch.Elapsed.TotalSeconds -lt 10 -and $null -eq $global:CvmKept) 'a VM that does not answer cannot hold the service'

    # Setup and the window never keep a connection.
    $null = Invoke-Fixture acquire
    $null = Invoke-Fixture restore -Discard
    $null = Invoke-Fixture start
    Assert-True ($script:sessions.Count -eq 1 -and $script:sessions[0].State -eq 'Closed') 'outside the service every connection is closed'

    $global:CvmKeep = $true
    try {
        $null = Invoke-Fixture restart
        $opened = $script:sessions.Count
        $script:picture = 3
        $first = Send-Ask 'one'
        $script:picture = 0
        $second = Send-Ask 'two'
        Assert-True ($script:sessions.Count -eq $opened -and ($script:sent -join ',') -eq 'helper,one,two' -and
            ($first.Text | ConvertFrom-Json).ok -and $first.Picture.Count -eq 3) 'start, look and click share one connection and one helper'
        Assert-True (($second.Text | ConvertFrom-Json).ok -and @($second.Picture).Count -eq 0 -and [WindowsToVm.Line]::Plain($first) -and [WindowsToVm.Line]::Plain($second)) 'an answer without a picture arrives too'

        $answer = Send-Ask 'other' $ownerB
        $refused = $answer.Text | ConvertFrom-Json
        Assert-True ([WindowsToVm.Line]::Plain($answer) -and $refused.code -eq 'busy' -and $script:sent -notcontains 'other') 'another session cannot use the open connection'

        $script:line = 'closed'
        $null = Send-Ask 'three'
        Assert-True (($script:sent -join ',') -eq 'helper,one,two,helper,three') 'a helper that ended is started again before the request is sent'

        $script:line = 'cut'
        $lost = Send-Ask 'four'
        Assert-True ((($lost.Text | ConvertFrom-Json).code -eq 'step_uncertain') -and @($script:sent | Where-Object { $_ -eq 'four' }).Count -eq 1) 'a request that was sent is never repeated'
        $script:line = ''
        $null = Send-Ask 'five'
        Assert-True ($script:sessions.Count -eq $opened + 1 -and $script:sent[-1] -eq 'five') 'the next request opens a new connection'

        $script:line = 'locked'
        $global:CvmKept.Helper = $false
        Assert-True (((Send-Ask 'six').Text | ConvertFrom-Json).code -eq 'desktop_unavailable' -and $script:sent -notcontains 'six') 'a locked desktop gets no input'
        $script:line = ''

        # The commands for the desktop use the same helper, with the real code of the service.
        . "$PSScriptRoot/../src/Desktop.ps1"
        $digest = 'a' * 64; $script:sent.Clear()
        function Use-Desktop([string] $Action, [string] $File, [string[]] $Answers, [string] $Hash = '') {
            $script:sent.Clear(); foreach ($one in $Answers) { $script:answers.Enqueue($one) }
            $said = Invoke-CvmController -Root $root -Action $Action -Owner $ownerA -FileName $File -Sha256 $Hash | ConvertFrom-Json
            $script:answers.Clear(); return $said
        }
        function Reply([string] $Result) { '{"ok":true,"code":"ok","result":{' + $Result + '}}' }
        function Refuse([string] $Code, [string] $Text) { '{"ok":false,"code":"' + $Code + '","message":"' + $Text + '","result":{}}' }
        $said = Use-Desktop 'desktop-check' '' (Reply '"front":"explorer"')
        Assert-True ($said.result.foreground -ceq 'explorer' -and $said.result.unlocked) 'the program in front comes from the helper'
        $said = Use-Desktop 'screenshot' 'one.png' (Reply '"ms":9')
        Assert-True ($said.ok -and $said.result.exitCode -eq 0 -and $script:sent[-1] -match '"save"' -and $script:sent[-1] -match '"one.png"' -and -not (Invoke-Fixture status).pending) "a picture is one request ($($script:sent[-1]))"
        $said = Use-Desktop 'screenshot' 'one.png' (Refuse 'guest_file_exists' 'one.png is already there.')
        Assert-True ($said.code -eq 'guest_file_exists' -and -not (Invoke-Fixture status).pending) 'a refusal arrives as it is and leaves nothing to settle'
        $said = Use-Desktop 'desktop' 'check.ps1' @((Reply '"job":4,"state":"running"'), (Reply '"job":4,"state":"running"'), (Reply '"job":4,"state":"ended","exitCode":7,"output":"text","outputFile":"check.ps1.1.txt"')) $digest
        Assert-True ($said.result.exitCode -eq 7 -and $said.result.output -ceq 'text' -and $said.result.outputFile -ceq 'check.ps1.1.txt' -and -not $said.result.truncated -and $script:sent.Count -eq 3 -and $script:sent[0] -match $digest) "a script runs until it ends ($($said | ConvertTo-Json -Compress))"
        $said = Use-Desktop 'desktop' 'check.ps1' (Reply '"job":5,"state":"ended","exitCode":0') $digest
        Assert-True ($said.ok -and $said.result.exitCode -eq 0 -and -not $said.result.PSObject.Properties['output'] -and $script:sent.Count -eq 1) "a short one without text needs one request ($($said | ConvertTo-Json -Compress), $($script:sent -join ' '))"
        $said = Use-Desktop 'desktop' 'check.ps1' @((Reply '"job":6,"state":"running"'), (Reply '"job":6,"state":"cancelled","exitCode":1')) $digest
        Assert-True ($said.code -eq 'cancelled' -and $said.result.exitCode -eq 1) 'a cancelled script says so'
        foreach ($case in @('script_changed','Another SHA-256.'), @('file_missing','Push it first.'), @('permission_question','Windows is asking.')) {
            $said = Use-Desktop 'desktop' 'check.ps1' (Refuse $case[0] $case[1]) $digest
            Assert-True ($said.code -eq $case[0] -and -not (Invoke-Fixture status).pending) "$($case[0]) starts nothing"
        }
        $said = Use-Desktop 'screenshot' 'two.png' (Refuse 'locked' 'Locked.')
        Assert-True ($said.code -eq 'desktop_unavailable' -and -not (Invoke-Fixture status).pending) 'a locked desktop gives no picture'
        $script:line = 'removed'; $global:CvmKept.Helper = $false
        $said = Use-Desktop 'screenshot' 'two.png' @()
        Assert-True ($said.code -eq 'helper_removed' -and $said.message -match 'Defender says so' -and -not (Invoke-Fixture status).pending) 'a removed helper is named, and nothing waits'
        $script:line = ''
        # Five minutes, without waiting for them.
        function New-Late { [pscustomobject]@{ Elapsed = [timespan]::FromSeconds(301) } }
        $late = (Get-Content -Raw "$PSScriptRoot/../src/Desktop.ps1").Replace('[Diagnostics.Stopwatch]::StartNew()', '(New-Late)')
        . ([scriptblock]::Create($late))
        $said = Use-Desktop 'desktop' 'check.ps1' @((Reply '"job":7,"state":"running"'), (Reply '"job":7,"state":"stopped","exitCode":1')) $digest
        Assert-True ($said.code -eq 'guest_timeout' -and $script:sent[-1] -match '"stop":true') 'a script that takes too long is stopped'
        . "$PSScriptRoot/../src/Desktop.ps1"
        # The helper forgot the script, for example after a crash. Nobody knows how it ended.
        $said = Use-Desktop 'desktop' 'check.ps1' @((Reply '"job":8,"state":"running"'), (Refuse 'job_missing' 'No job 8.')) $digest
        Assert-True ($said.code -eq 'guest_interrupted' -and (Invoke-Fixture status).pending -eq 'desktop') 'a script without a known end waits for cancel'
        $state = Read-CvmBinding $root; $state.Lease.Pending = ''; Save-CvmBinding $root $state

        $null = Invoke-Fixture shutdown
        Assert-True ($null -eq $global:CvmKept -and @($script:sessions | Where-Object State -eq 'Opened').Count -eq 0) 'shutdown ends the open connection'
        $off = (Send-Ask 'seven').Text | ConvertFrom-Json
        Assert-True ($off.code -eq 'owned_boot_required' -and $off.message -match 'Run start') 'a stopped VM gives the next step'
        $null = Invoke-Fixture release
        Assert-True (((Send-Ask 'eight').Text | ConvertFrom-Json).code -eq 'not_reserved') 'a finished run accepts no request'
    } finally {
        $global:CvmKeep = $false
        Clear-CvmKept
    }
}
