using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;

namespace WindowsToVm
{
    // One session that waits for a VM.
    internal sealed class Queued
    {
        internal string Owner = "", Agent = "";
        // Seconds since 1970, for people. The order never depends on it.
        internal long Since;
        // The last question of this session, and how many are open right now.
        internal long Seen;
        internal int Open;

        internal string When { get { return new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddSeconds(Since).ToLocalTime().ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture); } }
    }

    // Who waits for one VM, in the order in which they asked first. Only the
    // service keeps it, for every client. Asking keeps a place, also after a lost
    // answer. A session that is gone blocks nobody for longer than Keep. Each
    // caller holds the lock of this VM's Turn.
    internal sealed class Line
    {
        internal const int Keep = 300, Gone = 30;
        [DllImport("kernel32.dll")] static extern bool QueryUnbiasedInterruptTime(out ulong time);
        // Milliseconds in which the PC was awake. Nobody loses a place while it sleeps.
        internal static Func<long> Clock = delegate { ulong time; QueryUnbiasedInterruptTime(out time); return (long)(time / 10000); };
        // The start of the service. Places from before it count from then.
        internal static long Born;

        readonly List<Queued> places = new List<Queued>();
        readonly string file;
        string saved = "";

        internal Line(string path)
        {
            file = path;
            try { saved = File.Exists(file) ? File.ReadAllText(file) : ""; }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            foreach (string line in saved.Split(new[] { '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                // A damaged line takes no other place with it.
                string[] part = line.Split('|');
                Guid owner;
                long since;
                if (part.Length == 3 && Guid.TryParseExact(part[0], "D", out owner) && Find(part[0]) == null && Int64.TryParse(part[2], NumberStyles.None, CultureInfo.InvariantCulture, out since) && since < 100000000000)
                    places.Add(new Queued { Owner = part[0], Agent = part[1], Since = since, Seen = Born });
            }
        }

        Queued Find(string owner) { return places.Find(delegate(Queued one) { return String.Equals(one.Owner, owner, StringComparison.OrdinalIgnoreCase); }); }
        static bool Counts(Queued one) { return one.Open != 0 || Clock() - one.Seen <= Keep * 1000L; }

        // Gives the session its place and renews it. The place of a session that
        // asked before stays where it was.
        internal Queued Ask(string owner, string agent, bool enter)
        {
            var place = Find(owner);
            if (place != null) place.Seen = Clock();
            places.RemoveAll(delegate(Queued one) { return !Counts(one); });
            if (place == null && enter)
                places.Add(place = new Queued { Owner = owner, Agent = agent, Since = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds, Seen = Clock() });
            return place;
        }

        internal bool Leave(string owner) { return places.RemoveAll(delegate(Queued one) { return String.Equals(one.Owner, owner, StringComparison.OrdinalIgnoreCase); }) != 0; }

        // The places that count now. Looking changes nothing.
        internal List<Queued> View() { return places.FindAll(Counts); }

        // 1 goes next. 0 has no place.
        internal int Number(string owner) { return View().FindIndex(delegate(Queued one) { return String.Equals(one.Owner, owner, StringComparison.OrdinalIgnoreCase); }) + 1; }

        // Only the order is worth a write. When it cannot be stored, it still holds
        // until the service restarts.
        internal void Save()
        {
            string text = String.Join("", places.ConvertAll(delegate(Queued one) { return one.Owner + "|" + one.Agent + "|" + one.Since.ToString(CultureInfo.InvariantCulture) + "\n"; }).ToArray());
            if (text == saved) return;
            string next = file + ".new";
            try
            {
                File.WriteAllText(next, text);
                if (File.Exists(file)) File.Replace(next, file, null); else File.Move(next, file);
                saved = text;
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }

    // What the clients hear about the lines.
    internal static class Lines
    {
        internal static bool Leave(Turn turn, string owner)
        {
            lock (turn)
            {
                if (!turn.Line.Leave(owner)) return false;
                turn.Line.Save();
                turn.Changed();
                return true;
            }
        }

        static string Who(string agent) { return agent.Length == 0 ? "another session" : "another " + agent + " session"; }

        internal static string Busy(Machine machine, Turn turn, string owner)
        {
            List<Queued> line;
            int number;
            lock (turn) { line = turn.Line.View(); number = turn.Line.Number(owner); }
            string text = machine.Owner.Length != 0
                ? machine.Name + " is in use by " + Who(machine.Agent) + (machine.Since.Length == 0 ? "" : " since " + machine.Since) + "."
                : number > 1 ? Char.ToUpperInvariant(Who(line[0].Agent)[0]) + Who(line[0].Agent).Substring(1) + " has waited for " + machine.Name + " since " + line[0].When + " and goes first."
                : machine.Name + " is finishing another command.";
            text += " You are number " + number + " in line.";
            string place = text;
            text += " Ask again within " + Line.Keep / 60 + " minutes to keep your place, or give it up with release.";
            if (machine.Owner.Length != 0) text += " If that session is gone, ask the user to open Windows to VM Agent Adapter from the Start menu, select the VM and choose End test.";
            return Reply.Failure("busy", text, new { vm = machine.Name, reason = place, place = number, waiting = line.Count, session = machine.Owner, agent = machine.Agent, since = machine.Since });
        }

        // Who has each VM, who waits and which ones nobody asked for, without asking Hyper-V.
        internal static string Show(List<Machine> machines, string owner)
        {
            var uses = new List<object>();
            var waits = new List<object>();
            var free = new List<string>();
            foreach (var machine in machines)
            {
                var line = Of(machine, owner);
                if (machine.Owner.Length != 0) uses.Add(new { vm = machine.Name, agent = machine.Agent, session = machine.Owner, since = machine.Since, mine = String.Equals(machine.Owner, owner, StringComparison.OrdinalIgnoreCase) });
                else if (line.Count == 0) free.Add(machine.Name);
                waits.AddRange(line);
            }
            return Reply.Success(new { @using = uses, waiting = waits, free });
        }

        // Adds who waits to what Hyper-V and the settings say about the VMs.
        internal static string With(string json, string owner)
        {
            var reply = Reply.Parse(json);
            if (!reply.ok) return json;
            object list;
            if (!reply.result.TryGetValue("machines", out list)) return json;
            var known = Machines.All();
            foreach (Dictionary<string, object> one in (System.Collections.IEnumerable)list)
            {
                var machine = known.Find(delegate(Machine each) { return one.ContainsKey("id") && each.Key == new Guid((string)one["id"]).ToString("N"); });
                if (machine != null) one["waiting"] = Of(machine, owner);
            }
            return Reply.Success(reply.result);
        }

        internal static string With(string json, Machine machine, string owner)
        {
            var reply = Reply.Parse(json);
            if (!reply.ok) return json;
            reply.result["waiting"] = Of(Machines.Read(machine.Key) ?? machine, owner);
            return Reply.Success(reply.result);
        }

        internal static List<object> Of(Machine machine, string owner)
        {
            var turn = Machines.Turn(machine.Key);
            var all = new List<object>();
            lock (turn)
                foreach (var one in turn.Line.View())
                    // A grant that is just being written shows the session once.
                    if (!String.Equals(one.Owner, machine.Owner, StringComparison.OrdinalIgnoreCase))
                        all.Add(new { vm = machine.Name, place = all.Count + 1, agent = one.Agent, session = one.Owner, since = one.When, mine = String.Equals(one.Owner, owner, StringComparison.OrdinalIgnoreCase) });
            return all;
        }
    }
}
