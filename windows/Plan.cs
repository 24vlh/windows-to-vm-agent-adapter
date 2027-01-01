using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace WindowsToVm
{
    // Runs the steps of one plan file. A step that fails leaves the app open,
    // so the agent can look, repair the cause and continue from that step.
    internal static class Plan
    {
        static readonly string[] Verbs = { "send", "run", "click", "type", "key", "expect", "see", "fetch", "place", "close", "window" };
        // These refusals happen before any input. Trying again is safe.
        static readonly HashSet<string> Early = new HashSet<string> { "no_window", "window_missing", "window_ambiguous", "window_blocked",
            "control_missing", "control_covered", "control_disabled", "control_moved", "focus_refused" };

        internal static Answer Run(Tools.Session session, string path, int from)
        {
            if (!File.Exists(path)) throw new ToolException("invalid_source", "The plan file does not exist on this computer.");
            string home = Path.GetDirectoryName(path), name = Path.GetFileNameWithoutExtension(path);
            var steps = Read(path);
            if (from > steps.Count) throw new ToolException("invalid_request", "The plan has " + steps.Count + " steps.");
            string results = Folder(home, name, from > 1);
            var log = new List<object>();
            var total = Stopwatch.StartNew();
            for (int i = from; i <= steps.Count; i++)
            {
                var step = steps[i - 1];
                string what = Title(step);
                session.Tell("step " + i + " of " + steps.Count + ", " + what);
                var watch = Stopwatch.StartNew();
                var record = new Dictionary<string, object> { { "step", i }, { "what", what } };
                log.Add(record);
                try
                {
                    string said = Do(session, step, home, results);
                    record["result"] = "passed";
                    if (said.Length != 0) record["reply"] = said;
                    record["seconds"] = Math.Round(watch.Elapsed.TotalSeconds, 2);
                }
                catch (Exception e)
                {
                    var refusal = e as ToolException;
                    string reason = e is ToolException ? refusal.Code + ": " + e.Message : e.Message;
                    record["result"] = "failed";
                    record["reply"] = reason;
                    record["seconds"] = Math.Round(watch.Elapsed.TotalSeconds, 2);
                    byte[] picture = Evidence(session, results, i, record);
                    Save(session.Machine, results, name, from, steps.Count, log, "failed", total);
                    throw new ToolException("test_failed", "Step " + i + " of " + steps.Count + " failed: " + what + ".\n" + reason +
                        "\nThe app is still open. Repair the cause, then use test with from set to " + i + ".\nResults on this computer: " + Tools.Theirs(results)) { Picture = picture };
                }
            }
            Save(session.Machine, results, name, from, steps.Count, log, "passed", total);
            return new Answer { Text = "Passed: " + (from == 1 ? "all " + steps.Count + " steps" : "steps " + from + " to " + steps.Count) + " in " +
                (int)total.Elapsed.TotalSeconds + " seconds.\nResults on this computer: " + Tools.Theirs(results) };
        }

        static List<Dictionary<string, object>> Read(string path)
        {
            Dictionary<string, object> plan;
            try { plan = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(File.ReadAllText(path)); }
            catch (Exception e)
            {
                if (e is IOException || e is UnauthorizedAccessException) throw;
                throw new ToolException("invalid_plan", "The plan is not valid JSON: " + e.Message);
            }
            object list;
            if (plan == null || !plan.TryGetValue("steps", out list) || !(list is ArrayList)) throw new ToolException("invalid_plan", "The plan needs a list named steps.");
            // Check every step before the first one runs.
            var steps = new List<Dictionary<string, object>>();
            foreach (object one in (ArrayList)list)
            {
                var step = one as Dictionary<string, object>;
                if (step == null || Verb(step).Length == 0)
                    throw new ToolException("invalid_plan", "Step " + (steps.Count + 1) + " needs one of these: " + String.Join(", ", Verbs) + ".");
                foreach (string key in step.Keys)
                    if (Array.IndexOf(Verbs, key) < 0 && Array.IndexOf(new[] { "into", "kind", "seconds", "note", "gone", "replace", "arguments", "folder", "administrator", "name", "action", "amount", "x", "y", "times" }, key) < 0)
                        throw new ToolException("invalid_plan", "Step " + (steps.Count + 1) + " has an unknown entry: " + key + ".");
                steps.Add(step);
            }
            if (steps.Count == 0) throw new ToolException("invalid_plan", "The plan has no steps.");
            return steps;
        }

        // A window entry alone brings that window to the front.
        static string Verb(Dictionary<string, object> step)
        {
            foreach (string verb in Verbs) if (step.ContainsKey(verb)) return verb;
            return "";
        }

        static string Title(Dictionary<string, object> step)
        {
            string verb = Verb(step), text = verb == "place" ? "size" : Convert.ToString(step[verb]);
            if (text.Length > 60) text = text.Substring(0, 60) + "…";
            // The text can be a password. It stays out of replies and results.
            if (verb == "type") text = step.ContainsKey("into") ? Convert.ToString(step["into"]) : Convert.ToString(step[verb]).Length + " characters";
            string note = Tools.Text(step, "note");
            return (verb == "type" && step.ContainsKey("into") ? "type into" : verb) + " \"" + text + "\"" + (verb != "window" && step.ContainsKey("window") ? " in \"" + step["window"] + "\"" : "") + (note.Length != 0 ? " (" + note + ")" : "");
        }

        static string Folder(string home, string name, bool again)
        {
            // The same plan can start in several VMs at the same moment.
            lock (Verbs)
            {
            int n = 1;
            while (Directory.Exists(Path.Combine(home, name + "-results-" + n))) n++;
            if (again)
            {
                if (n == 1) throw new ToolException("invalid_request", "This plan has no earlier run to continue. Start it without from.");
                return Path.Combine(home, name + "-results-" + (n - 1));
            }
            return Directory.CreateDirectory(Path.Combine(home, name + "-results-" + n)).FullName;
            }
        }

        static string Do(Tools.Session session, Dictionary<string, object> step, string home, string results)
        {
            string verb = Verb(step), window = Tools.Text(step, "window");
            int seconds = Tools.Number(step, "seconds", verb == "run" ? 60 : 15, 0, 600);
            switch (verb)
            {
                case "send":
                    string path = Tools.Text(step, "send");
                    if (!path.StartsWith("/") && !Path.IsPathRooted(path)) path = Path.Combine(home, path.Replace('/', '\\'));
                    return Tools.Send(session, path, Tools.Text(step, "name")).Text;
                case "fetch": return Tools.Fetch(session, Tools.Text(step, "fetch"), results, true);
                case "run": return Start(session, step, window, seconds);
                case "expect": Until(session, window, Tools.Text(step, "expect"), Tools.Flag(step, "gone"), seconds); return "";
                case "see":
                    string file = Path.Combine(results, Tools.Text(step, "see") + ".png");
                    if (Path.GetDirectoryName(file) != results) throw new ToolException("invalid_plan", "see needs a plain picture name.");
                    byte[] picture;
                    var seen = Try(session, new Dictionary<string, object> { { "op", "see" }, { "window", window } }, seconds, out picture);
                    File.WriteAllBytes(file, picture);
                    File.WriteAllText(Path.ChangeExtension(file, ".txt"), Tools.Describe(seen));
                    return Path.GetFileName(file);
            }
            var request = new Dictionary<string, object> { { "op", verb }, { "window", window } };
            foreach (string key in new[] { "kind", "replace", "action", "amount", "x", "y", "times" }) if (step.ContainsKey(key)) request[key] = step[key];
            switch (verb)
            {
                case "click":
                    if (Tools.Text(step, "click").Length != 0) request["control"] = step["click"];
                    break;
                case "type":
                    request["text"] = step["type"];
                    if (step.ContainsKey("into")) request["control"] = step["into"];
                    break;
                case "key": request["keys"] = step["key"]; break;
                case "close": request["op"] = "window"; request["action"] = "close"; request["window"] = step["close"]; break;
                case "window": request["action"] = "front"; break;
                case "place":
                    var size = step["place"] as ArrayList;
                    if (size == null || size.Count != 2) throw new ToolException("invalid_plan", "place needs a width and a height, such as [1280, 800].");
                    request["op"] = "window"; request["action"] = "place"; request["width"] = size[0]; request["height"] = size[1];
                    break;
            }
            byte[] unused;
            var reply = Try(session, request, seconds, out unused);
            // An app can ask before it closes. The next step can answer that.
            reply.Remove("windows");
            string said = Tools.Describe(reply);
            return said == "Done." ? "" : said;
        }

        static Dictionary<string, object> Try(Tools.Session session, Dictionary<string, object> request, int seconds, out byte[] picture)
        {
            var watch = Stopwatch.StartNew();
            while (true)
            {
                try { return session.Ask(request, out picture); }
                catch (ToolException e)
                {
                    if (!Early.Contains(e.Code) || watch.Elapsed.TotalSeconds >= seconds) throw;
                    Thread.Sleep(150);
                }
            }
        }

        static void Until(Tools.Session session, string window, string text, bool gone, int seconds)
        {
            var watch = Stopwatch.StartNew();
            while (true)
            {
                int left = (int)Math.Max(0, Math.Min(2000, seconds * 1000L - watch.ElapsedMilliseconds));
                var reply = session.Ask("op", "wait", "window", window, "text", text, "gone", gone, "ms", left);
                if (Tools.Flag(reply, "met")) return;
                if (watch.ElapsedMilliseconds >= seconds * 1000L)
                    throw new ToolException("not_met", (gone ? "Still there after " : "Not there after ") + seconds + " seconds. " + Tools.Text(reply, "last"));
            }
        }

        // With a window, the step ends when that window is open. Without one,
        // the program must end by itself with exit code 0.
        static string Start(Tools.Session session, Dictionary<string, object> step, string window, int seconds)
        {
            var request = new Dictionary<string, object> { { "op", "run" }, { "file", step["run"] } };
            foreach (string key in new[] { "arguments", "folder", "administrator" }) if (step.ContainsKey(key)) request[key] = step[key];
            byte[] unused;
            var reply = session.Ask(request, out unused);
            object job = reply["job"];
            var watch = Stopwatch.StartNew();
            while (true)
            {
                bool running = Tools.Text(reply, "state") == "running";
                if (window.Length != 0)
                {
                    if (Tools.Flag(session.Ask("op", "wait", "window", window, "ms", 1000), "met")) return "";
                    if (!running && !Equals(reply["exitCode"], 0)) throw new ToolException("program_failed", Tools.Describe(reply));
                }
                else if (!running)
                {
                    if (Equals(reply["exitCode"], 0)) return Tools.Text(reply, "output");
                    throw new ToolException("program_failed", Tools.Describe(reply));
                }
                if (watch.Elapsed.TotalSeconds >= seconds)
                    throw new ToolException("not_met", (window.Length != 0 ? "The window \"" + window + "\" did not open in " : "The program was still running after ") + seconds + " seconds.\n" + Tools.Describe(reply));
                reply = session.Ask("op", "job", "job", job, "ms", window.Length != 0 ? 0 : 2000);
            }
        }

        static byte[] Evidence(Tools.Session session, string results, int number, Dictionary<string, object> record)
        {
            try
            {
                byte[] picture;
                var seen = session.Ask(new Dictionary<string, object> { { "op", "see" }, { "screen", true } }, out picture);
                string file = "failed-step-" + number + "-" + DateTime.Now.ToString("HHmmss") + ".png";
                File.WriteAllBytes(Path.Combine(results, file), picture);
                record["picture"] = file;
                record["windows"] = Tools.Describe(seen);
                return picture;
            }
            catch (Exception e) { record["picture"] = "No picture: " + e.Message; return null; }
        }

        static void Save(string machine, string results, string name, int from, int count, List<object> log, string outcome, Stopwatch total)
        {
            var report = new Dictionary<string, object> { { "plan", name }, { "vm", machine }, { "outcome", outcome }, { "from", from }, { "steps", count },
                { "finished", DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") }, { "seconds", (int)total.Elapsed.TotalSeconds }, { "log", log } };
            int n = 1;
            while (File.Exists(Path.Combine(results, "results-" + n + ".json"))) n++;
            File.WriteAllText(Path.Combine(results, "results-" + n + ".json"), new JavaScriptSerializer().Serialize(report), new UTF8Encoding(false));
        }
    }
}
