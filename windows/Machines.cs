using System;
using System.Collections.Generic;
using System.IO;
using System.Management.Automation.Runspaces;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

namespace WindowsToVm
{
    // One connected test VM. Its folder has its own settings, lock and staging
    // area, so several VMs can work at the same time without sharing anything.
    internal sealed class Machine
    {
        internal string Key = "", Name = "", Owner = "", Agent = "", Since = "";
        internal string Root { get { return Path.Combine(Engine.Data, Key); } }
        internal string Exchange { get { return Path.Combine(Root, "Exchange"); } }
    }

    // What the service keeps for one VM while it runs. Its lock covers only
    // decisions. A call to Hyper-V runs outside it, with Writing set.
    internal sealed class Turn
    {
        internal volatile bool Writing;
        internal Runspace Kept;
        internal readonly Line Line;
        // Grows with everything that can let somebody else go on.
        internal int Changes;

        internal Turn(string line) { Line = new Line(line); }

        internal void Changed() { lock (this) { Changes++; Monitor.PulseAll(this); } }

        // A client has its answer a moment before the turn is free again. Its next
        // command must not be refused for that.
        internal bool Take(int patience)
        {
            var watch = System.Diagnostics.Stopwatch.StartNew();
            lock (this)
            {
                while (Writing)
                {
                    long left = patience - watch.ElapsedMilliseconds;
                    if (left <= 0) return false;
                    Monitor.Wait(this, (int)left);
                }
                return Writing = true;
            }
        }

        internal void Free() { lock (this) { Writing = false; Changed(); } }
    }

    internal static class Machines
    {
        static readonly Dictionary<string, Turn> turns = new Dictionary<string, Turn>();

        internal static Turn Turn(string key)
        {
            lock (turns)
            {
                Turn turn;
                if (!turns.TryGetValue(key, out turn)) turns[key] = turn = new Turn(Path.Combine(Engine.Data, key, "line.txt"));
                return turn;
            }
        }

        // The VMs in which a command is running at this moment.
        internal static string[] Busy()
        {
            var keys = new List<string>();
            lock (turns) foreach (var pair in turns) if (pair.Value.Writing) keys.Add(pair.Key);
            return keys.ToArray();
        }

        internal static bool IsKey(string name) { return Regex.IsMatch(name, @"\A[a-f0-9]{32}\z"); }

        // One VM as its settings say it now, or null when it is not connected.
        internal static Machine Read(string key)
        {
            if (!IsKey(key)) return null;
            var machine = new Machine { Key = key };
            string text;
            try { text = Settings.Read(Path.Combine(machine.Root, "binding.json")); }
            catch (FileNotFoundException) { return null; }
            catch (DirectoryNotFoundException) { return null; }
            try
            {
                var record = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(text);
                machine.Name = (string)record["Name"];
                var lease = record["Lease"] as Dictionary<string, object>;
                if (lease != null)
                {
                    object agent, since;
                    machine.Owner = (string)lease["Owner"];
                    if (lease.TryGetValue("Agent", out agent)) machine.Agent = agent as string ?? "";
                    if (lease.TryGetValue("Since", out since) && since != null) machine.Since = new Queued { Since = Convert.ToInt64(since, System.Globalization.CultureInfo.InvariantCulture) }.When;
                }
            }
            // Damaged settings stay in the list. Only an approved step repairs them.
            catch (ArgumentException) { }
            catch (InvalidOperationException) { }
            catch (KeyNotFoundException) { }
            catch (InvalidCastException) { }
            catch (NullReferenceException) { }
            catch (FormatException) { }
            catch (OverflowException) { }
            return machine;
        }

        internal static List<Machine> All()
        {
            var all = new List<Machine>();
            if (!Directory.Exists(Engine.Data)) return all;
            foreach (string folder in Directory.GetDirectories(Engine.Data))
            {
                var machine = Read(Path.GetFileName(folder));
                if (machine != null) all.Add(machine);
            }
            all.Sort(delegate(Machine a, Machine b) { return String.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase); });
            return all;
        }

        static bool Same(string a, string b) { return String.Equals(a, b, StringComparison.OrdinalIgnoreCase); }

        // Finds the VM that a request means. Without a name it is the one that
        // the session holds, or the only one. The service never picks one of several.
        internal static Machine Find(List<Machine> all, string name, string owner, string action, out string refusal)
        {
            refusal = null;
            if (all.Count == 0)
            {
                refusal = Reply.Failure("unpaired", "The adapter does not know a test VM yet. Ask the user to open Windows to VM Agent Adapter from the Start menu on the PC.");
                return null;
            }
            Guid id;
            string key = Guid.TryParse(name, out id) ? id.ToString("N") : "";
            var held = new List<Machine>();
            var named = new List<Machine>();
            foreach (var one in all)
            {
                if (owner.Length != 0 && Same(one.Owner, owner)) held.Add(one);
                if (name.Length != 0 && (Same(one.Name, name) || one.Key == key)) named.Add(one);
            }
            if (name.Length != 0)
            {
                if (named.Count == 1) return named[0];
                refusal = named.Count == 0
                    ? Reply.Failure("unknown_vm", "No connected test VM has the name \"" + name + "\". Connected: " + Describe(all, owner) + ". Another VM on this PC is connected by the user in the window of Windows to VM Agent Adapter.")
                    : Reply.Failure("ambiguous_vm", "Two connected VMs have the name \"" + name + "\". Ask the user to rename one of them in Hyper-V Manager, then open Windows to VM Agent Adapter.");
                return null;
            }
            bool begins = action == "acquire" || action == "wait" || action == "stay" || action == "status";
            if (begins || held.Count != 0)
            {
                // A second acquire without a name is not a wish for a second VM.
                if (held.Count == 1) return held[0];
                if (held.Count > 1)
                {
                    refusal = Reply.Failure("choose_vm", "This session uses several test VMs: " + Describe(held, "") + ". Name one with -VM NAME.");
                    return null;
                }
            }
            if (all.Count == 1) return all[0];
            // A session that waits for one VM means that one.
            if (begins || action == "release")
            {
                var waits = all.FindAll(delegate(Machine one) { var turn = Turn(one.Key); lock (turn) return owner.Length != 0 && turn.Line.Number(owner) != 0; });
                if (waits.Count == 1) return waits[0];
            }
            refusal = begins
                ? Reply.Failure("choose_vm", "This PC has several test VMs: " + Describe(all, owner) + ". For a new run choose a free, powered-off connected VM. Name it with -VM NAME.")
                : Reply.Failure("not_reserved", "This session does not hold a test VM. Run acquire -VM NAME first.");
            return null;
        }

        internal static string Describe(List<Machine> machines, string owner)
        {
            var words = new List<string>();
            foreach (var one in machines)
                words.Add((one.Name.Length == 0 ? "a VM with damaged settings" : one.Name) +
                          (one.Owner.Length == 0 ? " (free)" : owner.Length != 0 && !Same(one.Owner, owner) ? " (in use)" : owner.Length != 0 ? " (yours)" : ""));
            return String.Join(", ", words.ToArray());
        }
    }
}
