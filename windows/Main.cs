using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace WindowsToVm
{
    // What the main window says about this PC, from the list of the service.
    // It only reads.
    internal sealed class Overview
    {
        internal sealed class Row
        {
            internal string Id = "", Name = "", Tests = "", Now = "", Memory = "", About = "", Session = "", Agent = "", Taken = "";
            // Starts: it is off and free, so its next test needs the memory in Needs.
            internal bool Connect, Disconnect, Free, Usable, Deleted, Making, Starts;
            internal double Needs;
            // The sessions that wait for it, the next one first.
            internal readonly List<Waiter> Line = new List<Waiter>();
        }

        internal sealed class Waiter { internal string Agent = "", Session = "", Since = ""; }

        internal readonly List<Row> Rows = new List<Row>();
        // Current: this window and the service have the same version.
        internal bool Current;
        internal double Free;
        internal string Version = "", Error = "", Adapter = "", Room = "";

        internal static Overview Read(Reply list, DateTime today)
        {
            var now = new Overview();
            if (!list.ok) { now.Error = list.message; return now; }
            now.Version = (string)list.result["adapterVersion"];
            foreach (Dictionary<string, object> one in (IEnumerable)list.result["machines"])
            {
                var row = Line(one, today);
                now.Rows.Add(row);
                object line;
                if (one.TryGetValue("waiting", out line) && line is IEnumerable)
                    foreach (Dictionary<string, object> place in (IEnumerable)line) row.Line.Add(new Waiter { Agent = Text(place, "agent"), Session = Text(place, "session"), Since = Text(place, "since") });
            }
            object free;
            if (list.result.TryGetValue("freeMemoryGB", out free) && Convert.ToDouble(free) > 0) { now.Room = " This PC has " + Number(free, true) + " GB of free memory."; now.Free = Convert.ToDouble(free); }
            // An update replaces both, so this window was open while it ran.
            now.Current = now.Version == Release.Version;
            now.Adapter = "Version " + now.Version + " is installed and running." + (now.Current ? "" : " This window is from version " + Release.Version + ". Close it and open it again.");
            return now;
        }

        static Row Line(Dictionary<string, object> one, DateTime today)
        {
            string state = Text(one, "state"), code = Text(one, "problemCode");
            var row = new Row { Id = Text(one, "id"), Name = Text(one, "vm") };
            if (row.Name.Length == 0) row.Name = "A deleted VM";
            if (one.ContainsKey("memoryGB")) { row.Memory = Number(one["memoryGB"], false) + " GB"; row.Needs = Convert.ToDouble(one["memoryGB"]); }
            if (!Flag(one, "connected"))
            {
                row.Tests = "No";
                row.Now = state == "Running" ? "On" : state;
                row.Connect = true;
                row.About = row.Name + " is not for tests, and the adapter never touches it. Connect it only if it holds none of your own files, because each test resets it.";
                return row;
            }
            row.Tests = "Yes";
            if (state.Length == 0)
            {
                row.Now = "Deleted in Hyper-V";
                row.Deleted = row.Disconnect = true;
                row.About = row.Name + " is not on this PC anymore. Disconnect it to take it off this list.";
            }
            else if (one.ContainsKey("problem"))
            {
                row.Now = "Needs attention";
                row.Connect = row.Disconnect = true;
                row.About = code == "vm_changed" ? row.Name + " was renamed or moved in Hyper-V, so no test can use it. Connect it again."
                                                 : "No test can use " + row.Name + " as it is now. Choose Connect to see what it needs.";
            }
            else if (Flag(one, "reserved"))
            {
                string agent = Text(one, "agent"), since = Text(one, "since");
                row.Usable = row.Free = true;
                row.Session = Text(one, "session");
                row.Agent = agent;
                row.Taken = since.Length == 0 ? "" : Since(since, today);
                row.Now = "In use" + (agent.Length == 0 ? "" : " by " + agent) + (since.Length == 0 ? "" : " since " + Since(since, today));
                row.About = "You can disconnect it after its test. If that session is gone, end the test.";
            }
            else if (state != "Off")
            {
                row.Now = state == "Running" ? "On" : state;
                row.Usable = row.Disconnect = true;
                row.About = row.Name + " is on, but no test uses it. Shut it down when you have finished in it, so that tests can use it.";
            }
            else
            {
                row.Usable = row.Disconnect = true;
                row.Now = "Free";
                row.Starts = true;
                row.About = row.Name + " is free and starts each test from its clean state.";
            }
            return row;
        }

        // ---- Who has a VM and who waits ----

        // The name that the user gave the session, or what else tells it apart.
        internal static string Who(string agent, string session, string name)
        {
            if (!String.IsNullOrEmpty(name)) return "\u201C" + name + "\u201D" + (agent.Length == 0 ? "" : " in " + agent);
            string part = session.Length < 8 ? "" : session.Substring(0, 8);
            return agent.Length == 0 ? (part.Length == 0 ? "a session" : "the session " + part) : agent + (part.Length == 0 ? "" : ", session " + part);
        }

        static string Named(Dictionary<string, string> names, string session) { string name; return names != null && session.Length != 0 && names.TryGetValue(session, out name) ? name : ""; }

        // What the main window says about a VM that somebody has or waits for.
        internal string Use(Row row, Dictionary<string, string> names)
        {
            var line = row.Line;
            string next = line.Count == 0 ? "" : " " + Upper(Who(line[0].Agent, line[0].Session, Named(names, line[0].Session))) + " goes next" + (line.Count == 1 ? "." : line.Count == 2 ? ", and one more waits." : ", and " + (line.Count - 1) + " more wait.");
            if (row.Free) return row.Name + " is in use by " + Who(row.Agent, row.Session, Named(names, row.Session)) + "." + next + " " + row.About;
            return row.About + next;
        }

        static string Upper(string text) { return Char.ToUpperInvariant(text[0]) + text.Substring(1); }

        // VM, place, session and since when, for every VM that tests can use.
        internal List<string[]> Queue(Dictionary<string, string> names, DateTime today)
        {
            var all = new List<string[]>();
            foreach (var row in Rows)
            {
                if (row.Tests != "Yes") continue;
                all.Add(row.Free ? new[] { row.Name, "Uses it", Upper(Who(row.Agent, row.Session, Named(names, row.Session))), row.Taken } : new[] { row.Name, row.Now, "", "" });
                int place = 0;
                foreach (var one in row.Line)
                {
                    place++;
                    all.Add(new[] { row.Name, place == 1 ? "Goes next" : place + (place == 2 ? "nd" : place == 3 ? "rd" : "th") + " in line", Upper(Who(one.Agent, one.Session, Named(names, one.Session))), Since(one.Since, today) });
                }
            }
            return all;
        }

        // The first line of the window. A VM that is being created counts already.
        // Without its Linux part no agent reaches a VM, so then only the VMs are ready.
        internal string Status(int more, bool linux)
        {
            int all = more, usable = 0;
            foreach (var row in Rows) { if (!row.Deleted) all++; if (row.Usable) usable++; }
            if (!linux && all > 0)
                return (all == 1 ? (usable == 1 ? "Your VM is ready for tests." : "Your VM is not ready for tests yet.")
                      : usable == 0 ? "None of your " + all + " VMs is ready for tests yet."
                      : usable + " of your " + all + " VMs " + (usable == 1 ? "is" : "are") + " ready for tests.") + Room;
            if (all > 1 && usable > 0 && Free > 0)
            {
                // A VM in use has its memory already. The smallest ones come first, as many as fit.
                double sum = 0; int waits = 0, fits = 0;
                foreach (var row in Rows.Where(one => one.Starts).OrderBy(one => one.Needs)) { waits++; sum += row.Needs; if (HostMemory.Fits(Free, sum)) fits++; }
                string has = "This PC has " + Number(Free, true) + " GB of free memory";
                if (fits == waits) return has + ", enough for the " + (usable == 1 ? "VM" : usable + " VMs") + " that agents can use.";
                return "Agents can use " + usable + " of your VMs. " + has + " and keeps " + HostMemory.Kept + " GB for Windows, " + (fits == 0 ? "not enough to start another one." : "enough for only " + fits + " more.");
            }
            return (all == 0 ? "This PC has no VM anymore."
                  : all == 1 ? (usable == 1 ? "Agents can use your VM." : "Agents cannot use your VM yet.")
                  : usable == 0 ? "Agents cannot use any of your " + all + " VMs yet."
                  : "Agents can use " + usable + " of your " + all + " VMs.") + Room;
        }

        static string Text(Dictionary<string, object> one, string name) { object value; return one.TryGetValue(name, out value) ? value as string ?? "" : ""; }
        static bool Flag(Dictionary<string, object> one, string name) { object value; return one.TryGetValue(name, out value) && value is bool && (bool)value; }
        static string Number(object value, bool rough)
        {
            double number = Convert.ToDouble(value, CultureInfo.InvariantCulture);
            return number.ToString(rough && number >= 10 ? "0" : "0.#", CultureInfo.InvariantCulture);
        }

        static string Since(string text, DateTime today)
        {
            DateTime time;
            if (!DateTime.TryParseExact(text, "yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out time)) return text;
            return time.ToString(time.Date == today.Date ? "HH:mm" : "d MMMM, HH:mm", CultureInfo.InvariantCulture);
        }

        internal static string Join(List<string> names)
        {
            int last = names.Count - 1;
            return last < 1 ? String.Join("", names.ToArray()) : String.Join(", ", names.GetRange(0, last).ToArray()) + " and " + names[last];
        }

        // A step in the words of its own window is too long for a row of the list.
        static readonly string[,] Words = {
            { "Reading ", "reading the file" }, { "Copying ", "copying Windows" }, { "Starting ", "starting it" }, { "Creating ", "adding it to Hyper-V" }, { "Windows starts for the first time", "first start of Windows" },
            { "Windows finishes its setup", "Windows sets itself up" },
            { "Checking Windows", "checking Windows" }, { "Shutting the test VM down", "shutting it down" }
        };
        internal static string Doing(string told)
        {
            string text = told.Length == 0 ? "" : Char.ToLowerInvariant(told[0]) + told.Substring(1);
            for (int i = 0; i < Words.GetLength(0); i++)
                if (told.StartsWith(Words[i, 0], StringComparison.Ordinal)) text = Words[i, 1] + Regex.Match(told, @"(, \d+ %)?$").Value;
            return text;
        }
    }

    // The Linux part, as the main window shows it. A title means that the user
    // has something to do.
    internal sealed class LinuxState
    {
        internal string Text = "", Title = "", Reason = "", Distro = "";
        // What Linux answered, or null.
        internal LinuxPart.Answer Found;
        // None: nothing is wrong, but no agent was found that the program could connect.
        internal bool Good, None;
        internal List<string> Choice;

        // The Linux where the agents work, or null when only the user knows it.
        internal static string Find(List<string> names)
        {
            return names.Count == 1 ? names[0] : names.Contains(LinuxPart.Chosen) ? LinuxPart.Chosen : null;
        }

        // Windows Installer removes the program. Its tools in Linux go too. What stays is said
        // only when somebody sees the windows of Windows Installer.
        internal static int Leave(bool seen)
        {
            string distro = "", left = null;
            try
            {
                distro = Find(LinuxPart.Distributions()) ?? "";
                LinuxPart.Chosen = "";
                // Without a choice between several nothing was ever set up.
                if (distro.Length != 0) left = LinuxPart.Run(distro, "remove").error;
            }
            catch (Exception ex) { left = "Windows reported: " + ex.Message; }
            if (left == null) return 0;
            Program.Log("The tools in " + distro + " are still there", left);
            if (seen) StepWindow.Refuse(Program.Title, "The tools in " + distro + " are still there. " + left);
            return 1;
        }

        // Brings the tools in Linux to the version of this program.
        internal static LinuxState Look(string version)
        {
            try
            {
                var names = LinuxPart.Distributions();
                string distro = Find(names);
                var now = distro == null ? null : LinuxPart.Run(distro, "check");
                if (now != null && now.error == null && !Complete(now, version)) now = LinuxPart.Run(distro, "install");
                var state = Read(names, distro, now);
                state.Distro = distro ?? "";
                state.Found = now;
                return state;
            }
            catch (Exception ex) { return new LinuxState { Text = "The Linux part could not be checked.", Title = "Linux needs attention", Reason = "Windows reported: " + ex.Message }; }
        }

        static bool Complete(LinuxPart.Answer now, string version)
        {
            bool complete = now.version == version;
            foreach (string state in now.agents.Values) complete &= state == "yes";
            return complete;
        }

        internal static LinuxState Read(List<string> names, string distro, LinuxPart.Answer now)
        {
            if (names.Count == 0)
                return new LinuxState { None = true, Text = "This PC has no Linux with agents. An agent in Windows takes the tools by hand.", Title = Nobody,
                                        Reason = LinuxPart.Automatic + " in WSL are connected by themselves. Install WSL and one of them, then choose Try again.\n\n" + Others };
            if (distro == null)
                return new LinuxState { Choice = names, Text = "This PC has more than one Linux.", Title = "Which Linux do your agents use?", Reason = "This PC has more than one. The tools for the test VMs go into the one that you choose." };
            if (now.error != null) return new LinuxState { Text = distro + " needs attention.", Title = distro + " needs attention", Reason = now.error };
            if (now.agents.Count == 0)
                return new LinuxState { None = true, Text = "The tools are in " + distro + ". Your agent takes them by hand.", Title = Nobody,
                                        Reason = "The tools for the test VMs are in " + distro + ". " + LinuxPart.Automatic + " are connected by themselves. Install one of them there, then choose Try again.\n\n" + Others };
            return new LinuxState { Good = true, Text = Overview.Join(new List<string>(now.agents.Keys)) + (now.agents.Count == 1 ? " is" : " are") + " connected in " + distro + "." };
        }
        const string Nobody = "No agent was found", Others = "Every other agent that can use MCP tools works too. You add the tools to it yourself, with one command.";
    }

    // One question in front of the main window.
    internal sealed class Question : StepWindow
    {
        internal int Answer = -1;

        internal Question(string title, string body, Control field, params string[] buttons) : base(Program.Title)
        {
            StartPosition = FormStartPosition.CenterParent;
            MinimizeBox = ShowInTaskbar = false;
            record = Program.Record();
            var all = new KeyValuePair<string, Action>[buttons.Length];
            for (int i = 0; i < all.Length; i++)
            {
                int me = i;
                all[i] = Choice(buttons[i], delegate { Answer = me; Close(); });
            }
            Show(title, body, field, all);
        }

        protected override void Begin() { }

        internal static int Ask(Form owner, string title, string body, Control field, params string[] buttons)
        {
            using (var window = new Question(title, body, field, buttons)) { window.ShowDialog(owner); return window.Answer; }
        }
    }

    // The service does not answer, so there is no list to show. Hyper-V can still be off,
    // which is normal after the installation. This window names the reason and the way on.
    internal sealed class MissingWindow : StepWindow, INext
    {
        readonly bool first;
        bool good;
        string leave = "";

        internal MissingWindow(bool first) : base(Program.Title)
        {
            this.first = first;
            record = Program.Record();
        }

        protected override void Begin() { First(Has("vmms")); }

        static bool Has(string service) { return Array.Exists(ServiceController.GetServices(), delegate(ServiceController one) { return one.ServiceName.Equals(service, StringComparison.OrdinalIgnoreCase); }); }

        internal void First(bool hyperv)
        {
            if (!hyperv) Show("Hyper-V is off", "Your test VMs run in Hyper-V, a part of Windows that is off on this PC. This program can turn it on. Windows asks for your approval and must restart afterwards.", Choice("Turn on Hyper-V", delegate { Ask("--hyperv"); }), Choice("Close", Close));
            else Show("The Windows service does not answer", "Without it, no agent can use your VMs. Repair it. Your VMs stay connected.", Choice("Repair\u2026", Repair), Choice("Uninstall\u2026", delegate { Package("uninstall"); }), Choice("Close", Close));
        }

        // A missing part comes from the package. Only an approved step sees why a service does not start.
        void Repair() { if (Has(Engine.ServiceName) && File.Exists(Engine.Installed)) Ask("--windows"); else Package("repair"); }

        void Package(string way) { leave = way; Close(); }

        // This window waits out of sight while the approved one works.
        void Ask(string word)
        {
            Approved child;
            try { child = Approved.Start(word); }
            catch (Exception ex)
            {
                string[] problem = Approved.Problem(ex);
                Failed(problem[0], problem[1], Begin);
                return;
            }
            Hide();
            Work<int>(Program.Title, "Working in the other window\u2026", child.Wait, delegate { return 1; }, delegate(int code)
            {
                if (code == 4) { Package("repair"); return; }
                good = code == 0;
                Close();
            });
        }

        public Func<Form> Next()
        {
            if (leave.Length != 0) Product.Open(leave);
            return good ? delegate { return new MainWindow(first, ""); } : (Func<Form>)null;
        }
    }

    // What is installed on this PC. It only reads, and the user can start a repair here.
    internal sealed class DetailsWindow : StepWindow
    {
        internal bool Repair;

        internal DetailsWindow(List<string[]> rows, bool repair) : base(Program.Title)
        {
            StartPosition = FormStartPosition.CenterParent;
            MinimizeBox = ShowInTaskbar = false;
            var table = new TableLayoutPanel { AutoSize = true, ColumnCount = 2, MinimumSize = new Size(440, 0), AccessibleName = "Details" };
            foreach (var row in rows)
            {
                table.Controls.Add(new Label { Text = row[0], AutoSize = true, UseMnemonic = false, ForeColor = SystemColors.GrayText, Margin = new Padding(0, 0, 24, 10), MinimumSize = new Size(100, 0) });
                table.Controls.Add(Put(new Label { Text = row[1], UseMnemonic = false }));
            }
            Row(table, "Updates", updates = Link("Check for updates", "Check for updates", Ask));
            Row(table, "Project page", Link(Web.Project.Substring(8), Web.Project.Substring(8), delegate { Web.Open(Web.Project); }));
            Row(table, "Other agents", Link("How to connect another agent", "How to connect another agent", delegate { Web.Open(Web.Connect); }));
            var choices = new List<KeyValuePair<string, Action>>();
            if (repair) choices.Add(Choice("Repair\u2026", delegate { Repair = true; Close(); }));
            choices.Add(Choice("Open the log", delegate { using (Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "notepad.exe"), "\"" + Program.Record() + "\"") { UseShellExecute = false })) { } }));
            choices.Add(Choice("Close", Close));
            Show("Details", "This is what is installed on this PC.", table, choices.ToArray());
        }

        protected override void Begin() { }

        static Label Put(Label value) { value.AutoSize = true; value.Margin = new Padding(0, 0, 0, 10); value.MaximumSize = new Size(310, 0); return value; }
        static void Row(TableLayoutPanel table, string name, LinkLabel value)
        {
            value.AccessibleName = value.Text;
            table.Controls.Add(new Label { Text = name, AutoSize = true, UseMnemonic = false, ForeColor = SystemColors.GrayText, Margin = new Padding(0, 0, 24, 10), MinimumSize = new Size(100, 0) });
            table.Controls.Add(Put(value));
        }

        // Only when the user asks. The browser opens the page with a newer version.
        readonly LinkLabel updates;
        internal static Func<string> Server = Web.Ask;
        void Ask()
        {
            if (updates.Text.EndsWith("page", StringComparison.Ordinal)) { Web.Open(Web.Newest); return; }
            Mark(updates, "Asking GitHub\u2026", "");
            var ui = TaskScheduler.FromCurrentSynchronizationContext();
            Task.Factory.StartNew(delegate { return Web.Said(Server, Release.Version); }).ContinueWith(delegate(Task<string[]> done) { if (!IsDisposed) Told(done.Result); }, ui);
        }
        internal void Told(string[] said)
        {
            Mark(updates, said[0] + (said[1].Length == 0 ? "" : " " + said[1]), said[1]);
            updates.AccessibleName = updates.Text;
            Program.Log("Check for updates", said[0]);
            if (said[1].Length == 0) ((Control)CancelButton).Select();
        }

        internal static List<string[]> Rows(Overview now, LinuxState side, string service)
        {
            var rows = new List<string[]>();
            rows.Add(new[] { "Version", now.Version });
            rows.Add(new[] { "Windows service", service });
            rows.Add(new[] { "Program folder", Engine.Home });
            // The service answers nobody else.
            rows.Add(new[] { "Installed for", "This Windows user" });
            var found = side == null ? null : side.Found;
            bool known = found != null && found.error == null && found.agents != null;
            rows.Add(new[] { "Linux", side == null ? "Looking at Linux\u2026" : !known ? side.Text
                                    : side.Distro + (found.version == now.Version ? ", same version" : String.IsNullOrEmpty(found.version) ? ", not set up" : ", version " + found.version) });
            // The agents that Linux really has.
            if (known)
                foreach (var agent in found.agents) rows.Add(new[] { agent.Key, agent.Value == "yes" ? "Connected" : agent.Value == "other" ? "Has other tools with the same name" : "Not connected" });
            int all = now.Rows.FindAll(delegate(Overview.Row row) { return row.Tests == "Yes"; }).Count, used = now.Rows.FindAll(delegate(Overview.Row row) { return row.Free; }).Count;
            rows.Add(new[] { "Connected VMs", all == 0 ? "None" : all + (used == 0 ? "" : used == 1 ? ", one in use" : ", " + used + " in use") });
            return rows;
        }

        internal static string Service()
        {
            try
            {
                using (var one = new ServiceController(Engine.ServiceName))
                    return (one.Status == ServiceControllerStatus.Running ? "Running" : "Not running") + (one.StartType == ServiceStartMode.Automatic ? ", starts with Windows" : ", does not start with Windows");
            }
            catch (InvalidOperationException) { return "Missing"; }
        }
    }

    // Who has each VM and who waits for it. The main window renews it.
    internal sealed class QueueWindow : StepWindow
    {
        internal readonly ListView Lines = new Table { View = View.Details, FullRowSelect = true, MultiSelect = false, ShowItemToolTips = true, AccessibleName = "Queue", HeaderStyle = ColumnHeaderStyle.Nonclickable, Size = new Size(660, 26 + 22 * 8) };

        internal QueueWindow() : base(Program.Title)
        {
            StartPosition = FormStartPosition.CenterParent;
            MinimizeBox = ShowInTaskbar = false;
            foreach (var column in new[] { new KeyValuePair<string, int>("Test VM", 150), new KeyValuePair<string, int>("Place", 130), new KeyValuePair<string, int>("Session", 230), new KeyValuePair<string, int>("Since", 125) })
                Lines.Columns.Add(column.Key, (int)(column.Value * Zoom));
            Lines.SmallImageList = new ImageList { ImageSize = new Size(1, (int)(22 * Zoom)) };
            Show("Queue", "Looking at this PC\u2026", Lines, Choice("Close", Close));
        }

        protected override void Begin() { }

        internal void Take(List<string[]> all, string note)
        {
            Tell(note);
            MainWindow.Set(Lines, all);
        }
    }

    // A row changes every few seconds while a VM is created, and must not flicker.
    internal sealed class Table : ListView { internal Table() { DoubleBuffered = true; } }

    // Every VM of this PC and what can be done with it. Runs as the ordinary user.
    // Each change opens the approved window for one step.
    internal sealed class MainWindow : Form, INext
    {
        const int Wide = 780, Side = 200;

        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] static extern int SetWindowTheme(IntPtr window, string name, string list);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);

        readonly Label status = Words(0), about = Words(10), adapter = Words(10), result = Words(0);
        readonly Panel good = new Panel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Padding = new Padding(10, 8, 10, 8), Margin = new Padding(0, 2, 0, 12), MinimumSize = new Size(Wide, 0), Visible = false };
        readonly ListView list = new Table { View = View.Details, FullRowSelect = true, HideSelection = false, MultiSelect = false, ShowItemToolTips = true, AccessibleName = "VMs on this PC",
                                                HeaderStyle = ColumnHeaderStyle.Nonclickable, Size = new Size(Wide, 26 + 22 * 6), Margin = new Padding(0, 0, 0, 10) };
        readonly Button connect, disconnect, free, queue, stop, make, details, uninstall, linux, close, points;
        readonly LinkLabel file;
        readonly ToolTip tips = new ToolTip { AutoPopDelay = 20000, InitialDelay = 400 };
        readonly System.Windows.Forms.Timer second = new System.Windows.Forms.Timer { Interval = 1000 };

        Overview now;
        LinuxState side;
        // What the user calls the sessions. The window that shows the queue is open or null.
        Dictionary<string, string> names;
        QueueWindow line;
        // The approved window with a question, and the one that creates a VM out of sight.
        Approved child, maker;
        Report report;
        Overview.Row made;
        string doing = "";
        DateTime since, fresh, looked = DateTime.MinValue;
        bool asking, stopping, looking, settling, linuxing;
        // What the last step achieved. It is said when the list and Linux show it.
        // What a step reached, and what that means for the agents. The second needs Linux.
        string done = "", use = "", pick = "";
        const string Now = "Agents can use it now, also in sessions that are already open.";
        // The adapter did not answer the last time, so the list is older.
        bool stale;
        // first: the setup opened this window. begins: no VM was connected until now.
        bool first, begins;
        // Only the newest look at the PC counts.
        int turn;
        Task writing;
        // The list cannot be shown, or Windows Installer goes on with the program.
        bool missing;
        string leave = "";
        // The button that opened the approved window.
        Control from;

        // made: a VM that was finished after the last main window was closed.
        internal MainWindow(bool first, string ready)
        {
            this.first = first;
            if (ready.Length != 0) { done = ready + " is ready."; use = Now; pick = ready; }
            SuspendLayout();
            Text = Program.Title;
            using (var drawn = typeof(MainWindow).Assembly.GetManifestResourceStream("Adapter.ico")) Icon = new Icon(drawn);
            Font = SystemFonts.MessageBoxFont;
            BackColor = SystemColors.Window;
            AutoScaleMode = AutoScaleMode.Dpi;
            AutoScaleDimensions = new SizeF(96, 96);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            MaximizeBox = false;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
            StartPosition = FormStartPosition.CenterScreen;
            var heading = Words(6);
            heading.Text = "VMs on this PC";
            heading.Font = new Font(Font.FontFamily, Font.Size * 1.35f);
            status.Margin = new Padding(0, 0, 0, 10);
            status.Text = "Looking at this PC\u2026";
            about.ForeColor = SystemColors.GrayText;
            result.MaximumSize = new Size(Wide - 24, 0);
            result.Margin = Padding.Empty;
            result.Location = new Point(10, 8);
            // The colour would hide the text in a high contrast theme.
            if (!SystemInformation.HighContrast) good.BackColor = Color.FromArgb(223, 240, 226);
            good.Controls.Add(result);
            connect = Press("Connect\u2026", "Lets agents use this VM for tests. You enter the account and the password of its Windows.", delegate { Act("--connect " + Selected.Id, Selected.Name + " is ready.", Now); });
            disconnect = Press("Disconnect\u2026", "Takes this VM away from all agents and deletes its saved password. The VM itself stays in Hyper-V.", delegate { Act("--disconnect " + Selected.Id, Selected.Name + " is no longer for tests.", ""); });
            points = Press("Choose checkpoint\u2026", "Chooses the saved state of Windows that every test in this VM starts from.", delegate { Act("--checkpoint " + Selected.Id, "The next test in " + Selected.Name + " starts from your choice.", ""); });
            free = Press("End test\u2026", "Ends a test whose session is gone, so that other agents can use this VM. Sessions that wait keep their place. You can save its files first.", delegate { Act("--free " + Selected.Id, "", ""); });
            queue = Press("Queue\u2026", "Shows which session uses each VM and who waits for it.", Queue);
            stop = Press("Stop creating\u2026", "Stops creating this VM and removes it again. Your other VMs stay as they are.", Stop);
            make = Press("Create new VM", "Creates a VM in Hyper-V, installs Windows 11 in it and lets agents use it.", Make);
            details = Press("Details\u2026", "Shows what is installed, looks for a newer version and opens the log.", Details);
            uninstall = Press("Uninstall\u2026", "Removes this program from the PC. Your VMs stay in Hyper-V.", Uninstall);
            linux = Press("Connect agents\u2026", "Shows what is missing before an agent can use your VMs.", Linux);
            close = Press("Close", "", Close);
            CancelButton = close;
            file = StepWindow.WindowsFile(delegate { Web.Open(Web.WindowsFile); });
            file.MaximumSize = status.MaximumSize = new Size(Wide - Side - 24, 0);
            file.Margin = new Padding(0, 0, 0, 14);
            var left = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, FlowDirection = FlowDirection.TopDown, WrapContents = false, Margin = Padding.Empty };
            left.Controls.AddRange(new Control[] { heading, status, file });
            Hero(make);
            var table = new TableLayoutPanel { AutoSize = true, ColumnCount = 1, Padding = new Padding(24, 20, 24, 20) };
            foreach (Control part in new Control[] { Across(left, make, 0), good, list, about, Buttons(null, 16, connect, disconnect, points, free, queue, stop),
                                                     new Panel { BackColor = SystemColors.ControlLight, Size = new Size(Wide, 1), Margin = new Padding(0, 0, 0, 14) },
                                                     adapter, Buttons(close, 0, details, uninstall, linux) }) table.Controls.Add(part);
            Controls.Add(table);
            ResumeLayout(true);
            // Two lines have room from the start, so the buttons keep their place.
            about.Text = "A\nA";
            about.MinimumSize = adapter.MinimumSize = new Size(0, about.PreferredHeight);
            // Windows Forms scales neither columns nor the height of a row.
            foreach (var column in new[] { new KeyValuePair<string, int>("Name", 150), new KeyValuePair<string, int>("For tests", 75), new KeyValuePair<string, int>("Now", 380), new KeyValuePair<string, int>("Waiting", 70), new KeyValuePair<string, int>("Memory", 75) })
                list.Columns.Add(column.Key, (int)(column.Value * Zoom));
            list.SmallImageList = new ImageList { ImageSize = new Size(1, (int)(22 * Zoom)) };
            list.HandleCreated += delegate { SetWindowTheme(list.Handle, "Explorer", null); };
            list.ItemSelectionChanged += delegate(object sender, ListViewItemSelectionChangedEventArgs e) { if (e.IsSelected && !settling) Follow(); };
            second.Tick += delegate { Tick(); };
            Follow();
            StepWindow.Keep(this);
            Shown += delegate { SetForegroundWindow(Handle); second.Start(); Look(); };
            Activated += delegate { if (looked != DateTime.MinValue && DateTime.Now - looked > TimeSpan.FromSeconds(5) && !looking) Look(); };
            // A page of the approved window belongs to this one, so it goes first.
            FormClosing += delegate(object sender, FormClosingEventArgs e) { e.Cancel = e.CloseReason != CloseReason.WindowsShutDown && (child != null || asking || StepWindow.Starting); };
            FormClosed += delegate { second.Dispose(); tips.Dispose(); if (report != null) report.Dispose(); };
        }

        float Zoom { get { return CurrentAutoScaleDimensions.Width / 96f; } }

        static Label Words(int below) { return new Label { AutoSize = true, MaximumSize = new Size(Wide, 0), Margin = new Padding(0, 0, 0, below), UseMnemonic = false }; }

        // about: what the button does, for the mouse and for a screen reader. Allow puts the
        // reason in its place while the button is off.
        Button Press(string text, string about, Action action)
        {
            var button = new Button { Text = text, AutoSize = true, MinimumSize = new Size(88, 28), Padding = new Padding(8, 0, 8, 0), Margin = new Padding(0, 0, 8, 0), UseVisualStyleBackColor = true,
                                      AccessibleDescription = about, Tag = about };
            button.Click += delegate { if (!StepWindow.Starting) action(); };
            tips.SetToolTip(button, about);
            return button;
        }

        // A button is off only for a reason, and the reason is what it then says. Empty: it is on.
        void Allow(Button button, string reason)
        {
            button.Enabled = reason.Length == 0;
            string say = button.Enabled ? (string)button.Tag : reason;
            if (button.AccessibleDescription == say) return;
            button.AccessibleDescription = say;
            tips.SetToolTip(button, say);
        }

        // Windows tells a button that is off nothing about the mouse. The panel below it hears it.
        void Hints(Control panel)
        {
            Control over = null;
            panel.MouseMove += delegate(object sender, MouseEventArgs e)
            {
                var at = panel.GetChildAtPoint(e.Location, GetChildAtPointSkip.Invisible);
                if (at == over) return;
                over = at;
                if (at == null || at.Enabled) tips.Hide(panel); else tips.Show(at.AccessibleDescription, panel, at.Left, at.Bottom + 4, tips.AutoPopDelay);
            };
            panel.MouseLeave += delegate { over = null; tips.Hide(panel); };
        }

        // The button that most people open this window for. In a high contrast theme it keeps
        // the colours of Windows.
        static void Hero(Button button)
        {
            button.Font = new Font(SystemFonts.MessageBoxFont.FontFamily, SystemFonts.MessageBoxFont.Size * 1.2f, FontStyle.Bold);
            button.MinimumSize = new Size(Side, 48);
            if (SystemInformation.HighContrast) return;
            button.UseVisualStyleBackColor = false;
            button.FlatStyle = FlatStyle.Flat;
            button.ForeColor = Color.White;
            button.FlatAppearance.BorderColor = Color.FromArgb(0, 62, 115);
            button.FlatAppearance.MouseOverBackColor = Color.FromArgb(25, 117, 197);
            button.FlatAppearance.MouseDownBackColor = Color.FromArgb(0, 83, 153);
            EventHandler colour = delegate
            {
                button.BackColor = button.Enabled ? Color.FromArgb(0, 103, 192) : SystemColors.ControlLight;
                // Black and white lines would be lost on the blue, so the frame shows the keyboard.
                button.FlatAppearance.BorderSize = button.Enabled && button.Focused ? 3 : 0;
            };
            button.EnabledChanged += colour;
            button.GotFocus += colour;
            button.LostFocus += colour;
            colour(null, null);
        }

        // One control on the left, one on the right.
        Control Across(Control left, Control right, int below)
        {
            var row = new TableLayoutPanel { AutoSize = true, ColumnCount = 2, RowCount = 1, MinimumSize = new Size(Wide, 0), Margin = new Padding(0, 0, 0, below) };
            row.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            row.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            row.Controls.Add(left, 0, 0);
            if (right == null) return row;
            right.Margin = Padding.Empty;
            right.Anchor = AnchorStyles.Right | AnchorStyles.Top;
            row.Controls.Add(right, 1, 0);
            Hints(row);
            return row;
        }

        // The last button stands apart, on the right.
        Control Buttons(Button last, int below, params Button[] others)
        {
            var left = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false, Margin = Padding.Empty };
            left.Controls.AddRange(others);
            Hints(left);
            return Across(left, last, below);
        }

        // The work goes on away from the window. Its answer is lost when the window
        // was closed meanwhile.
        Task Behind<T>(Func<T> work, Action<T> then)
        {
            var task = Task.Factory.StartNew(work, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
            task.ContinueWith(delegate
            {
                if (IsDisposed) return;
                try { then(task.Result); }
                catch (Exception ex)
                {
                    Program.Log(StepWindow.BrokenTitle, StepWindow.BrokenText(ex));
                    if (!IsDisposed) Question.Ask(this, StepWindow.BrokenTitle, StepWindow.BrokenText(ex), null, "Close");
                }
            }, TaskScheduler.FromCurrentSynchronizationContext());
            return task;
        }

        // ---- The list ----

        void Look()
        {
            looking = true;
            int mine = ++turn;
            Behind(delegate
            {
                try { return Overview.Read(Reply.Parse(Client.List()), DateTime.Now); }
                catch (Exception ex) { return new Overview { Error = ex.Message }; }
            }, delegate(Overview seen)
            {
                if (mine != turn) return;
                looking = false;
                looked = DateTime.Now;
                // Only an approved step can see and repair a service that does not answer.
                if (seen.Error.Length != 0 && now == null)
                {
                    Program.Log("The service does not answer", seen.Error);
                    missing = true;
                    Close();
                    return;
                }
                stale = seen.Error.Length != 0;
                if (!stale)
                {
                    fresh = DateTime.Now;
                    begins |= !seen.Rows.Exists(delegate(Overview.Row row) { return row.Tests == "Yes"; });
                    Take(seen);
                }
                else { Program.Log("The list could not be renewed", seen.Error); Follow(); }
                if (side == null) LookLinux(); else { Finish(); LookNames(); }
            });
        }

        // The service knows the sessions by their IDs. What the user calls them is in Linux
        // and in Codex for Windows. That can take seconds, so the list does not wait for it.
        void LookNames()
        {
            if (stale || linuxing || now == null) return;
            int mine = turn;
            var sessions = new List<string>();
            foreach (var row in now.Rows)
            {
                if (row.Session.Length != 0) sessions.Add(row.Session);
                foreach (var one in row.Line) sessions.Add(one.Session);
            }
            if (sessions.Count == 0) return;
            Behind(delegate
            {
                var found = new Dictionary<string, string>();
                try
                {
                    string distro = LinuxState.Find(LinuxPart.Distributions());
                    if (distro != null && LinuxPart.Running(distro))
                    {
                        var said = LinuxPart.Run(distro, "names", sessions.ToArray());
                        if (said.names != null) found = said.names; else Nameless(said.error);
                    }
                    LinuxPart.Name(found, sessions);
                }
                // Without a name the list shows the ID.
                catch (Exception ex) { Nameless(ex.Message); }
                return found;
            }, delegate(Dictionary<string, string> found) { if (mine == turn) Call(found); });
        }

        // Once is enough in the record, because the list renews itself.
        bool nameless;
        void Nameless(string why)
        {
            if (!nameless) Program.Log("The names of the sessions could not be read", why);
            nameless = true;
        }

        internal void Call(Dictionary<string, string> found)
        {
            names = found;
            Take(now);
        }

        void Queue()
        {
            using (line = new QueueWindow())
            {
                if (now != null) Tell();
                if (!looking) Look();
                line.ShowDialog(this);
            }
            line = null;
        }

        void Tell()
        {
            line.Take(now.Queue(names, DateTime.Now), stale ? status.Text
                : "This list renews itself. It is from " + fresh.ToString("HH:mm:ss", CultureInfo.InvariantCulture) + ".");
        }

        // Shows what the PC has now. The selection stays on its VM.
        internal void Take(Overview seen)
        {
            now = seen;
            Fill();
            Follow();
            if (line != null) Tell();
        }

        List<Overview.Row> Rows()
        {
            var rows = new List<Overview.Row>();
            if (now != null) foreach (var row in now.Rows) if (made == null || !String.Equals(row.Name, made.Name, StringComparison.OrdinalIgnoreCase)) rows.Add(row);
            if (made != null)
            {
                int place = rows.FindIndex(delegate(Overview.Row row) { return row.Tests == "No"; });
                rows.Insert(place < 0 ? rows.Count : place, made);
            }
            return rows;
        }

        void Fill()
        {
            var rows = Rows();
            string name = list.SelectedItems.Count == 0 ? "" : ((Overview.Row)list.SelectedItems[0].Tag).Name;
            settling = true;
            Set(list, rows.ConvertAll(delegate(Overview.Row row)
            {
                int waiting = row.Line.Count;
                return new[] { row.Name, row.Tests, row.Now, waiting == 0 ? "" : waiting.ToString(CultureInfo.InvariantCulture), row.Memory };
            }));
            for (int i = 0; i < rows.Count; i++) list.Items[i].Tag = rows[i];
            int wanted = Math.Max(0, rows.FindIndex(delegate(Overview.Row row) { return row.Name == name; }));
            if (rows.Count != 0 && !list.Items[wanted].Selected) { list.Items[wanted].Selected = true; list.Items[wanted].Focused = true; }
            settling = false;
            list.Height = (int)((26 + 22 * Math.Max(6, Math.Min(14, rows.Count + 1))) * Zoom);
        }

        // Writes only what changed, so that the list keeps its place and does not flicker.
        internal static void Set(ListView list, List<string[]> rows)
        {
            list.BeginUpdate();
            while (list.Items.Count > rows.Count) list.Items.RemoveAt(list.Items.Count - 1);
            for (int i = 0; i < rows.Count; i++)
            {
                if (i == list.Items.Count) list.Items.Add(new ListViewItem(new string[rows[i].Length]));
                var item = list.Items[i];
                for (int part = 0; part < rows[i].Length; part++) if (item.SubItems[part].Text != rows[i][part]) item.SubItems[part].Text = rows[i][part];
                item.ToolTipText = rows[i][2];
            }
            list.EndUpdate();
        }

        Overview.Row Selected { get { return list.SelectedItems.Count == 0 ? new Overview.Row() : (Overview.Row)list.SelectedItems[0].Tag; } }

        // The keyboard returns to the button that opened the other window, or to the
        // list when that button is off now.
        void Back()
        {
            if (from != null && from.Enabled && from.Visible) from.Select(); else if (list.Visible) list.Select();
            from = null;
        }

        // Everything around the list: the texts and the buttons that fit now.
        void Follow()
        {
            Control at = ActiveControl;
            SuspendLayout();
            bool known = now != null, none = known && now.Rows.Count == 0 && made == null;
            var row = Selected;
            // Why nothing can be chosen here, whichever VM it is.
            string wait = !known ? "The list is still being read." : !now.Current ? "This window is from another version. Close it and open it again." : row.Name.Length == 0 ? "Choose a VM in the list first." : "";
            list.Visible = !none;
            about.Visible = !none;
            if (none) status.Text = "This PC has no VM yet. Agents test Windows programs in one or more, away from your own Windows.\n\nThis program creates it for you. That needs a Windows 11 file (ISO) from Microsoft, 60 GB of disk space and about 20 minutes.";
            else if (known) status.Text = now.Rows.Count == 0 ? "Agents can use it when it is ready." : now.Status(made == null || now.Rows.Exists(delegate(Overview.Row one) { return one.Name == made.Name; }) ? 0 : 1, side == null || side.Title.Length == 0);
            if (stale) status.Text = "The adapter does not answer at this moment. This list is from " + fresh.ToString("HH:mm", CultureInfo.InvariantCulture) + ".";
            about.Text = child != null || asking ? "Go on in the window that opened." : row.Making || !known ? row.About : now.Use(row, names);
            file.Visible = none;
            stop.Visible = row.Making;
            connect.Visible = disconnect.Visible = points.Visible = free.Visible = !none && !row.Making;
            queue.Visible = !none && known && now.Rows.Exists(delegate(Overview.Row one) { return one.Tests == "Yes"; });
            string gone = row.Name + " is not on this PC anymore.", unknown = row.Name + " is not connected. ", busy = "A test uses " + row.Name + ". ";
            Allow(stop, stopping ? "It is being removed already." : asking ? "Answer the question in the other window first." : "");
            Allow(connect, wait.Length != 0 ? wait : row.Connect ? "" : row.Deleted ? gone : row.Name + " is connected already.");
            Allow(disconnect, wait.Length != 0 ? wait : row.Disconnect ? "" : row.Free ? busy + "You can disconnect it afterwards." : unknown + "There is nothing to take away from agents.");
            Allow(points, wait.Length != 0 ? wait : row.Deleted ? gone : row.Disconnect ? "" : row.Free ? busy + "You can choose another checkpoint afterwards." : unknown + "You choose its checkpoint when you connect it.");
            Allow(free, wait.Length != 0 ? wait : row.Free ? "" : row.Deleted ? gone : row.Connect && row.Disconnect ? row.Name + " needs attention. Choose Connect to see what it needs." : "No test uses " + row.Name + ", so there is none to end.");
            Allow(make, made != null ? "Only one VM is created at a time. Wait until " + made.Name + " is ready." : known && now.Current ? "" : wait);
            Allow(details, known ? "" : wait);
            // While Linux is read, its part may be written.
            Allow(uninstall, !known ? wait : made != null ? "Wait until " + made.Name + " is ready, or stop creating it." : side == null ? "Linux is still being read." : "");
            linux.Visible = side != null && side.Title.Length != 0;
            adapter.Text = !known ? "" : now.Adapter + "\n" + (side == null ? "Looking at Linux\u2026" : side.Text);
            Enabled = child == null && !asking;
            ResumeLayout(true);
            PerformLayout();
            if (Enabled && at is Button && !at.Enabled && list.Visible) list.Select();
        }

        void Tick()
        {
            if (made != null) Progress();
            // A question in front of this window comes first.
            if (now != null && child == null && !looking && (OwnedForms.Length == 0 || line != null) && Due(ActiveForm == this || (line != null && ActiveForm == line), WindowState == FormWindowState.Minimized, DateTime.Now - looked)) Look();
        }

        // A test begins and ends without a word to this window, and somebody can watch
        // it while they work in another one. A look costs Windows some seconds of work,
        // so it is rarer then. Nobody sees a minimized window, and it looks when it comes back.
        internal static bool Due(bool front, bool minimized, TimeSpan age) { return (front || !minimized) && age > TimeSpan.FromSeconds(front ? 30 : 120); }

        void Say(string text)
        {
            result.Text = text;
            good.Visible = text.Length != 0;
            if (text.Length != 0) Program.Log(Text, text);
        }

        // ---- The steps ----

        // Opens the approved window. The answer comes when that window is closed.
        Approved Open(string words, Action again)
        {
            Say("");
            from = ActiveControl;
            try { return Approved.Start(words); }
            catch (Exception ex)
            {
                string[] problem = Approved.Problem(ex);
                Program.Log(problem[0], problem[1]);
                if (Question.Ask(this, problem[0], problem[1], null, "Try again", "Close") == 0) BeginInvoke(again);
                return null;
            }
        }

        void Act(string words, string success, string then)
        {
            child = Open(words, delegate { Act(words, success, then); });
            if (child == null) return;
            Follow();
            var mine = child;
            Behind<int>(mine.Wait, delegate(int code)
            {
                child = null;
                if (code == 3) { Close(); return; }
                if (code == 0) { done = success; use = then; }
                Follow();
                SetForegroundWindow(Handle);
                Back();
                // The list shows what a step did before the window says so.
                Look();
            });
        }

        void Make()
        {
            string name = Guid.NewGuid().ToString("N");
            report = Report.Listen(name, delegate(string[] line) { BeginInvoke(new Action(delegate { Heard(line); })); });
            maker = Open("--new " + name, Make);
            if (maker == null) { report.Dispose(); report = null; return; }
            asking = true;
            Follow();
            var mine = maker;
            Behind<int>(mine.Wait, delegate(int code)
            {
                string who = made == null ? "" : made.Name;
                maker = null;
                made = null;
                doing = "";
                asking = stopping = false;
                report.Dispose();
                report = null;
                if (code == 3) { Close(); return; }
                if (code == 0)
                {
                    done = who + " is ready.";
                    use = Now;
                    pick = who;
                }
                Fill();
                Follow();
                SetForegroundWindow(Handle);
                if (from != null) Back();
                if (code == 5) Say(who + " was stopped and removed.");
                Look();
                // Windows or a person ended it, so nothing was cleaned up.
                if (who.Length != 0 && code != 0 && code != 1 && code != 5)
                    Question.Ask(this, who + " is not finished", "The work ended while this VM was created. Restart this PC. If Hyper-V Manager shows " + who + ", delete it there. Then delete its folder and create it again.", null, "Close");
            });
        }

        // What the approved window tells while it creates a VM.
        internal void Heard(string[] line)
        {
            // It never names the address itself.
            if (line[0] == "file") { Web.Open(Web.WindowsFile); return; }
            bool making = line[0] == "making" && line.Length == 3;
            if (making)
            {
                bool begins = made == null;
                if (begins) since = DateTime.Now;
                made = new Overview.Row { Name = line[1], Tests = "Soon", Memory = line[2] + " GB", Making = true,
                                          About = line[1] + " is being created. You can use the other VMs meanwhile. Stopping removes it again." };
                asking = false;
                Progress();
                Fill();
                if (begins) Pick(made.Name);
            }
            else if (line[0] == "now" && line.Length == 2) { doing = line[1]; Progress(); return; }
            else if (line[0] == "asks") { asking = true; Progress(); }
            Follow();
            // From now on the user can do something else here.
            if (making && from != null) { from = null; Back(); }
        }

        void Progress()
        {
            if (made == null) return;
            string time = StepWindow.Time(DateTime.Now - since);
            made.Now = stopping ? "Being removed" : asking ? "Goes on in the other window" : "Being created" + (doing.Length == 0 ? "" : ": " + Overview.Doing(doing)) + (time.Length == 0 ? "" : ", " + time);
            foreach (ListViewItem item in list.Items)
                if (((Overview.Row)item.Tag).Making && item.SubItems[2].Text != made.Now) { item.SubItems[2].Text = made.Now; item.ToolTipText = made.Now; }
        }

        void Pick(string name)
        {
            foreach (ListViewItem item in list.Items) if (item.Text == name) { item.Selected = item.Focused = true; item.EnsureVisible(); }
        }

        void Stop()
        {
            if (Question.Ask(this, "Stop creating " + made.Name + "?", "It is removed again, with everything that was copied so far. Your other VMs stay as they are.", null, "Stop", "Go on") != 0 || made == null) return;
            stopping = true;
            report.Send("stop");
            Progress();
            Follow();
        }

        void Uninstall()
        {
            string distro = LinuxState.Find(LinuxPart.Distributions());
            if (Question.Ask(this, "Uninstall " + Program.Title + "?", Goes(distro), null, "Uninstall", "Cancel") == 0) Package("uninstall");
        }
        static string Goes(string distro)
        {
            return "No agent can then use your VMs. The service, the Start menu entry, the saved VM passwords and the tools in " + (distro ?? "your Linux") + " go.\n\nThe VMs and their files stay in Hyper-V. Windows asks for your approval.";
        }

        void Details()
        {
            using (var window = new DetailsWindow(DetailsWindow.Rows(now, side, DetailsWindow.Service()), made == null))
            {
                window.ShowDialog(this);
                if (window.Repair) Package("repair");
            }
        }

        // Windows Installer works when this program has ended.
        void Package(string way)
        {
            leave = way;
            Close();
        }

        // ---- Linux ----

        void LookLinux()
        {
            if (linuxing) return;
            linuxing = true;
            bool opened = first, ask = first || done.Length != 0;
            var seen = now;
            writing = Behind<LinuxState>(delegate { return seen.Current ? LinuxState.Look(seen.Version) : new LinuxState(); }, delegate(LinuxState state)
            {
                linuxing = false;
                side = state;
                first = false;
                Follow();
                Finish();
                LookNames();
                // An agent that the program cannot see is no fault. Say it once.
                if (ask && state.Title.Length != 0 && (opened || !state.None)) Linux();
            });
        }

        // The last step, in the words that fit what this PC has now.
        void Finish()
        {
            if (side == null) return;
            string text = done + (done.Length != 0 && use.Length != 0 && side.Title.Length == 0 ? " " + use : "");
            if (begins && side.Good)
            {
                var ready = new List<string>();
                foreach (var row in now.Rows) if (row.Usable) ready.Add(row.Name);
                begins = ready.Count == 0;
                if (!begins) text = Overview.Join(ready) + (ready.Count == 1 ? " is ready." : " are ready.") +
                       " Start a new session of your agent and ask for a test, for example:\n\u201COpen Notepad in the test VM, type hello and show me a picture.\u201D";
            }
            done = use = "";
            if (text.Length != 0) Say(text);
            if (pick.Length != 0) Pick(pick);
            pick = "";
        }

        void Linux()
        {
            if (side.Choice != null)
            {
                var names = new ListBox { Width = 440, AccessibleName = "Linux" };
                foreach (string name in side.Choice) names.Items.Add(name);
                names.SelectedIndex = 0;
                string chosen = (string)names.SelectedItem;
                names.SelectedIndexChanged += delegate { chosen = (string)names.SelectedItem; };
                if (Question.Ask(this, side.Title, side.Reason, names, "Continue", "Cancel") != 0) return;
                LinuxPart.Chosen = chosen;
            }
            else
            {
                int answer = side.None ? Question.Ask(this, side.Title, side.Reason, null, "Try again", "How to connect an agent", "Close")
                                       : Question.Ask(this, side.Title, "The Windows part is installed. Only the Linux part needs something.\n\n" + side.Reason, null, "Try again", "Close");
                if (side.None && answer == 1) Web.Open(Web.Connect);
                if (answer != 0) return;
            }
            side = null;
            Follow();
            LookLinux();
        }

        // ---- After the window ----

        // The Linux part finishes what it writes. A VM that is being created goes on in
        // the approved window, and this window opens again when it is ready.
        public Func<Form> Next()
        {
            if (writing != null) writing.Wait();
            if (leave.Length != 0) { Product.Open(leave); return null; }
            if (missing) return delegate { return new MissingWindow(first); };
            if (maker == null) return null;
            string who = made == null ? "" : made.Name;
            if (maker.Wait() != 0) return null;
            return delegate { return new MainWindow(false, who); };
        }
    }
}
