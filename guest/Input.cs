using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Threading;

namespace WindowsToVmGuest
{
    internal static class Input
    {
        static readonly Dictionary<string, ushort> Keys = new Dictionary<string, ushort>(StringComparer.OrdinalIgnoreCase)
        {
            { "Ctrl", 0x11 }, { "Control", 0x11 }, { "Shift", 0x10 }, { "Alt", 0x12 }, { "Win", 0x5B },
            { "Enter", 0x0D }, { "Return", 0x0D }, { "Tab", 0x09 }, { "Esc", 0x1B }, { "Escape", 0x1B }, { "Space", 0x20 },
            { "Backspace", 0x08 }, { "Delete", 0x2E }, { "Del", 0x2E }, { "Insert", 0x2D }, { "Home", 0x24 }, { "End", 0x23 },
            { "PageUp", 0x21 }, { "PageDown", 0x22 }, { "Up", 0x26 }, { "Down", 0x28 }, { "Left", 0x25 }, { "Right", 0x27 },
            { "Menu", 0x5D }, { "PrintScreen", 0x2C }, { "Plus", 0xBB }, { "Minus", 0xBD }
        };
        static readonly HashSet<ushort> Extended = new HashSet<ushort> { 0x2E, 0x2D, 0x24, 0x23, 0x21, 0x22, 0x26, 0x28, 0x25, 0x27, 0x5B, 0x5D, 0x2C };

        // One match, or one control that contains its own identical label.
        static Item Match(Win w, List<Item> list, string name, string kind, out Item disabled)
        {
            disabled = null;
            var hits = new List<Item>();
            for (int pass = 0; pass < 3 && hits.Count == 0; pass++)
                hits = list.FindAll(delegate(Item x)
                {
                    if (kind.Length != 0 && !String.Equals(x.Kind, kind, StringComparison.OrdinalIgnoreCase)) return false;
                    if (pass == 0) return x.Name == name;
                    if (pass == 1) return x.Id == name;
                    return String.Equals(x.Name.TrimEnd(':', '.', '…', ' '), name.TrimEnd(':', '.', '…', ' '), StringComparison.OrdinalIgnoreCase);
                });
            if (hits.Exists(delegate(Item x) { return !x.Hidden; })) hits.RemoveAll(delegate(Item x) { return x.Hidden; });
            // The app's own Close button comes before the one in the title bar.
            if (hits.Exists(delegate(Item x) { return !x.Frame; })) hits.RemoveAll(delegate(Item x) { return x.Frame; });
            // A label next to a field often has the same name as the field.
            if (hits.Exists(delegate(Item x) { return x.Type != 50020; })) hits.RemoveAll(delegate(Item x) { return x.Type == 50020; });
            if (hits.Count == 0) return null;
            // A section that contains a switch of the same name is not that switch.
            foreach (var outer in hits)
                if (hits.TrueForAll(delegate(Item x) { return outer.Box.Contains(x.Box) && (x == outer || x.State != "on" && x.State != "off"); }))
                {
                    if (outer.Enabled) return outer;
                    disabled = outer;
                    return null;
                }
            var places = new List<string>();
            foreach (var x in hits)
                if (places.Count < 8) places.Add((x.Number != 0 ? "number " + x.Number + ", " : "") + x.Kind + (x.State.Length != 0 ? " " + x.State : "") + " at " + (x.Middle.X - Screen.Origin(w).X) + "," + (x.Middle.Y - Screen.Origin(w).Y));
            throw new Refusal("control_ambiguous", hits.Count + " controls fit \"" + name + "\": " + String.Join("; ", places) + ". Use number, kind, or x and y.");
        }

        static Item Locate(Win w, Ask q)
        {
            string name = q.Text("control"), kind = q.Text("kind");
            int number = q.Number("number", 0, 1, 100000);
            var known = Screen.Known(w);
            Item disabled = null, item = null;
            if (number != 0)
            {
                item = known == null ? null : known.Find(delegate(Item x) { return x.Number == number; });
                if (item == null) throw new Refusal("control_missing", "There is no control number " + number + ". Use see first, then its number.");
                if (!item.Enabled) throw new Refusal("control_disabled", "Control " + number + ", \"" + item.Name + "\", was disabled at the last look. Use see again if that changed.");
                string cover = Screen.Covering(w, item, Screen.Popups(w, Screen.Windows()));
                if (cover != null) throw new Refusal("control_moved", "Control " + number + " is not there any more. Use see again.");
                return item;
            }
            // The control is normally where the last look found it.
            if (known != null)
            {
                item = Match(w, known, name, kind, out disabled);
                if (item != null && !item.Hidden && Screen.Covering(w, item, Screen.Popups(w, Screen.Windows())) == null) return item;
            }
            string covered = null;
            bool revealed = false;
            List<Item> list;
            var watch = Stopwatch.StartNew();
            do
            {
                var popups = Screen.Popups(w, Screen.Windows());
                list = Screen.Look(w, popups);
                item = Match(w, list, name, kind, out disabled);
                if (item != null && item.Hidden)
                {
                    if (revealed || !Screen.Reveal(w, item)) break;
                    revealed = true;
                    continue;
                }
                covered = item == null ? null : Screen.Covering(w, item, popups);
                if (item != null && covered == null) return item;
                Thread.Sleep(20);
            } while (watch.ElapsedMilliseconds < 2500);
            if (item != null && item.Hidden) throw new Refusal("control_hidden", "\"" + name + "\" is out of view. Scroll to it, then use see.");
            if (covered != null) throw new Refusal("control_covered", "\"" + name + "\" is covered by " + covered + ".");
            if (disabled != null) throw new Refusal("control_disabled", "\"" + name + "\" is there, but it is disabled.");
            var names = new List<string>();
            foreach (var x in list)
                if (x.Number != 0 && x.Name.Length != 0 && x.Type != 50020 && names.Count < 25) names.Add("\"" + (x.Name.Length > 40 ? x.Name.Substring(0, 40) + "…" : x.Name) + "\"");
            throw new Refusal("control_missing", "\"" + name + "\" is not in \"" + w.Label + "\"." +
                (names.Count != 0 ? " It has: " + String.Join(", ", names) + "." : " Use see to look at it."));
        }

        // Windows takes no keys while it shows a permission question. A key that
        // went down before it is released with the next input.
        static readonly List<Native.INPUT> Held = new List<Native.INPUT>();

        static void Release(List<Native.INPUT> up)
        {
            bool seen = true;
            try { Screen.Ready(); } catch (Refusal) { seen = false; }
            if (Native.SendInput((uint)up.Count, up.ToArray(), Marshal.SizeOf(typeof(Native.INPUT))) != up.Count || !seen) Held.AddRange(up);
        }

        static void Send(List<Native.INPUT> events)
        {
            Screen.Ready();
            if (Held.Count != 0)
            {
                var late = Held.ToArray();
                Held.Clear();
                Release(new List<Native.INPUT>(late));
            }
            if (Native.SendInput((uint)events.Count, events.ToArray(), Marshal.SizeOf(typeof(Native.INPUT))) != events.Count)
                throw new Refusal("input_refused", "Windows did not accept the input. Use see to check what is in front.");
        }

        static Native.INPUT Mouse(uint what, int amount = 0) { return new Native.INPUT { type = 0, mouse = what, data = unchecked((uint)amount) }; }

        static Native.INPUT Key(ushort key, bool up)
        {
            return new Native.INPUT { type = 1, key = key, scan = (ushort)Native.MapVirtualKey(key, 0),
                                      flags = (Extended.Contains(key) ? 1u : 0u) | (up ? 2u : 0u) };
        }

        static void Hit(Win w, Point p, string action, int amount)
        {
            Native.SetCursorPos(p.X, p.Y);
            var events = new List<Native.INPUT>();
            switch (action)
            {
                case "": case "click": events.Add(Mouse(2)); events.Add(Mouse(4)); break;
                case "double": events.Add(Mouse(2)); events.Add(Mouse(4)); events.Add(Mouse(2)); events.Add(Mouse(4)); break;
                case "right": events.Add(Mouse(8)); events.Add(Mouse(16)); break;
                case "hover": events.Add(Mouse(1)); break;
                case "scroll": events.Add(Mouse(0x800, -120 * amount)); break;
                default: throw new Refusal("invalid_request", "action must be click, double, right, hover or scroll.");
            }
            Send(events);
        }

        internal static void Click(Ask q, Dictionary<string, object> a)
        {
            var before = Screen.Windows();
            IntPtr front = Native.GetForegroundWindow();
            var w = Screen.Pick(q.Text("window"));
            Screen.Front(w);
            Point p;
            if (q.Has("x") || q.Has("y"))
            {
                var origin = Screen.Origin(w);
                p = new Point(origin.X + q.Number("x", 0, -10000, 10000), origin.Y + q.Number("y", 0, -10000, 10000));
                IntPtr hit = Native.GetAncestor(Native.WindowFromPoint(new Native.POINT { X = p.X, Y = p.Y }), 2);
                if (hit != w.Handle && !Screen.Popups(w, Screen.Windows()).Exists(delegate(Win x) { return x.Handle == hit; }))
                    throw new Refusal("control_covered", "That point is not on \"" + w.Label + "\". Use see again.");
            }
            else if (q.Has("control") || q.Has("number")) p = Locate(w, q).Middle;
            else if (q.Text("action") == "scroll") p = new Point(w.Box.X + w.Box.Width / 2, w.Box.Y + w.Box.Height / 2);
            else throw new Refusal("invalid_request", "Name a control, a number, or x and y.");
            Hit(w, p, q.Text("action"), q.Number("amount", 3, -100, 100));
            Changes(before, front, q, a);
        }

        // A click often opens or closes a window. Report that at once, so the
        // next step needs no extra look.
        static void Changes(List<Win> before, IntPtr front, Ask q, Dictionary<string, object> a)
        {
            var watch = Stopwatch.StartNew();
            int limit = q.Number("settle", 250, 0, 5000);
            List<Win> now;
            var opened = new List<string>();
            var closed = new List<string>();
            bool after = false;
            do
            {
                Thread.Sleep(Math.Min(20, limit));
                now = Screen.Windows();
                closed.Clear();
                foreach (var w in now) if (!w.Popup && !before.Exists(delegate(Win x) { return x.Handle == w.Handle; })) opened.Add(w.Label);
                foreach (var w in before) if (!w.Popup && !now.Exists(delegate(Win x) { return x.Handle == w.Handle; })) closed.Add(w.Label);
                // The next window of a series can appear a moment after the last
                // one closed.
                if (opened.Count == 0 && closed.Count != 0 && !after) { after = true; limit = limit == 0 ? 0 : (int)watch.ElapsedMilliseconds + 400; }
            } while (opened.Count == 0 && watch.ElapsedMilliseconds < limit);
            if (opened.Count != 0) a["opened"] = opened;
            if (closed.Count != 0) a["closed"] = closed;
            IntPtr current = Native.GetForegroundWindow();
            var top = now.Find(delegate(Win x) { return x.Handle == current; });
            if (top != null) a["front"] = top.Label;
        }

        internal static void Type(Ask q, Dictionary<string, object> a)
        {
            string text = q.Text("text");
            if (text.Length == 0 && !q.Flag("replace")) throw new Refusal("invalid_request", "text is empty.");
            if (text.Length > 20000) throw new Refusal("invalid_request", "Type up to 20,000 characters. Send longer text as a file.");
            var w = Screen.Pick(q.Text("window"));
            Screen.Front(w);
            Item target = null;
            if (q.Has("control") || q.Has("number"))
            {
                target = Locate(w, q);
                for (int i = 0; ; i++)
                {
                    Hit(w, target.Middle, "click", 0);
                    Thread.Sleep(30);
                    var now = Screen.Focus();
                    if (now == null || now.Focused && now.Box.IntersectsWith(target.Box)) break;
                    if (i == 3) throw new Refusal("focus_refused", "\"" + target.Name + "\" did not take the focus. Use see to check it.");
                }
            }
            text = Lines(text);
            int process;
            IntPtr layout = Native.GetKeyboardLayout(Native.GetWindowThreadProcessId(w.Handle, out process));
            var field = Ready(w);
            // Some fields correct a finished word a moment later, and can lose
            // letters typed in that moment. Type them word by word.
            bool corrects = field != null && field.Corrects;
            var parts = Parts(text, layout, corrects);
            if (parts.Count > (corrects ? 250 : 700))
                throw new Refusal("invalid_request", "Typing this text takes too long. Type it in shorter parts, or send it as a file.");
            if (q.Flag("replace")) { Clear(w); field = Field(); }
            string before = field == null ? null : field.Content;
            bool follow = before != null;
            int size = follow ? before.Length : 0, done = 0;
            bool left = q.Flag("replace") && follow && before.Trim('\n').Length != 0;
            var start = field;
            // A line that the field held before the typing can be a selection
            // that the first key replaced. That is no loss.
            bool sure = follow && before.Trim('\n').Length == 0;
            int again = 0, tries = 0, mended = -1;
            var starts = new List<int>();
            foreach (var part in parts) { starts.Add(done); done += part.Length; }
            var watch = Stopwatch.StartNew();
            for (int at = 0; at < parts.Count; at++)
            {
                var part = parts[at];
                done = starts[at];
                if (watch.ElapsedMilliseconds > 40000)
                    throw new Refusal("typing_slow", "The app takes the text too slowly. Only the first " + done + " of " + text.Length + " characters were typed. Look with see, then type the rest.");
                var shift = new List<ushort>();
                if (part.Shift) shift.Add(0x10);
                done += part.Length;
                bool sends = part.Events[0][0].key == 0x0D && done == text.Length;
                Predicate<string> shown = delegate(string now) { return now.Length == size + done && now.Contains(text.Substring(0, done)); };
                Hold(w, shift, delegate
                {
                    foreach (var one in part.Events)
                    {
                        Enter(w, one);
                        if (!follow || part.Events.Count > 1) Taken(w.Handle);
                    }
                    // Go on only when the field shows the text so far. A field
                    // that formats its text gets the rest at a fixed pace.
                    // A last Enter can send the text and empty the field.
                    if (sends || !follow && (sure || before == null || at != 1)) return;
                    // The first keys can replace a selection. The rest of the
                    // field is then the text that was there before.
                    string rest = null;
                    follow = Until(delegate(string now)
                    {
                        if (shown(now)) return true;
                        rest = sure || at > 1 ? null : Replaced(before, text.Substring(0, done), now);
                        return rest != null;
                    }, 1000);
                    if (rest != null) { before = rest; size = rest.Length; }
                    if (follow) sure = true;
                });
                if (!corrects) continue;
                bool last = at == parts.Count - 1;
                if (part.Word) Thread.Sleep(40);
                if (last && follow && !sends && parts.Exists(delegate(Part x) { return x.Word; })) { Thread.Sleep(300); follow = Until(shown, 1000); }
                if (follow || sends || !sure || tries == 3 || again == 25) continue;
                int back = Mend(w, start, before, text.Substring(0, done), starts);
                if (back < 0) continue;
                tries = back == mended ? tries + 1 : 1;
                mended = back;
                follow = true;
                again++;
                at = back - 1;
            }
            // Read the field back, so a wrong or lost character is visible.
            string wanted = text.TrimEnd('\n');
            bool same = follow || Until(delegate(string now) { return (now != before || now.TrimEnd('\n') == wanted) && now.Contains(wanted); }, 600);
            field = Field();
            // Enter and Tab can move on to another field, or close the window.
            bool moves = text.IndexOfAny(new[] { '\n', '\t' }) >= 0;
            if (field == null)
            {
                if (!moves) a["unchecked"] = true;
                return;
            }
            a["field"] = field.Name.Length != 0 ? field.Name : field.Id;
            if (field.Secret) a["secret"] = true;
            else if (field.Value != null) a["value"] = field.Value.Length > 500 ? field.Value.Substring(0, 500) + "…" : field.Value;
            if (field.Content == null || !Same(start, field))
            {
                if (!moves && !field.Secret) a["unchecked"] = true;
                return;
            }
            if (left && field.Content.TrimEnd('\n') != wanted) same = false;
            // The app can still replace the text after it took it.
            if (!moves && !field.Content.Contains(wanted)) same = false;
            if (!same) a["differs"] = true;
            else if (again != 0) a["mended"] = again;
        }

        internal static string Lines(string text) { return text.Replace("\r\n", "\n").Replace('\r', '\n'); }

        // What a field still holds of its earlier text when the typed text took
        // the place of a part of it. Null when that is not what happened.
        internal static string Replaced(string before, string typed, string now)
        {
            int gone = before.Length + typed.Length - now.Length;
            if (now == before || gone <= 0) return null;
            for (int at = now.IndexOf(typed, StringComparison.Ordinal); at >= 0 && at + gone <= before.Length; at = now.IndexOf(typed, at + 1, StringComparison.Ordinal))
                if (String.CompareOrdinal(now, 0, before, 0, at) == 0 &&
                    String.CompareOrdinal(now, at + typed.Length, before, at + gone, before.Length - at - gone) == 0)
                    return before.Remove(at, gone);
            return null;
        }

        // A field can grow with its text.
        static bool Same(Item one, Item two)
        {
            return one != null && one.Type == two.Type && one.Id == two.Id && one.Box.IntersectsWith(two.Box);
        }

        // The windows that already had their time to get a field.
        static readonly HashSet<IntPtr> opened = new HashSet<IntPtr>();

        // A window can be there before the field that takes its text. Without the field nobody
        // can see whether the text arrives, and letters can change on the way. An app that
        // draws its fields itself never names one, so each window gets this time only once.
        static Item Ready(Win w)
        {
            var field = Field();
            if (!opened.Add(w.Handle)) return field;
            var watch = Stopwatch.StartNew();
            while ((field == null || field.Kind == "window" || field.Kind == "pane") && watch.ElapsedMilliseconds < 1500)
            {
                Thread.Sleep(20);
                field = Field();
            }
            return field;
        }

        static Item Field()
        {
            var field = Screen.Focus();
            return field != null && field.Focused ? field : null;
        }

        // Waits as long as the field's text still changes.
        static bool Until(Predicate<string> met, int patience)
        {
            string last = null;
            var watch = Stopwatch.StartNew();
            var whole = Stopwatch.StartNew();
            while (true)
            {
                var field = Field();
                // Some fields never rest, such as a clock.
                if (field == null || field.Content == null || whole.ElapsedMilliseconds > patience + 3000) return false;
                string now = field.Content;
                if (met(now)) return true;
                if (now != last) { last = now; watch.Restart(); }
                else if (watch.ElapsedMilliseconds > patience) return false;
                Thread.Sleep(5);
            }
        }

        // The field lost letters and changed nothing else. Deletes back to the
        // last complete part and returns the part to type again, or -1. An app
        // that empties its field, or moves on to the next one, lost nothing.
        static int Mend(Win w, Item start, string before, string typed, List<int> starts)
        {
            Taken(w.Handle);
            var field = Field();
            if (field == null || field.Content == null || !Same(start, field)) return -1;
            string now = field.Content, wanted = before + typed;
            if (now.Length >= wanted.Length || now.Length <= before.Length || !now.StartsWith(before, StringComparison.Ordinal)) return -1;
            int found = 0, good = 0;
            foreach (char c in wanted) if (found < now.Length && now[found] == c) found++;
            if (found != now.Length) return -1;
            while (good < now.Length && now[good] == wanted[good]) good++;
            int part = starts.FindLastIndex(delegate(int x) { return x < typed.Length && before.Length + x <= good; });
            if (part < 0) return -1;
            int keep = before.Length + starts[part];
            // Enter and Tab can do more than write in a field with one line.
            foreach (char c in new[] { '\n', '\t' })
                if (now.IndexOf(c) < 0 && typed.IndexOf(c, starts[part]) >= 0) return -1;
            string rest = now.Substring(0, keep);
            Chord(w, w.Handle, new List<ushort> { 0x11, 0x23 });
            while (now.Length > keep)
            {
                // One Backspace removes a whole emoji or accented letter. Look
                // again after each of those.
                int count = 0;
                while (count < 10 && now.Length - count > keep && now[now.Length - count - 1] < 0x300) count++;
                int most = now.Length - Math.Max(1, count);
                for (int i = 0; i < Math.Max(1, count); i++) Enter(w, new List<Native.INPUT> { Key(0x08, false), Key(0x08, true) });
                Taken(w.Handle);
                if (!Until(delegate(string x) { now = x; return x.Length <= most; }, 600) || !now.StartsWith(rest, StringComparison.Ordinal)) return -1;
            }
            return part;
        }

        static void Clear(Win w)
        {
            Predicate<string> empty = delegate(string now) { return now.Trim('\n').Length == 0; };
            var delete = new List<ushort> { 0x2E };
            Chord(w, w.Handle, new List<ushort> { 0x11, 0x41 });
            Chord(w, w.Handle, delete);
            var field = Field();
            if (field == null || field.Content == null || Until(empty, 300)) return;
            // Some older text boxes do not know Ctrl+A.
            Chord(w, w.Handle, new List<ushort> { 0x11, 0x24 });
            Chord(w, w.Handle, new List<ushort> { 0x11, 0x10, 0x23 });
            Chord(w, w.Handle, delete);
            Until(empty, 300);
        }

        static void Enter(Win w, List<Native.INPUT> events)
        {
            if (Native.GetForegroundWindow() != w.Handle)
                throw new Refusal("focus_changed", "Another window came to the front while typing. Part of the text may be missing. Use see.");
            Send(events);
        }

        // The second answer comes only after the app handled the keys before it.
        static void Taken(IntPtr window)
        {
            IntPtr unused;
            Thread.Sleep(10);
            for (int i = 0; i < 2; i++) Native.SendMessageTimeout(window, 0, IntPtr.Zero, IntPtr.Zero, 2, 1000, out unused);
        }

        // Some apps read Shift and Ctrl only when they handle the key. So they
        // stay down until the action has seen its result.
        static void Hold(Win w, List<ushort> keys, Action action)
        {
            if (keys.Count == 0) { action(); return; }
            var up = new List<Native.INPUT>();
            var down = new List<Native.INPUT>();
            foreach (ushort key in keys) { down.Add(Key(key, false)); up.Insert(0, Key(key, true)); }
            if (w != null) Enter(w, down); else Send(down);
            try { action(); }
            finally { Release(up); }
        }

        // One key, or the last key with the others held down.
        // With w, only while that window is in front.
        static void Chord(Win w, IntPtr window, List<ushort> keys)
        {
            var last = new List<Native.INPUT> { Key(keys[keys.Count - 1], false), Key(keys[keys.Count - 1], true) };
            var held = keys.GetRange(0, keys.Count - 1);
            Hold(w, held, delegate { if (w != null) Enter(w, last); else Send(last); if (held.Count != 0) Taken(window); });
        }

        sealed class Part
        {
            internal bool Shift, Word;
            internal int Length;
            internal readonly List<List<Native.INPUT>> Events = new List<List<Native.INPUT>>();
        }

        // Splits a text into parts that an app cannot mix up: keys with Shift,
        // keys without it, a new line, or one character that is not on the
        // keyboard. With words, a part also ends after each word.
        static List<Part> Parts(string text, IntPtr layout, bool words)
        {
            var parts = new List<Part>();
            string kind = "";
            for (int i = 0; i < text.Length; i++)
            {
                ushort key;
                bool shift;
                if (!Stroke(text[i], layout, out key, out shift))
                {
                    var special = new Part { Length = 1, Word = words && i > 0 && Char.IsLetterOrDigit(text[i - 1]) && Char.IsPunctuation(text[i]) };
                    special.Events.Add(Character(text[i]));
                    if (Char.IsHighSurrogate(text[i]) && i + 1 < text.Length) { special.Events.Add(Character(text[++i])); special.Length = 2; }
                    parts.Add(special);
                    kind = "";
                    continue;
                }
                string now = key == 0x0D ? "line" : shift ? "shift" : "plain";
                if (now != kind || now == "line" || parts[parts.Count - 1].Length == 50)
                {
                    parts.Add(new Part { Shift = shift });
                    parts[parts.Count - 1].Events.Add(new List<Native.INPUT>());
                    kind = now;
                }
                var part = parts[parts.Count - 1];
                part.Length++;
                part.Events[0].Add(Key(key, false));
                part.Events[0].Add(Key(key, true));
                if (words && i > 0 && Char.IsLetterOrDigit(text[i - 1]) && !Char.IsLetterOrDigit(text[i])) { part.Word = true; kind = ""; }
            }
            return parts;
        }

        static List<Native.INPUT> Character(char c)
        {
            return new List<Native.INPUT> { new Native.INPUT { type = 1, scan = c, flags = 4 }, new Native.INPUT { type = 1, scan = c, flags = 6 } };
        }

        // False when the character needs AltGr, starts an accent, or is not on
        // the keyboard.
        static bool Stroke(char c, IntPtr layout, out ushort key, out bool shift)
        {
            key = c == '\n' ? (ushort)0x0D : (ushort)0x09;
            shift = false;
            if (c == '\n' || c == '\t') return true;
            short code = c < ' ' ? (short)-1 : Native.VkKeyScanEx(c, layout);
            if (code == -1 || (code >> 8 & 0xFE) != 0) return false;
            key = (ushort)(code & 0xFF);
            shift = (code >> 8 & 1) != 0;
            return (Native.MapVirtualKeyEx(key, 2, layout) & 0x80000000) == 0;
        }

        internal static void Press(Ask q, Dictionary<string, object> a)
        {
            var before = Screen.Windows();
            IntPtr front = Native.GetForegroundWindow();
            if (q.Text("window").Length != 0) Screen.Front(Screen.Pick(q.Text("window")));
            string all = q.Text("keys").Trim();
            if (all.Length == 0) throw new Refusal("invalid_request", "Name a key, such as Enter or Ctrl+S.");
            int times = q.Number("times", 1, 1, 200);
            var presses = new List<List<ushort>>();
            foreach (string one in all.Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries))
            {
                var held = new List<ushort>();
                foreach (string part in one.Split('+'))
                {
                    ushort key;
                    int number;
                    if (Keys.TryGetValue(part, out key)) { held.Add(key); continue; }
                    if (part.Length > 1 && (part[0] == 'F' || part[0] == 'f') && Int32.TryParse(part.Substring(1), out number) && number >= 1 && number <= 24)
                    { held.Add((ushort)(0x6F + number)); continue; }
                    short code = part.Length == 1 ? Native.VkKeyScan(Char.ToLowerInvariant(part[0])) : (short)-1;
                    if (code == -1) throw new Refusal("invalid_request", "\"" + part + "\" is not a known key. Examples: Enter, Tab, Esc, F5, Ctrl+S, Alt+F4, Plus.");
                    if ((code >> 8 & 1) != 0) held.Add(0x10);
                    held.Add((ushort)(code & 0xFF));
                }
                presses.Add(held);
            }
            var watch = Stopwatch.StartNew();
            int sent = 0;
            for (int n = 0; n < times; n++)
                foreach (var held in presses)
                {
                    if (watch.ElapsedMilliseconds > 40000)
                        throw new Refusal("typing_slow", "The app takes the keys too slowly. Only the first " + sent + " of " + times * presses.Count + " presses were sent. Look with see, then send the rest.");
                    sent++;
                    Chord(null, Native.GetForegroundWindow(), held);
                    Thread.Sleep(15);
                }
            Changes(before, front, q, a);
        }
    }
}
