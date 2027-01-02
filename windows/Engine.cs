using System;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

[assembly: AssemblyTitle("Windows to VM Agent Adapter")]
[assembly: AssemblyProduct("Windows to VM Agent Adapter")]
[assembly: AssemblyVersion(WindowsToVm.Release.Version + ".0")]
[assembly: AssemblyFileVersion(WindowsToVm.Release.Version + ".0")]
[assembly: AssemblyInformationalVersion(WindowsToVm.Release.Version)]

namespace WindowsToVm
{
    public static class Release
    {
        public const string Version = "1.1.1";
    }

    public static class GuestImage
    {
        public static string Base64(string program)
        {
            using (var stream = typeof(GuestImage).Assembly.GetManifestResourceStream(program))
            using (var buffer = new MemoryStream())
            {
                stream.CopyTo(buffer);
                return Convert.ToBase64String(buffer.ToArray());
            }
        }
    }

    // Only the administrator and the dedicated service identity can read the
    // encrypted record. Machine DPAPI alone does not provide that restriction.
    public static class CredentialBox
    {
        public static string Seal(SecureString password)
        {
            var bytes = new byte[password.Length * 2];
            IntPtr ptr = Marshal.SecureStringToGlobalAllocUnicode(password);
            try
            {
                Marshal.Copy(ptr, bytes, 0, bytes.Length);
                return Convert.ToBase64String(ProtectedData.Protect(bytes, null, DataProtectionScope.LocalMachine));
            }
            finally
            {
                Marshal.ZeroFreeGlobalAllocUnicode(ptr);
                Array.Clear(bytes, 0, bytes.Length);
            }
        }

        public static SecureString Open(string sealedValue)
        {
            byte[] plain = ProtectedData.Unprotect(Convert.FromBase64String(sealedValue), null, DataProtectionScope.LocalMachine);
            try
            {
                if (plain.Length == 0 || plain.Length % 2 != 0) throw new InvalidDataException();
                var result = new SecureString();
                for (int i = 0; i < plain.Length; i += 2)
                    result.AppendChar((char)(plain[i] | plain[i + 1] << 8));
                result.MakeReadOnly();
                return result;
            }
            finally { Array.Clear(plain, 0, plain.Length); }
        }
    }

    internal sealed class Reply
    {
        public bool ok { get; set; }
        public string code { get; set; }
        public string message { get; set; }
        public System.Collections.Generic.Dictionary<string, object> result { get; set; }
        public static string Failure(string reason, string explanation)
        {
            return new JavaScriptSerializer().Serialize(new { ok = false, code = reason, message = explanation });
        }
        public static string Failure(string reason, string explanation, object details)
        {
            return new JavaScriptSerializer().Serialize(new { ok = false, code = reason, message = explanation, result = details });
        }
        public static string Success(object details)
        {
            return new JavaScriptSerializer().Serialize(new { ok = true, code = "ok", result = details });
        }
        public static Reply Parse(string json)
        {
            var response = new JavaScriptSerializer().Deserialize<Reply>(json);
            if (response == null || String.IsNullOrEmpty(response.code)) throw new InvalidDataException();
            return response;
        }
    }

    internal static class Engine
    {
        internal static readonly string Home = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Windows to VM Agent Adapter");
        internal static readonly string Data = Path.Combine(Home, "State");
        internal static readonly string Installed = Path.Combine(Home, "cvm.exe");
        // What the Start menu opens.
        internal static readonly string Window = Path.Combine(Home, "WindowsToVmAgentAdapter.exe");
        internal const string ServiceName = "WindowsToVmAgentAdapter";
        internal const string Account = @"NT SERVICE\WindowsToVmAgentAdapter";
        internal const string Channel = "WindowsToVmAgentAdapter.v1";

        static readonly string Body = Load();
        static string Load()
        {
            // In particular, do not resolve modules through the caller's profile
            // or dot-source a checkout in the privileged process. Windows looks for
            // modules in the user's Documents first, where any program can write.
            var source = new StringBuilder("$env:PSModulePath = \"$PSHOME\\Modules\"\r\n");
            foreach (var name in new[] { "State", "HyperV", "Guest", "Lifecycle", "Exchange", "Desktop", "Helper", "Free", "Controller" })
            {
                using (var stream = typeof(Engine).Assembly.GetManifestResourceStream(name + ".ps1"))
                using (var reader = new StreamReader(stream))
                    source.AppendLine(reader.ReadToEnd());
            }
            return source.ToString();
        }

        // Spaces that only read. Each one has the commands of Hyper-V loaded, which
        // takes longer than most questions. Several can read at the same time.
        static readonly System.Collections.Concurrent.ConcurrentBag<Runspace> readers = new System.Collections.Concurrent.ConcurrentBag<Runspace>();
        const int Readers = 2;

        static string Look(Func<PowerShell, string> question)
        {
            Runspace space;
            bool warm = readers.TryTake(out space);
            if (!warm)
            {
                space = RunspaceFactory.CreateRunspace();
                space.Open();
            }
            bool good = false;
            try
            {
                using (var ps = PowerShell.Create())
                {
                    ps.Runspace = space;
                    if (!warm)
                    {
                        ps.AddScript(Body).Invoke();
                        ps.Commands.Clear();
                    }
                    string answer = question(ps);
                    good = Reply.Parse(answer).ok;
                    return answer;
                }
            }
            finally
            {
                // A space in which something failed is not used again.
                if (good && readers.Count < Readers) readers.Add(space); else space.Dispose();
            }
        }

        // Reads one VM without taking its lock or changing its reservation. A VM
        // that is gone and damaged settings hold nothing.
        internal static bool Reserved(Machine machine)
        {
            var check = Reply.Parse(Run(machine, new Request { Action = "removalCheck" }));
            return check.ok && (bool)check.result["reserved"];
        }

        internal static string Run(Machine machine, Request request, bool inProgress = false)
        {
            return Look(delegate(PowerShell ps) { return Control(ps, machine, request, inProgress); });
        }

        // Every VM on this PC: the connected ones with their use, the others by name.
        internal static string List(string owner)
        {
            return Look(delegate(PowerShell ps)
            {
                ps.AddCommand("Get-CvmInventory").AddParameter("Data", Data).AddParameter("Owner", owner).AddParameter("Busy", Machines.Busy());
                return Text(ps);
            });
        }

        // The service handles one change at a time in each VM. These calls share
        // one PowerShell space, so the connection to that VM can stay open. The first
        // one takes a space that is ready already, and a new one gets ready behind it.
        static PowerShell Keep(Turn turn)
        {
            var ps = PowerShell.Create();
            if (turn.Kept != null && turn.Kept.RunspaceStateInfo.State == RunspaceState.Opened)
            {
                ps.Runspace = turn.Kept;
                return ps;
            }
            if (turn.Kept != null) turn.Kept.Dispose();
            bool warm = readers.TryTake(out turn.Kept);
            if (warm) Warm();
            else
            {
                turn.Kept = RunspaceFactory.CreateRunspace();
                turn.Kept.Open();
            }
            turn.Kept.SessionStateProxy.SetVariable("CvmKeep", true);
            ps.Runspace = turn.Kept;
            if (!warm)
            {
                ps.AddScript(Body).Invoke();
                ps.Commands.Clear();
            }
            return ps;
        }

        // The first question loads the commands of Hyper-V, which takes seconds. Ask one
        // ahead, so that nobody waits for it. A failure shows when somebody asks.
        internal static void Warm()
        {
            ThreadPool.QueueUserWorkItem(delegate { try { List(""); } catch (Exception) { } });
        }

        static void Forget(Turn turn)
        {
            if (turn.Kept != null)
            {
                // The connection to the test VM has its own space. Closing it
                // can wait for a VM that does not answer.
                try
                {
                    var space = turn.Kept.SessionStateProxy.GetVariable("CvmSpace") as Runspace;
                    if (space != null) ThreadPool.QueueUserWorkItem(delegate { try { space.Dispose(); } catch (Exception) { } });
                }
                catch (Exception) { }
                turn.Kept.Dispose();
            }
            turn.Kept = null;
        }

        internal static string Write(Machine machine, Turn turn, Request request)
        {
            using (var ps = Keep(turn))
            {
                try { return Control(ps, machine, request, false); }
                catch { Forget(turn); throw; }
            }
        }

        internal static string Ask(Machine machine, Turn turn, Request request, byte[] body, out byte[] picture)
        {
            using (var ps = Keep(turn))
            {
                try
                {
                    var output = ps.AddCommand("Invoke-CvmAsk").AddParameter("Root", machine.Root).AddParameter("Owner", request.Owner)
                                   .AddParameter("Body", body).Invoke();
                    if (output.Count != 1) throw new InvalidDataException("Unexpected helper output.");
                    var answer = (System.Collections.Hashtable)output[0].BaseObject;
                    picture = (byte[])answer["Picture"];
                    return (string)answer["Text"];
                }
                catch { Forget(turn); throw; }
            }
        }

        static string Control(PowerShell ps, Machine machine, Request request, bool inProgress)
        {
            ps.AddCommand("Invoke-CvmController")
                .AddParameter("Root", machine.Root).AddParameter("Action", request.Action)
                .AddParameter("Owner", request.Owner).AddParameter("FileName", request.FileName)
                .AddParameter("Sha256", request.Hash).AddParameter("Discard", request.Discard)
                .AddParameter("Agent", request.Agent).AddParameter("Run", request.Run)
                .AddParameter("Destination", request.Destination)
                .AddParameter("InProgress", inProgress);
            return Text(ps);
        }

        static string Text(PowerShell ps)
        {
            var output = ps.Invoke();
            if (output.Count != 1 || !(output[0].BaseObject is string))
                throw new InvalidDataException("Unexpected controller output.");
            return (string)output[0].BaseObject;
        }

        // Only the window of the program carries this script. The service has no request that
        // could run it.
        // The step that runs in the approved window. Stopping it still runs the
        // parts that take back what it had begun.
        static PowerShell step;
        internal static void Stop()
        {
            var ps = step;
            if (ps != null) ps.BeginStop(null, null);
        }

        // PowerShell hands some values over in a wrapper that no cast to text accepts,
        // such as every result of Join-Path. The pages read plain values only.
        internal static System.Collections.Hashtable Plain(System.Collections.Hashtable values)
        {
            foreach (object key in new System.Collections.ArrayList(values.Keys))
            {
                var wrapped = values[key] as PSObject;
                if (wrapped != null) values[key] = wrapped.BaseObject;
            }
            return values;
        }

        internal static System.Collections.Hashtable Prepare(string step, System.Collections.Hashtable given, PSCredential credential,
            Action<string> tell, Func<string, PSCredential> ask, Action repair)
        {
            using (var stream = typeof(Engine).Assembly.GetManifestResourceStream("Prepare.ps1"))
            using (var reader = new StreamReader(stream))
            using (var ps = PowerShell.Create())
            {
                given = given ?? new System.Collections.Hashtable();
                ps.AddScript(Body).AddStatement().AddScript(reader.ReadToEnd()).AddStatement()
                  .AddCommand("Invoke-CvmPrepare").AddParameter("Root", Data).AddParameter("Step", step)
                  .AddParameter("Given", given).AddParameter("Credential", credential)
                  .AddParameter("Tell", tell).AddParameter("Ask", ask).AddParameter("Repair", repair)
                  .AddParameter("ReadStatus", new Func<string>(Client.List));
                Engine.step = ps;
                System.Collections.ObjectModel.Collection<PSObject> output;
                // A stopped step has no answer, but it has written into the given values.
                try { output = ps.Invoke(); } finally { Engine.step = null; Plain(given); }
                if (output.Count != 1 || !(output[0].BaseObject is System.Collections.Hashtable))
                    throw new InvalidDataException("Unexpected answer from the step " + step + ".");
                return Plain((System.Collections.Hashtable)output[0].BaseObject);
            }
        }
    }
}
