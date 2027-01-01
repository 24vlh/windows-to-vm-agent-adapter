using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

namespace WindowsToVm
{
    // What a new test VM may be called, where it may lie and which account it may
    // get. The page checks this while the user can still correct it. The step that
    // makes the VM checks it again. An empty answer means that nothing is wrong.
    public static class NewMachine
    {
        public const string Usual = "WORK-VM";
        const long Room = 60L << 30;

        static bool Is(string a, string b) { return String.Equals(a, b, StringComparison.OrdinalIgnoreCase); }

        // One part of a Windows path. The rule is Windows' own, so it is the same
        // wherever this runs.
        static bool Part(string name)
        {
            return name.Length != 0 && !Regex.IsMatch(name, "[<>:\"/\\\\|?*\\p{Cc}]|[. ]$|^ ") &&
                   !Regex.IsMatch(name, @"^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9]|LPT[0-9]) *(\.|$)", RegexOptions.IgnoreCase);
        }

        public static string Name(string name, string[] taken)
        {
            if (name.Length == 0) return "Enter a name for the VM.";
            // Agents name a VM on a command line, and Hyper-V reads [ ] and ` as patterns.
            if (name.Length > 64 || !Part(name) || Regex.IsMatch(name, @"[\[\]`]|^-"))
                return "This name cannot be used. Leave out < > : \" / \\ | ? * [ ] ` and a dash at the start, and use at most 64 characters.";
            foreach (string one in taken) if (Is(one, name)) return "Hyper-V already has a VM with the name " + one + ". Choose another name.";
            return "";
        }

        // The next free name, as WORK-VM, WORK-VM-2, WORK-VM-3.
        public static string Free(string[] taken, string parent)
        {
            for (int number = 1; ; number++)
            {
                string name = number == 1 ? Usual : Usual + "-" + number;
                string own = Path.Combine(parent, name);
                if (Name(name, taken).Length == 0 && !Directory.Exists(own) && !File.Exists(own)) return name;
            }
        }

        // Where new VMs lie, unless the user chooses another folder.
        public static string Home(string profile) { return profile.Length == 0 ? "" : Path.Combine(Path.Combine(profile, "Documents"), "Hyper-V-Machines"); }

        // The VM gets a folder with its name. A user who names that folder already means
        // the same place.
        public static string Parent(string parent, string name)
        {
            string text = parent.Length > 3 ? parent.TrimEnd('\\', '/') : parent;
            int cut = text.LastIndexOfAny(new[] { '\\', '/' });
            return cut > 2 && Is(text.Substring(cut + 1), name) ? text.Substring(0, cut) : text;
        }

        // The folder that will hold the folder of the VM.
        public static string Folder(string parent, string name)
        {
            if (!Regex.IsMatch(parent, @"\A[A-Za-z]:\\")) return "Enter the full folder on a drive of this PC, for example D:\\Virtual Machines.";
            foreach (string part in parent.Substring(3).TrimEnd('\\').Split('\\'))
                if (!Part(part) && parent.Length > 3) return "This folder cannot be used: " + parent;
            // Hyper-V adds folders and long file names of its own below this one.
            if (parent.Length + name.Length > 150) return "This folder has too long a path. Choose a shorter one.";
            var drive = new DriveInfo(parent.Substring(0, 3));
            if (!drive.IsReady || drive.DriveType != DriveType.Fixed) return "Choose a folder on a drive that is built into this PC.";
            if (drive.DriveFormat != "NTFS" && drive.DriveFormat != "ReFS") return "Drive " + drive.Name + " is formatted as " + drive.DriveFormat + ". Hyper-V needs NTFS or ReFS.";
            if (Left(drive) < Room) return "Drive " + drive.Name + " has " + Space(drive) + " free. The VM needs 60 GB.";
            if (File.Exists(parent)) return "This is a file and not a folder: " + parent;
            string own = Path.Combine(parent, name);
            if (Directory.Exists(own) || File.Exists(own)) return "This folder exists already: " + own + ". Choose another name.";
            return "";
        }

        // What is free on a drive now.
        static Func<DriveInfo, long> Left = delegate(DriveInfo drive) { return drive.AvailableFreeSpace; };
        static string Space(DriveInfo drive) { return (Left(drive) >> 30) + " GB"; }

        // Where the VM will lie, as a line for the page.
        public static string Place(string parent, string name)
        {
            try { return "It goes to " + Path.Combine(Parent(parent, name), name) + ". " + Space(new DriveInfo(parent.Substring(0, 3))) + " are free there."; }
            catch (ArgumentException) { return ""; }
            catch (IOException) { return ""; }
            catch (UnauthorizedAccessException) { return ""; }
        }

        public static string Account(string name)
        {
            return Regex.IsMatch(name, @"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,19}\z") ? "" : "Enter the name of the Windows account in the test VM.";
        }

        // An account that this program makes. Windows keeps these names for itself.
        static readonly string[] Kept = { "Administrator", "Guest", "DefaultAccount", "WDAGUtilityAccount", "SYSTEM", "NETWORK", "SERVICE", "Users", "Administrators", "None", "Default", "Public", "defaultuser0" };
        public static string NewAccount(string name)
        {
            foreach (string own in Kept) if (Is(own, name)) return "Windows uses the name " + own + " itself. Choose another one.";
            // Its profile is a folder with this name.
            if (Regex.IsMatch(name, @"\A[A-Za-z0-9_.-]*[A-Za-z0-9_-]\z") && !Part(name)) return "Windows uses the name " + name + " itself. Choose another one.";
            return Regex.IsMatch(name, @"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,19}\z") && !name.EndsWith(".") ? "" : "Name the Windows account with up to 20 letters, digits, dots, dashes and underscores. It starts with a letter or a digit and does not end with a dot.";
        }

        // The checkpoint that the adapter makes.
        public static string Checkpoint(string name)
        {
            return name.Trim().Length == 0 ? "Enter a name for the checkpoint." : name.Length > 100 || Regex.IsMatch(name, @"\p{C}") ? "Name the checkpoint with up to 100 characters." : "";
        }

        // The password of that account. Windows signs in by itself with up to 127 characters.
        public static string Secret(int length)
        {
            return length == 0 ? "Enter a password. It cannot be empty." : length > 127 ? "Enter a password with up to 127 characters." : "";
        }

        // The memory of a new VM in GB: the least that it keeps, what it has when it
        // starts, and the most that it can get. Every slider has these steps.
        public static readonly int[] Steps = { 2, 4, 6, 8, 10 };
        // Windows 11 asks for this much. Only the least can be lower, once it runs.
        public const int LeastStart = 4;
        public const int Least = 2, Start = 4, Most = 8;

        public static string Memory(int least, int start, int most)
        {
            foreach (int one in new[] { least, start, most }) if (Array.IndexOf(Steps, one) < 0) return "Choose 2, 4, 6, 8 or 10 GB of memory.";
            if (start < LeastStart) return "Windows 11 needs " + LeastStart + " GB of memory at the start.";
            return least <= start && start <= most ? "" : "The memory at the start lies between the least and the most.";
        }

        // The processor cores of a new VM. Windows 11 needs two, and Hyper-V gives a VM
        // no more than this PC has.
        public const int LeastCores = 2;
        const int UsualCores = 4;

        public static int Cores(int present) { return Math.Max(LeastCores, Math.Min(UsualCores, present)); }

        public static string Processors(int chosen, int present)
        {
            return chosen >= LeastCores && chosen <= present ? "" : "Choose from " + LeastCores + " to " + present + " processor cores.";
        }

        // Windows on this PC needs some memory for itself while the VM starts. The text
        // never names more than is there.
        public static string Gigabytes(long bytes) { return (Math.Floor(bytes / 107374182.4) / 10).ToString("0.#", CultureInfo.InvariantCulture) + " GB"; }
        [StructLayout(LayoutKind.Sequential)]
        struct Status { public uint Size, Load; public ulong Total, Free, PageTotal, PageFree, AddressTotal, AddressFree, Extended; }
        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        static extern bool GlobalMemoryStatusEx(ref Status status);

        // The memory that is free on this PC now.
        public static long Spare()
        {
            var now = new Status { Size = (uint)Marshal.SizeOf(typeof(Status)) };
            if (!GlobalMemoryStatusEx(ref now)) throw new System.ComponentModel.Win32Exception();
            return (long)now.Free;
        }

        public static string Fits(long free, int start)
        {
            return free >= (long)(start + 1) << 30 ? "" : "This PC has " + Gigabytes(free) + " of free memory, and the new VM needs " + (start + 1) +
                                                          " GB to start. Choose less memory at the start, shut down another VM or close programs.";
        }

        // The name that Windows in the VM suggests for itself: that of the VM as far as the
        // rules for a computer allow it. It must not be the name of the account, because
        // Windows then finds the computer in its place and does not make the account an
        // administrator.
        public static string Computer(string name, string account)
        {
            string text = Regex.Replace(name, "[^A-Za-z0-9]+", "-").Trim('-');
            if (text.Length > 15) text = text.Substring(0, 15).Trim('-');
            foreach (string one in new[] { text.ToUpperInvariant(), "TEST-VM" }) if (ComputerName(one, account).Length == 0) return one;
            return Usual;
        }

        public static string ComputerName(string name, string account)
        {
            if (!Regex.IsMatch(name, @"\A[A-Za-z0-9]([A-Za-z0-9-]{0,13}[A-Za-z0-9])?\z") || Regex.IsMatch(name, @"\A[0-9]+\z"))
                return "Name the computer with up to 15 letters, digits and dashes. It has at least one letter and no dash at the start or the end.";
            return Is(name, account) ? "The computer and the Windows account need different names. Capital letters make no difference." : "";
        }

        // Where a Windows file is looked for: in the folder that HYPERV_ISO_DIR names, in
        // Downloads and in its folder iso.
        public static string[] Places(string profile, string named)
        {
            var all = new List<string> { named };
            if (profile.Length != 0) { all.Add(Path.Combine(profile, "Downloads")); all.Add(Path.Combine(profile, "Downloads", "iso")); }
            return all.FindAll(delegate(string one) { return !String.IsNullOrEmpty(one); }).ToArray();
        }

        // The files of the first place that has any. Only names and sizes are read, and
        // nothing is opened. A place that cannot be read counts as empty.
        public static string[] Discs(string[] places)
        {
            foreach (string place in places ?? new string[0])
            {
                try
                {
                    var found = new List<string>();
                    foreach (var file in new DirectoryInfo(place).GetFiles("*.iso"))
                        if (file.Length > 3L << 30 && Regex.IsMatch(file.Name, @"^(Win(dows)?[ _-]?11|.*en[-_]gb)", RegexOptions.IgnoreCase)) found.Add(file.FullName);
                    found.Sort(StringComparer.OrdinalIgnoreCase);
                    if (found.Count != 0) return found.ToArray();
                }
                catch (IOException) { } catch (UnauthorizedAccessException) { } catch (ArgumentException) { } catch (NotSupportedException) { }
            }
            return new string[0];
        }

        // The list of editions stands uncompressed in the Windows file. Reading it
        // there takes a moment. The tools of Windows open each edition for it, which
        // took a minute.
        public static string Editions(string file)
        {
            using (var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (var reader = new BinaryReader(stream))
            {
                byte[] head = reader.ReadBytes(208);
                if (head.Length != 208 || Encoding.ASCII.GetString(head, 0, 8) != "MSWIM\0\0\0") return "";
                long size = BitConverter.ToInt64(head, 72) & 0xFFFFFFFFFFFFFF, start = BitConverter.ToInt64(head, 80);
                if (size < 2 || size > 16 << 20 || start < 208 || start > stream.Length - size) return "";
                stream.Position = start;
                return Encoding.Unicode.GetString(reader.ReadBytes((int)size)).TrimStart('\uFEFF').TrimEnd('\0');
            }
        }
    }
}
