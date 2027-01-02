using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

namespace WindowsToVm
{
    // A refusal that the agent reads. The picture shows the test VM then.
    internal sealed class ToolException : Exception
    {
        internal readonly string Code;
        internal byte[] Picture;
        internal ToolException(string code, string text) : base(text) { Code = code; }
    }

    internal sealed class Answer
    {
        internal string Text = "";
        internal byte[] Picture;
        internal bool Failed;
    }

    // Native tools for every agent that speaks MCP over standard input and output.
    // This process has the rights of the user. The service decides everything.
    internal static class Tools
    {
        // Some agents stop a tool after 60 seconds. Answer before that.
        const int Patience = 45000;
        static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 100000000, RecursionLimit = 40 };
        static readonly object Output = new object(), Turn = new object();
        static Stream output;
        static int open;
        // The name that the agent gave when it connected.
        static string agent = Client.Agent();
        // One piece of long work per session and VM. Several VMs work side by side.
        static readonly List<Work> current = new List<Work>();

        // Work that can outlast one call. Only wait collects its result.
        internal sealed class Work
        {
            internal string Tool, Owner, Machine, Step = "starting";
            internal readonly ManualResetEvent Done = new ManualResetEvent(false);
            internal Answer Result;
            internal readonly Stopwatch Watch = Stopwatch.StartNew();
            // While begin waits in line: what the service says about it, when the agent
            // asked last, and whether it gave the place up. Change these under its lock.
            internal bool Queued, Leaving;
            internal long Asked = WindowsToVm.Line.Clock();
        }
        // The agent is gone. Nobody would use a VM that comes now.
        static volatile bool ended;

        // Each call carries its own session. A shared process stays correct.
        internal sealed class Session
        {
            // Without a name the service takes the one VM of this session.
            internal string Owner, Agent, Machine = "";
            internal Action<string> Tell = delegate { };
            internal Work Work;

            internal Session In(string machine) { return new Session { Owner = Owner, Agent = Agent, Machine = machine }; }

            internal Reply Do(string action, string file = "", bool discard = false, string folder = "")
            {
                var reply = Reply.Parse(Client.Exchange(new Request { Action = action, Owner = Owner, Agent = Agent, Machine = Machine, FileName = file, Discard = discard },
                    folder.Length == 0 ? Path.GetTempPath() : folder));
                if (!reply.ok) throw Refused(reply, Machine);
                return reply;
            }

            internal Dictionary<string, object> Ask(Dictionary<string, object> request, out byte[] picture)
            {
                var reply = Client.Act(new Request { Action = "ui", Owner = Owner, Agent = Agent, Machine = Machine }, Json.Serialize(request), out picture);
                if (!reply.ok) throw Refused(reply, Machine);
                return reply.result;
            }

            // The service names the commands of cvm. An agent that has the
            // tools uses begin, which knows how to continue every run.
            internal static ToolException Refused(Reply reply, string machine)
            {
                string text = reply.message.Replace("Name one with -VM NAME.", "Name it in vm.").Replace("Name it with -VM NAME.", "Pass its name to begin in vm.");
                if (reply.code == "not_reserved") text = "This session does not hold a test VM. Use begin first.";
                if (reply.code == "owned_boot_required") text = "The test VM is not running for this session. Use begin. It continues the run with its files.";
                if (reply.code == "vm_in_use") text = (machine.Length == 0 ? "The VM" : machine) + " is on, but no session reserved it. The user may be working in it. Try a free VM first. Only with their explicit consent to discard that work, use begin with " + (machine.Length == 0 ? "" : "vm set to this name and ") + "takeOver set to true. It switches the VM off and resets it to its clean state.";
                if (reply.code == "interrupted" && text.IndexOf(". ") > 0) text = text.Substring(0, text.IndexOf(". ") + 2) + "Use begin to continue the run. Its files stay.";
                return new ToolException(reply.code, text);
            }

            internal Dictionary<string, object> Ask(params object[] pairs)
            {
                byte[] unused;
                var request = new Dictionary<string, object>();
                for (int i = 0; i < pairs.Length; i += 2) request[(string)pairs[i]] = pairs[i + 1];
                return Ask(request, out unused);
            }
        }

        internal static int Run()
        {
            output = Console.OpenStandardOutput();
            using (var input = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false)))
            {
                string line;
                while ((line = input.ReadLine()) != null)
                {
                    if (line.Trim().Length == 0) continue;
                    Dictionary<string, object> message;
                    try { message = Json.Deserialize<Dictionary<string, object>>(line); }
                    catch (Exception) { Write(Error(null, -32700, "This is not valid JSON.")); continue; }
                    // A notification needs no answer.
                    if (message == null || !message.ContainsKey("id") || !message.ContainsKey("method")) continue;
                    Interlocked.Increment(ref open);
                    ThreadPool.QueueUserWorkItem(delegate { try { Write(Handle(message)); } finally { Interlocked.Decrement(ref open); } });
                }
            }
            ended = true;
            List<Work> left;
            lock (current) left = current.FindAll(delegate(Work one) { return one.Queued; });
            foreach (var one in left) GiveUp(one);
            // No more questions come. The last ones still get their answers.
            for (var watch = Stopwatch.StartNew(); Volatile.Read(ref open) != 0 && watch.Elapsed.TotalSeconds < 60;) Thread.Sleep(10);
            return 0;
        }

        static void Write(object message)
        {
            byte[] data = new UTF8Encoding(false).GetBytes(Json.Serialize(message) + "\n");
            // The agent can be gone already.
            try { lock (Output) { output.Write(data, 0, data.Length); output.Flush(); } } catch (IOException) { }
        }

        static object Error(object id, int code, string text)
        {
            return new Dictionary<string, object> { { "jsonrpc", "2.0" }, { "id", id }, { "error", new Dictionary<string, object> { { "code", code }, { "message", text } } } };
        }

        static object Handle(Dictionary<string, object> message)
        {
            object id = message["id"], result;
            var given = Part(message, "params");
            switch (message["method"] as string)
            {
                case "initialize":
                    string name = Called(Part(given, "clientInfo"));
                    if (name.Length != 0) agent = name;
                    string version = given.ContainsKey("protocolVersion") ? given["protocolVersion"] as string ?? "" : "";
                    result = new Dictionary<string, object>
                    {
                        { "protocolVersion", Regex.IsMatch(version, @"\A20\d\d-\d\d-\d\d\z") ? version : "2025-06-18" },
                        { "capabilities", new Dictionary<string, object> { { "tools", new Dictionary<string, object>() } } },
                        { "serverInfo", new Dictionary<string, object> { { "name", "testvm" }, { "title", "Windows test VM" }, { "version", Release.Version } } },
                        { "instructions", "Tests Windows apps and websites in separate Windows 11 test VMs on the user's PC. Start with begin. Without a name it takes a free VM. To use several at once, choose free ones with vms, start them together in one call with their names in vms, split the tests between them, and name one in vm on every other call. Use only as many as the tests need. When every VM is in use, begin gives you a place in line: wait goes on waiting, end gives it up. Look with see before you click. Finish with end. Every refusal says what to do next." }
                    };
                    break;
                case "ping": result = new Dictionary<string, object>(); break;
                case "tools/list": result = List(); break;
                case "tools/call": result = Call(given); break;
                default: return Error(id, -32601, "This method is not available.");
            }
            return new Dictionary<string, object> { { "jsonrpc", "2.0" }, { "id", id }, { "result", result } };
        }

        // The name as its user knows it. Some agents send only a technical one, such as
        // "codex-mcp-client" or "claude-code".
        internal static string Called(Dictionary<string, object> client)
        {
            object value;
            string name = client.TryGetValue("title", out value) ? value as string ?? "" : "";
            if (name.Trim().Length == 0)
            {
                name = client.TryGetValue("name", out value) ? value as string ?? "" : "";
                name = Regex.Replace(name, @"[-_ ]?mcp([-_ ]?client)?\z|[-_ ]client\z", "", RegexOptions.IgnoreCase).Replace('-', ' ').Replace('_', ' ');
                if (name == name.ToLowerInvariant()) name = System.Globalization.CultureInfo.InvariantCulture.TextInfo.ToTitleCase(name);
            }
            name = Regex.Replace(name, @"[^\p{L}\p{M}\p{N} ._()+&'-]", "").TrimStart(' ', '.', '_', '(', ')', '+', '&', '\'', '-');
            if (name.Length > 40) name = name.Substring(0, 40);
            name = name.Trim();
            return Request.Names.IsMatch(name) ? name : "";
        }

        static object List()
        {
            using (var stream = typeof(Tools).Assembly.GetManifestResourceStream("Tools.json"))
            using (var reader = new StreamReader(stream)) return Json.DeserializeObject(reader.ReadToEnd());
        }

        internal static Dictionary<string, object> Part(Dictionary<string, object> from, string key)
        {
            object v;
            return from != null && from.TryGetValue(key, out v) && v is Dictionary<string, object> ? (Dictionary<string, object>)v : new Dictionary<string, object>();
        }

        internal static string Text(Dictionary<string, object> from, string key)
        {
            object v;
            if (!from.TryGetValue(key, out v) || v == null) return "";
            if (v is string) return (string)v;
            throw new ToolException("invalid_request", key + " must be text.");
        }

        internal static bool Flag(Dictionary<string, object> from, string key)
        {
            object v;
            if (!from.TryGetValue(key, out v) || v == null) return false;
            if (v is bool) return (bool)v;
            throw new ToolException("invalid_request", key + " must be true or false.");
        }

        internal static int Number(Dictionary<string, object> from, string key, int otherwise, int least, int most)
        {
            object v;
            if (!from.TryGetValue(key, out v) || v == null) return otherwise;
            if (v is int && (int)v >= least && (int)v <= most) return (int)v;
            throw new ToolException("invalid_request", key + " must be a whole number from " + least + " to " + most + ".");
        }

        static List<string> Names(Dictionary<string, object> from)
        {
            object list;
            var names = new List<string>();
            string one = Text(from, "vm");
            if (one.Length != 0) names.Add(one);
            if (!from.TryGetValue("vms", out list) || list == null) return names;
            if (one.Length != 0 || !(list is IEnumerable) || list is string) throw new ToolException("invalid_request", "Use vm for one name or vms for a list of names.");
            foreach (object name in (IEnumerable)list)
            {
                if (!(name is string) || ((string)name).Length == 0) throw new ToolException("invalid_request", "vms must be a list of names.");
                if (names.Exists(delegate(string known) { return Same(known, (string)name); })) throw new ToolException("invalid_request", "vms names " + name + " twice.");
                names.Add((string)name);
            }
            if (names.Count == 0) throw new ToolException("invalid_request", "vms is empty.");
            return names;
        }

        static bool Same(string a, string b) { return String.Equals(a, b, StringComparison.OrdinalIgnoreCase); }

        static object Call(Dictionary<string, object> given)
        {
            Answer answer;
            try { answer = Dispatch(Text(given, "name"), Part(given, "arguments"), Identify(Part(given, "_meta"))); }
            catch (Exception e) { answer = Explain(e); }
            var content = new List<object>();
            if (answer.Text.Length != 0) content.Add(new Dictionary<string, object> { { "type", "text" }, { "text", answer.Text } });
            if (answer.Picture != null && answer.Picture.Length != 0)
                content.Add(new Dictionary<string, object> { { "type", "image" }, { "data", Convert.ToBase64String(answer.Picture) }, { "mimeType", "image/png" } });
            var result = new Dictionary<string, object> { { "content", content } };
            if (answer.Failed) result["isError"] = true;
            return result;
        }

        static Answer Explain(Exception e)
        {
            var refusal = e as ToolException;
            if (refusal != null) return new Answer { Failed = true, Text = refusal.Code + ": " + refusal.Message, Picture = refusal.Picture };
            if (e is RequestException) return new Answer { Failed = true, Text = "invalid_request: " + e.Message };
            if (e is System.TimeoutException) return new Answer { Failed = true, Text = "service_timeout: The adapter service on the Windows PC did not answer. Nothing was repeated. Use see to check the test VM." };
            return new Answer { Failed = true, Text = "client_error: " + e.GetType().Name + ": " + e.Message };
        }

        // Claude Code sets its session when it starts this process, but can
        // change it later. Its record of its own process has the present one.
        static string present = "";
        static string Present()
        {
            string folder = Environment.GetEnvironmentVariable("CVM_SESSIONS") ?? "", process = Environment.GetEnvironmentVariable("CVM_SESSION_PID") ?? "";
            // Claude Code can be writing the record at this moment.
            for (int i = 0; i < 3 && folder.Length != 0 && Regex.IsMatch(process, @"\A[0-9]{1,10}\z"); i++)
            {
                if (i != 0) Thread.Sleep(40);
                try
                {
                    string text;
                    using (var file = new FileStream(Path.Combine(folder, process + ".json"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    using (var reader = new StreamReader(file)) text = reader.ReadToEnd();
                    var record = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(text);
                    object id;
                    Guid valid;
                    if (record != null && record.TryGetValue("sessionId", out id) && Guid.TryParseExact(id as string, "D", out valid)) return present = (string)id;
                }
                catch (Exception e)
                {
                    if (!(e is IOException || e is UnauthorizedAccessException || e is ArgumentException || e is InvalidOperationException)) throw;
                }
            }
            return present.Length != 0 ? present : Client.Owner();
        }

        // Codex sends the thread with each call, because one process can serve several
        // threads. An agent that names no session is one session as long as this
        // process runs.
        static readonly string own = Guid.NewGuid().ToString("D");
        static Session Identify(Dictionary<string, object> meta)
        {
            object thread;
            string owner = meta.TryGetValue("threadId", out thread) && thread is string ? (string)thread : Present();
            Guid id;
            return new Session { Owner = Guid.TryParseExact(owner, "D", out id) && id != Guid.Empty ? owner : own, Agent = agent };
        }

        // An agent in Linux names its own files. Windows reaches them through
        // the distribution's share.
        internal static string Local(string path)
        {
            string distribution = Environment.GetEnvironmentVariable("WSL_DISTRO_NAME") ?? "";
            if (path.StartsWith("/") && distribution.Length != 0)
            {
                var drive = Regex.Match(path, @"\A/mnt/([a-z])(/.*)?\z");
                return drive.Success ? drive.Groups[1].Value.ToUpperInvariant() + ":" + (drive.Groups[2].Length == 0 ? "\\" : drive.Groups[2].Value.Replace('/', '\\'))
                                     : @"\\wsl.localhost\" + distribution + path.Replace('/', '\\');
            }
            if (path.Length < 3 || !Path.IsPathRooted(path) || (path[1] != ':' && !path.StartsWith(@"\\")))
                throw new ToolException("invalid_request", "Give the full path on this computer. \"" + path + "\" is not a full path.");
            return Path.GetFullPath(path);
        }

        // The same path in the way the agent writes its own files.
        internal static string Theirs(string path)
        {
            string distribution = Environment.GetEnvironmentVariable("WSL_DISTRO_NAME") ?? "", share = @"\\wsl.localhost\" + distribution + "\\";
            if (distribution.Length == 0) return path;
            if (path.StartsWith(share, StringComparison.OrdinalIgnoreCase)) return path.Substring(share.Length - 1).Replace('\\', '/');
            return Regex.IsMatch(path, @"\A[A-Za-z]:\\") ? "/mnt/" + Char.ToLowerInvariant(path[0]) + path.Substring(2).Replace('\\', '/') : path;
        }

        static Answer Dispatch(string tool, Dictionary<string, object> given, Session session)
        {
            var names = Names(given);
            given = new Dictionary<string, object>(given);
            given.Remove("vm");
            given.Remove("vms");
            bool several = names.Count > 1;
            switch (tool)
            {
                case "vms": return Overview(session);
                case "begin": return Long(tool, session, names, delegate(Session s) { return Begin(s, Flag(given, "fresh"), Flag(given, "linux"), Flag(given, "takeOver")); });
                case "test": return Long(tool, session, names, delegate(Session s) { return Plan.Run(s, Local(Text(given, "plan")), Number(given, "from", 1, 1, 10000)); });
                case "end": return Long(tool, session, names, delegate(Session s) { return End(s, given, several); });
                case "send": return Long(tool, session, names, delegate(Session s) { return Send(s, Text(given, "path"), Text(given, "name")); });
            }
            if (tool == "wait") return Wait(session, names, given);
            if (several) throw new ToolException("invalid_request", tool + " works in one VM. Name it in vm.");
            switch (tool)
            {
                case "fetch": return Long(tool, session, names, delegate(Session s) { return new Answer { Text = Fetch(s, Text(given, "path"), Local(Text(given, "to"))) }; });
                case "run": return Long(tool, session, names, delegate(Session s) { return Start(s, given); });
            }
            if (names.Count == 1) session = session.In(names[0]);
            return Step(tool, session, Patience, delegate { return Act(tool, session, given); });
        }

        // A step that Windows answers at once. When Windows in the VM hangs, the agent hears
        // that in time, and wait brings the answer.
        static Answer Step(string tool, Session session, int patience, Func<Answer> action)
        {
            lock (current) Busy(session);
            var work = new Work { Tool = tool, Owner = session.Owner, Machine = session.Machine, Step = "Windows in the test VM has not answered yet" };
            new Thread(delegate()
            {
                try { work.Result = action(); }
                catch (Exception e) { work.Result = Explain(e); }
                work.Done.Set();
            }) { IsBackground = true }.Start();
            if (!work.Done.WaitOne(patience)) lock (current) current.Add(work);
            return Collect(new List<Work> { work }, 0);
        }

        static Answer Act(string tool, Session session, Dictionary<string, object> given)
        {
            byte[] picture;
            var request = new Dictionary<string, object>(given);
            request["op"] = tool;
            switch (tool)
            {
                case "see":
                    string save = Text(given, "save");
                    request.Remove("save");
                    string file = save.Length == 0 ? "" : Local(save);
                    if (file.Length != 0 && (!file.EndsWith(".png", StringComparison.OrdinalIgnoreCase) || File.Exists(file) || !Directory.Exists(Path.GetDirectoryName(file))))
                        throw new ToolException("invalid_request", "save must name a new .png file in an existing folder.");
                    var seen = session.Ask(request, out picture);
                    string text = Describe(seen);
                    if (file.Length != 0)
                    {
                        using (var stream = new FileStream(file, FileMode.CreateNew)) stream.Write(picture, 0, picture.Length);
                        text += "\nSaved: " + save;
                    }
                    return new Answer { Text = text, Picture = picture };
                case "click": case "type": case "key": case "window":
                    return new Answer { Text = Describe(session.Ask(request, out picture)) };
            }
            throw new ToolException("invalid_request", "There is no tool named " + tool + ".");
        }

        // Work without a name can be in any VM of the session.
        static bool Meets(Work work, Session session)
        {
            return work.Owner == session.Owner && (work.Machine.Length == 0 || session.Machine.Length == 0 || Same(work.Machine, session.Machine));
        }

        static void Busy(Session session)
        {
            foreach (var work in current)
                // Without a name the call means the VM that the session has.
                if (Meets(work, session) && !work.Done.WaitOne(0) && !(work.Queued && session.Machine.Length == 0))
                    throw new ToolException("still_running", (work.Machine.Length == 0 ? "" : work.Machine + ": ") + work.Tool + " is still running: " + work.Step + ". Use wait.");
        }

        // Starts the same work in every named VM at once.
        static Answer Long(string tool, Session session, List<string> names, Func<Session, Answer> action)
        {
            var started = new List<Work>();
            if (names.Count == 0) names.Add("");
            lock (current)
            {
                var lines = new Dictionary<string, Work>();
                foreach (string name in names)
                {
                    var own = session.In(name);
                    var waits = tool != "begin" && tool != "end" ? null : current.Find(delegate(Work old) { return old.Queued && Meets(old, own); });
                    if (waits == null) Busy(own); else lines[name] = waits;
                }
                foreach (string name in names)
                {
                    var own = session.In(name);
                    Work waits;
                    // To begin again is to go on waiting.
                    if (lines.TryGetValue(name, out waits) && tool == "begin") { started.Add(waits); continue; }
                    // A result that nobody asked for any more.
                    current.RemoveAll(delegate(Work old) { return Meets(old, own) && !started.Contains(old) && (old == waits || old.Done.WaitOne(0)); });
                    var work = new Work { Tool = tool, Owner = session.Owner, Machine = name };
                    own.Work = work;
                    own.Tell = delegate(string step) { work.Step = step; };
                    var job = waits == null ? action : delegate { return GiveUp(waits); };
                    started.Add(work);
                    current.Add(work);
                    new Thread(delegate()
                    {
                        try { work.Result = job(own); }
                        catch (Exception e) { work.Result = Explain(e); }
                        work.Done.Set();
                    }) { IsBackground = false }.Start();
                }
            }
            return Collect(started, Patience, true);
        }

        // For end, and when the agent is gone. The place counts for nobody any more,
        // also when the VM comes in this very moment.
        static Answer GiveUp(Work work)
        {
            lock (work) work.Leaving = true;
            Quit(work.Owner, work.Machine);
            work.Done.WaitOne(30000);
            return new Answer { Text = work.Machine + ": You gave up your place in line. Nothing is reserved." };
        }

        static void Quit(string owner, string machine)
        {
            // Without this the place ends by itself after some minutes.
            try { new Session { Owner = owner, Agent = agent, Machine = machine }.Do("release"); }
            catch (ToolException) { } catch (IOException) { } catch (System.TimeoutException) { } catch (AggregateException) { }
        }

        // Waits until the service gives this VM to the session. The agent hears its
        // place at once and can work in other VMs meanwhile. Whoever named no VM also
        // takes another one that comes free first.
        static Reply Queue(Session session, bool takeOver, Func<Reply> other)
        {
            var work = session.Work;
            var request = new Request { Owner = session.Owner, Agent = session.Agent, Machine = session.Machine, Discard = takeOver };
            var gone = new ToolException("left_line", "This session gave up its place in line for " + session.Machine + ". Nothing is reserved.");
            for (int patience = 0; ; patience = other == null ? Request.Patience : 3000)
            {
                var asked = Stopwatch.StartNew();
                string json;
                var reply = Client.Ask(request, patience, out json);
                bool left, forgotten;
                lock (work)
                {
                    left = work.Leaving || ended;
                    forgotten = !left && WindowsToVm.Line.Clock() - work.Asked > WindowsToVm.Line.Keep * 1000L;
                    if (!left && !forgotten && !reply.ok && Client.Again(reply))
                    {
                        object reason;
                        work.Step = reply.result != null && reply.result.TryGetValue("reason", out reason) ? (string)reason : reply.message;
                        work.Machine = session.Machine;
                        work.Queued = true;
                    }
                    else work.Queued = false;
                }
                if (left || forgotten)
                {
                    Quit(session.Owner, session.Machine);
                    if (left) throw gone;
                    throw new ToolException("left_line", "Nobody asked for " + session.Machine + " for " + WindowsToVm.Line.Keep / 60 + " minutes, so this session lost its place in line. Nothing is reserved. Use begin to wait again.");
                }
                if (reply.ok) return reply;
                if (!Client.Again(reply))
                {
                    // The service keeps the place for a command that asks again. The agent has
                    // its answer, so nobody waits behind it from now on.
                    if (reply.code == "vm_in_use") Quit(session.Owner, session.Machine);
                    throw Session.Refused(reply, session.Machine);
                }
                if (patience == 0) continue;
                string line = session.Machine;
                var found = other == null ? null : other();
                if (found != null)
                {
                    lock (work) { work.Queued = false; work.Machine = session.Machine; left = work.Leaving || ended; }
                    Quit(session.Owner, line);
                    if (!left) return found;
                    Quit(session.Owner, session.Machine);
                    throw gone;
                }
                Client.Pause(asked.ElapsedMilliseconds, 1000);
            }
        }

        // atOnce: who waits in line hears it now and not only when the time is over.
        static Answer Collect(List<Work> works, int limit, bool atOnce = false)
        {
            var watch = Stopwatch.StartNew();
            var all = new Answer();
            var text = new List<string>();
            foreach (var work in works)
            {
                string who = work.Machine.Length == 0 || works.Count == 1 ? "" : work.Machine + ": ";
                lock (work) work.Asked = WindowsToVm.Line.Clock();
                while (!work.Done.WaitOne((int)Math.Max(0, Math.Min(50, limit - watch.ElapsedMilliseconds))) && watch.ElapsedMilliseconds < limit && !(atOnce && work.Queued)) { }
                if (!work.Done.WaitOne(0))
                {
                    lock (work) if (work.Queued)
                    {
                        text.Add("in_line: " + work.Step + " Use wait until it is yours, at least every " + WindowsToVm.Line.Keep / 60 + " minutes, or end to give up this place. Meanwhile you can begin in another VM.");
                        continue;
                    }
                    text.Add("still_running: " + (work.Machine.Length == 0 ? "" : work.Machine + ": ") + work.Tool + " has worked for " + (int)work.Watch.Elapsed.TotalSeconds + " seconds. Now: " + work.Step + ". Use wait to continue.");
                    continue;
                }
                lock (current) current.Remove(work);
                text.Add(who + work.Result.Text);
                all.Failed |= work.Result.Failed;
                if (all.Picture == null || work.Result.Failed) all.Picture = work.Result.Picture ?? all.Picture;
            }
            all.Text = String.Join("\n", text.ToArray());
            return all;
        }

        // Every VM of the PC, in short lines.
        static Answer Overview(Session session)
        {
            var list = session.Do("list").result;
            var text = new List<string>();
            int connected = 0;
            foreach (Dictionary<string, object> one in (IEnumerable)list["machines"])
            {
                if (!(bool)one["connected"]) { text.Add(one["vm"] + ": not connected. The user can connect it in the window of Windows to VM Agent Adapter on the PC."); continue; }
                connected++;
                string use = one.ContainsKey("problem") ? "cannot be used now. " + one["problem"]
                    : Flag(one, "mine") ? "yours, " + (string)one["state"] + "."
                    : Flag(one, "reserved") ? "in use by another " + (Text(one, "agent").Length == 0 ? "agent" : Text(one, "agent")) + " session." + Waiting(one)
                    : Idle(one) ? "on, but no session uses it. The user may be working in it. If they agree, begin with its name and takeOver switches it off and resets it." + Waiting(one)
                    : Waiting(one).Length != 0 ? "off." + Waiting(one) : "free.";
                text.Add(one["vm"] + ": " + use + (one.ContainsKey("memoryGB") ? " Memory: " + one["memoryGB"] + " GB." : "") + (Flag(one, "wslCheckpoint") ? " Has a clean state with Linux." : ""));
            }
            text.Add("Free memory on the PC: " + list["freeMemoryGB"] + " GB. All VMs that you start need their memory at the same time, and " + HostMemory.Kept + " GB stays for Windows on the PC.");
            if (connected > 1) text.Add("begin without a name takes a free one. For several at once, pass the names of free ones in vms.");
            return new Answer { Text = String.Join("\n", text.ToArray()) };
        }

        // On without a session. Only the user can say whether the work in it may go.
        static bool Idle(Dictionary<string, object> machine) { return !Flag(machine, "reserved") && Text(machine, "state") != "Off"; }

        // How many wait for this VM, and which of them the session is.
        static string Waiting(Dictionary<string, object> machine)
        {
            object all;
            if (!machine.TryGetValue("waiting", out all) || !(all is ICollection) || ((ICollection)all).Count == 0) return "";
            int count = ((ICollection)all).Count, mine = 0;
            foreach (Dictionary<string, object> one in (IEnumerable)all) if (Flag(one, "mine")) mine = Convert.ToInt32(one["place"]);
            return " " + count + (count == 1 ? " session waits" : " sessions wait") + " for it" + (mine == 0 ? "." : ", and you are number " + mine + ".");
        }

        static Answer Wait(Session session, List<string> names, Dictionary<string, object> given)
        {
            int seconds = Number(given, "seconds", 30, 0, 45);
            // A question about a window or a job means the VM that the session has.
            bool inside = given.ContainsKey("job") || given.ContainsKey("window") || given.ContainsKey("text");
            var works = new List<Work>();
            if (names.Count == 0) names.Add("");
            lock (current) foreach (string name in names)
                foreach (var work in current) if (Meets(work, session.In(name)) && !works.Contains(work) && !(work.Queued && name.Length == 0 && inside)) works.Add(work);
            if (works.Count != 0) return Collect(works, Math.Max(seconds, given.ContainsKey("seconds") ? 0 : 45) * 1000);
            if (names.Count > 1) return new Answer { Text = "Nothing is running in these VMs." };
            session = session.In(names[0]);
            bool job = given.ContainsKey("job"), stop = Flag(given, "stop");
            if (stop && !job)
            {
                session.Do("cancel");
                return new Answer { Text = "The script was stopped." };
            }
            if (!job && Text(given, "window").Length == 0 && Text(given, "text").Length == 0)
                return new Answer { Text = "Nothing is running. Name a window, a text or a job to wait for." };
            return Step("wait", session, Patience + 5000, delegate { return Watch(session, given, job, stop, seconds); });
        }

        static Answer Watch(Session session, Dictionary<string, object> given, bool job, bool stop, int seconds)
        {
            var watch = Stopwatch.StartNew();
            while (true)
            {
                int left = (int)Math.Max(0, Math.Min(2000, seconds * 1000L - watch.ElapsedMilliseconds));
                var reply = job ? session.Ask("op", "job", "job", given["job"], "stop", stop, "ms", left)
                                : session.Ask("op", "wait", "window", Text(given, "window"), "text", Text(given, "text"), "gone", Flag(given, "gone"), "ms", left);
                bool done = job ? Text(reply, "state") != "running" : Flag(reply, "met");
                if (!done && watch.ElapsedMilliseconds < seconds * 1000L) continue;
                string text = job ? Describe(reply) : done ? "Yes, after " + (watch.ElapsedMilliseconds / 1000.0).ToString("0.0", System.Globalization.CultureInfo.InvariantCulture) + " seconds." + (reply.ContainsKey("found") ? "\n" + Line(Part(reply, "found")) : "")
                                                          : "Not yet, after " + seconds + " seconds. " + Text(reply, "last") + "\n" + Describe(reply);
                return new Answer { Text = text };
            }
        }

        static bool Mine(Reply status) { return Convert.ToBoolean(status.result["mine"]); }
        static string Value(Reply status, string key) { object v; return status.result.TryGetValue(key, out v) ? Convert.ToString(v) : ""; }

        static bool Script(string pending) { return pending == "exec" || pending == "desktop" || pending == "screenshot"; }

        // Settles a command that did not finish. The files stay.
        static void Settle(Session session, string state, string pending)
        {
            session.Do(state == "Running" && Script(pending) ? "cancel" : "reconcile");
        }

        // The machines of a list that a new run can use, and how many sessions are
        // before it in each one.
        static IEnumerable<KeyValuePair<Dictionary<string, object>, int>> Usable(IEnumerable machines, bool linux)
        {
            foreach (Dictionary<string, object> one in machines)
            {
                object line;
                if (!Flag(one, "connected") || one.ContainsKey("problem") || (linux && !Flag(one, "wslCheckpoint"))) continue;
                int before = one.TryGetValue("waiting", out line) && line is ICollection ? ((ICollection)line).Count : 0;
                yield return new KeyValuePair<Dictionary<string, object>, int>(one, before + (Flag(one, "reserved") ? 1 : 0));
            }
        }

        // Reserves a free VM for a begin that names none. It is off and nobody has it or
        // waits for it. Hyper-V can free more memory than the PC shows, so large: also one
        // that does not fit, for when nothing else is left.
        static Reply Take(Session session, bool linux, Dictionary<string, object> list, bool large)
        {
            double memory = Convert.ToDouble(list["freeMemoryGB"]);
            var free = Usable((IEnumerable)list["machines"], linux).Where(one => one.Value == 0 && Text(one.Key, "state") == "Off" && !Flag(one.Key, "inProgress"))
                .Select(one => new { Name = Text(one.Key, "vm"), Needs = Convert.ToDouble(one.Key["memoryGB"]) })
                .Where(one => HostMemory.Fits(memory, one.Needs) || large).OrderBy(one => HostMemory.Fits(memory, one.Needs) ? 0 : one.Needs).ToList();
            foreach (var one in free)
            {
                // Another begin of this session can be on its way into this one.
                lock (current) if (current.Exists(delegate(Work work) { return work != session.Work && work.Owner == session.Owner && Same(work.Machine, one.Name) && !work.Done.WaitOne(0); })) continue;
                string json;
                var reply = Client.Ask(new Request { Owner = session.Owner, Agent = session.Agent, Machine = one.Name }, 0, out json);
                if (reply.ok) { session.Machine = one.Name; return reply; }
                // Somebody was quicker. Keep no place in that line.
                if (reply.code != "service_busy") Quit(session.Owner, one.Name);
            }
            return null;
        }

        // While a begin without a name waits: a VM that came free elsewhere. The first
        // question is a cheap one, because it comes every few seconds. It cannot see a VM
        // that is on or too large, so the same answer leads to the next one only seldom.
        static Reply Other(Session session, bool linux, ref string known, Stopwatch since)
        {
            try
            {
                object free;
                var any = session.In("");
                any.Work = session.Work;
                string names = any.Do("waiting").result.TryGetValue("free", out free) ? String.Join("|", ((IEnumerable)free).Cast<string>().ToArray()) : "";
                if (names.Length == 0 || (names == known && since.ElapsedMilliseconds < 15000)) { if (names.Length == 0) known = ""; return null; }
                known = names;
                since.Restart();
                var reply = Take(any, linux, any.Do("list").result, false);
                if (reply != null) session.Machine = any.Machine;
                return reply;
            }
            // The service starts again, for example. The place in the other line stays.
            catch (ToolException) { } catch (IOException) { } catch (System.TimeoutException) { } catch (AggregateException) { }
            return null;
        }

        // For a begin without a name on a PC with several VMs: a free one, or else the
        // shortest line, or else one that does not fit into the free memory. It never picks a
        // VM in which the user may be working. The service itself never picks any.
        static void Choose(Session session, bool linux, ToolException asked)
        {
            var list = session.Do("list").result;
            foreach (Dictionary<string, object> one in (IEnumerable)list["machines"]) if (Flag(one, "mine")) throw asked;
            if (Take(session, linux, list, false) != null) return;
            double memory = Convert.ToDouble(list["freeMemoryGB"]);
            var all = Usable((IEnumerable)list["machines"], linux).ToList();
            var line = all.Where(one => !Idle(one.Key) && (one.Value != 0 || HostMemory.Fits(memory, Convert.ToDouble(one.Key["memoryGB"])))).OrderBy(one => Math.Max(1, one.Value)).ToList();
            if (line.Count != 0) { session.Machine = Text(line[0].Key, "vm"); return; }
            if (Take(session, linux, list, true) != null) return;
            string on = String.Join(", ", all.Where(one => Idle(one.Key)).Select(one => Text(one.Key, "vm")).ToArray());
            if (on.Length != 0)
                throw new ToolException("vm_in_use", "No VM is free. On without a session: " + on + ". The user may be working there. Nothing was reserved. Ask the user to shut one down. Only with their explicit consent to discard the work in one of them, use begin with its name in vm and takeOver set to true.");
            throw new ToolException(linux ? "wsl_not_paired" : "no_vm", (linux ? "No connected VM that can be used now has a clean state with Linux. Use begin without linux." : "None of the connected VMs can be used now.") + " Nothing was reserved. vms says more about each one.");
        }

        // What a Windows that is still starting answers, or one that restarts. Asking again
        // is safe, because the question changes nothing.
        static readonly HashSet<string> Starting = new HashSet<string> { "desktop_unavailable", "locked", "heartbeat_unavailable", "helper_unavailable",
            "step_uncertain", "guest_probe_failed", "direct_unavailable" };

        static ToolException Unnamed()
        {
            return new ToolException("choose_vm", "takeOver ends the work in one VM, so name the VM to which the user agreed in vm. vms lists them. Nothing was reserved or changed. To get any free VM, use begin without takeOver.");
        }

        static Answer Begin(Session session, bool fresh, bool linux, bool takeOver)
        {
            session.Tell("checking who uses the VM");
            // any: no VM was named, so each one will do. chosen: this call has just reserved it.
            bool any = session.Machine.Length == 0, chosen = false;
            Reply status;
            try { status = session.Do("status"); }
            catch (ToolException e)
            {
                if (e.Code != "choose_vm" || !any) throw;
                if (takeOver) throw Unnamed();
                Choose(session, linux, e);
                chosen = true;
                status = session.Do("status");
            }
            // On a PC with one VM it is clear which one the user meant. In a line of
            // several it is not.
            if (any && takeOver && !Mine(status) && ((IEnumerable)session.In("").Do("list").result["machines"]).Cast<Dictionary<string, object>>().Count(one => Flag(one, "connected")) > 1) throw Unnamed();
            // The whole run stays in this one VM.
            session.Machine = Value(status, "vm");
            string state = Value(status, "state"), phase = Value(status, "phase"), pending = Value(status, "pending"), note;
            bool kept = false;
            // Say it before the VM is reserved for nothing.
            if (linux && !Mine(status) && Value(status, "wslCheckpoint") != "True")
                throw new ToolException("wsl_not_paired", session.Machine + " has no clean state with Linux. That is a second checkpoint, directly below the one that tests start from and made while Windows was shut down. Nothing was reserved or changed. Only the user can make it, as the guide says under Add a saved state with WSL, and choose it in the window of the adapter with Choose checkpoint. Use begin without linux, or another VM.");
            if (Mine(status) && pending.Length != 0)
            {
                try { Settle(session, state, pending); }
                catch (ToolException e)
                {
                    throw new ToolException(e.Code, "The last " + pending + " did not finish, and Windows does not answer yet. Wait a minute and begin again. If it stays like this, use end. " + e.Message);
                }
                status = session.Do("status");
                state = Value(status, "state");
                phase = Value(status, "phase");
            }
            bool had = !chosen && Mine(status);
            string known = "";
            var since = Stopwatch.StartNew();
            for (int again = 0; !Mine(status); again++)
            {
                // Another session can have used the VM until this moment.
                try { status = Queue(session, takeOver, !any ? (Func<Reply>)null : delegate { return Other(session, linux, ref known, since); }); }
                catch (ToolException e)
                {
                    if (e.Code != "vm_in_use" || !any || takeOver || again == 5) throw;
                    // The user has switched this one on. Look further.
                    session.Machine = "";
                    Choose(session, linux, e);
                    status = session.Do("status");
                    lock (session.Work) session.Work.Machine = session.Machine;
                }
                state = Value(status, "state");
            }
            if (had && !fresh && phase == "active" && state == "Running") kept = true;
            else if (had && !fresh && Value(status, "resumable") == "True")
            {
                session.Tell("starting Windows with this run's files");
                session.Do("start");
                kept = true;
            }
            else
            {
                if (state != "Off") Off(session);
                session.Tell("resetting the test VM");
                session.Do(linux ? "restore-wsl" : "restore", "", true);
                session.Tell("starting Windows");
                try { session.Do("start"); }
                catch (ToolException e)
                {
                    if (e.Code != "not_enough_memory") throw;
                    // It is off and clean. Others can use it as soon as the memory is there.
                    Quit(session.Owner, session.Machine);
                    throw new ToolException(e.Code, e.Message + " Nothing is reserved.");
                }
            }
            session.Tell("waiting for the Windows desktop");
            var watch = Stopwatch.StartNew();
            Dictionary<string, object> ready;
            for (int refused = 0; ;)
            {
                try { ready = session.Ask("op", "ready"); break; }
                catch (ToolException e)
                {
                    // Ten wrong passwords lock the account, and a Windows that restarts can
                    // call the right one wrong. So ask that only a few times.
                    bool password = e.Code == "direct_unavailable";
                    if (!Starting.Contains(e.Code) || watch.Elapsed.TotalSeconds > 120 || (password && ++refused == 5)) throw;
                    Thread.Sleep(password ? 10000 : 400);
                }
            }
            note = kept ? session.Machine + " is ready. This continues your run, and its files are still there. Use begin with fresh set to true for a clean start."
                        : session.Machine + " is ready and clean.";
            return new Answer { Text = note + " Screen: " + ready["width"] + "x" + ready["height"] + "." };
        }

        // Every run starts from the checkpoint, so nothing in this Windows has to be saved.
        static void Off(Session session)
        {
            session.Tell("switching the test VM off");
            session.Do("stop", "", true);
        }

        static Answer End(Session session, Dictionary<string, object> given, bool several)
        {
            var status = session.Do("status");
            session.Machine = Value(status, "vm");
            if (!Mine(status)) return new Answer { Text = "This session does not hold " + session.Machine + ". Nothing to finish." };
            string state = Value(status, "state"), pending = Value(status, "pending");
            object names;
            var text = new StringBuilder();
            bool files = given.TryGetValue("fetch", out names) && names is IEnumerable && !(names is string);
            try
            {
                // A script that still runs keeps the VM to itself. Windows may not answer any more.
                if (!files && state == "Running" && Script(pending))
                    try { Settle(session, state, pending); } catch (ToolException) { }
                if (files)
                {
                    string to = Local(Text(given, "to"));
                    // Several VMs can have results with the same name.
                    if (several) to = Path.Combine(to, Regex.Replace(session.Machine, @"[^\p{L}\p{N}._ -]", "-"));
                    try
                    {
                        // Nothing can be copied before a command that was cut off is settled.
                        if (state == "Running" && pending.Length != 0) Settle(session, state, pending);
                        foreach (object name in (IEnumerable)names) text.AppendLine(Fetch(session, name as string ?? "", to));
                    }
                    catch (ToolException e)
                    {
                        throw new ToolException(e.Code, e.Message + "\nThe VM is still yours, with its files. To finish without the missing ones, use end without fetch.");
                    }
                }
                if (state != "Off") Off(session);
                if (Value(session.Do("status"), "pending").Length != 0) session.Do("reconcile");
                session.Tell("releasing the test VM");
                session.Do("release");
            }
            catch (ToolException e) { throw new ToolException(e.Code, text + e.Message); }
            return new Answer { Text = text + session.Machine + " is off and free." };
        }

        static string FileName(string name)
        {
            if (!Regex.IsMatch(name, @"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,99}\z") || name.EndsWith("."))
                throw new ToolException("invalid_request", "\"" + name + "\" cannot be used as a name in the test VM. Set name, with only letters, digits, dot, underscore and hyphen.");
            return name;
        }

        internal static Answer Send(Session session, string path, string name)
        {
            string local = Local(path).TrimEnd('\\');
            if (name.Length == 0) name = Path.GetFileName(local);
            FileName(name);
            bool folder = Directory.Exists(local);
            if (!folder && !File.Exists(local)) throw new ToolException("invalid_source", path + " does not exist on this computer.");
            // The service copies one plain file with a safe name.
            string work = Path.Combine(Path.GetTempPath(), "cvm-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(work);
            try
            {
                string file = folder ? Guid.NewGuid().ToString("N") + ".zip" : name;
                string from = work;
                if (folder)
                {
                    session.Tell("packing " + name);
                    ZipFile.CreateFromDirectory(local, Path.Combine(work, file), CompressionLevel.Fastest, false);
                }
                else if (Path.GetFileName(local) == name) from = Path.GetDirectoryName(local);
                else File.Copy(local, Path.Combine(work, file));
                session.Tell("sending " + name);
                var sent = session.Do("push", file, false, from);
                if (!folder) return new Answer { Text = "Sent " + name + ", " + sent.result["bytes"] + " bytes, SHA-256 " + sent.result["sha256"] + "." };
                var made = session.Ask("op", "unpack", "file", file, "folder", name);
                return new Answer { Text = "Sent the folder " + name + " with " + made["files"] + (Convert.ToInt32(made["files"]) == 1 ? " file" : " files") + ". In the test VM: " + made["folder"] };
            }
            finally { Directory.Delete(work, true); }
        }

        internal static string Fetch(Session session, string path, string to, bool number = false)
        {
            if (path.Length == 0) throw new ToolException("invalid_request", "Name a file or folder in the test VM.");
            session.Tell("copying " + path);
            var packed = session.Ask("op", "pack", "path", path);
            // A program in the test VM could have changed this answer.
            if (Text(packed, "name").Length == 0 || Path.GetFileName(Text(packed, "name")) != Text(packed, "name")) throw new ToolException("invalid_result", "The test VM gave a file name that cannot be used here. Nothing was copied.");
            if (!Directory.Exists(to))
                try { Directory.CreateDirectory(to); }
                catch (Exception e) { throw new ToolException("invalid_request", "The folder for the results cannot be made on this computer. " + e.Message); }
            string name = Text(packed, "name"), final = Path.Combine(to, name);
            // A step that runs again keeps its earlier file.
            for (int n = 2; number && File.Exists(final); n++) final = Path.Combine(to, Path.GetFileNameWithoutExtension(name) + "-" + n + Path.GetExtension(name));
            // The same file can be there from a call that did not finish.
            bool exists = File.Exists(final), same = false;
            string stage = Text(packed, "file");
            string place = exists || File.Exists(Path.Combine(to, stage)) ? Directory.CreateDirectory(Path.Combine(to, Guid.NewGuid().ToString("N"))).FullName : to;
            Reply got;
            try
            {
                got = session.Do("pull", stage, false, place);
                if (exists) using (var file = File.OpenRead(final)) same = String.Equals(Wire.Digest(file), (string)got.result["sha256"], StringComparison.OrdinalIgnoreCase);
                if (!exists && Path.Combine(place, stage) != final) File.Move(Path.Combine(place, stage), final);
            }
            finally { if (place != to) Directory.Delete(place, true); }
            if (stage != name) session.Ask("op", "unstage", "file", stage);
            if (exists && !same) throw new ToolException("destination_exists", "Another " + name + " is already in that folder on this computer. Use another folder.");
            return (exists ? "Already there and complete: " : "Copied ") + Path.GetFileName(final) + ", " + got.result["bytes"] + " bytes, SHA-256 " + got.result["sha256"] + ".";
        }

        static Answer Start(Session session, Dictionary<string, object> given)
        {
            var request = new Dictionary<string, object>(given);
            request["op"] = "run";
            byte[] unused;
            session.Tell("starting " + Text(given, "file"));
            return new Answer { Text = Describe(session.Ask(request, out unused)) };
        }

        static string Line(Dictionary<string, object> c)
        {
            var text = new StringBuilder("[" + c["n"] + "] " + c["kind"]);
            if (Text(c, "name").Length != 0) text.Append(" \"" + Text(c, "name").Replace("\n", " / ") + "\"");
            if (c.ContainsKey("id")) text.Append(" (" + c["id"] + ")");
            if (c.ContainsKey("value")) text.Append(" = \"" + Text(c, "value").Replace("\n", " / ") + "\"");
            if (c.ContainsKey("state")) text.Append(" " + c["state"]);
            if (c.ContainsKey("disabled")) text.Append(" disabled");
            if (c.ContainsKey("focus")) text.Append(" focused");
            return text.Append(" at " + c["x"] + "," + c["y"] + " size " + c["w"] + "x" + c["h"]).ToString();
        }

        // Short plain lines. They cost the agent less than raw data.
        internal static string Describe(Dictionary<string, object> r)
        {
            var text = new List<string>();
            if (r.ContainsKey("controls")) text.Add("Window \"" + r["window"] + "\" (" + r["id"] + "), picture " + r["width"] + "x" + r["height"] + ".");
            else if (r.ContainsKey("width")) text.Add("Picture " + r["width"] + "x" + r["height"] + ".");
            if (r.ContainsKey("job"))
                text.Add(r["name"] + ", job " + r["job"] + ": " + r["state"] + (r.ContainsKey("exitCode") ? ", exit code " + r["exitCode"] : "") + ", " + r["seconds"] + " seconds." +
                         (Text(r, "state") == "running" ? " Use wait with this job number for its end." : ""));
            if (r.ContainsKey("secret")) text.Add("Field \"" + r["field"] + "\" got the text. It hides its text, so this cannot be checked.");
            else if (r.ContainsKey("field")) text.Add("Field \"" + r["field"] + "\"" + (r.ContainsKey("value") ? " now has \"" + Text(r, "value").Replace("\n", " / ") + "\"." : " has the focus."));
            if (r.ContainsKey("mended")) text.Add("The app lost letters while it checked the spelling. They were typed again, and the text is now complete.");
            if (r.ContainsKey("unchecked")) text.Add("The app does not show this text to other programs, so it was not checked. Use see.");
            if (r.ContainsKey("differs")) text.Add("This is not exactly the typed text. The app may format or correct it. If not, use see and type it again.");
            if (r.ContainsKey("denied")) text.Add("Answered No to the permission question of Windows.");
            foreach (string key in new[] { "opened", "closed", "stays" })
                if (r.ContainsKey(key))
                {
                    var names = new List<string>();
                    foreach (object name in (IEnumerable)r[key]) names.Add("\"" + name + "\"");
                    text.Add(key == "stays" ? String.Join(", ", names) + " is still open. It may ask something first. Use see." : (key == "opened" ? "Opened: " : "Closed: ") + String.Join(", ", names) + ".");
                }
            if (r.ContainsKey("front")) text.Add("In front: \"" + r["front"] + "\".");
            if (r.ContainsKey("windows"))
            {
                var names = new List<string>();
                foreach (Dictionary<string, object> w in (IEnumerable)r["windows"])
                    names.Add("\"" + w["title"] + "\" (" + w["id"] + ", " + w["app"] + ", " + w["w"] + "x" + w["h"] + (w.ContainsKey("front") ? ", in front" : "") + (w.ContainsKey("minimized") ? ", minimized" : "") + ")");
                text.Add(names.Count == 0 ? "No window is open." : "Open windows: " + String.Join(", ", names) + ".");
            }
            if (r.ContainsKey("controls")) foreach (Dictionary<string, object> c in (IEnumerable)r["controls"]) text.Add(Line(c));
            if (r.ContainsKey("more")) text.Add(r["more"] + " more controls are not listed.");
            if (r.ContainsKey("outOfView")) text.Add(r["outOfView"] + " more controls are out of view. Click one by name to scroll to it.");
            if (r.ContainsKey("unread")) text.Add(Text(r, "unread"));
            if (r.ContainsKey("output")) text.Add((r.ContainsKey("truncated") ? "End of its text (all of it is in " + r["outputFile"] + "):\n" : "Its text:\n") + r["output"]);
            return text.Count == 0 ? "Done." : String.Join("\n", text);
        }
    }
}
