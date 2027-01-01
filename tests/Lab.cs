using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Threading;

namespace WindowsToVm
{
    // Stand-in VMs for the real service, tools and client. lab.py compiles this
    // together with the product's own source. Nothing here can reach Hyper-V,
    // the installed adapter or its folder.
    public sealed class LabPoint
    {
        public Guid Id { get; set; }
        public Guid VMId { get; set; }
        public DateTime CreationTime { get { return new DateTime(2026, 12, 12, 14, 20, 0); } }
        public string Name { get; set; }
        public string State { get; set; }
    }

    public sealed class LabVm
    {
        public Guid Id { get; set; }
        public string Name { get; set; }
        public string Path { get; set; }
        public string State { get; set; }
        public int Generation { get { return 2; } }
        public TimeSpan Uptime { get { return TimeSpan.FromMinutes(3); } }
        public string Heartbeat { get { return "OkApplicationsHealthy"; } }
        public bool AutomaticCheckpointsEnabled { get { return false; } }
        public string CheckpointType { get { return "Production"; } }
        public long MemoryStartup { get { return Memory * 1073741824L; } }
        // In GB. The PC has 32 of them free.
        public int Memory = 4;
        public LabPoint Point { get; set; }
        public LabPoint Active { get; set; }
        public int Restored { get; set; }
        // How long this one needs to start, in milliseconds.
        public int Slow { get; set; }
        // What its helper answers instead of its desktop, and how many times.
        public string Refusal { get; set; }
        public int Refusals { get; set; }
        // How long its helper needs for its next answer, in milliseconds.
        public int Hangs { get; set; }
    }

    public static class Lab
    {
        public static readonly string Home = Environment.GetEnvironmentVariable("CVM_LAB");
        public static readonly string Channel = Environment.GetEnvironmentVariable("CVM_LAB_PIPE");
        static readonly object Gate = new object();
        static readonly Dictionary<Guid, LabVm> machines = new Dictionary<Guid, LabVm>();
        // How long each look at a VM takes, as Hyper-V needs its time too.
        public static readonly int Delay = Int32.Parse(Environment.GetEnvironmentVariable("CVM_LAB_DELAY") ?? "0");
        // How long the tools wait for an answer before they say that it is still running.
        public static readonly int Patience = Int32.Parse(Environment.GetEnvironmentVariable("CVM_LAB_PATIENCE") ?? "45000");
        static int trips;
        // Added to the clock of the waiting line, so that no test waits for minutes.
        static long ahead;
        public static long Ahead
        {
            get
            {
                string file = Path.Combine(Home, "ahead.txt");
                if (!File.Exists(file)) return ahead;
                try { ahead = Int64.Parse(File.ReadAllText(file)) * 1000; } catch (IOException) { } catch (FormatException) { }
                return ahead;
            }
        }
        public static void Trip() { Interlocked.Increment(ref trips); }

        // Every line of the file names one VM: ID, name, name of its checkpoint.
        public static LabVm[] Machines()
        {
            if (Delay != 0) Thread.Sleep(Delay);
            lock (Gate)
            {
                foreach (string line in File.ReadAllLines(Path.Combine(Home, "machines.txt")))
                {
                    string[] parts = line.Split('|');
                    Guid id = new Guid(parts[0]);
                    if (machines.ContainsKey(id)) continue;
                    var point = new LabPoint { Id = new Guid(parts[3]), VMId = id, Name = parts[2], State = "Off" };
                    machines[id] = new LabVm { Id = id, Name = parts[1], Path = "Lab", State = parts[4], Point = point, Active = point };
                }
                return new List<LabVm>(machines.Values).ToArray();
            }
        }

        // With CVM_LAB_MODULE the real commands of Hyper-V are loaded, for their time.
        // The names below still come first.
        internal static readonly string Script = (Environment.GetEnvironmentVariable("CVM_LAB_MODULE") == "1" ? "" : "\nfunction Import-CvmHyperV { }") + @"
function Get-VM { param($Name, $Id, $ErrorAction) @([WindowsToVm.Lab]::Machines() | Where-Object { (-not $Name -or $_.Name -eq $Name) -and (-not $Id -or $_.Id -eq [guid]$Id) }) }
function Get-VMSnapshot { param($VM, $ParentOf) if ($VM) { $VM.Point } elseif ($ParentOf -is [WindowsToVm.LabVm]) { $ParentOf.Active } }
function Get-VMProcessor { param($VM) @{ ExposeVirtualizationExtensions = $true } }
function Get-VMHardDiskDrive { param($VM) @{ Path = 'lab.avhdx' } }
function Get-VMNetworkAdapter { param($VM) @{ SwitchName = 'Lab' } }
function Get-VMDvdDrive { param($VM) }
function Get-VMFirmware { param($VM) @{ SecureBoot = 'On' } }
function Get-VMSecurity { param($VM) @{ TpmEnabled = $true } }
function Start-VM { param($VM, $Confirm) if ($VM.Memory -gt 32) { throw 'Zu wenig Arbeitsspeicher.' }; Start-Sleep -Milliseconds $VM.Slow; $VM.State = 'Running' }
function Stop-VM { param($VM, [switch] $TurnOff, $Confirm) $VM.State = 'Off' }
function Restore-VMSnapshot { param($VMSnapshot, $Confirm) $vm = Get-VM -Id $VMSnapshot.VMId; $vm.Active = $VMSnapshot; $vm.Restored++ }
function Remove-VMSavedState { param($VM) $VM.State = 'Off' }
function Get-CimInstance { param($Namespace, $ClassName, $Filter, $ErrorAction)
    if ($ClassName -eq 'Win32_OperatingSystem') { return @{ FreePhysicalMemory = 33554432 } }
    $id = $Filter.Split([char]39)[1]; $vm = Get-VM -Id $id
    [pscustomobject]@{ Name = $id; EnabledState = $(if ($vm.State -eq 'Off') { 3 } else { 2 }) } }
function Open-CvmVerifiedSession { 'lab' }
function Close-CvmSession { }
function Invoke-CvmTimed { }
function Request-CvmShutdown($Binding, $Target) { $Target.VM.State = 'Off' }
function Invoke-CvmHelper([string] $Root, [string] $Owner, [byte[]] $Body) {
    $binding = Read-CvmBinding $Root
    $vm = Get-VM -Id $binding.VMId
    Assert-CvmTransition $binding.Lease 'desktop-check' ([string]$vm.State) $false
    if ($vm.Hangs) { $time = $vm.Hangs; $vm.Hangs = 0; Start-Sleep -Milliseconds $time }
    if ($vm.Refusals -gt 0) { $vm.Refusals--; Stop-Cvm $vm.Refusal 'Windows is not ready.' }
    @{ Text = '{""ok"":true,""code"":""ok"",""result"":{""width"":1280,""height"":800}}'; Picture = [byte[]]@() } }
";

        // A client that ends before its answer comes: drop ACTION OWNER VM SIZE WAIT.
        internal static int Drop(string[] args)
        {
            using (var pipe = new System.IO.Pipes.NamedPipeClientStream(".", Channel, System.IO.Pipes.PipeDirection.InOut, System.IO.Pipes.PipeOptions.Asynchronous))
            {
                pipe.Connect(5000);
                Wire.Send(pipe, new Request { Action = args[1], Owner = args[2], Machine = args[3], Size = Int64.Parse(args[4]), Agent = "Codex" }.Header());
                Thread.Sleep(Int32.Parse(args[5]));
            }
            return 0;
        }

        // The service in a plain process. It ends with its input.
        internal static void Serve(object broker)
        {
            const BindingFlags hidden = BindingFlags.Instance | BindingFlags.NonPublic;
            broker.GetType().GetMethod("OnStart", hidden).Invoke(broker, new object[] { new string[0] });
            Console.WriteLine("ready " + System.Diagnostics.Process.GetCurrentProcess().Id);
            for (string line; (line = Console.ReadLine()) != null; )
                if (line == "trips") Console.WriteLine(Interlocked.Exchange(ref trips, 0));
                else if (line == "cost")
                {
                    var me = System.Diagnostics.Process.GetCurrentProcess();
                    Console.WriteLine((long)me.TotalProcessorTime.TotalMilliseconds + " " + me.PrivateMemorySize64 / 1048576 + " " + me.Threads.Count);
                }
                else if (line == "stop") Console.WriteLine(Stop(broker) ? "stopped" : "refused");
                // NAME state Running: as if the user did it in Hyper-V.
                else foreach (var vm in Machines())
                {
                    string[] word = line.Split(' ');
                    if (word[0] != vm.Name) continue;
                    if (word[1] == "state") vm.State = word[2];
                    if (word[1] == "slow") vm.Slow = Int32.Parse(word[2]);
                    if (word[1] == "hangs") vm.Hangs = Int32.Parse(word[2]);
                    if (word[1] == "memory") vm.Memory = Int32.Parse(word[2]);
                    if (word[1] == "point") vm.Point.Name = word[2];
                    if (word[1] == "refuse") { vm.Refusal = word[2]; vm.Refusals = Int32.Parse(word[3]); }
                    Console.WriteLine(word[1] == "restored" ? vm.Restored.ToString() : word[1] == "refusals" ? vm.Refusals.ToString() : word[1] == "is" ? vm.State : "set");
                }
            Stop(broker);
            Environment.Exit(0);
        }

        // As Windows asks a service to stop. One that refuses goes on.
        static bool Stop(object broker)
        {
            try { broker.GetType().GetMethod("OnStop", BindingFlags.Instance | BindingFlags.NonPublic).Invoke(broker, null); return true; }
            catch (TargetInvocationException ex) { if (ex.InnerException is InvalidOperationException) return false; throw; }
        }
    }
}
