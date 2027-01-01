using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Management.Automation;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace WindowsToVm
{
    // The program in the Start menu. It works for the ordinary user. For a change that needs
    // the approval of Windows it starts itself once more, for that one step.
    internal static class Program
    {
        internal const string Title = StepWindow.MainTitle;

        [DllImport("advapi32.dll", SetLastError = true)]
        static extern bool GetTokenInformation(IntPtr token, int kind, out int value, int size, out int used);

        // True after an approval. False also on a PC that never asks for one.
        static bool Elevated()
        {
            int kind, used;
            if (!GetTokenInformation(WindowsIdentity.GetCurrent().Token, 18, out kind, 4, out used)) throw new Win32Exception();
            return kind == 2;
        }

        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr window);
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr window, int command);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);

        // A second start brings the open window to the front.
        static bool Front()
        {
            IntPtr one = StepWindow.Other(IntPtr.Zero);
            if (one == IntPtr.Zero) return false;
            if (IsIconic(one)) ShowWindow(one, 9);
            SetForegroundWindow(one);
            return true;
        }

        // The folders where the approved window looks for a Windows file. They travel as
        // one word without spaces and quotes, whatever their names are.
        // Before them stands the folder for new VMs, which belongs to the user who started it.
        internal static string[] Places = new string[0];
        internal static string Into = "";
        internal static string From(string profile, string named)
        {
            string word = Convert.ToBase64String(Encoding.UTF8.GetBytes(NewMachine.Home(profile) + "\n" + String.Join("\n", NewMachine.Places(profile, (named ?? "").Trim().Trim('"')))));
            return "--from=" + (word.Length > 8000 ? "" : word.Replace('+', '-').Replace('/', '_').TrimEnd('='));
        }

        // Only folders on a drive of this PC. The answer of a server could take minutes.
        // The first one is the folder for new VMs, or empty.
        internal static string[] Told(string word)
        {
            word = word.Substring(7).Replace('-', '+').Replace('_', '/');
            try
            {
                var all = new List<string>(Encoding.UTF8.GetString(Convert.FromBase64String(word.PadRight((word.Length + 3) / 4 * 4, '='))).Split('\n'));
                Predicate<string> strange = delegate(string one) { return !Regex.IsMatch(one, @"\A[A-Za-z]:\\") || one.IndexOfAny(Path.GetInvalidPathChars()) >= 0; };
                string into = strange(all[0]) ? "" : all[0];
                all.RemoveAt(0);
                all.RemoveAll(strange);
                all.Insert(0, into);
                return all.ToArray();
            }
            catch (FormatException) { return new[] { "" }; }
        }

        // The approved window works on one thing that the main window names.
        static bool Known(string[] args)
        {
            Guid id;
            if (args.Length == 1) return args[0] == "--windows" || args[0] == "--hyperv";
            return args.Length == 2 && (args[0] == "--new" ? Regex.IsMatch(args[1], @"\A[a-f0-9]{32}\z")
                                        : (args[0] == "--connect" || args[0] == "--disconnect" || args[0] == "--checkpoint" || args[0] == "--free") && Guid.TryParse(args[1], out id));
        }

        static int Main(string[] args)
        {
            StepWindow.Prepare();
            if (args.Length > 1 && Regex.IsMatch(args[args.Length - 1], @"\A--from=[A-Za-z0-9_-]{0,8000}\z"))
            {
                var told = new List<string>(Told(args[args.Length - 1]));
                Into = told[0];
                Places = told.GetRange(1, told.Count - 1).ToArray();
                Array.Resize(ref args, args.Length - 1);
            }
            // Windows Installer takes the program away, and this part belongs to the user.
            if (args.Length == 2 && args[0] == "--leave-linux") return LinuxState.Leave(args[1] == "5");
            bool first = args.Length == 1 && args[0] == "--first", open = args.Length == 0 || first;
            if (!open && !Known(args)) return 2;
            bool administrator = new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
            if (open)
            {
                if (Elevated())
                {
                    StepWindow.Refuse(Title, "Close this message and open it again without administrator rights. It asks for your approval itself.");
                    return 1;
                }
                using (var one = new Mutex(false, "WindowsToVmAgentAdapter.Program"))
                {
                    // The run before can still finish its work without a window.
                    bool mine = false;
                    for (int wait = 0; !mine && wait < 60 && (wait == 0 || !Front()); wait++)
                        try { mine = one.WaitOne(wait == 0 ? 0 : 1000); } catch (AbandonedMutexException) { mine = true; }
                    if (!mine) return 0;
                    try { Run(delegate { return new MainWindow(first, ""); }); } finally { one.ReleaseMutex(); }
                }
                return 0;
            }
            if (!administrator) return 1;
            if (!Setup.SameUser())
            {
                StepWindow.Refuse(Title, "Approve this with your own Windows account. Your account must be an administrator of this PC.");
                return 1;
            }
            if (args[0] == "--free")
            {
                FreeWindow free = null;
                StepWindow.Run(delegate { return free = new FreeWindow(args[1]); });
                return free.Freed ? 0 : 1;
            }
            ApprovedWindow window = null;
            StepWindow.Run(delegate { return window = new ApprovedWindow(args[0], args.Length == 2 ? args[1] : ""); });
            return window.Done ? 0 : window.Restart ? 3 : window.Damaged ? 4 : window.Stopped ? 5 : 1;
        }

        // One window after another, until none names a next one.
        static void Run(Func<Form> open)
        {
            while (open != null)
            {
                Form window = null;
                var now = open;
                StepWindow.Run(delegate { return window = now(); });
                var follows = window as INext;
                open = follows == null ? null : follows.Next();
            }
        }

        // Everything that the windows said, for a report about a fault. No
        // page shows a password.
        static string record;
        internal static string Record()
        {
            if (record != null) return record;
            record = Path.Combine(Path.GetTempPath(), "WindowsToVmAgentAdapter.log");
            // Earlier runs stay readable, so a message can still be found later.
            try
            {
                string old = File.Exists(record) ? File.ReadAllText(record) : "";
                if (old.Length > 100000) File.WriteAllText(record, old.Substring(old.Length - 50000));
                File.AppendAllText(record, "=== " + DateTime.Now.ToString("yyyy-MM-dd HH:mm") + ", version " + Release.Version + " ===\r\n\r\n");
            }
            catch (IOException) { } catch (UnauthorizedAccessException) { }
            return record;
        }

        internal static void Log(string title, string body)
        {
            try { File.AppendAllText(Record(), DateTime.Now.ToString("HH:mm:ss ") + title + "\r\n" + body + "\r\n\r\n"); }
            catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }

    // A window can name the one that follows it.
    internal interface INext { Func<Form> Next(); }

    // Runs after the approval: Hyper-V, the VMs and a service that does not answer.
    internal sealed class ApprovedWindow : StepWindow
    {
        readonly string word, with;
        // The free memory of this PC now. It changes while the page is open, and the page
        // itself asks for that.
        static Func<long> Unused = NewMachine.Spare;
        readonly List<string> skipped = new List<string>();
        Hashtable given;
        // The new VM that a running step makes, as the user described it.
        Hashtable making;
        // The one VM that the main window named.
        Hashtable one;
        bool pairing, away, alone;
        volatile bool stopping;
        Report report;
        internal bool Done, Restart, Damaged, Stopped;

        // The user said yes to Hyper-V before the approval.
        readonly bool agreed;

        internal ApprovedWindow(string word, string with = "") : base(Program.Title)
        {
            agreed = word == "--hyperv";
            this.word = agreed ? "--windows" : word;
            this.with = with;
            if (word == "--connect" || word == "--checkpoint") one = new Hashtable { { "Id", with }, { "Name", "the VM" } };
            FormClosed += delegate { HandOver(); if (report != null) report.Dispose(); };
        }

        protected override void Begin()
        {
            switch (word)
            {
                case "--new": Plan(); break;
                case "--connect": case "--checkpoint": Continue(); break;
                case "--disconnect": AskDrop(); break;
                default: Look(); break;
            }
        }

        void End() { Done = true; Close(); }
        protected override void Broken(Exception ex) { Return(); base.Broken(ex); }

        // While a VM is made, the main window shows how far it is. This one comes
        // back when it needs an answer, when something failed, or when the main
        // window is closed.
        void Away()
        {
            if (report == null && word == "--new" && !alone) report = Report.Open(with, Heard, Alone);
            if (report == null) return;
            HandOver();
            report.Send("making", (string)making["Name"], making["Start"].ToString());
            away = true;
            Hide();
        }

        void Return()
        {
            if (!away) return;
            away = false;
            report.Send("asks");
            Visible = true;
            Front();
        }

        void Heard(string[] line)
        {
            if (line.Length != 1 || line[0] != "stop") return;
            // Only the work that is running now can be meant.
            BeginInvoke(new Action(delegate { if (making == null) return; stopping = true; Engine.Stop(); }));
        }

        void Alone()
        {
            try { BeginInvoke(new Action(delegate { alone = true; Return(); report = null; })); }
            // This window is closed too.
            catch (InvalidOperationException) { }
        }

        static Hashtable Result(string next, string title, string text) { return new Hashtable { { "Next", next }, { "Title", title }, { "Text", text } }; }

        void Step(string title, string body, Func<Hashtable> operation)
        {
            Work(title, body, operation, delegate(Exception ex)
            {
                var cause = ex.GetBaseException();
                return (string)cause.Data["CvmCode"] == "busy" ? Result("busy", "A test VM is in use", cause.Message) : Result("failed", "This step did not finish", cause.Message);
            }, Next);
        }

        void Look()
        {
            var known = new Hashtable { { "Skip", skipped.ToArray() } };
            Step(Program.Title, "Looking at this PC\u2026", delegate { return Setup.Step("look", known, null, null, null); });
        }

        void Do(string step, string title, string body, Hashtable data, PSCredential credential)
        {
            Step(title, body, delegate { return Setup.Step(step, data, credential, delegate(string now)
            {
                Say(now + "\u2026\n\nKeep this window open. You can minimize it.");
                var to = report;
                if (to != null) to.Send("now", now);
                // The word can have come before the step was running.
                if (stopping) Engine.Stop();
            }, Again); });
        }

        void Continue()
        {
            if (word == "--checkpoint") { Do("choice", "Checkpoint of " + one["Name"], "Reading its checkpoints\u2026", one, null); return; }
            if (one != null) { Do("chosen", "Connecting " + one["Name"], "Checking it\u2026", one, null); return; }
            Look();
        }

        void LeaveOut(Hashtable step)
        {
            skipped.Add((string)step["Id"]);
            Continue();
        }

        void Next(Hashtable step)
        {
            string title = (string)step["Title"], text = (string)step["Text"];
            Action again = one != null || word == "--windows" ? (Action)Continue : Begin;
            bool paired = pairing;
            pairing = false;
            var draft = making;
            making = null;
            if (stopping)
            {
                // It can also have been finished a moment before.
                stopping = false;
                if ((string)step["Next"] == "done") { End(); return; }
                Stopped = true;
                // If its settings cannot go now, the main window shows a deleted VM to disconnect.
                try { if (draft["Id"] != null) Setup.Drop((string)draft["Id"]); }
                catch (InvalidOperationException) { } catch (IOException) { } catch (UnauthorizedAccessException) { }
                string folder = (string)draft["Folder"];
                if (folder == null || !Directory.Exists(folder)) { Close(); return; }
                Return();
                Show(draft["Name"] + " was stopped", "Some of its files are still there, because Windows uses them. Restart this PC, then delete this folder:\n" + folder, Choice("Close", Close));
                return;
            }
            if ((string)step["Next"] != "done") Return();
            // One VM that cannot be used must not stop the others.
            bool several = step.ContainsKey("Several") && (bool)step["Several"];
            var leave = several ? Choice("Leave this VM out", delegate { LeaveOut(step); }) : Choice("Cancel", Close);
            var cancelled = Choice("Cancel", Close);
            switch ((string)step["Next"])
            {
                case "ready": End(); break;
                case "done":
                    string[] refused = step.ContainsKey("Refused") ? Texts(step["Refused"]) : new string[0];
                    if (refused.Length != 0)
                    {
                        step.Remove("Refused");
                        making = draft; pairing = paired;
                        Return();
                        Show((draft ?? given)["Name"] + " is ready", "Agents can use it. Windows in it did not accept some settings for tests: " + String.Join(", ", refused) + ".", Choice("Continue", delegate { Next(step); }));
                        break;
                    }
                    if (word == "--disconnect" || (draft != null && word == "--new") || (paired && one != null)) { End(); break; }
                    Continue();
                    break;
                case "enable":
                    Action enable = delegate { Do("enable", title, "This takes some minutes. Keep this window open.", null, null); };
                    if (agreed) enable(); else Show(title, text, Choice("Switch on Hyper-V", enable), cancelled);
                    break;
                case "restart":
                    Restart = true;
                    Show(title, text, Choice("Restart now", delegate
                    {
                        using (Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "shutdown.exe"), "/r /t 0") { UseShellExecute = false, CreateNoWindow = true })) { }
                        Close();
                    }), Choice("Later", Close));
                    break;
                case "power":
                    Show(title, text, Choice("Shut it down", delegate { Do("power", title, "Shutting it down\u2026", step, null); }), leave);
                    break;
                case "busy":
                    var ways = new List<KeyValuePair<string, Action>>();
                    ways.Add(Choice("Try again", again));
                    ways.Add(Choice("Free the test VM\u2026", delegate { using (var free = new FreeWindow()) free.ShowDialog(this); again(); }));
                    if (several) ways.Add(leave);
                    ways.Add(Choice("Close", Close));
                    Show(title, text, ways.ToArray());
                    break;
                case "gone": Drop((string)step["Id"]); break;
                case "damaged":
                    // Windows Installer repairs the program itself. It asks for its own approval.
                    Show(title, text, Choice("Repair\u2026", delegate { Damaged = true; Close(); }), cancelled);
                    break;
                case "point": Choose(step, title, text, leave); break;
                case "make": Make(step, ""); break;
                case "password":
                    given = step;
                    // The name that the user typed for a VM whose setup was interrupted.
                    if (one != null && one.ContainsKey("Checkpoint") && (bool)step["Fresh"]) step["Point"] = one["Checkpoint"];
                    Password(title, text, step, Pair, leave);
                    break;
                default:
                    if (draft != null && Object.Equals(step["Made"], false))
                    {
                        // Nothing of the VM is left. What the user typed is.
                        if ((string)step["Code"] == "refused") Make(draft, text);
                        else Show(title, text, Choice("Try again", delegate { Make(draft, ""); }), Choice("Close", Close));
                    }
                    else if (draft != null)
                    {
                        // The VM is there, and the next attempt goes on with it.
                        if (word == "--new") one = draft;
                        Failed(title, text, Continue);
                    }
                    else if ((string)step["Code"] == "cancelled") { if (word == "--windows") Look(); else Close(); }
                    else if (several) Show(title, text, Choice("Try again", again), leave, Choice("Close", Close));
                    else Failed(title, text, again);
                    break;
            }
        }

        void Drop(string id) { Step(Program.Title, "Updating the list of test VMs\u2026", delegate { Setup.Drop(id); return Result("done", "", ""); }); }

        void AskDrop()
        {
            var all = Machines.All();
            var machine = all.Find(delegate(Machine each) { return each.Key == new Guid(with).ToString("N"); });
            AskFor(machine == null || machine.Name.Length == 0 ? "this VM" : machine.Name, all.Count == 1);
        }

        // The VM may have been deleted already, so the question promises nothing about it.
        void AskFor(string name, bool last)
        {
            Show("Disconnect " + name + "?", "Agents can no longer use it. " + (last ? "They have no other test VM. " : "") + "This removes only the connection and the saved password. Nothing changes in Hyper-V, and you can connect the VM again as long as it is there.",
                 Choice("Disconnect", delegate { Drop(with); }), Choice("Cancel", Close));
        }

        void Plan() { Step("Create new VM", "Looking for a free name and a folder\u2026", delegate { return Setup.Step("plan", new Hashtable { { "Places", Program.Places }, { "Into", Program.Into } }, null, null, null); }); }

        static string[] Texts(object list)
        {
            var all = new List<string>();
            foreach (object one in (IEnumerable)(list is PSObject ? ((PSObject)list).BaseObject : list)) all.Add(one.ToString());
            return all.ToArray();
        }

        // Everything about a new VM on one page: the VM on the left, the Windows in it on
        // the right, or one below the other on a narrow screen. All of it has a start
        // value except the password, and the file when none or several were found.
        void Make(Hashtable plan, string problem)
        {
            var taken = Texts(plan["Taken"]);
            var file = new ComboBox { Width = 240, AccessibleName = "Windows 11 file", Text = (string)plan["File"] };
            file.Items.AddRange(Texts(plan["Files"]));
            TextBox name = Box("VM name", 240, (string)plan["Name"]), parent = Box("Folder", 240, (string)plan["Parent"]), computer = Box("Computer name", 240, (string)plan["Computer"]),
                    account = Box("Account", 240, (string)plan["Account"]), secret = Secret("Password", 240), repeat = Secret("Password again", 240);
            Label about = Hint(), place = Hint(), zone = Hint(), reach = Hint();
            var note = Note();
            note.MaximumSize = new Size(440, 0);
            note.Text = problem;

            // The VM.
            bool wide = Room(this).Width >= 1010 * Zoom;
            TableLayoutPanel left = Table(), right = wide ? Table() : left;
            Head(left, "The VM");
            Row(left, file, Pick("Choose the Windows 11 file", delegate
            {
                using (var open = new OpenFileDialog { Title = "Choose the Windows 11 file", Filter = "Windows 11 file (*.iso)|*.iso", CheckFileExists = true })
                    if (open.ShowDialog(this) == DialogResult.OK) { file.Text = open.FileName; Read(file, about); }
            }));
            Under(left, about);
            var get = WindowsFile(Get);
            get.MaximumSize = about.MaximumSize;
            get.Margin = about.Margin;
            Under(left, get);
            Row(left, name);
            Row(left, parent, Pick("Choose the folder", delegate
            {
                using (var open = new FolderBrowserDialog { Description = "Choose the folder for the new VM. The VM gets a folder of its own in it.", SelectedPath = parent.Text })
                    if (open.ShowDialog(this) == DialogResult.OK) parent.Text = open.SelectedPath;
            }));
            Under(left, place);
            var cores = Cores(left, plan);
            var free = Hint();
            var memory = Sliders(left, plan, free);

            // The Windows in it.
            Head(right, "Windows in the VM");
            bool mine = false, automatic = (bool)plan["ComputerAuto"];
            var again = new Button { Text = "Automatic", AutoSize = true, AccessibleName = "Take the computer name from the VM name", UseVisualStyleBackColor = true, Margin = new Padding(3, 0, 0, 3), Enabled = !automatic };
            Row(right, computer, again);
            Row(right, account);
            Row(right, secret);
            Row(right, repeat);
            var regions = Hashes(plan["Regions"]);
            var region = Pull("Region", 240);
            foreach (var one in regions) region.Items.Add((string)one["Id"] == "uk" ? "United Kingdom" : "As on this PC");
            region.SelectedIndex = Math.Max(0, regions.FindIndex(delegate(Hashtable one) { return (string)one["Id"] == (string)plan["Region"]; }));
            Row(right, region);
            Under(right, zone);
            var networks = Hashes(plan["Networks"]);
            var network = Pull("Network", 240);
            foreach (var one in networks) network.Items.Add((bool)one["Usual"] ? "Internet through this PC" : one["Name"] + Kind(one));
            network.SelectedIndex = networks.FindIndex(delegate(Hashtable one) { return (string)one["Id"] == (string)plan["Switch"]; });
            Row(right, network);
            Under(right, reach);
            var point = Box("Checkpoint name", 240, (string)plan["Checkpoint"]);
            Row(right, point);
            var saved = Hint();
            saved.Text = "The clean state that every test starts from. It is saved when Windows is ready.";
            Under(right, saved);

            // The name of the computer follows the VM until the user types another one.
            Action follow = delegate
            {
                if (!automatic) return;
                mine = true;
                computer.Text = NewMachine.Computer(name.Text.Trim(), account.Text.Trim());
                mine = false;
            };
            // The usual folder can lie on a drive without room.
            string moved = (string)plan["Moved"] ?? "", instead = (string)plan["Instead"] ?? "";
            Action where = delegate { place.Text = (moved.Length != 0 && parent.Text.Trim() == instead ? moved + " " : "") + NewMachine.Place(parent.Text.Trim(), name.Text.Trim()); };
            Action located = delegate { var one = regions[region.SelectedIndex]; zone.Text = one["Locale"] + ", keyboard " + Keyboard((string)one["Keyboard"]) + ", " + one["TimeZone"] + "." + (String.IsNullOrEmpty((string)one["Custom"]) ? "" : " Your own keyboard, " + Keyboard((string)one["Custom"]) + ", is not part of Windows, so the VM gets the usual one.") + " The language of Windows comes with the file."; };
            Action reached = delegate
            {
                zone.Parent.SuspendLayout();
                reach.Text = network.SelectedIndex < 0 ? "The usual network of Hyper-V is missing. Choose another one, or restart this PC."
                    : ((bool)networks[network.SelectedIndex]["Usual"] ? "The VM reaches the internet. Other devices in your network cannot reach it."
                    : (string)networks[network.SelectedIndex]["Kind"] == "External" ? "The VM joins your own network like another PC. Your devices and the VM can reach each other."
                    : "The VM reaches only this PC or other VMs. Without internet, tests of websites and updates do not work.") + " Until Windows is set up it has no network.";
                zone.Parent.ResumeLayout();
            };
            name.TextChanged += delegate { where(); follow(); };
            account.TextChanged += delegate { follow(); };
            parent.TextChanged += delegate { where(); };
            computer.TextChanged += delegate { if (!mine) { automatic = false; again.Enabled = true; } };
            again.Click += delegate { automatic = true; follow(); again.Enabled = false; computer.Select(); };
            region.SelectedIndexChanged += delegate { located(); };
            network.SelectedIndexChanged += delegate { reached(); };
            file.TextChanged += delegate { about.Text = Found(file, plan); };
            file.SelectionChangeCommitted += delegate { BeginInvoke(new Action(delegate { Read(file, about); })); };
            where(); located(); reached();
            about.Text = Found(file, plan);

            var page = new TableLayoutPanel { AutoSize = true, ColumnCount = 2 };
            page.Controls.Add(left, 0, 0);
            if (wide) { left.Margin = new Padding(0, 0, 28, 0); page.Controls.Add(right, 1, 0); }
            page.Controls.Add(note, 0, 1);
            page.SetColumnSpan(note, 2);
            var ways = new List<KeyValuePair<string, Action>> { Choice("Create VM", delegate
                 {
                     plan["File"] = file.Text.Trim().Trim('"');
                     plan["Name"] = name.Text.Trim();
                     plan["Parent"] = NewMachine.Parent(parent.Text.Trim().Trim('"').Replace('/', '\\'), name.Text.Trim());
                     plan["Computer"] = computer.Text.Trim();
                     plan["ComputerAuto"] = automatic;
                     plan["Account"] = account.Text.Trim();
                     plan["Region"] = regions[region.SelectedIndex]["Id"];
                     plan["Switch"] = network.SelectedIndex < 0 ? "" : networks[network.SelectedIndex]["Id"];
                     plan["Checkpoint"] = point.Text.Trim();
                     plan["Cores"] = cores.Value;
                     for (int i = 0; i < Parts.Length; i++) plan[Parts[i]] = NewMachine.Steps[memory[i].Value];
                     plan["Free"] = Unused();
                     free.Text = Spare(plan);
                     var wrong = Wrong(plan, taken, secret.Text, repeat.Text);
                     note.Text = wrong.Value;
                     if (wrong.Value.Length != 0)
                     {
                         new Control[] { file, name, parent, memory[1], computer, account, secret, repeat, network, point }[wrong.Key].Select();
                         return;
                     }
                     given = making = plan;
                     Away();
                     Do("create", "Creating " + plan["Name"], "Starting\u2026", plan, new PSCredential((string)plan["Account"], Hidden(secret.Text)));
                 }) };
            ways.Add(Choice("Cancel", Close));
            Show((string)plan["Title"], plan["Text"] + "\n\nPrograms under test could read the password, so choose one that you use nowhere else. Write it down. You need it to sign in to the VM yourself.", page, ways.ToArray());
            (file.Text.Length == 0 ? file : (Control)secret).Select();
        }

        // The browser opens from the main window. From here it would get the approval of this one.
        void Get()
        {
            if (report == null && word == "--new" && !alone) report = Report.Open(with, Heard, Alone);
            if (report != null) report.Send("file"); else Refuse(Program.Title, "The address is:\n" + Web.WindowsFile);
        }

        // What is known about the file without opening it.
        static string Found(ComboBox file, Hashtable plan)
        {
            int count = file.Items.Count;
            if (file.Text.Length == 0) return count > 1 ? count + " files were found. Open the list and choose one." : "No file was found in your Downloads folder. Choose the one from Microsoft.";
            return file.Items.Contains(file.Text) && file.Text == (string)plan["File"] ? "Found in your Downloads folder. It is checked before the VM is created." : "It is checked before the VM is created.";
        }

        // Opening a file takes some seconds, so only the one that the user chose is opened.
        void Read(ComboBox file, Label about)
        {
            string path = file.Text;
            about.Text = "Reading the file\u2026";
            Task.Factory.StartNew(delegate
            {
                try { return Setup.Step("file", new Hashtable { { "File", path } }, null, null, null); }
                catch (Exception ex) { return Result("failed", "", ex.GetBaseException().Message); }
            }, System.Threading.CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default).ContinueWith(delegate(Task<Hashtable> done)
            {
                if (about.IsDisposed || file.Text != path) return;
                var one = done.Result;
                about.Text = (string)one["Next"] == "image" ? one["Title"] + ", build " + one["Build"] + ", " + Language((string)one["Language"]) + "." : (string)one["Text"];
            }, TaskScheduler.FromCurrentSynchronizationContext());
        }

        static string Language(string name) { try { return System.Globalization.CultureInfo.GetCultureInfo(name).EnglishName; } catch (ArgumentException) { return name; } }
        static string Keyboard(string id)
        {
            using (var key = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Keyboard Layouts\" + id.Substring(id.IndexOf(':') + 1)))
                return key == null ? id : (string)key.GetValue("Layout Text", id);
        }
        static string Kind(Hashtable one) { return (string)one["Kind"] == "External" ? " (your network)" : (string)one["Kind"] == "Private" ? " (only VMs)" : " (only this PC)"; }

        static List<Hashtable> Hashes(object list)
        {
            var all = new List<Hashtable>();
            foreach (object one in (IEnumerable)(list is PSObject ? ((PSObject)list).BaseObject : list)) all.Add((Hashtable)(one is PSObject ? ((PSObject)one).BaseObject : one));
            return all;
        }
        static ComboBox Pull(string name, int width) { return new ComboBox { Width = width, AccessibleName = name, DropDownStyle = ComboBoxStyle.DropDownList, Margin = new Padding(3, 3, 3, 7) }; }
        static Label Hint() { return new Label { AutoSize = true, MaximumSize = new Size(330, 0), ForeColor = SystemColors.GrayText, Margin = new Padding(3, 0, 3, 8), UseMnemonic = false }; }
        static void Under(TableLayoutPanel table, Label hint) { table.Controls.Add(hint, 1, table.RowCount++); table.SetColumnSpan(hint, 2); }
        static TableLayoutPanel Table() { return new TableLayoutPanel { AutoSize = true, ColumnCount = 3, Margin = Padding.Empty }; }
        void Head(TableLayoutPanel table, string title)
        {
            var head = new Label { Text = title, AutoSize = true, Font = new Font(Font, FontStyle.Bold), Margin = new Padding(0, table.RowCount > 1 ? 12 : 0, 0, 6) };
            table.Controls.Add(head, 0, table.RowCount++);
            table.SetColumnSpan(head, 3);
        }

        static TrackBar Slider(string name) { return new TrackBar { AccessibleName = name, AutoSize = false, Size = new Size(248, 30), Margin = new Padding(0), LargeChange = 1, BackColor = SystemColors.Window }; }
        static Label Value() { return new Label { AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(3, 0, 3, 0), UseMnemonic = false }; }

        // The processor cores of the new VM, out of those that this PC has.
        static TrackBar Cores(TableLayoutPanel table, Hashtable plan)
        {
            int present = Convert.ToInt32(plan["Present"]);
            var value = Value();
            var bar = Slider("Processor cores");
            bar.Maximum = present;
            bar.Minimum = NewMachine.LeastCores;
            bar.Value = Convert.ToInt32(plan["Cores"]);
            Action said = delegate { value.Text = bar.AccessibleDescription = bar.Value + " of " + present; };
            said();
            bar.ValueChanged += delegate { said(); };
            Row(table, bar, value);
            return bar;
        }

        // The memory of the new VM. The least, the start and the most keep their order:
        // a slider takes the others along when it passes them.
        static readonly string[] Parts = { "Least", "Start", "Most" };
        static string Spare(Hashtable plan) { return "This PC has " + NewMachine.Gigabytes(Convert.ToInt64(plan["Free"])) + " of free memory. A VM with Linux or Hyper-V inside keeps what it has at the start."; }
        static TrackBar[] Sliders(TableLayoutPanel table, Hashtable plan, Label hint)
        {
            string[] labels = { "Least memory", "Memory at the start", "Most memory" };
            var all = new TrackBar[Parts.Length];
            for (int i = 0; i < all.Length; i++)
            {
                int me = i;
                var value = Value();
                all[i] = Slider(labels[i]);
                all[i].Maximum = NewMachine.Steps.Length - 1;
                // Windows 11 asks for 4 GB. Only the least can be lower, once it runs. All
                // three keep one scale, so a slider goes back instead of ending earlier.
                int floor = me == 0 ? 0 : Array.IndexOf(NewMachine.Steps, NewMachine.LeastStart);
                Action said = delegate { value.Text = all[me].AccessibleDescription = NewMachine.Steps[all[me].Value] + " GB"; };
                all[i].Value = Math.Max(floor, Array.IndexOf(NewMachine.Steps, Convert.ToInt32(plan[Parts[i]])));
                said();
                all[i].ValueChanged += delegate
                {
                    if (all[me].Value < floor) { all[me].Value = floor; return; }
                    said();
                    if (me > 0 && all[me - 1].Value > all[me].Value) all[me - 1].Value = all[me].Value;
                    if (me < all.Length - 1 && all[me + 1].Value < all[me].Value) all[me + 1].Value = all[me].Value;
                };
                Row(table, all[i], value);
            }
            hint.Text = Spare(plan);
            Under(table, hint);
            return all;
        }

        // The first thing that is wrong, with the number of its field.
        internal static KeyValuePair<int, string> Wrong(Hashtable plan, string[] taken, string secret, string repeat)
        {
            string file = (string)plan["File"], name = (string)plan["Name"];
            var all = new[] {
                file.Length == 0 ? "Choose the Windows 11 file (.iso) from Microsoft." : File.Exists(file) ? "" : "This file does not exist: " + file,
                NewMachine.Name(name, taken), NewMachine.Folder((string)plan["Parent"], name), NewMachine.Fits(Convert.ToInt64(plan["Free"]), (int)plan["Start"]),
                NewMachine.ComputerName((string)plan["Computer"], (string)plan["Account"]), NewMachine.NewAccount((string)plan["Account"]),
                NewMachine.Secret(secret.Length), secret != repeat ? "The two passwords are different." : "",
                ((string)plan["Switch"]).Length == 0 ? "Choose a network for the VM." : "",
                NewMachine.Checkpoint((string)plan["Checkpoint"])
            };
            for (int i = 0; i < all.Length; i++) if (all[i].Length != 0) return new KeyValuePair<int, string>(i, all[i]);
            return new KeyValuePair<int, string>(0, "");
        }

        void Pair(PSCredential credential)
        {
            pairing = true;
            Do("pair", "Connecting " + given["Name"], "Starting\u2026", given, credential);
        }

        // A running step waits here until the user enters the password again.
        PSCredential Again(string reason)
        {
            var answer = new TaskCompletionSource<PSCredential>();
            BeginInvoke(new Action(delegate
            {
                bool hidden = away;
                Return();
                Action<PSCredential> go = delegate(PSCredential value)
                {
                    cancel = null;
                    if (hidden) Away();
                    Show("Connecting " + given["Name"], value == null ? "Shutting the VM down\u2026" : "Checking the password\u2026");
                    answer.SetResult(value);
                };
                cancel = delegate { go(null); };
                Password("That did not work", reason, null, go, Choice("Cancel", cancel));
            }));
            return answer.Task.Result;
        }

        void Password(string title, string text, Hashtable step, Action<PSCredential> next, KeyValuePair<string, Action> stop)
        {
            TextBox name = Box("Account", 280, ""), secret = Secret("Password", 280);
            var note = Note();
            var table = new TableLayoutPanel { AutoSize = true, ColumnCount = 2 };
            Row(table, name);
            Row(table, secret);
            // A wrong password asks again, and the checkpoint is chosen by then.
            Func<string> chosen = step == null ? delegate { return ""; } : Points(table, step);
            table.Controls.Add(note, 1, table.RowCount);
            Show(title, text, table, Choice("Continue", delegate
            {
                string account = name.Text.Trim();
                note.Text = NewMachine.Account(account);
                if (note.Text.Length == 0 && secret.TextLength == 0) note.Text = "Enter a password. It cannot be empty.";
                if (note.Text.Length == 0) note.Text = chosen();
                if (note.Text.Length == 0) next(new PSCredential(account, Hidden(secret.Text)));
            }), stop);
            name.Select();
        }

        // Where the tests of this VM start: a name for the checkpoint that is made now, or
        // two lists of those that it has. The answer keeps the choice and says what is missing.
        static Func<string> Points(TableLayoutPanel table, Hashtable step)
        {
            Label hint = Hint(), more = Hint();
            string wanted = (string)step["Point"];
            if (!step.ContainsKey("Points"))
            {
                var name = Box("Checkpoint name", 280, wanted);
                Row(table, name);
                hint.Text = "The checkpoint is made now. Every test starts from it.";
                table.Controls.Add(hint, 1, table.RowCount++);
                return delegate { step["Point"] = name.Text.Trim(); return NewMachine.Checkpoint((string)step["Point"]); };
            }
            var points = Hashes(step["Points"]);
            List<Hashtable> below = null;
            ComboBox start = Pull("Checkpoint", 280), linux = Pull("Checkpoint with Linux", 280);
            foreach (var one in points) start.Items.Add(Made(one));
            int hidden = Convert.ToInt32(step["Hidden"]);
            hint.Text = "Every test starts from it. Nothing in it changes." + (hidden == 0 ? "" : hidden == 1 ? " One more is not in the list, because it was made while Windows was on."
                                                                             : " " + hidden + " more are not in the list, because they were made while Windows was on.");
            Action follow = delegate
            {
                var point = start.SelectedIndex < 0 ? null : points[start.SelectedIndex];
                below = point == null ? new List<Hashtable>() : Hashes(point["Linux"]);
                linux.Items.Clear();
                linux.Items.Add("None");
                foreach (var one in below) linux.Items.Add(Made(one));
                // The choice from before, or the one whose name says what it is for.
                string usual = point == null ? "" : (string)point["Name"] == wanted && step["Linux"] != null ? step["Linux"].ToString() : point["Name"] + "-WSL";
                linux.SelectedIndex = 1 + below.FindIndex(delegate(Hashtable one) { return (string)one["Name"] == usual; });
                more.Text = below.Count == 0 && point != null ? "This checkpoint has none below it." : "Only for tests that need Linux.";
            };
            Row(table, start);
            table.Controls.Add(hint, 1, table.RowCount++);
            Row(table, linux);
            table.Controls.Add(more, 1, table.RowCount++);
            start.SelectedIndexChanged += delegate { follow(); };
            start.SelectedIndex = points.FindIndex(delegate(Hashtable one) { return (string)one["Name"] == wanted; });
            if (start.SelectedIndex < 0) follow();
            return delegate
            {
                if (start.SelectedIndex < 0) return "Choose the checkpoint that tests start from.";
                step["Point"] = points[start.SelectedIndex]["Name"];
                step["Linux"] = linux.SelectedIndex < 1 ? "" : below[linux.SelectedIndex - 1]["Name"];
                return "";
            };
        }

        static string Made(Hashtable point) { return point["Name"] + ", " + ((DateTime)point["Made"]).ToString("d MMMM yyyy, HH:mm", System.Globalization.CultureInfo.InvariantCulture); }

        void Choose(Hashtable step, string title, string text, KeyValuePair<string, Action> stop)
        {
            var table = new TableLayoutPanel { AutoSize = true, ColumnCount = 2 };
            var chosen = Points(table, step);
            var note = Note();
            table.Controls.Add(note, 1, table.RowCount);
            Show(title, text, table, Choice("Save", delegate
            {
                note.Text = chosen();
                if (note.Text.Length != 0) return;
                pairing = true;
                Do("point", title, "Saving your choice\u2026", step, null);
            }), stop);
        }

        static SecureString Hidden(string text)
        {
            var hidden = new SecureString();
            foreach (char letter in text) hidden.AppendChar(letter);
            hidden.MakeReadOnly();
            return hidden;
        }

        static TextBox Box(string label, int width, string text) { return new TextBox { Width = width, AccessibleName = label, Text = text ?? "" }; }
        static TextBox Secret(string label, int width) { return new TextBox { Width = width, AccessibleName = label, UseSystemPasswordChar = true }; }
        static Label Note()
        {
            // The red would be hard to read on the black of a high contrast theme.
            var note = new Label { AutoSize = true, MaximumSize = new Size(300, 0), ForeColor = SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(176, 0, 32), Margin = new Padding(3, 6, 3, 0), UseMnemonic = false, Visible = false };
            // Without a text it takes no room.
            note.TextChanged += delegate { note.Visible = note.Text.Length != 0; };
            return note;
        }

        static Button Pick(string label, Action action)
        {
            var button = new Button { Text = "Choose\u2026", AutoSize = true, AccessibleName = label, UseVisualStyleBackColor = true, Margin = new Padding(3, 0, 0, 3) };
            button.Click += delegate { action(); };
            return button;
        }

        static void Row(TableLayoutPanel table, Control box, Control pick = null)
        {
            table.Controls.Add(new Label { Text = box.AccessibleName, AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, 0, 12, 0) }, 0, table.RowCount);
            box.Anchor = AnchorStyles.Left;
            table.Controls.Add(box, 1, table.RowCount);
            if (pick != null) table.Controls.Add(pick, 2, table.RowCount);
            table.RowCount++;
        }
    }
}
