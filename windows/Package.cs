using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace WindowsToVm
{
    // Writes the setup as a package for Windows Installer. Windows itself copies the
    // files, keeps the service, the Start menu and the list of installed apps, and takes
    // everything back when a step fails. A program that did this by itself looked like a
    // harmful one to an antivirus. Only two parts of Windows are used here: msi.dll for
    // the database and makecab.exe for the files. build.cmd starts this on the PC of a
    // developer. It is no part of the product.
    internal static class Package
    {
        const string Product = "Windows to VM Agent Adapter", Service = "WindowsToVmAgentAdapter";
        // These three name the product for ever. Windows finds the version before by them.
        // Product.cs has the first one too.
        const string Family = "{6E46D1DE-4E37-45AC-83BB-E036465DC9A3}";
        const string ProgramPart = "{F962C02D-8B4C-489B-AD17-4B06C1C48EE2}", WindowPart = "{F1211248-A3BA-4CBC-8BDA-D4A06601EDA3}";

        // ---- msi.dll ----

        [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiOpenDatabase(string path, IntPtr mode, out IntPtr database);
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiDatabaseOpenView(IntPtr database, string query, out IntPtr view);
        [DllImport("msi.dll")] static extern uint MsiViewExecute(IntPtr view, IntPtr record);
        [DllImport("msi.dll")] static extern IntPtr MsiCreateRecord(uint fields);
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiRecordSetString(IntPtr record, uint field, string value);
        [DllImport("msi.dll")] static extern uint MsiRecordSetInteger(IntPtr record, uint field, int value);
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiRecordSetStream(IntPtr record, uint field, string path);
        [DllImport("msi.dll")] static extern uint MsiDatabaseCommit(IntPtr database);
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiGetSummaryInformation(IntPtr database, string path, uint changes, out IntPtr summary);
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiSummaryInfoSetProperty(IntPtr summary, uint property, uint kind, int number, IntPtr time, string text);
        [DllImport("msi.dll")] static extern uint MsiSummaryInfoPersist(IntPtr summary);
        [DllImport("msi.dll")] static extern uint MsiCloseHandle(IntPtr handle);
        [DllImport("msi.dll")] static extern IntPtr MsiGetLastErrorRecord();
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiFormatRecord(IntPtr install, IntPtr record, StringBuilder text, ref uint size);

        static IntPtr database;

        static void Good(uint result, string doing)
        {
            if (result == 0) return;
            var text = new StringBuilder(1024);
            uint size = 1024;
            IntPtr last = MsiGetLastErrorRecord();
            if (last != IntPtr.Zero) MsiFormatRecord(IntPtr.Zero, last, text, ref size);
            throw new InvalidOperationException(doing + ": Windows Installer code " + result + " " + text);
        }

        static void Run(string query, object[] row)
        {
            IntPtr view, record = IntPtr.Zero;
            Good(MsiDatabaseOpenView(database, query, out view), query);
            try
            {
                if (row != null)
                {
                    record = MsiCreateRecord((uint)row.Length);
                    for (uint i = 0; i < row.Length; i++)
                    {
                        object value = row[i];
                        if (value == null) continue;
                        if (value is int) Good(MsiRecordSetInteger(record, i + 1, (int)value), query);
                        else if (value is FileInfo) Good(MsiRecordSetStream(record, i + 1, ((FileInfo)value).FullName), query);
                        else Good(MsiRecordSetString(record, i + 1, (string)value), query);
                    }
                }
                Good(MsiViewExecute(view, record), query + (row == null ? "" : " [" + String.Join(" | ", row) + "]"));
            }
            finally { MsiCloseHandle(view); if (record != IntPtr.Zero) MsiCloseHandle(record); }
        }

        // A table with its columns as Windows Installer documents them: s and l are texts,
        // i is a number, v is a file. A capital letter means that the value can be missing.
        // The first columns are the key.
        static readonly Dictionary<string, string> inserts = new Dictionary<string, string>();
        static void Table(string name, int keys, params string[] columns)
        {
            var made = new List<string>();
            var names = new List<string>();
            foreach (string column in columns)
            {
                string[] part = column.Split(' ');
                char kind = Char.ToLowerInvariant(part[1][0]);
                int size = Int32.Parse(part[1].Substring(1));
                string type = kind == 'v' ? "OBJECT" : kind == 'i' ? (size == 2 ? "SHORT" : "LONG") : size == 0 ? "LONGCHAR" : "CHAR(" + size + ")";
                made.Add("`" + part[0] + "` " + type + (Char.IsLower(part[1][0]) ? " NOT NULL" : "") + (kind == 'l' ? " LOCALIZABLE" : ""));
                names.Add("`" + part[0] + "`");
            }
            Run("CREATE TABLE `" + name + "` (" + String.Join(", ", made) + " PRIMARY KEY " + String.Join(", ", names.GetRange(0, keys)) + ")", null);
            inserts[name] = "INSERT INTO `" + name + "` (" + String.Join(", ", names) + ") VALUES (" + String.Join(", ", names.ConvertAll(delegate { return "?"; })) + ")";
        }

        static void Add(string table, params object[] row) { Run(inserts[table], row); }

        // ---- The pages ----

        const int Wide = 370, High = 172, Edge = 18;
        const int Visible = 1, Enabled = 2, Shield = 0x800000, Plain = 0x20000;

        sealed class Press
        {
            internal readonly string Name, Text;
            internal readonly int More;
            internal readonly string[] Does;
            internal Press(string name, string text, int more, params string[] does) { Name = name; Text = text; More = more; Does = does; }
        }

        // One page looks like one page of the program: a heading, a text and the buttons, of
        // which the first one is the default and the last one closes the window.
        static void Page(string name, string title, string text, int kind, params Press[] presses)
        {
            Add("Dialog", name, 50, 50, Wide, High, kind, "[ProductName]", presses[0].Name, presses[0].Name, presses[presses.Length - 1].Name);
            Control(name, "Heading", "Text", Edge, 14, Wide - 2 * Edge, 20, Visible | Enabled | Plain, null, "{\\Heading}" + title, null);
            Control(name, "Body", "Text", Edge, 40, Wide - 2 * Edge, 88, Visible | Enabled | Plain, null, text, null);
            int x = Wide - Edge;
            for (int i = presses.Length - 1; i >= 0; i--)
            {
                var press = presses[i];
                x -= 66;
                Control(name, press.Name, "PushButton", x, High - 36, 66, 21, Visible | Enabled | press.More, null, press.Text, presses[(i + 1) % presses.Length].Name);
                x -= 6;
                for (int j = 0; j < press.Does.Length; j += 2) Add("ControlEvent", name, press.Name, press.Does[j], press.Does[j + 1], "1", j / 2 + 1);
            }
        }

        static void Control(string page, string name, string type, int x, int y, int width, int height, int attributes, string property, string text, string next)
        {
            Add("Control", page, name, type, x, y, width, height, attributes, property, text, next, null);
        }

        static void Pages()
        {
            Table("Dialog", 1, "Dialog s72", "HCentering i2", "VCentering i2", "Width i2", "Height i2", "Attributes I4", "Title L128", "Control_First s50", "Control_Default S50", "Control_Cancel S50");
            Table("Control", 2, "Dialog_ s72", "Control s50", "Type s20", "X i2", "Y i2", "Width i2", "Height i2", "Attributes I4", "Property S50", "Text L0", "Control_Next S50", "Help L50");
            Table("ControlEvent", 5, "Dialog_ s72", "Control_ s50", "Event s50", "Argument s255", "Condition S255", "Ordering I2");
            Table("ControlCondition", 4, "Dialog_ s72", "Control_ s50", "Action s50", "Condition s255");
            Table("EventMapping", 3, "Dialog_ s72", "Control_ s50", "Event s50", "Attribute s50");
            Table("TextStyle", 1, "TextStyle s72", "FaceName s32", "Size i2", "Color I4", "StyleBits I2");
            Add("TextStyle", "Body", "Segoe UI", 9, null, null);
            Add("TextStyle", "Heading", "Segoe UI", 12, null, null);

            // Without the 16 the page that shows the progress would be gone afterwards.
            const int modal = 3, window = 1, stay = 16, error = 65536;
            string[] go = { "EndDialog", "Return" }, stop = { "EndDialog", "Exit" };
            // Whoever leaves before anything began needs no page that says so.
            string[] leave = { "[LEFT]", "1", stop[0], stop[1] };
            var cancel = new Press("Cancel", "Cancel", 0, leave);

            Page("Install", "Install [ProductName] [ProductVersion]", "AI agents can then test Windows programs in virtual machines on this PC, away from your own Windows. You choose which VMs they may use.\r\n\r\n" +
                "This installs a Windows service and an entry in the Start menu. Windows asks for your approval. When you then open the program, it connects the agents in your Linux.", modal,
                new Press("Go", "Install", Shield, "[DOING]", "Installing", go[0], go[1]), cancel);
            Page("Update", "Update to version [ProductVersion]?", "Version [THERE] is installed. Your VMs stay connected and their passwords are kept.\r\n\r\nWindows asks for your approval. While an agent uses a VM, the update waits.", modal,
                new Press("Go", "Update", Shield, "[DOING]", "Updating", "[DID]", "update", go[0], go[1]), cancel);
            Page("There", "Version [ProductVersion] is already installed", "Open it to see your VMs. If something does not work, repair it. Your VMs stay connected.", modal,
                new Press("Open", "Open", 0, "DoAction", "Open", leave[0], leave[1], leave[2], leave[3]),
                new Press("Repair", "Repair", Shield, "[DOING]", "Repairing", "[DID]", "repair", "ReinstallMode", "emus", "Reinstall", "ALL", go[0], go[1]),
                new Press("Remove", "Uninstall\u2026", 0, "NewDialog", "Uninstall"),
                new Press("Close", "Close", 0, leave));
            Page("Uninstall", "Uninstall [ProductName]?", "No agent can then use your VMs. The service, the Start menu entry, the saved VM passwords and the tools in your Linux go.\r\n\r\nThe VMs and their files stay in Hyper-V. Windows asks for your approval.", modal,
                new Press("Go", "Uninstall", Shield, "[DOING]", "Uninstalling", "[DID]", "remove", "Remove", "ALL", go[0], go[1]), cancel);

            Page("Progress", "[DOING]", "This takes about a minute.", window, new Press("Cancel", "Cancel", 0, "SpawnDialog", "Stop"));
            Control("Progress", "Now", "Text", Edge, 76, Wide - 2 * Edge, 16, Visible | Enabled | Plain, null, null, null);
            Control("Progress", "Bar", "ProgressBar", Edge, 96, Wide - 2 * Edge, 8, Visible | 0x10000, null, null, null);
            Add("EventMapping", "Progress", "Now", "ActionText", "Text");
            Add("EventMapping", "Progress", "Bar", "SetProgress", "Progress");
            Page("Stop", "Stop now?", "Windows then puts everything back as it was.", modal | stay, new Press("Stop", "Stop", 0, "EndDialog", "Exit"), new Press("On", "Go on", 0, "EndDialog", "Return"));

            // The same last page has three texts. Only the one that fits is shown.
            Page("Done", "[ProductName] is installed", "Job done.", modal,
                new Press("Open", "Open", 0, "DoAction", "Open", go[0], go[1]), new Press("Close", "Close", 0, go));
            Variant("update", "Version [ProductVersion] is installed", "Job done. Open it once, so that your agents get the new tools too.");
            Variant("repair", "[ProductName] is repaired", "Job done.");
            Add("ControlCondition", "Done", "Heading", "Hide", "DID");
            Add("ControlCondition", "Done", "Body", "Hide", "DID");
            // A page of its own, because Windows gives the keyboard to the first button, and here
            // nothing is left to open.
            Page("Gone", "[ProductName] is uninstalled", "Job done.", modal, new Press("Close", "Close", 0, go));
            Page("Failed", "This did not finish", "Windows put everything back as it was. The log says at which step it stopped.", modal,
                new Press("Log", "Open the log", 0, "DoAction", "OpenLog", stop[0], stop[1]), new Press("Close", "Close", 0, stop));
            Page("Stopped", "You stopped it", "Nothing was changed.", modal, new Press("Close", "Close", 0, stop));

            // Windows Installer fills these two itself. It makes only the buttons that fit, so none may
            // name another one as the next.
            Add("Dialog", "Problem", 50, 50, Wide, High, modal | error, "[ProductName]", "ErrorText", null, null);
            Control("Problem", "ErrorText", "Text", Edge, 20, Wide - 2 * Edge, 104, Visible | Enabled | Plain, null, null, null);
            // Windows looks for this one before it shows an error, and stops with another error when
            // it is missing. It stays hidden, because the page needs no picture.
            Control("Problem", "ErrorIcon", "Icon", 0, 0, 24, 24, 0x500000, null, null, null);
            string[] answers = { "R", "Try again", "ErrorRetry", "Y", "Yes", "ErrorYes", "O", "OK", "ErrorOk", "I", "Go on", "ErrorIgnore", "N", "No", "ErrorNo", "A", "Stop", "ErrorAbort", "C", "Cancel", "ErrorCancel" };
            for (int i = 0; i < answers.Length; i += 3)
            {
                Control("Problem", answers[i], "PushButton", Edge, High - 36, 66, 21, Visible | Enabled, null, answers[i + 1], null);
                Add("ControlEvent", "Problem", answers[i], "EndDialog", answers[i + 2], "1", 1);
            }
            Page("FilesInUse", "[ProductName] is still open", "Close its window, then try again. If it creates a VM, let that finish first.\r\n\r\nOnly an agent session is left? Then choose Go on. It keeps the tools from before until it ends.", modal | stay,
                new Press("Retry", "Try again", 0, "EndDialog", "Retry"), new Press("Exit", "Cancel", 0, stop));
            // An open agent session uses the tools until it ends, and nobody wants to end it for this.
            Control("FilesInUse", "Ignore", "PushButton", Edge, High - 36, 66, 21, Visible | Enabled, null, "Go on", null);
            Add("ControlEvent", "FilesInUse", "Ignore", "EndDialog", "Ignore", "1", 1);
            Table("ListBox", 2, "Property s72", "Order i2", "Value s64", "Text L64");
            Control("FilesInUse", "List", "ListBox", Edge, 98, Wide - 2 * Edge, 32, Visible | Enabled | 4, "FileInUseProcess", null, null);
        }

        static void Variant(string did, string title, string text)
        {
            Control("Done", "Heading" + did, "Text", Edge, 14, Wide - 2 * Edge, 20, Enabled | Plain, null, "{\\Heading}" + title, null);
            Control("Done", "Body" + did, "Text", Edge, 40, Wide - 2 * Edge, 88, Enabled | Plain, null, text, null);
            foreach (string part in new[] { "Heading", "Body" }) Add("ControlCondition", "Done", part + did, "Show", "DID=\"" + did + "\"");
        }

        // ---- The package ----

        static void Sequence(string table, params object[] rows)
        {
            Table(table, 1, "Action s72", "Condition S255", "Sequence I2");
            for (int i = 0; i < rows.Length; i += 3) Add(table, rows[i], rows[i + 1], rows[i + 2]);
        }

        static string Number(string path)
        {
            using (var hash = SHA256.Create()) using (var stream = File.OpenRead(path)) return BitConverter.ToString(hash.ComputeHash(stream));
        }

        // The same content always gets the same number, and other content another one.
        static string Name(string text)
        {
            using (var hash = SHA256.Create())
            {
                var bytes = new byte[16];
                Array.Copy(hash.ComputeHash(Encoding.UTF8.GetBytes(text)), bytes, 16);
                bytes[7] = (byte)(bytes[7] & 15 | 128);
                bytes[8] = (byte)(bytes[8] & 63 | 128);
                return new Guid(bytes).ToString("B").ToUpperInvariant();
            }
        }

        static string Cabinet(string folder, params string[] files)
        {
            string list = Path.Combine(folder, "cabinet.ddf"), name = "product.cab";
            var lines = new List<string> { ".OPTION EXPLICIT", ".Set CabinetNameTemplate=" + name, ".Set DiskDirectoryTemplate=\"" + folder + "\"", ".Set Cabinet=on", ".Set Compress=on",
                                           ".Set CompressionType=LZX", ".Set CompressionMemory=21", ".Set MaxDiskSize=0", ".Set RptFileName=nul", ".Set InfFileName=nul" };
            for (int i = 0; i < files.Length; i += 2) lines.Add("\"" + Path.Combine(folder, files[i]) + "\" " + files[i + 1]);
            File.WriteAllLines(list, lines, Encoding.ASCII);
            using (var task = Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "makecab.exe"), "/F \"" + list + "\"") { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = folder, RedirectStandardOutput = true }))
            {
                string said = task.StandardOutput.ReadToEnd();
                task.WaitForExit();
                if (task.ExitCode != 0) throw new InvalidOperationException("makecab.exe: " + said);
            }
            File.Delete(list);
            return Path.Combine(folder, name);
        }

        static int Main(string[] args)
        {
            string home = Path.GetFullPath(args[0]), icon = Path.GetFullPath(args[1]);
            // Windows Installer writes only on a drive of this PC, so the work lies in a folder there.
            string folder = Path.Combine(Path.GetFullPath(args[2]), Service + "-" + Guid.NewGuid().ToString("N")), target = Path.Combine(folder, Service + ".msi");
            Directory.CreateDirectory(folder);
            try
            {
                foreach (string name in new[] { "cvm.exe", "WindowsToVmAgentAdapter.exe" }) File.Copy(Path.Combine(home, name), Path.Combine(folder, name));
                Write(folder, icon, target);
                File.Copy(target, Path.Combine(home, Service + ".msi"), true);
            }
            finally { Directory.Delete(folder, true); }
            return 0;
        }

        static void Write(string folder, string icon, string target)
        {
            string program = Path.Combine(folder, "cvm.exe"), window = Path.Combine(folder, "WindowsToVmAgentAdapter.exe");
            var version = new Version(FileVersionInfo.GetVersionInfo(program).FileVersion);
            string number = version.ToString(3), content = Number(program) + Number(window) + Number(System.Reflection.Assembly.GetExecutingAssembly().Location);
            string cabinet = Cabinet(folder, "cvm.exe", "Program", "WindowsToVmAgentAdapter.exe", "Window");
            Good(MsiOpenDatabase(target, (IntPtr)3, out database), target);

            IntPtr summary;
            Good(MsiGetSummaryInformation(database, null, 12, out summary), "summary");
            foreach (var one in new Dictionary<uint, object> { { 1, 1252 }, { 2, "Installation Database" }, { 3, Product }, { 4, "24vlh" }, { 6, "Installs " + Product + " " + number + "." }, { 7, "x64;1033" },
                                                              { 9, Name("package " + content) }, { 14, 500 }, { 15, 2 }, { 18, Product }, { 19, 2 } })
                Good(MsiSummaryInfoSetProperty(summary, one.Key, one.Value is string ? 30u : one.Key == 1 ? 2u : 3u, one.Value is string ? 0 : (int)one.Value, IntPtr.Zero, one.Value as string), "summary " + one.Key);
            Good(MsiSummaryInfoPersist(summary), "summary");
            MsiCloseHandle(summary);

            Table("Property", 1, "Property s72", "Value l0");
            foreach (var one in new[] {
                "ProductCode", Name("product " + content), "ProductName", Product, "ProductVersion", number, "ProductLanguage", "1033", "Manufacturer", "24vlh", "UpgradeCode", Family,
                "ALLUSERS", "1", "ARPPRODUCTICON", "Adapter.ico", "SecureCustomProperties", "NEWER;OLDER", "DefaultUIFont", "Body", "ErrorDialog", "Problem",
                // A file of the same version is written again, because it can be damaged.
                "REINSTALLMODE", "emus",
                // An open agent session keeps its tools until it ends. So Windows may only look who
                // uses a file and ends nothing. "Disable" brings back an older look,
                // which took 74 seconds on a PC in use instead of one.
                "MSIRESTARTMANAGERCONTROL", "DisableShutdown", "REBOOT", "ReallySuppress", "MsiLogging", "voicewarmup", "DOING", "Working" }.Pairs())
                Add("Property", one.Key, one.Value);

            Table("Directory", 1, "Directory s72", "Directory_Parent S72", "DefaultDir l255");
            Add("Directory", "TARGETDIR", null, "SourceDir");
            Add("Directory", "ProgramFiles64Folder", "TARGETDIR", ".");
            Add("Directory", "HOME", "ProgramFiles64Folder", "VMAGENT|" + Product);
            Add("Directory", "KEPT", "HOME", "Setup");
            Add("Directory", "ProgramMenuFolder", "TARGETDIR", ".");
            Add("Directory", "System64Folder", "TARGETDIR", ".");

            Table("Feature", 1, "Feature s38", "Feature_Parent S38", "Title L64", "Description L255", "Display I2", "Level i2", "Directory_ S72", "Attributes i2");
            Add("Feature", "All", null, Product, null, 1, 1, "HOME", 0);
            Table("Component", 1, "Component s72", "ComponentId S38", "Directory_ s72", "Attributes i2", "Condition S255", "KeyPath S72");
            Table("FeatureComponents", 2, "Feature_ s38", "Component_ s72");
            Table("File", 1, "File s72", "Component_ s72", "FileName l255", "FileSize i4", "Version S72", "Language S20", "Attributes I2", "Sequence i2");
            Part("Program", ProgramPart, program, "cvm.exe", version, 1);
            Part("Window", WindowPart, window, "VMAGENT.EXE|WindowsToVmAgentAdapter.exe", version, 2);
            Table("Media", 1, "DiskId i2", "LastSequence i2", "DiskPrompt L64", "Cabinet S255", "VolumeLabel S32", "Source S72");
            Add("Media", 1, 2, null, "#product.cab", null, null);
            // Only Windows can keep a stream in the database, under its own name.
            Run("INSERT INTO `_Streams` (`Name`, `Data`) VALUES (?, ?)", new object[] { "product.cab", new FileInfo(cabinet) });

            // A repair needs this package again, also when the download is gone. Windows copies
            // it into the program folder, looks there, and removes it with the program.
            Table("MoveFile", 1, "FileKey s72", "Component_ s72", "SourceName L255", "DestName L255", "SourceFolder S72", "DestFolder s72", "Options i2");
            Add("MoveFile", "Keep", "Window", null, null, "PACKAGE", "KEPT", 0);
            // An open agent session keeps running the program from before. Windows would look
            // through the whole PC for it, which took two minutes, and then want a restart. So
            // it first gives that file another name. The next update, repair or removal deletes it.
            Add("MoveFile", "Aside", "Program", "cvm.exe", "cvm.before-" + number + ".exe", "HOME", "HOME", 1);
            Table("RemoveFile", 1, "FileKey s72", "Component_ s72", "FileName L255", "DirProperty s72", "InstallMode i2");
            Add("RemoveFile", "Kept", "Window", "*.msi", "KEPT", 2);
            Add("RemoveFile", "KeptFolder", "Window", null, "KEPT", 2);
            Add("RemoveFile", "Aside", "Program", "cvm.before-*.exe", "HOME", 3);

            Table("Icon", 1, "Name s72", "Data v0");
            Add("Icon", "Adapter.ico", new FileInfo(icon));
            Table("Shortcut", 1, "Shortcut s72", "Directory_ s72", "Name l128", "Component_ s72", "Target s72", "Arguments S255", "Description L255", "Hotkey I2", "Icon_ S72", "IconIndex I2", "ShowCmd I2", "WkDir S72");
            Add("Shortcut", "Entry", "ProgramMenuFolder", "VMAGENT|" + Product, "Window", "[#Window]", null, "The VMs that your agents may use", null, "Adapter.ico", 0, 1, "System64Folder");

            // The service starts with Windows, as an account of its own. Without Hyper-V it cannot
            // start. The program switches Hyper-V on, and the restart after that starts the service.
            Table("ServiceInstall", 1, "ServiceInstall s72", "Name s255", "DisplayName L255", "ServiceType i4", "StartType i4", "ErrorControl i4", "LoadOrderGroup S255", "Dependencies S255", "StartName S255", "Password S255", "Arguments S255", "Component_ s72", "Description L255");
            Add("ServiceInstall", "Service", Service, Product, 16, 2, 1, null, "vmms[~][~]", "NT SERVICE\\" + Service, null, "service", "Program", "Lets AI agents use the virtual machines that you chose.");
            Table("ServiceControl", 1, "ServiceControl s72", "Name l255", "Event i2", "Arguments S255", "Wait I2", "Component_ s72");
            // Stop before every change, start afterwards, and delete it with the program. The
            // service refuses to stop while an agent session has reserved a VM.
            Add("ServiceControl", "Turn", Service, 1 + 2 + 32 + 128, null, 1, "Program");

            // Three things that Windows Installer cannot do by itself: the private folder and the
            // rights of the service, the same back, and the tools in Linux. The installed program
            // does them.
            Table("CustomAction", 1, "Action s72", "Type i2", "Source S72", "Target S255", "ExtendedType I4");
            const int installed = 18, later = 1024, system = 2048, back = 256, free = 64, alone = 128;
            Add("CustomAction", "Own", installed + later + system, "Program", "rights own [UserSID]", null);
            Add("CustomAction", "Give", installed + later + system, "Program", "rights give [UserSID]", null);
            Add("CustomAction", "Undo", installed + later + system + back, "Program", "rights undo", null);
            Add("CustomAction", "Take", installed + later + system, "Program", "rights take", null);
            Add("CustomAction", "GiveBack", installed + later + system + back, "Program", "rights give [UserSID]", null);
            Add("CustomAction", "LeaveLinux", installed + later + free, "Window", "--leave-linux [UILevel]", null);
            // A repair gets none, because it runs from the package that is already kept.
            // Windows Installer puts a backslash behind every path that it copies from, and then misses its
            // own package. So it gets a value of ours and keeps its own.
            Add("CustomAction", "Package", 51, "PACKAGE", "[OriginalDatabase]", null);
            Add("CustomAction", "Sources", 51, "SOURCELIST", "[KEPT]", null);
            Add("CustomAction", "Open", installed + free + alone, "Window", "--first", null);
            Add("CustomAction", "OpenLog", 34 + free + alone, "System64Folder", "\"[System64Folder]notepad.exe\" \"[MsiLogFileLocation]\"", null);

            Table("Upgrade", 5, "UpgradeCode s38", "VersionMin S20", "VersionMax S20", "Language S255", "Attributes i4", "Remove S255", "ActionProperty s72");
            Add("Upgrade", Family, null, number, null, 1 + 512, null, "OLDER");
            Add("Upgrade", Family, number, null, null, 2, null, "NEWER");

            Table("AppSearch", 2, "Property s72", "Signature_ s72");
            // It stays empty, because nothing searches for a file. Windows Installer asks for it all the same.
            Table("Signature", 1, "Signature s72", "FileName s255", "MinVersion S20", "MaxVersion S20", "MinSize I4", "MaxSize I4", "MinDate I4", "MaxDate I4", "Languages S255");
            Table("RegLocator", 1, "Signature_ s72", "Root i2", "Key s255", "Name S255", "Type I2");
            Look("BUILD", @"SOFTWARE\Microsoft\Windows NT\CurrentVersion", "CurrentBuildNumber");
            Look("EDITION", @"SOFTWARE\Microsoft\Windows NT\CurrentVersion", "EditionID");
            Look("PROCESSOR", @"SYSTEM\CurrentControlSet\Control\Session Manager\Environment", "PROCESSOR_ARCHITECTURE");
            Look("THERE", @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\[OLDER]", "DisplayVersion");
            Look("HYPERV", @"SYSTEM\CurrentControlSet\Services\vmms", "Start");
            Table("LaunchCondition", 1, "Condition s255", "Description l255");
            Add("LaunchCondition", "Installed OR (BUILD>=22000 AND PROCESSOR=\"AMD64\" AND MsiNTProductType=1)", "This PC cannot be used. The adapter needs a 64-bit PC with Windows 11.");
            Add("LaunchCondition", "Installed OR NOT (EDITION><\"Core\")", "Windows 11 Pro is needed. This PC has Windows 11 Home, which has no Hyper-V. Change it to Windows 11 Pro in Settings, then open this file again.");
            Add("LaunchCondition", "Installed OR NOT NEWER", "A newer version is already installed. This file has the older version [ProductVersion].");

            Pages();

            const string gone = "REMOVE=\"ALL\" AND NOT UPGRADINGPRODUCTCODE", fresh = "NOT Installed AND NOT OLDER", stays = "(Installed OR OLDER) AND NOT (REMOVE=\"ALL\")";
            // 2 and 3 are the ways in which Windows can start Hyper-V.
            const string able = "HYPERV=\"#2\" OR HYPERV=\"#3\"";
            Sequence("InstallUISequence", "Failed", null, -3, "Stopped", "NOT LEFT", -2, "Done", "NOT (DID=\"remove\")", -1, "FindRelatedProducts", null, 25, "AppSearch", null, 50, "LaunchConditions", null, 100, "ValidateProductID", null, 700,
                "Package", "NOT Installed", 790, "CostInitialize", null, 800, "FileCost", null, 900, "CostFinalize", null, 1000, "Install", fresh, 1210, "Update", "NOT Installed AND OLDER", 1220, "There", "Installed AND NOT RESUME AND NOT Preselected", 1230,
                "Progress", null, 1280, "ExecuteAction", null, 1300, "Gone", "DID=\"remove\"", 1310);
            Sequence("InstallExecuteSequence", "FindRelatedProducts", null, 25, "AppSearch", null, 50, "LaunchConditions", null, 100, "ValidateProductID", null, 700, "Package", "NOT Installed", 790, "CostInitialize", null, 800, "FileCost", null, 900, "CostFinalize", null, 1000, "Sources", "NOT Installed", 1010,
                "InstallValidate", null, 1400, "InstallInitialize", null, 1500, "ProcessComponents", null, 1600, "UnpublishFeatures", null, 1800, "StopServices", null, 1900, "LeaveLinux", gone, 1950, "DeleteServices", null, 2000,
                "RemoveShortcuts", null, 3200,
                // The saved passwords go last, because nothing brings them back.
                "GiveBack", gone, 3390, "Take", gone, 3400, "RemoveFiles", null, 3500, "RemoveFolders", null, 3600, "CreateFolders", null, 3700, "MoveFiles", null, 3800, "InstallFiles", null, 4000, "CreateShortcuts", null, 4500,
                "InstallServices", null, 5800, "Undo", fresh, 5840, "Own", fresh, 5850, "Give", stays, 5860, "StartServices", able, 5900, "RegisterUser", null, 6000, "RegisterProduct", null, 6100, "PublishFeatures", null, 6300, "PublishProduct", null, 6400,
                // The new version comes first and the one before goes last, so the service stays registered.
                "InstallExecute", null, 6500, "RemoveExistingProducts", null, 6550, "InstallFinalize", null, 6600);
            Sequence("AdminExecuteSequence", "CostInitialize", null, 800, "FileCost", null, 900, "CostFinalize", null, 1000, "InstallValidate", null, 1400, "InstallInitialize", null, 1500, "InstallAdminPackage", null, 3900, "InstallFiles", null, 4000, "InstallFinalize", null, 6600);

            Table("ActionText", 1, "Action s72", "Description L64", "Template L128");
            foreach (var one in new[] { "InstallValidate", "Looking at this PC", "StopServices", "Stopping the service", "LeaveLinux", "Removing the tools in your Linux", "DeleteServices", "Removing the service", "Take", "Removing the saved connections",
                "RemoveFiles", "Removing the program", "InstallFiles", "Copying the program", "CreateShortcuts", "Creating the Start menu entry", "InstallServices", "Installing the service", "Own", "Giving the service its rights", "Give", "Giving the service its rights", "StartServices", "Starting the service",
                "RemoveExistingProducts", "Removing the version before", "Rollback", "Putting everything back" }.Pairs()) Add("ActionText", one.Key, one.Value, null);
            Table("Error", 1, "Error i2", "Message L0");
            // An antivirus that removed an earlier version keeps its place closed, and Windows
            // then only says "System error 0".
            Add("Error", 1310, "Windows cannot write this file: [3]. If an antivirus removed an earlier version, it can keep this place closed. Restart this PC and open this file again.");
            Add("Error", 1920, "The Windows service could not be started. Try again. If this stays, restart this PC and open this file again.");
            Add("Error", 1921, "An agent uses a test VM now, so the service goes on. Let the test finish. If its session is gone, end its test in the program. Then try again.");
            Add("Error", 1722, "The program could not finish this step. Windows puts everything back as it was. The log says why.");
            Table("UIText", 1, "Key s72", "Text L255");
            foreach (var one in new[] { "bytes", "bytes", "GB", "GB", "KB", "KB", "MB", "MB", "TimeRemaining", "Time left: {[1] minutes }{[2] seconds}" }.Pairs()) Add("UIText", one.Key, one.Value);

            Good(MsiDatabaseCommit(database), "commit");
            MsiCloseHandle(database);
        }

        static void Part(string name, string id, string path, string shown, Version version, int place)
        {
            Add("Component", name, id, "HOME", 256, null, name);
            Add("FeatureComponents", "All", name);
            Add("File", name, name, shown, (int)new FileInfo(path).Length, version.ToString(), "0", 512, place);
        }

        static void Look(string property, string key, string name)
        {
            Add("AppSearch", property, property);
            Add("RegLocator", property, 2, key, name, 2 + 16);
        }

        static IEnumerable<KeyValuePair<string, string>> Pairs(this string[] all)
        {
            for (int i = 0; i < all.Length; i += 2) yield return new KeyValuePair<string, string>(all[i], all[i + 1]);
        }
    }
}
