using System;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace WindowsToVm
{
    internal sealed class Broker : ServiceBase
    {
        readonly ManualResetEvent stopping = new ManualResetEvent(false);
        // A test or a copy can take minutes. Keep listeners for the other VMs and
        // for inspection. Overlapping writes in one VM are refused, not queued.
        // Half of them at most may hold the question of a session that waits.
        readonly Thread[] workers = new Thread[32];
        int waiting;

        [DllImport("kernel32.dll")]
        static extern bool PeekNamedPipe(SafePipeHandle pipe, IntPtr buffer, int size, IntPtr read, IntPtr available, IntPtr left);

        internal Broker() { ServiceName = Engine.ServiceName; Line.Born = Line.Clock(); }

        protected override void OnStart(string[] args)
        {
            var owner = new SecurityIdentifier(File.ReadAllText(Path.Combine(Engine.Data, "operator.sid")));
            var acl = new PipeSecurity();
            acl.SetAccessRuleProtection(true, false);
            acl.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.NetworkSid, null),
                PipeAccessRights.FullControl, AccessControlType.Deny));
            acl.AddAccessRule(new PipeAccessRule(WindowsIdentity.GetCurrent().User, PipeAccessRights.FullControl, AccessControlType.Allow));
            acl.AddAccessRule(new PipeAccessRule(owner, PipeAccessRights.ReadWrite | PipeAccessRights.Synchronize, AccessControlType.Allow));
            try
            {
                for (int i = 0; i < workers.Length; i++)
                {
                    var server = new NamedPipeServerStream(Engine.Channel, PipeDirection.InOut, workers.Length, PipeTransmissionMode.Byte,
                        PipeOptions.Asynchronous, 65536, 65536, acl);
                    workers[i] = new Thread(delegate() { Listen(server); }) { IsBackground = true };
                    workers[i].Start();
                }
            }
            catch { stopping.Set(); throw; }
            Engine.Warm();
        }

        protected override void OnStop()
        {
            // An update, a repair and the removal all stop the service first. The test of an agent
            // would be lost, so Windows gets a refusal and the service goes on.
            if (Reserved()) throw new InvalidOperationException("An agent session has reserved a test VM.");
            stopping.Set();
            // The journal remains pending if Windows interrupts an active call.
            foreach (var worker in workers) if (worker != null) worker.Join(5000);
        }

        static bool Reserved()
        {
            if (Machines.Busy().Length != 0) return true;
            foreach (var machine in Machines.All())
                if (machine.Owner.Length != 0 && Engine.Reserved(machine)) return true;
            return false;
        }

        void Listen(NamedPipeServerStream server)
        {
            using (server)
            {
                while (!stopping.WaitOne(0))
                {
                    IAsyncResult connection = server.BeginWaitForConnection(null, null);
                    var ready = connection.AsyncWaitHandle;
                    // Windows still signals the handle of a wait that ends here. Without
                    // the handle that would end the whole service as if it had failed.
                    if (WaitHandle.WaitAny(new[] { ready, stopping }) != 0) return;
                    server.EndWaitForConnection(connection);
                    ready.Dispose();
                    try { Dispatch(server); }
                    catch (Exception problem)
                    {
                        // Name the kind of failure, never its private details.
                        try { Wire.Send(server, Reply.Failure("controller_error", "The adapter service could not finish this command (" + problem.GetType().Name + "). It may have taken effect. Check status, or use see, before you repeat it.")); }
                        catch (Exception) { /* Client no longer present. */ }
                    }
                    // Disconnect can discard unread writes. Wait for the client
                    // to finish reading, even if a command was refused.
                    try { Wire.Receive(server, true); } catch (Exception) { }
                    server.Disconnect();
                }
            }
        }

        void Dispatch(NamedPipeServerStream pipe)
        {
            var request = Request.Parse(Wire.Receive(pipe, true));
            // Read it before any refusal, so the client can read the answer.
            byte[] body = request.Action == "ui" ? Wire.Receive(pipe, Wire.AskLimit, 10000) : null;
            if (request.Action == "list")
            {
                Wire.Send(pipe, Lines.With(Engine.List(request.Owner), request.Owner));
                return;
            }
            if (request.Action == "waiting")
            {
                Wire.Send(pipe, Lines.Show(Machines.All(), request.Owner));
                return;
            }
            string refusal;
            var machine = Machines.Find(Machines.All(), request.Machine, request.Owner, request.Action, out refusal);
            if (machine == null)
            {
                Wire.Send(pipe, refusal);
                return;
            }
            var turn = Machines.Turn(machine.Key);
            // The running script's command keeps the write turn. A cancel may
            // pass it, because it only stops that script.
            if (request.Action == "status" || (request.Action == "cancel" && turn.Writing))
            {
                string said = Engine.Run(machine, request, turn.Writing);
                Wire.Send(pipe, request.Action == "status" ? Lines.With(said, machine, request.Owner) : said);
                return;
            }
            if (request.Action == "acquire" || request.Action == "wait")
            {
                Wire.Send(pipe, Reserve(pipe, machine, turn, request));
                return;
            }
            if (request.Action == "release" && Lines.Leave(turn, request.Owner) && !Same(Machines.Read(machine.Key), request.Owner))
            {
                Wire.Send(pipe, Reply.Success(new { vm = machine.Name, mine = false, gaveUpPlace = true }));
                return;
            }
            if (!turn.Take(3000))
            {
                Wire.Send(pipe, Reply.Failure("service_busy", "Another command is running in " + machine.Name + ". This one was not started. Wait for it to finish. To stop a running script, use cancel."));
                return;
            }
            try { Execute(pipe, machine, turn, request, body); }
            finally { turn.Free(); }
        }

        static bool Same(Machine machine, string owner) { return machine != null && String.Equals(machine.Owner, owner, StringComparison.OrdinalIgnoreCase); }

        // The only way to a reservation, for every client. Who asked first goes
        // first. Looking at the order and starting the grant are one step under the
        // lock of this VM. Hyper-V is asked after it, so no other VM waits for that.
        string Reserve(NamedPipeServerStream pipe, Machine machine, Turn turn, Request request)
        {
            var ask = new Request { Action = "acquire", Owner = request.Owner, Agent = request.Agent, Discard = request.Discard };
            var watch = System.Diagnostics.Stopwatch.StartNew();
            for (bool first = true; ; first = false)
            {
                int changes, number;
                bool took = false;
                Queued place;
                lock (turn) changes = turn.Changes;
                machine = Machines.Read(machine.Key) ?? machine;
                if (Same(machine, request.Owner))
                {
                    // Also after a lost answer. The controller says how to go on.
                    Lines.Leave(turn, request.Owner);
                    if (!turn.Take(3000)) return Reply.Failure("service_busy", "Another command is running in " + machine.Name + ". This one was not started. Wait for it to finish. To stop a running script, use cancel.");
                    // To wait for a VM that the session has already is no mistake.
                    if (request.Action == "wait") ask.Action = "status";
                    try { return Engine.Write(machine, turn, ask); } finally { turn.Free(); }
                }
                // The user agreed to what is in the VM at that moment, and not to what
                // somebody does in it after the run of another session.
                if (machine.Owner.Length != 0) ask.Discard = false;
                lock (turn)
                {
                    place = turn.Line.Ask(request.Owner, request.Agent, first);
                    if (place == null) return Reply.Failure("left_line", "This session gave up its place in line for " + machine.Name + ". Nothing was reserved.");
                    number = turn.Line.Number(request.Owner);
                    if (number == 1 && machine.Owner.Length == 0 && !turn.Writing) turn.Writing = took = true;
                    else turn.Line.Save();
                }
                if (took)
                {
                    string answer;
                    bool later;
                    try
                    {
                        answer = Engine.Write(machine, turn, ask);
                        var reply = Reply.Parse(answer);
                        // Somebody outside the service holds the VM for a moment: the user, who frees it, or an approved step.
                        later = reply.code == "busy" || reply.code == "lock_unavailable";
                        lock (turn)
                        {
                            if (!later && reply.code != "vm_in_use") turn.Line.Leave(request.Owner);
                            turn.Line.Save();
                        }
                    }
                    finally { turn.Free(); }
                    if (!later) return answer;
                    lock (turn) changes = turn.Changes;
                }
                // The command that just ends there can be the release before this one.
                long left = (request.Action == "wait" ? request.Size : number == 1 && machine.Owner.Length == 0 && !took ? 3000 : 0) - watch.ElapsedMilliseconds;
                if (left <= 0 || stopping.WaitOne(0)) return Lines.Busy(machine, turn, request.Owner);
                if (Interlocked.Increment(ref waiting) > workers.Length / 2)
                {
                    Interlocked.Decrement(ref waiting);
                    return Lines.Busy(machine, turn, request.Owner);
                }
                try
                {
                    // Every change in the service wakes this at once. The user can also
                    // free a VM outside it, so look again every second.
                    lock (turn)
                    {
                        place.Open++;
                        try { if (turn.Changes == changes) Monitor.Wait(turn, (int)Math.Min(left, 1000)); }
                        finally { place.Open--; place.Seen = Line.Clock(); }
                        // Nobody would use a VM that goes to a client that has ended.
                        // Its place stays only for as long as asking again takes.
                        if (!PeekNamedPipe(pipe.SafePipeHandle, IntPtr.Zero, 0, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero))
                        {
                            place.Seen -= (Line.Keep - Line.Gone) * 1000L;
                            throw new IOException();
                        }
                    }
                }
                finally { Interlocked.Decrement(ref waiting); }
            }
        }

        static void Execute(NamedPipeServerStream pipe, Machine machine, Turn turn, Request request, byte[] body)
        {
            if (request.Action == "ui")
            {
                byte[] picture;
                string said = Engine.Ask(machine, turn, request, body, out picture);
                Wire.Send(pipe, said);
                if (picture != null) Wire.Send(pipe, picture);
                return;
            }
            if (request.Action != "push" && request.Action != "pull")
            {
                Wire.Send(pipe, Engine.Write(machine, turn, request));
                return;
            }

            string answer = Engine.Write(machine, turn, new Request { Action = request.Action + "-check", Owner = request.Owner });
            var check = Reply.Parse(answer);
            if (!check.ok)
            {
                Wire.Send(pipe, answer);
                return;
            }
            Guid run = Guid.ParseExact((string)check.result["run"], "N");
            // Only the service can access this staging area. The client's local
            // file path never crosses the pipe, even for privileged file copies.
            string folder = Path.Combine(machine.Exchange, run.ToString("N"));
            string path = Path.Combine(folder, request.FileName);
            if ((File.GetAttributes(folder) & FileAttributes.ReparsePoint) != 0) throw new InvalidDataException();
            // Only a stopped service leaves a copy here. The original is still
            // with the client or in the guest.
            if (File.Exists(path)) File.Delete(path);
            string result;
            try
            {
                if (request.Action == "push")
                {
                    using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    {
                        Wire.Send(pipe, "upload");
                        Wire.Transfer(pipe, file, request.Size, false);
                    }
                }
                result = Engine.Write(machine, turn, request);
                if (request.Action == "pull" && Reply.Parse(result).ok)
                {
                    Wire.Send(pipe, result);
                    using (var file = File.OpenRead(path)) Wire.Transfer(pipe, file, file.Length, true);
                    return;
                }
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
            Wire.Send(pipe, result);
        }
    }
}
