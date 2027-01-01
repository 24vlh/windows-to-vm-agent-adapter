using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// Walks through the pages of a setup package as Windows Installer really shows them, on a desktop
// that nobody sees. The copy it opens has lost every step that could install something.
// Walk.exe NAME PACKAGE "CHANGE;CHANGE" "BUTTON;BUTTON" "PAGE | PAGE" presses each button when its page
// is there and writes the pages it met to NAME.txt. It waits for a page and not for a length of time.
static class Walk
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Startup { internal int Size; internal string Reserved, Desktop, Title; internal int X, Y, Wide, High, Columns, Rows, Fill, Flags; internal short Show, More; internal IntPtr Bytes, Input, Output, Error; }
    [StructLayout(LayoutKind.Sequential)]
    struct Started { internal IntPtr Process, Thread; internal int Id, ThreadId; }
    [StructLayout(LayoutKind.Sequential)]
    struct Area { internal int Left, Top, Right, Bottom; }
    delegate bool Each(IntPtr window, IntPtr data);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr mode, int flags, uint rights, IntPtr security);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateProcess(string program, StringBuilder line, IntPtr process, IntPtr thread, bool inherit, int flags, IntPtr environment, string folder, ref Startup startup, out Started started);
    [DllImport("kernel32.dll")] static extern int WaitForSingleObject(IntPtr handle, int time);
    [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr process, int code);
    [DllImport("user32.dll")] static extern bool EnumDesktopWindows(IntPtr desktop, Each each, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr window, Each each, IntPtr data);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Area area);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SendMessageTimeout(IntPtr window, int message, IntPtr size, StringBuilder text, int flags, int time, out IntPtr result);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, int message, IntPtr first, IntPtr second);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiOpenDatabase(string path, IntPtr mode, out IntPtr database);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiDatabaseOpenView(IntPtr database, string query, out IntPtr view);
    [DllImport("msi.dll")] static extern uint MsiViewExecute(IntPtr view, IntPtr record);
    [DllImport("msi.dll")] static extern uint MsiDatabaseCommit(IntPtr database);
    [DllImport("msi.dll")] static extern uint MsiCloseHandle(IntPtr handle);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiGetSummaryInformation(IntPtr database, string path, uint changes, out IntPtr summary);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiSummaryInfoSetProperty(IntPtr summary, uint property, uint kind, int number, IntPtr time, string text);
    [DllImport("msi.dll")] static extern uint MsiSummaryInfoPersist(IntPtr summary);

    static string Kind(IntPtr window) { var text = new StringBuilder(100); GetClassName(window, text, 100); return text.ToString(); }
    static string Text(IntPtr window) { var text = new StringBuilder(1000); IntPtr result; SendMessageTimeout(window, 0x0D, (IntPtr)1000, text, 2, 1000, out result); return text.ToString(); }

    static List<IntPtr> Windows()
    {
        var all = new List<IntPtr>();
        EnumDesktopWindows(IntPtr.Zero, delegate(IntPtr window, IntPtr data)
        {
            // #32770 with OK is a plain message of Windows. It comes when a page itself is broken.
            // Without OK it only says that Windows prepares.
            if (IsWindowVisible(window) && (Kind(window).StartsWith("MsiDialog") || Kind(window) == "#32770" && Has(window, "OK"))) all.Add(window);
            return true;
        }, IntPtr.Zero);
        return all;
    }

    static bool Has(IntPtr window, string label)
    {
        bool has = false;
        EnumChildWindows(window, delegate(IntPtr part, IntPtr data) { has |= Text(part) == label; return !has; }, IntPtr.Zero);
        return has;
    }

    // The heading is the highest text on a page.
    static string Heading(IntPtr window)
    {
        string heading = ""; int top = Int32.MaxValue;
        EnumChildWindows(window, delegate(IntPtr part, IntPtr data)
        {
            Area area; string text = Text(part);
            if (IsWindowVisible(part) && Kind(part).IndexOf("Static", StringComparison.OrdinalIgnoreCase) >= 0 && text.Trim() != "" && GetWindowRect(part, out area) && area.Top < top) { top = area.Top; heading = text; }
            return true;
        }, IntPtr.Zero);
        return heading;
    }

    static string Pages()
    {
        var all = new List<string>();
        foreach (IntPtr window in Windows()) { string heading = Heading(window); if (heading != "") all.Add(heading); }
        all.Sort(StringComparer.Ordinal);
        return String.Join(" + ", all.ToArray());
    }

    static bool Press(string label)
    {
        bool done = false;
        foreach (IntPtr window in Windows()) EnumChildWindows(window, delegate(IntPtr part, IntPtr data)
        {
            if (!done && IsWindowVisible(part) && Text(part) == label) done = PostMessage(part, 0xF5, IntPtr.Zero, IntPtr.Zero);
            return true;
        }, IntPtr.Zero);
        return done;
    }

    // When the expected page does not come, the answer is what stands there instead.
    static string Wait(string expected, IntPtr process)
    {
        string now = "";
        for (int i = 0; i < 600; i++)
        {
            if (WaitForSingleObject(process, 100) == 0) return "closed";
            now = Pages();
            if (now == expected) break;
        }
        return now == "" ? "nothing" : now;
    }

    static Started Start(string line, string desktop)
    {
        var startup = new Startup { Desktop = desktop }; startup.Size = Marshal.SizeOf(startup);
        Started started;
        if (!CreateProcess(null, new StringBuilder(line), IntPtr.Zero, IntPtr.Zero, false, 0x08000000, IntPtr.Zero, null, ref startup, out started)) throw new InvalidOperationException("Windows did not start it: " + Marshal.GetLastWin32Error());
        return started;
    }

    static string Go(string name, string package, string changes, string buttons, string pages)
    {
        string copy = Path.Combine(Path.GetDirectoryName(typeof(Walk).Assembly.Location), name + ".msi");
        File.Copy(package, copy, true);
        IntPtr database, view;
        if (MsiOpenDatabase(copy, (IntPtr)1, out database) != 0) return "The package does not open";
        // Without these Windows has nothing to install, and no button starts a program.
        // Windows knows a package by this number and a product by the other. With the same ones it
        // would take the version that is installed on this PC.
        IntPtr summary;
        if (MsiGetSummaryInformation(database, null, 1, out summary) != 0 || MsiSummaryInfoSetProperty(summary, 9, 30, 0, IntPtr.Zero, Guid.NewGuid().ToString("B").ToUpperInvariant()) != 0 || MsiSummaryInfoPersist(summary) != 0) return "The package keeps its number";
        MsiCloseHandle(summary);
        var queries = new List<string> { "UPDATE Property SET Value='" + Guid.NewGuid().ToString("B").ToUpperInvariant() + "' WHERE Property='ProductCode'", "DELETE FROM Upgrade", "DELETE FROM InstallExecuteSequence", "DELETE FROM InstallUISequence WHERE Action='ExecuteAction'", "DELETE FROM ControlEvent WHERE Event='DoAction'" };
        queries.AddRange(changes.Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries));
        foreach (string query in queries)
        {
            uint result = MsiDatabaseOpenView(database, query.Trim(), out view);
            if (result == 0) { result = MsiViewExecute(view, IntPtr.Zero); MsiCloseHandle(view); }
            if (result != 0) return "Windows refused (" + result + "): " + query;
        }
        MsiDatabaseCommit(database); MsiCloseHandle(database);

        Started setup = Start("\"" + Path.Combine(Environment.SystemDirectory, "msiexec.exe") + "\" /i \"" + copy + "\" /l*v! \"" + copy + ".log\"", null);
        string[] labels = buttons.Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries), expected = pages.Split(new[] { " | " }, StringSplitOptions.None);
        string way = "";
        for (int i = 0; i < expected.Length; i++)
        {
            if (i > 0 && !Press(labels[i - 1])) { way += " | no button " + labels[i - 1]; break; }
            string at = Wait(expected[i], setup.Process);
            way += (i > 0 ? " | " : "") + at;
            if (at != expected[i]) break;
        }
        if (WaitForSingleObject(setup.Process, 0) != 0) { TerminateProcess(setup.Process, 1); WaitForSingleObject(setup.Process, 5000); }
        return way;
    }

    static int Main(string[] words)
    {
        string self = typeof(Walk).Assembly.Location;
        if (words.Length == 6)
        {
            string way; try { way = Go(words[1], words[2], words[3], words[4], words[5]); } catch (Exception problem) { way = problem.Message; }
            File.WriteAllText(Path.Combine(Path.GetDirectoryName(self), words[1] + ".txt"), way);
            return 0;
        }
        // Programs on different desktops cannot talk to each other, so this one starts itself over there.
        string desktop = "walk-" + Guid.NewGuid().ToString("N");
        if (CreateDesktop(desktop, IntPtr.Zero, IntPtr.Zero, 0, 0x10000000, IntPtr.Zero) == IntPtr.Zero) return 2;
        Started other = Start("\"" + self + "\" there \"" + String.Join("\" \"", words) + "\"", desktop);
        if (WaitForSingleObject(other.Process, 250000) == 0) return 0;
        TerminateProcess(other.Process, 1);
        return 3;
    }
}
