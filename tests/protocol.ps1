param([Parameter(Mandatory)][string] $Scratch)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Core' -or -not $IsLinux) { throw 'Linux fixtures only' }
$code = [IO.File]::ReadAllText("$PSScriptRoot/../windows/Protocol.cs")
$fixture = @'
public static class WireFixture {
    public static bool Accepts(string header) {
        try { return WindowsToVm.Request.Parse(header).Header() == header; }
        catch (System.Exception) { return false; }
    }
    public static void Transfer(string path, int length) {
        // Linux makes a file for the pipe and allows a path of 108 letters. The folder of a test can be longer.
        var name = "/tmp/cvm-pipe-" + System.Guid.NewGuid().ToString("N").Substring(0, 10);
        using (var server = new NamedPipeServerStream(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous))
        using (var client = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous)) {
            var wait = server.BeginWaitForConnection(null, null);
            client.Connect(5000);
            server.EndWaitForConnection(wait);
            var payload = new byte[length];
            new System.Random(1).NextBytes(payload);
            File.WriteAllBytes(path, payload);
            using (var f = File.OpenRead(path))
            using (var g = new FileStream(path+".out", FileMode.CreateNew, FileAccess.ReadWrite)) {
                var job = System.Threading.Tasks.Task.Factory.StartNew(() => WindowsToVm.Wire.Transfer(client, f, f.Length, true, true),
                    System.Threading.Tasks.TaskCreationOptions.LongRunning);
                string received = WindowsToVm.Wire.Transfer(server, g, f.Length, false, true);
                string sent = job.GetAwaiter().GetResult();
                if (f.Position != length || g.Position != length || sent != received ||
                    sent != WindowsToVm.Wire.Digest(f) || received != WindowsToVm.Wire.Digest(g)) throw new InvalidDataException();
                WindowsToVm.Wire.Send(server, "receipt");
                if (WindowsToVm.Wire.Receive(client, false) != "receipt") throw new InvalidDataException();
            }
        }
    }
}
'@
Add-Type -TypeDefinition ($code + $fixture)
$owner = [guid]::NewGuid().ToString()
foreach ($item in @("3|restore|$owner||||1|0|","3|restore-wsl|$owner||||1|0|","3|push|$owner||input.zip||0|21|","3|desktop-check|$owner||||0|0|","3|status|||||0|0|","3|list|||||0|0|","3|acquire|$owner|Codex|||0|0|Lab VM 2","3|acquire|$owner|Codex|||1|0|Lab VM 2","3|status|||||0|0|Próba (2)","3|cancel|$owner|Claude Code|||0|0|","3|acquire|$owner|Codex|||0|0|","3|acquire|$owner|My Helper 2.0 (beta)|||0|0|","3|wait|$owner|Codex|||1|20000|","3|stay|$owner|Codex|||0|20000|")) {
    if (-not [WireFixture]::Accepts($item)) { throw "Rejected legal message" }
}
foreach ($item in @("3|setup|$owner||||0|0|","3|enroll|$owner||||0|0|","3|boot|$owner||||0|0|","3|update|$owner||||0|0|",
    "3|desktop-check|$owner||secret||0|0|","3|wizard|$owner||||0|0|","3|automatic|$owner||||0|0|","3|check|$owner||||0|0|",
    "3|inspect|$owner||||0|0|","3|removalCheck|$owner||||0|0|","3|remove|$owner||||0|0|","3|free|$owner||||0|0|","3|free-save|$owner||||0|0|","3|free-check|$owner||||0|0|",
    "3|push-check|$owner||||0|0|","3|wait|$owner||||0|20001|","3|stay|$owner||||1|0|","3|stay|||||0|0|","3|acquire|$owner|<b>|||0|0|","3|acquire|$owner| Codex|||0|0|",("3|acquire|$owner|" + "a" * 41 + "|||0|0|"),"2|acquire|$owner|Codex|||0|0","3|cancel|$owner||x.ps1||0|0|",
    "3|pull|$owner||..\x||0|0|","3|push|$owner||input||0|1073741825|","3|exec|$owner||bad.ps1||0|0|",
    "3|acquire|||||0|0|","3|restore|$owner||||1|0|a|override","3|list|||||0|0|Lab VM","3|acquire|$owner||||0|0|a`nb",("3|acquire|$owner||||0|0|" + "a" * 101))) {
    if ([WireFixture]::Accepts($item)) { throw 'Unexpectedly accepted a forbidden operation' }
}
# Which VM a request means. The service never picks one of several.
$stubs = @'
namespace System.Web.Script.Serialization { public class JavaScriptSerializer {
    static object Plain(System.Text.Json.JsonElement e) {
        if (e.ValueKind == System.Text.Json.JsonValueKind.Null) return null;
        if (e.ValueKind != System.Text.Json.JsonValueKind.Object) return e.ToString();
        var d = new System.Collections.Generic.Dictionary<string, object>();
        foreach (var p in e.EnumerateObject()) d[p.Name] = Plain(p.Value);
        return d;
    }
    public T Deserialize<T>(string text) {
        try { return (T)Plain(System.Text.Json.JsonDocument.Parse(text).RootElement); }
        catch (System.Text.Json.JsonException e) { throw new System.ArgumentException(e.Message); }
    } } }
namespace WindowsToVm {
    internal static class Engine { internal static string Data = ""; }
    internal static class Reply { internal static string Failure(string code, string text) { return code + ": " + text; } internal static string Failure(string code, string text, object result) { return Failure(code, text); }
        internal static string Success(object result) { return "ok"; } internal static Answer Parse(string json) { return new Answer(); } }
    internal sealed class Answer { internal bool ok; internal System.Collections.Generic.Dictionary<string, object> result; }
    public static class FindFixture {
        public static void At(string folder) { Engine.Data = folder; }
        public static void Close(object file) { ((IDisposable)file).Dispose(); }
        public static void Back(object file) { File.Move(file + ".away", (string)file); }
        public static string Find(string name, string owner, string action) {
            string refusal;
            var one = Machines.Find(Machines.All(), name, owner, action, out refusal);
            return one == null ? refusal : one.Name;
        }
    }
}
'@
$line = [IO.File]::ReadAllText("$PSScriptRoot/../windows/Line.cs") -replace '(?m)^using .*$'
$settings = [IO.File]::ReadAllText("$PSScriptRoot/../windows/Settings.cs") -replace '(?m)^using .*$'
Add-Type -TypeDefinition ("using System.Globalization;`nusing System.Runtime.InteropServices;`n" + [IO.File]::ReadAllText("$PSScriptRoot/../windows/Machines.cs") + $settings + $line + $stubs) -IgnoreWarnings -ReferencedAssemblies System.Text.Json,System.Collections,System.Runtime.Extensions,System.Management.Automation,System.Text.RegularExpressions,System.Threading,System.Threading.Thread,System.Runtime,System.Linq,System.Memory
$state = Join-Path $Scratch 'State'
[WindowsToVm.FindFixture]::At($state)
function Expect($Name, $Who, $Action, $Want) {
    $got = [WindowsToVm.FindFixture]::Find($Name, $Who, $Action)
    if ($got -notmatch $Want) { throw "$Action '$Name' gave: $got" }
}
function Add-Machine($Name, $Who) {
    $id = [guid]::NewGuid(); $folder = Join-Path $state $id.ToString('N'); $null = [IO.Directory]::CreateDirectory($folder)
    [IO.File]::WriteAllText((Join-Path $folder 'binding.json'), (@{ Name = $Name; Lease = $(if ($Who) { @{ Owner = $Who } }) } | ConvertTo-Json -Compress))
    return $id
}
$guest = [guid]::NewGuid().ToString()
Expect '' $owner 'acquire' '^unpaired'
$first = Add-Machine 'One' ''
Expect '' $owner 'acquire' '^One$'; Expect '' '' 'status' '^One$'; Expect '' $owner 'ui' '^One$'
$null = Add-Machine 'Two' ''; $null = Add-Machine 'Three' $guest
Expect '' $owner 'acquire' '^choose_vm.*One \(free\), Three \(in use\), Two \(free\).*choose a free, powered-off connected VM.*-VM NAME'
Expect '' $owner 'push' '^not_reserved'; Expect '' $guest 'push' '^Three$'; Expect '' $guest 'acquire' '^Three$'
# While the settings of one VM are replaced, every request still finds all VMs.
$file = Join-Path (Join-Path $state $first.ToString('N')) 'binding.json'
$held = [IO.File]::Open($file, 'Open', 'ReadWrite', 'None')
$later = [Threading.Timer]::new([Threading.TimerCallback][WindowsToVm.FindFixture]::Close, $held, 150, -1)
Expect 'One' $owner 'acquire' '^One$'
[IO.File]::Move($file, "$file.away")
$again = [Threading.Timer]::new([Threading.TimerCallback][WindowsToVm.FindFixture]::Back, $file, 150, -1)
Expect 'One' $owner 'acquire' '^One$'
$later.Dispose(); $again.Dispose()
Expect 'two' $owner 'acquire' '^Two$'; Expect ([string]$first) $owner 'acquire' '^One$'; Expect 'Four' $owner 'acquire' '^unknown_vm'
$null = Add-Machine 'Four' $guest
Expect '' $guest 'ui' '^choose_vm.*uses several'; Expect 'Four' $guest 'ui' '^Four$'
$null = Add-Machine 'Two' ''; Expect 'Two' $owner 'acquire' '^ambiguous_vm'
[IO.File]::WriteAllText((Join-Path (Join-Path $state $first.ToString('N')) 'binding.json'), '{"Name":'); Expect ([string]$first) $owner 'status' '^$'; Expect 'Four' $guest 'ui' '^Four$'
foreach ($length in 0,1,65535,65536,65537,250007,16777217) {
    [WireFixture]::Transfer((Join-Path $Scratch "sample-$length"),$length)
}
'Validated the choice of a VM, native request schema, operator command refusals and binary pipe round trip'
