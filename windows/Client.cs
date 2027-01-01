using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.ServiceProcess;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace WindowsToVm
{
    internal static class Client
    {
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetNamedPipeServerProcessId(SafePipeHandle handle, out uint pid);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr OpenSCManager(string computer, string database, uint rights);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr OpenService(IntPtr manager, string name, uint rights);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool QueryServiceStatusEx(IntPtr service, int level, byte[] data, int size, out int needed);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool QueryServiceConfig(IntPtr service, IntPtr data, int size, out int needed);
        [DllImport("advapi32.dll")] static extern bool CloseServiceHandle(IntPtr handle);

        static void VerifyServer(NamedPipeClientStream pipe)
        {
            uint pid;
            if (!GetNamedPipeServerProcessId(pipe.SafePipeHandle, out pid) || pid == 0) throw new InvalidDataException();
            uint runs;
            string account = Account(Engine.ServiceName, out runs);
            if (runs != pid || !String.Equals(account, Engine.Account, StringComparison.OrdinalIgnoreCase)) throw new UnauthorizedAccessException();
        }

        // Asks the service manager itself. The same question over WMI took up to 90 ms
        // before every command, and a wait of WMI held every command.
        internal static string Account(string name, out uint process)
        {
            IntPtr manager = OpenSCManager(null, null, 1), service = IntPtr.Zero, data = IntPtr.Zero;
            try
            {
                if (manager == IntPtr.Zero || (service = OpenService(manager, name, 5)) == IntPtr.Zero) throw new UnauthorizedAccessException();
                int size;
                var state = new byte[36];
                if (!QueryServiceStatusEx(service, 0, state, state.Length, out size)) throw new UnauthorizedAccessException();
                process = BitConverter.ToUInt32(state, 28);
                data = Marshal.AllocHGlobal(8192);
                if (!QueryServiceConfig(service, data, 8192, out size)) throw new UnauthorizedAccessException();
                // The account is the seventh value of QUERY_SERVICE_CONFIG.
                return Marshal.PtrToStringUni(Marshal.ReadIntPtr(data, 48));
            }
            finally
            {
                if (data != IntPtr.Zero) Marshal.FreeHGlobal(data);
                if (service != IntPtr.Zero) CloseServiceHandle(service);
                if (manager != IntPtr.Zero) CloseServiceHandle(manager);
            }
        }

        static void Collect(NamedPipeClientStream pipe, string destination, Reply reply)
        {
            string temp = Path.Combine(Path.GetDirectoryName(destination), Guid.NewGuid().ToString("N") + ".partial");
            bool staged = false;
            try
            {
                using (var file = new FileStream(temp, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, 65536))
                {
                    staged = true;
                    string hash = Wire.Transfer(pipe, file, Convert.ToInt64(reply.result["bytes"]), false, true);
                    if (hash != (string)reply.result["sha256"]) throw new InvalidDataException();
                    Acknowledge(pipe);
                    // Finish the local read-back independently of the connection.
                    if (Wire.Digest(file) != hash) throw new InvalidDataException();
                }
                File.Move(temp, destination);
                staged = false;
            }
            finally { if (staged) File.Delete(temp); }
        }

        static void Acknowledge(NamedPipeClientStream pipe)
        {
            // The final message only releases the server's wait. Once we have
            // the complete reply a lost acknowledgement cannot undo the work.
            try { Wire.Send(pipe, "received"); }
            catch (IOException) { }
            catch (System.TimeoutException) { }
            catch (AggregateException ex) { if (!(ex.GetBaseException() is IOException)) throw; }
        }

        internal static string Exchange(Request request, string directory)
        {
            string local = Path.Combine(directory, request.FileName);
            bool push = request.Action == "push";
            if (request.Action == "pull" && File.Exists(local))
                return Reply.Failure("destination_exists", request.FileName + " already exists in " + directory + ". Move it or use another folder.");
            if (push && !File.Exists(local))
                return Reply.Failure("invalid_source", request.FileName + " was not found in " + directory + ".");
            if (push && (File.GetAttributes(local) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0)
                return Reply.Failure("invalid_source", request.FileName + " is a link. Send the real file.");
            using (var input = push ? File.OpenRead(local) : null)
            using (var pipe = new NamedPipeClientStream(".", Engine.Channel,
                    PipeAccessRights.ReadWrite | PipeAccessRights.Synchronize, PipeOptions.Asynchronous,
                    TokenImpersonationLevel.Identification, HandleInheritability.None))
            {
                if (push) request.Size = input.Length;
                try { pipe.Connect(5000); }
                catch (IOException ex)
                {
                    // Windows can return ERROR_SEM_TIMEOUT or ERROR_PIPE_BUSY
                    // when every server instance is serving another client.
                    if (ex.HResult != unchecked((int)0x80070079) && ex.HResult != unchecked((int)0x800700E7)) throw;
                    return Reply.Failure("service_busy", "No request was sent. Wait for the active adapter command to finish, then check status.");
                }
                catch (System.TimeoutException)
                {
                    return Reply.Failure("service_timeout", "No request was sent. Check the service and any command already running.");
                }
                VerifyServer(pipe);
                Wire.Send(pipe, request.Header());
                string json = Wire.Receive(pipe, false);
                string uploaded = null;
                if (push && json == "upload")
                {
                    uploaded = Wire.Transfer(pipe, input, request.Size, true, true);
                    json = Wire.Receive(pipe, false);
                }
                var reply = Reply.Parse(json);
                if (reply.ok && push && (uploaded == null || request.Size != Convert.ToInt64(reply.result["bytes"]) ||
                    uploaded != (string)reply.result["sha256"])) throw new InvalidDataException();
                if (reply.ok && request.Action == "pull") Collect(pipe, local, reply);
                else Acknowledge(pipe);
                return json;
            }
        }

        // One request to the helper in the test VM, with an optional picture.
        internal static Reply Act(Request request, string body, out byte[] picture)
        {
            picture = null;
            using (var pipe = new NamedPipeClientStream(".", Engine.Channel,
                    PipeAccessRights.ReadWrite | PipeAccessRights.Synchronize, PipeOptions.Asynchronous,
                    TokenImpersonationLevel.Identification, HandleInheritability.None))
            {
                pipe.Connect(5000);
                VerifyServer(pipe);
                byte[] data = Wire.Encode(body);
                if (data.Length > Wire.AskLimit) throw new RequestException("The request is too long. Send long text as a file.");
                Wire.Send(pipe, request.Header());
                Wire.Send(pipe, data);
                var reply = Reply.Parse(Wire.Decode(Wire.Receive(pipe, Wire.AnswerLimit, 120000)));
                if (reply.ok) picture = Wire.Receive(pipe, Wire.PictureLimit, 30000);
                Acknowledge(pipe);
                return reply;
            }
        }

        // One question of a session that waits for a VM. The service answers as soon as
        // the VM is its own, or after this time. A lost connection loses no place.
        internal static Reply Ask(Request request, long milliseconds, out string json)
        {
            if (request.Action != "stay") request.Action = "wait";
            request.Size = Math.Max(0, Math.Min(Request.Patience, milliseconds));
            json = null;
            try { json = Exchange(request, Path.GetTempPath()); }
            catch (IOException) { }
            catch (AggregateException ex) { if (!(ex.GetBaseException() is IOException)) throw; }
            if (json == null) json = Reply.Failure("service_timeout", "The adapter service ended the connection. This session keeps its place in line for " + Line.Keep / 60 + " minutes. Ask again.");
            var reply = Reply.Parse(json);
            // The user agreed to what was in the VM at this moment. The next question is
            // about a later one, when somebody may have begun something else there.
            if (!reply.ok && reply.code != "service_busy") request.Discard = false;
            // From now on it has a place. The service forgets it when the session gives it up.
            if (reply.code == "busy") request.Action = "stay";
            return reply;
        }

        // Whether asking again can bring the VM.
        internal static bool Again(Reply reply) { return reply.code == "busy" || reply.code == "service_busy" || reply.code == "service_timeout"; }

        // A service that answers early is asked once a second at most.
        internal static void Pause(long asked, long left) { Thread.Sleep((int)Math.Max(0, Math.Min(1000 - asked, left))); }

        static string Queue(Request request, int seconds)
        {
            var watch = Stopwatch.StartNew();
            while (true)
            {
                long begun = watch.ElapsedMilliseconds;
                string json;
                var reply = Ask(request, seconds * 1000L - begun, out json);
                long left = seconds * 1000L - watch.ElapsedMilliseconds;
                if (left <= 0 || !Again(reply)) return json;
                Pause(watch.ElapsedMilliseconds - begun, left);
            }
        }

        internal static string List()
        {
            return Exchange(new Request { Action = "list" }, Directory.GetCurrentDirectory());
        }

        // The session that gives this command. Codex and Claude Code say which one is at
        // work. In Linux the launcher cvm reads the same values and hands over what it found.
        static string Value(string name) { return Environment.GetEnvironmentVariable(name) ?? ""; }
        static readonly string[,] Sessions = { { "CODEX_THREAD_ID", "Codex" }, { "CLAUDE_CODE_SESSION_ID", "Claude Code" } };
        static int Known()
        {
            for (int one = 0; Value("CVM_OWNER").Length == 0 && one < Sessions.GetLength(0); one++) if (Value(Sessions[one, 0]).Length != 0) return one;
            return -1;
        }
        internal static string Owner() { return Known() < 0 ? Value("CVM_OWNER") : Value(Sessions[Known(), 0]); }
        internal static string Agent() { return Known() < 0 ? Value("CVM_AGENT") : Sessions[Known(), 1]; }

        static string Invoke(string[] args)
        {
            var request = new Request { Owner = Owner(), Agent = Agent() };
            if (args.Length != 0) request.Action = args[0].ToLowerInvariant();
            // A script can name its VM once for all of its commands.
            if (request.Action != "list" && request.Action != "waiting") request.Machine = Environment.GetEnvironmentVariable("CVM_VM") ?? "";
            string directory = Directory.GetCurrentDirectory();
            int wait = 0;
            for (int i = 1; i < args.Length; i++)
            {
                string option = args[i].ToLowerInvariant();
                if (option != "-discard" && i + 1 == args.Length) throw new RequestException("Add a value after " + args[i] + ".");
                switch (option)
                {
                    case "-filename": request.FileName = args[++i]; break;
                    case "-sha256": request.Hash = args[++i]; break;
                    case "-directory": directory = Path.GetFullPath(args[++i]); break;
                    case "-vm": request.Machine = args[++i]; break;
                    case "-discard": request.Discard = true; break;
                    case "-wait":
                        if (!Int32.TryParse(args[++i], NumberStyles.None, CultureInfo.InvariantCulture, out wait) || wait < 1 || wait > 600) throw new RequestException("-Wait takes 1 to 600 seconds.");
                        break;
                    default: throw new RequestException("Unknown option " + args[i] + ".");
                }
            }
            if (request.Action == "ui") throw new RequestException("Use the native tools for this.");
            if (request.Waits) throw new RequestException("Use acquire -Wait SECONDS.");
            if (wait != 0 && request.Action != "acquire") throw new RequestException("-Wait is only for acquire.");
            request.Validate();
            if (wait != 0) return Queue(request, wait);
            return Exchange(request, directory);
        }

        static int Main(string[] args)
        {
            if (args.Length == 1 && args[0] == "version")
            {
                Console.WriteLine(Release.Version);
                return 0;
            }
            if (args.Length == 1 && args[0] == "tools") return Tools.Run();
            if (args.Length != 0 && args[0] == "rights") return Rights.Run(args);
            if (args.Length == 1 && args[0] == "service")
            {
                Environment.CurrentDirectory = Engine.Home;
                ServiceBase.Run(new Broker());
                return 0;
            }
            string json;
            try { json = Invoke(args); }
            catch (System.TimeoutException) { json = Reply.Failure("service_timeout", "Check service availability and status before retrying."); }
            catch (RequestException ex) { json = Reply.Failure("invalid_command", ex.Message); }
            catch (InvalidDataException) { json = Reply.Failure("invalid_reply", "The answer from the adapter service could not be verified. Check status before you repeat the command."); }
            catch (Exception) { json = Reply.Failure("client_error", "Check service, local access and command arguments. Inspect status before retrying."); }
            // A script can print any language. ASCII survives every console.
            Console.WriteLine(System.Text.RegularExpressions.Regex.Replace(json, "[^\u0000-\u007F]",
                m => "\\u" + ((int)m.Value[0]).ToString("x4")));
            Reply reply = Reply.Parse(json);
            return reply.ok ? 0 : (reply.code == "guest_failed" ? 3 : 1);
        }
    }
}
