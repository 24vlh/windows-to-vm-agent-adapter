using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using UIA = Interop.UIAutomationClient;

namespace WindowsToVmGuest
{
    internal sealed class Win
    {
        internal IntPtr Handle;
        internal string Title = "", App = "";
        internal int Process;
        internal Rectangle Box;
        // Menus, open lists and tooltips. They belong to a normal window.
        internal bool Popup;

        internal string Label { get { return Title.Length != 0 ? Title : "(no title)"; } }
    }

    internal sealed class Item
    {
        internal int Number, Type;
        internal string Name = "", Id = "", Value, State = "";
        // The whole text of a field that can be read. A password cannot.
        internal string Content;
        internal Rectangle Box;
        internal bool Enabled, Hidden, Focused, Frame, Secret;
        // The app can correct a word here while the next one is typed.
        internal bool Corrects;

        internal string Kind
        {
            get { return Type >= 50000 && Type < 50000 + Screen.Kinds.Length ? Screen.Kinds[Type - 50000] : "control"; }
        }
        internal Point Middle { get { return new Point(Box.X + Box.Width / 2, Box.Y + Box.Height / 2); } }
    }

    internal static class Screen
    {
        internal static readonly string[] Kinds = { "button", "calendar", "check box", "combo box", "field", "link", "image",
            "list item", "list", "menu", "menu bar", "menu item", "progress bar", "radio button", "scroll bar", "slider", "spinner",
            "status bar", "tab list", "tab", "text", "toolbar", "tooltip", "tree", "tree item", "custom", "group", "thumb", "grid",
            "row", "document", "split button", "window", "pane", "header", "header item", "table", "title bar", "separator", "zoom", "app bar" };
        // Shown even without a name, because a person can use them.
        static readonly HashSet<int> Usable = new HashSet<int> { 50000, 50002, 50003, 50004, 50005, 50007, 50011, 50013, 50015, 50016,
            50019, 50024, 50029, 50030, 50031 };
        static readonly HashSet<int> Decoration = new HashSet<int> { 50014, 50027, 50037, 50038 };

        static UIA.IUIAutomation automation;
        static UIA.IUIAutomationCacheRequest fields, live;
        static readonly Dictionary<IntPtr, List<Item>> seen = new Dictionary<IntPtr, List<Item>>();
        static readonly Dictionary<IntPtr, Point> origins = new Dictionary<IntPtr, Point>();

        // The desktop must be the signed-in, unlocked console.
        internal static void Ready()
        {
            uint session = Native.WTSGetActiveConsoleSessionId();
            IntPtr data;
            int size;
            bool open = false;
            if (session == (uint)Process.GetCurrentProcess().SessionId &&
                Native.WTSQuerySessionInformation(IntPtr.Zero, session, 25, out data, out size))
            {
                // WTSINFOEX level 1: connection state, then lock flags.
                try { open = size >= 20 && Marshal.ReadInt32(data, 12) == 0 && Marshal.ReadInt32(data, 16) == 1; }
                finally { Native.WTSFreeMemory(data); }
            }
            if (!open) throw new Refusal("locked", "The Windows desktop in the test VM is locked. Restart the test VM.");
            if (Asks()) throw new Refusal("permission_question", "Windows is asking for administrator permission in the test VM. No tool can answer Yes. To answer No, use key with Escape. If the app needs this permission, then start it again with run and administrator set to true.");
        }

        // Windows shows its permission question on a protected screen.
        internal static bool Asks()
        {
            bool asks = false;
            foreach (var prompt in Process.GetProcessesByName("consent")) using (prompt) asks = true;
            return asks;
        }

        // Ends the question with the result that No gives: cancelled by the user.
        internal static void Deny()
        {
            var watch = Stopwatch.StartNew();
            while (Asks())
            {
                if (watch.ElapsedMilliseconds > 15000) throw new Refusal("permission_question", "The permission question of Windows did not close. Use end, then begin.");
                Process.EnterDebugMode();
                foreach (var prompt in Process.GetProcessesByName("consent"))
                    using (prompt)
                    {
                        IntPtr handle = Native.OpenProcess(1, false, prompt.Id);
                        if (handle == IntPtr.Zero) continue;
                        Native.TerminateProcess(handle, 1223);
                        Native.CloseHandle(handle);
                    }
                Thread.Sleep(300);
            }
        }

        internal static List<Win> Windows()
        {
            var all = new List<Win>();
            var names = new Dictionary<int, string>();
            int self = Process.GetCurrentProcess().Id;
            Native.EnumWindows(delegate(IntPtr h, IntPtr unused)
            {
                int cloaked, process;
                if (!Native.IsWindowVisible(h) || (Native.DwmCloaked(h, 14, out cloaked, 4) == 0 && cloaked != 0)) return true;
                var kind = new StringBuilder(128);
                Native.GetClassName(h, kind, kind.Capacity);
                string type = kind.ToString();
                if (type == "Progman" || type == "WorkerW" || type == "Shell_TrayWnd" || type == "Shell_SecondaryTrayWnd") return true;
                Native.GetWindowThreadProcessId(h, out process);
                var box = Bounds(h);
                if (process == self || box.Width <= 0 || box.Height <= 0) return true;
                string name;
                if (!names.TryGetValue(process, out name))
                {
                    try { using (var p = Process.GetProcessById(process)) name = p.ProcessName; }
                    catch (Exception) { return true; }
                    names[process] = name;
                }
                var title = new StringBuilder(512);
                Native.GetWindowText(h, title, title.Capacity);
                long style = Native.GetWindowLongPtr(h, -16).ToInt64();
                bool caption = (style & 0xC00000) == 0xC00000;
                all.Add(new Win { Handle = h, Title = title.ToString().Trim(), App = name, Process = process, Box = box,
                                  Popup = !caption && title.Length == 0 && !Native.IsIconic(h) });
                return true;
            }, IntPtr.Zero);
            return all;
        }

        internal static Rectangle Bounds(IntPtr h)
        {
            Native.RECT r;
            if (Native.DwmBounds(h, 9, out r, 16) != 0) Native.GetWindowRect(h, out r);
            return Rectangle.FromLTRB(r.L, r.T, r.R, r.B);
        }

        internal static string Names(List<Win> all)
        {
            var text = new List<string>();
            foreach (var w in all) if (!w.Popup) text.Add("\"" + w.Label + "\" (#" + w.Handle.ToInt64() + ", " + w.App + ")");
            return text.Count == 0 ? "No window is open." : "Open windows: " + String.Join(", ", text) + ".";
        }

        // An exact title wins. A part of the title is enough when it fits only
        // one window. Without a name this is the window in front.
        internal static Win Pick(string wanted, bool required = true)
        {
            var all = Windows();
            if (wanted.Length == 0)
            {
                IntPtr front = Native.GetForegroundWindow();
                var w = all.Find(delegate(Win x) { return x.Handle == front; });
                if (w != null && w.Popup)
                {
                    IntPtr owner = Native.GetAncestor(front, 3);
                    w = all.Find(delegate(Win x) { return x.Handle == owner && !x.Popup; });
                }
                if (w == null && required) throw new Refusal("no_window", "No app window is in front. Name a window. " + Names(all));
                return w;
            }
            long id;
            List<Win> hits;
            if (wanted[0] == '#' && Int64.TryParse(wanted.Substring(1), out id))
                hits = all.FindAll(delegate(Win x) { return x.Handle.ToInt64() == id; });
            else
            {
                hits = all.FindAll(delegate(Win x) { return !x.Popup && x.Title == wanted; });
                if (hits.Count == 0)
                    hits = all.FindAll(delegate(Win x) { return !x.Popup && x.Title.IndexOf(wanted, StringComparison.OrdinalIgnoreCase) >= 0; });
            }
            if (hits.Count == 1) return hits[0];
            if (hits.Count == 0)
            {
                if (!required) return null;
                throw new Refusal("window_missing", "No window named \"" + wanted + "\" is open. " + Names(all));
            }
            throw new Refusal("window_ambiguous", "More than one window fits \"" + wanted + "\". Use its number, such as #123. " + Names(hits));
        }

        internal static List<Win> Popups(Win w, List<Win> all)
        {
            return all.FindAll(delegate(Win x)
            {
                if (!x.Popup || x.Process != w.Process) return false;
                IntPtr owner = Native.GetAncestor(x.Handle, 3);
                if (owner == w.Handle) return true;
                if (owner != x.Handle) return false;
                // A menu without an owner belongs to its app's front window.
                var first = all.Find(delegate(Win y) { return !y.Popup && y.Process == w.Process; });
                return first != null && first.Handle == w.Handle;
            });
        }

        // Windows can refuse the first request for focus. Try again for up to
        // three seconds, and say what is in the way when it does not work.
        internal static void Front(Win w)
        {
            if (Native.GetForegroundWindow() == w.Handle) return;
            if (!Native.IsWindowEnabled(w.Handle))
            {
                IntPtr child = Native.GetWindow(w.Handle, 6);
                var other = Windows().Find(delegate(Win x) { return x.Handle == child; });
                throw new Refusal("window_blocked", "\"" + w.Label + "\" waits for another window" +
                    (other != null && child != w.Handle ? ": \"" + other.Label + "\" (#" + child.ToInt64() + ")" : "") + ". Use that window first.");
            }
            if (Native.IsIconic(w.Handle)) Native.ShowWindow(w.Handle, 9);
            var watch = Stopwatch.StartNew();
            while (watch.ElapsedMilliseconds < 3000)
            {
                if (watch.ElapsedMilliseconds < 300) Native.SetForegroundWindow(w.Handle);
                else
                {
                    int unused;
                    uint me = Native.GetCurrentThreadId();
                    uint other = Native.GetWindowThreadProcessId(Native.GetForegroundWindow(), out unused);
                    Native.AttachThreadInput(me, other, true);
                    try { Native.BringWindowToTop(w.Handle); Native.SetForegroundWindow(w.Handle); }
                    finally { Native.AttachThreadInput(me, other, false); }
                }
                for (int i = 0; i < 5; i++)
                {
                    if (Native.GetForegroundWindow() == w.Handle) { Native.DwmFlush(); Native.DwmFlush(); return; }
                    Thread.Sleep(10);
                }
            }
            throw new Refusal("focus_refused", "Windows did not bring \"" + w.Label + "\" to the front. " + Names(Windows()));
        }

        static void Prepare()
        {
            if (automation != null) return;
            var made = (UIA.IUIAutomation)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("e22ad333-b25f-460c-83d0-0581107395c9")));
            var limits = made as UIA.IUIAutomation2;
            // An app that does not answer must not hold up the whole test.
            if (limits != null) { limits.ConnectionTimeout = 3000; limits.TransactionTimeout = 5000; }
            fields = Fields(made, UIA.AutomationElementMode.AutomationElementMode_None);
            live = Fields(made, UIA.AutomationElementMode.AutomationElementMode_Full);
            foreach (int id in new[] { 30012, 30024 }) live.AddProperty(id);
            automation = made;
        }

        static UIA.IUIAutomationCacheRequest Fields(UIA.IUIAutomation from, UIA.AutomationElementMode mode)
        {
            var request = from.CreateCacheRequest();
            foreach (int id in new[] { 30001, 30003, 30005, 30008, 30010, 30011, 30019, 30022, 30045, 30070, 30079, 30086 }) request.AddProperty(id);
            request.AutomationElementMode = mode;
            return request;
        }

        static Item Describe(UIA.IUIAutomationElement e)
        {
            var b = e.CachedBoundingRectangle;
            var item = new Item { Type = e.CachedControlType, Name = (e.CachedName ?? "").Trim(), Id = e.CachedAutomationId ?? "",
                Box = Rectangle.FromLTRB(b.left, b.top, Math.Max(b.left, b.right), Math.Max(b.top, b.bottom)),
                Enabled = e.CachedIsEnabled != 0, Hidden = e.CachedIsOffscreen != 0, Focused = e.CachedHasKeyboardFocus != 0 };
            var value = e.GetCachedPropertyValueEx(30045, 1) as string;
            if (value != null) value = Input.Lines(value);
            // Many apps report an empty password field in any case.
            item.Secret = e.CachedIsPassword != 0;
            if (value != null && item.Secret) value = value.Length == 0 ? "(hidden or empty)" : "(hidden)";
            else item.Content = value;
            if (value != null && value != item.Name) item.Value = value;
            object toggle = e.GetCachedPropertyValueEx(30086, 1), chosen = e.GetCachedPropertyValueEx(30079, 1), open = e.GetCachedPropertyValueEx(30070, 1);
            if (toggle is int) item.State = (int)toggle == 0 ? "off" : (int)toggle == 1 ? "on" : "partly on";
            else if (chosen is bool && (bool)chosen) item.State = "selected";
            else if (open is int && (int)open < 2) item.State = (int)open == 0 ? "closed" : "open";
            return item;
        }

        // Reads the window and its open menus in one request each.
        internal static List<Item> Look(Win w, List<Win> popups)
        {
            Prepare();
            var list = new List<Item>();
            // A window can hold thousands of controls, so nothing here compares each with each.
            var met = new HashSet<string>();
            var roots = new List<IntPtr> { w.Handle };
            foreach (var p in popups) roots.Add(p.Handle);
            foreach (var root in roots)
            {
                var hits = automation.ElementFromHandle(root).FindAllBuildCache(UIA.TreeScope.TreeScope_Descendants, automation.ControlViewCondition, fields);
                var bar = Rectangle.Empty;
                for (int i = 0; i < hits.Length && list.Count < 3000; i++)
                {
                    var item = Describe(hits.GetElement(i));
                    if (item.Type == 50037) bar = item.Box;
                    item.Frame = !bar.IsEmpty && item.Type == 50000 && bar.Contains(item.Box);
                    if (!item.Hidden && (item.Box.Width <= 0 || item.Box.Height <= 0)) item.Hidden = true;
                    if (met.Add(item.Type + "|" + item.Box + "|" + item.Id.Length + "|" + item.Id + item.Name)) list.Add(item);
                }
            }
            var named = new Dictionary<string, List<Item>>();
            foreach (var item in list)
            {
                if (item.Type == 50020 || item.Hidden) continue;
                List<Item> same;
                if (!named.TryGetValue(item.Name, out same)) named[item.Name] = same = new List<Item>();
                same.Add(item);
            }
            int number = 0;
            foreach (var item in list) if (Shown(item, named)) item.Number = ++number;
            seen[w.Handle] = list;
            return list;
        }

        static bool Shown(Item item, Dictionary<string, List<Item>> named)
        {
            if (item.Hidden || item.Frame || Decoration.Contains(item.Type)) return false;
            if (item.Name.Length == 0 && String.IsNullOrEmpty(item.Value) && !Usable.Contains(item.Type)) return false;
            // A button already shows its own label.
            List<Item> same;
            return item.Type != 50020 || !named.TryGetValue(item.Name, out same) || !same.Exists(delegate(Item x) { return x.Box.Contains(item.Box); });
        }

        internal static List<Item> Known(Win w)
        {
            List<Item> list;
            return seen.TryGetValue(w.Handle, out list) ? list : null;
        }

        internal static Point Origin(Win w)
        {
            Point p;
            return origins.TryGetValue(w.Handle, out p) ? p : w.Box.Location;
        }

        // Another window or panel can cover a control. Ask Windows what a real
        // click at this point would reach.
        internal static string Covering(Win w, Item item, List<Win> popups)
        {
            var p = item.Middle;
            IntPtr hit = Native.GetAncestor(Native.WindowFromPoint(new Native.POINT { X = p.X, Y = p.Y }), 2);
            if (hit != w.Handle && !popups.Exists(delegate(Win x) { return x.Handle == hit; }))
            {
                var other = Windows().Find(delegate(Win x) { return x.Handle == hit; });
                return other == null ? "another window" : "the window \"" + other.Label + "\"";
            }
            var e = automation.ElementFromPointBuildCache(new UIA.tagPOINT { x = p.X, y = p.Y }, live);
            string first = null;
            for (int i = 0; i < 12 && e != null; i++)
            {
                var found = Describe(e);
                if (found.Type == item.Type && found.Name == item.Name && found.Box.IntersectsWith(item.Box)) return null;
                if (first == null) first = found.Kind + (found.Name.Length != 0 ? " \"" + found.Name + "\"" : "");
                e = automation.ControlViewWalker.GetParentElementBuildCache(e, live);
            }
            return first ?? "something else";
        }

        // Asks the app to scroll a control into view, when it can.
        internal static bool Reveal(Win w, Item item)
        {
            Prepare();
            var condition = automation.CreateAndCondition(automation.CreatePropertyCondition(30005, item.Name), automation.CreatePropertyCondition(30003, item.Type));
            var e = automation.ElementFromHandle(w.Handle).FindFirst(UIA.TreeScope.TreeScope_Descendants, condition);
            if (e == null) return false;
            var scroll = e.GetCurrentPattern(10017) as UIA.IUIAutomationScrollItemPattern;
            if (scroll == null) return false;
            scroll.ScrollIntoView();
            Thread.Sleep(60);
            return true;
        }

        internal static Item Focus()
        {
            Prepare();
            try
            {
                var e = automation.GetFocusedElementBuildCache(live);
                if (e == null) return null;
                var item = Describe(e);
                item.Corrects = item.Content != null && (e.CachedFrameworkId == "XAML" || (e.CachedClassName ?? "").StartsWith("RichEditD2D"));
                return item;
            }
            catch (COMException) { return null; }
        }

        static Rectangle Whole { get { return new Rectangle(Native.GetSystemMetrics(76), Native.GetSystemMetrics(77), Native.GetSystemMetrics(78), Native.GetSystemMetrics(79)); } }

        static byte[] Picture(Rectangle r)
        {
            using (var image = new Bitmap(r.Width, r.Height, PixelFormat.Format24bppRgb))
            {
                using (var g = Graphics.FromImage(image)) g.CopyFromScreen(r.Location, Point.Empty, r.Size);
                using (var memory = new MemoryStream())
                {
                    image.Save(memory, ImageFormat.Png);
                    return memory.ToArray();
                }
            }
        }

        // The whole screen as a file of this run.
        internal static void Save(string folder, string name)
        {
            if (name != Path.GetFileName(name) || !name.EndsWith(".png", StringComparison.OrdinalIgnoreCase)) throw new Refusal("invalid_request", "Give the picture a plain name that ends in .png.");
            string path = Path.Combine(folder, name);
            if (File.Exists(path)) throw new Refusal("guest_file_exists", name + " is already in the test VM for this run. Choose a new name.");
            byte[] picture = Picture(Whole);
            using (var file = new FileStream(path, FileMode.CreateNew)) file.Write(picture, 0, picture.Length);
        }

        // A category only. A window title can contain private test data.
        internal static string InFront()
        {
            int id;
            IntPtr window = Native.GetForegroundWindow();
            if (window == IntPtr.Zero || Native.GetWindowThreadProcessId(window, out id) == 0) return "none";
            string name;
            // The window can close during the look.
            try { using (var process = Process.GetProcessById(id)) name = process.ProcessName.ToLowerInvariant(); }
            catch (ArgumentException) { return "none"; }
            catch (InvalidOperationException) { return "none"; }
            if (name == "explorer") return "explorer";
            return Array.IndexOf(new[] { "useroobebroker", "cloudexperiencehostbroker", "getstarted", "oobenetworkconnectionflow" }, name) >= 0 ? "setup" : "other";
        }

        static Dictionary<string, object> Show(Item item, Point origin)
        {
            var one = new Dictionary<string, object> { { "n", item.Number }, { "kind", item.Kind }, { "name", Short(item.Name) },
                { "x", item.Box.X - origin.X }, { "y", item.Box.Y - origin.Y }, { "w", item.Box.Width }, { "h", item.Box.Height } };
            if (item.Value != null) one["value"] = Short(item.Value);
            if (item.State.Length != 0) one["state"] = item.State;
            if (item.Name.Length == 0 && item.Id.Length != 0) one["id"] = item.Id;
            if (!item.Enabled) one["disabled"] = true;
            if (item.Focused) one["focus"] = true;
            return one;
        }

        static string Short(string text) { return text.Length <= 200 ? text : text.Substring(0, 200) + "…"; }

        internal static byte[] See(Ask q, Dictionary<string, object> a)
        {
            bool screen = q.Flag("screen");
            string wanted = q.Text("window");
            Win w = screen ? null : Pick(wanted, wanted.Length != 0);
            var all = Windows();
            Describe(all, a);
            if (w == null)
            {
                a["width"] = Whole.Width;
                a["height"] = Whole.Height;
                return Picture(Whole);
            }
            if (wanted.Length != 0) { Front(w); w.Box = Bounds(w.Handle); all = Windows(); }
            var popups = Popups(w, all);
            var area = w.Box;
            foreach (var p in popups) area = Rectangle.Union(area, p.Box);
            area = Rectangle.Intersect(area, Whole);
            if (area.IsEmpty) throw new Refusal("window_outside", "\"" + w.Label + "\" is outside the screen. Use window with x and y to move it.");
            origins[w.Handle] = area.Location;
            a["window"] = w.Label;
            a["id"] = "#" + w.Handle.ToInt64();
            a["width"] = area.Width;
            a["height"] = area.Height;
            // Take the picture first. Reading the controls can take longer.
            byte[] picture = Picture(area);
            if (q.Flag("pictureOnly")) return picture;
            var shown = new List<object>();
            int hidden = 0, more = 0;
            try
            {
                foreach (var item in Look(w, popups))
                {
                    if (item.Number != 0) { if (shown.Count < 300) shown.Add(Show(item, area.Location)); else more++; }
                    else if (item.Hidden && item.Name.Length != 0 && Usable.Contains(item.Type)) hidden++;
                }
            }
            catch (COMException) { a["unread"] = "The app did not answer when its controls were read. The picture is correct. Click by x and y."; }
            a["controls"] = shown;
            if (hidden != 0) a["outOfView"] = hidden;
            if (more != 0) a["more"] = more;
            return picture;
        }

        internal static void Describe(List<Win> all, Dictionary<string, object> a)
        {
            IntPtr front = Native.GetForegroundWindow();
            var list = new List<object>();
            foreach (var w in all)
            {
                if (w.Popup) continue;
                var one = new Dictionary<string, object> { { "id", "#" + w.Handle.ToInt64() }, { "title", w.Label }, { "app", w.App },
                    { "x", w.Box.X }, { "y", w.Box.Y }, { "w", w.Box.Width }, { "h", w.Box.Height } };
                if (w.Handle == front) one["front"] = true;
                if (Native.IsIconic(w.Handle)) one["minimized"] = true;
                list.Add(one);
            }
            a["windows"] = list;
        }

        internal static void Arrange(Ask q, Dictionary<string, object> a)
        {
            string action = q.Text("action");
            if (action.Length != 0 && action != "list")
            {
                var w = Pick(q.Text("window"));
                switch (action)
                {
                    case "front": Front(w); break;
                    case "minimize": Native.ShowWindow(w.Handle, 6); break;
                    case "maximize": Front(w); Native.ShowWindow(w.Handle, 3); break;
                    case "restore": Native.ShowWindow(w.Handle, 9); break;
                    case "close": Native.PostMessage(w.Handle, 0x10, IntPtr.Zero, IntPtr.Zero); break;
                    case "place":
                        Front(w);
                        if (Native.IsZoomed(w.Handle)) Native.ShowWindow(w.Handle, 9);
                        // The visible frame is smaller than the window that Windows
                        // moves. Use the visible size, as in a picture.
                        Native.RECT full;
                        Native.GetWindowRect(w.Handle, out full);
                        var now = Bounds(w.Handle);
                        int x = q.Number("x", now.X, -10000, 10000), y = q.Number("y", now.Y, -10000, 10000);
                        int width = q.Number("width", now.Width, 1, 10000), height = q.Number("height", now.Height, 1, 10000);
                        Native.SetWindowPos(w.Handle, IntPtr.Zero, x - (now.X - full.L), y - (now.Y - full.T),
                            width + (full.R - full.L - now.Width), height + (full.B - full.T - now.Height), 0x14);
                        break;
                    default: throw new Refusal("invalid_request", "action must be list, front, place, minimize, maximize, restore or close.");
                }
                var watch = Stopwatch.StartNew();
                while (action == "close" && watch.ElapsedMilliseconds < 1500 && Windows().Exists(delegate(Win x) { return x.Handle == w.Handle; }) &&
                       Native.IsWindowEnabled(w.Handle)) Thread.Sleep(30);
                Thread.Sleep(action == "close" ? 0 : 120);
                if (action == "close") a[Windows().Exists(delegate(Win x) { return x.Handle == w.Handle; }) ? "stays" : "closed"] = new List<string> { w.Label };
            }
            Describe(Windows(), a);
        }

        // One short look for a window or a text. The caller repeats it.
        internal static void Wait(Ask q, Dictionary<string, object> a)
        {
            string text = q.Text("text"), wanted = q.Text("window");
            bool gone = q.Flag("gone");
            if (text.Length == 0 && wanted.Length == 0) throw new Refusal("invalid_request", "Name a window or a text to wait for.");
            var watch = Stopwatch.StartNew();
            int limit = q.Number("ms", 2000, 0, 20000);
            string last;
            do
            {
                bool found = false;
                long begun = watch.ElapsedMilliseconds;
                var w = Pick(wanted, false);
                last = w == null ? "The window is not open." : "The window is open.";
                if (w != null && text.Length == 0) found = true;
                else if (w != null)
                {
                    try
                    {
                        foreach (var item in Look(w, Popups(w, Windows())))
                            if (!item.Hidden && (item.Name.IndexOf(text, StringComparison.OrdinalIgnoreCase) >= 0 ||
                                (item.Value != null && item.Value.IndexOf(text, StringComparison.OrdinalIgnoreCase) >= 0)))
                            {
                                found = true;
                                a["found"] = Show(item, Origin(w));
                                break;
                            }
                        last = found ? "The text is there." : "The text is not in \"" + w.Label + "\".";
                    }
                    catch (COMException) { last = "\"" + w.Label + "\" does not answer."; }
                }
                if (found != gone) { a["met"] = true; return; }
                // Reading a large window is work for the app too. Leave it at least as much time.
                Thread.Sleep((int)Math.Max(40, Math.Min(500, watch.ElapsedMilliseconds - begun)));
            } while (watch.ElapsedMilliseconds < limit);
            a["met"] = false;
            a["last"] = last;
            Describe(Windows(), a);
        }
    }
}
