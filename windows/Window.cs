using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace WindowsToVm
{
    // One small window with one step at a time: a heading, a text, at most one
    // input and the buttons. The first button is the default.
    internal abstract class StepWindow : Form
    {
        // Windows goes on delivering clicks and keys while it starts the approved window.
        // Each of them would start another copy, or close the window that waits for it.
        internal static bool Starting { get; set; }

        readonly Label heading = new Label { AutoSize = true, UseMnemonic = false }, text = new Label { AutoSize = true, UseMnemonic = false };
        readonly Panel input = new Panel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Visible = false };
        readonly ProgressBar progress = new ProgressBar { Style = ProgressBarStyle.Marquee, Visible = false };
        // How long the running step already takes.
        readonly Label clock = new Label { AutoSize = true, ForeColor = SystemColors.GrayText, Visible = false };
        readonly System.Windows.Forms.Timer second = new System.Windows.Forms.Timer { Interval = 1000 };
        DateTime started;
        readonly FlowLayoutPanel buttons = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.RightToLeft, WrapContents = false };
        protected bool working;
        // The pages that the user saw, for a report about a failed setup. No page
        // shows a password.
        protected string record = null;
        // While a running step waits for an answer, closing means "Cancel".
        protected Action cancel = null;

        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool SetProcessDPIAware();
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool ShowWindow(IntPtr window, int command);
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(int process);
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
        [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string kind, string title);

        protected StepWindow(string title)
        {
            // Without this the window scales itself while it is still empty, and all
            // its parts keep the size of a screen at 100 %.
            SuspendLayout();
            Text = title;
            Font = SystemFonts.MessageBoxFont;
            AutoScaleMode = AutoScaleMode.Dpi;
            AutoScaleDimensions = new SizeF(96, 96);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
            BackColor = SystemColors.Window;
            heading.Font = new Font(Font.FontFamily, Font.Size * 1.35f);
            heading.MaximumSize = text.MaximumSize = new Size(440, 0);
            heading.Margin = new Padding(0, 0, 0, 8);
            text.Margin = new Padding(0, 0, 0, 16);
            input.Margin = new Padding(0, 0, 0, 16);
            progress.Size = new Size(440, 6);
            progress.Margin = new Padding(0, 0, 0, 8);
            clock.Margin = new Padding(0, 0, 0, 8);
            second.Tick += delegate
            {
                clock.Text = Time(DateTime.Now - started);
            };
            buttons.Anchor = AnchorStyles.Right;
            buttons.Margin = Padding.Empty;
            var layout = new TableLayoutPanel { AutoSize = true, ColumnCount = 1, Padding = new Padding(24, 20, 24, 20), MinimumSize = new Size(488, 0) };
            foreach (Control part in new Control[] { heading, text, input, progress, clock, buttons }) layout.Controls.Add(part);
            Controls.Add(layout);
            ResumeLayout(true);
            Keep(this);
            // The parent can start this process with a hidden first window, so
            // ask a second time.
            Shown += delegate { Front(); Begin(); };
            FormClosing += delegate(object sender, FormClosingEventArgs e)
            {
                e.Cancel = working || cancel != null || Starting;
                if (cancel != null) cancel();
            };
        }

        // Nothing for a step that has only begun.
        internal static string Time(TimeSpan time)
        {
            return time.TotalSeconds < 5 ? "" : time.TotalMinutes < 1 ? (int)time.TotalSeconds + " seconds" : (int)time.TotalMinutes + (time.TotalMinutes < 2 ? " minute" : " minutes");
        }

        protected abstract void Begin();
        protected void Front() { ShowWindow(Handle, 5); SetForegroundWindow(Handle); }
        // The window that waits for this one gets the keyboard when this one goes. It is
        // switched off until then, so Windows would take the desktop. Only the program
        // in front can choose the next one, and a permission for another program ends with
        // the next key or click. So this one does it itself.
        protected void HandOver()
        {
            if (GetForegroundWindow() != Handle) return;
            AllowSetForegroundWindow(-1);
            IntPtr next = Other(Handle);
            if (next != IntPtr.Zero) SetForegroundWindow(next);
        }

        // Another open window of this program.
        internal const string MainTitle = "Windows to VM Agent Adapter";
        internal static IntPtr Other(IntPtr mine)
        {
            IntPtr one = IntPtr.Zero;
            while ((one = FindWindowEx(IntPtr.Zero, one, null, MainTitle)) != IntPtr.Zero) if (one != mine && IsWindowVisible(one)) return one;
            return IntPtr.Zero;
        }

        protected void Show(string title, string body, params KeyValuePair<string, Action>[] choices)
        {
            Show(title, body, null, choices);
        }

        // A page can be larger than the one before, and a window grows down and to the right.
        // One that would leave the screen there moves up or to the left, and one that is too tall for the
        // screen scrolls. Otherwise nobody would see the buttons.
        internal static void Keep(Form window)
        {
            window.SizeChanged += delegate { if (window.IsHandleCreated && window.WindowState == FormWindowState.Normal) Place(window); };
        }

        // The screen without the taskbar. A test sets a smaller one.
        internal static Func<Form, Rectangle> Room = delegate(Form window) { return Screen.FromControl(window).WorkingArea; };
        static void Place(Form window)
        {
            var room = Room(window);
            // The window changes its size before its content does.
            bool tall = window.Controls[0].PreferredSize.Height + window.Height - window.ClientSize.Height > room.Height;
            if (tall != window.AutoScroll)
            {
                window.Padding = new Padding(0, 0, tall ? SystemInformation.VerticalScrollBarWidth : 0, 0);
                window.MaximumSize = tall ? room.Size : Size.Empty;
                window.AutoScroll = tall;
            }
            if (window.Bottom > room.Bottom) window.Top = Math.Max(room.Top, room.Bottom - window.Height);
            if (window.Right > room.Right) window.Left = Math.Max(room.Left, room.Right - window.Width);
        }

        // A control that a page brings along was made for 96 dpi. Only what the window
        // had from the start grows with the screen by itself.
        internal float Zoom { get { return CurrentAutoScaleDimensions.Width / 96f; } }

        // Shows every entry of an ordinary list and leaves room for some more.
        void Fit(ListBox list)
        {
            list.IntegralHeight = false;
            list.Height = list.ItemHeight * Math.Max(6, Math.Min(14, list.Items.Count + 1)) + 6;
        }

        // The first button is the default. The last one closes the window.
        protected void Show(string title, string body, Control field, params KeyValuePair<string, Action>[] choices)
        {
            if (record != null)
                try { File.AppendAllText(record, DateTime.Now.ToString("HH:mm:ss ") + title + "\r\n" + body + "\r\n\r\n"); }
                catch (IOException) { } catch (UnauthorizedAccessException) { }
            SuspendLayout();
            heading.Text = title;
            text.Text = body;
            while (input.Controls.Count != 0) input.Controls[0].Dispose();
            if (field != null)
            {
                field.Scale(new SizeF(Zoom, Zoom));
                input.Controls.Add(field);
                if (field is ListBox) Fit((ListBox)field);
            }
            // The text is as wide as a wide page, so that it takes fewer lines.
            text.MaximumSize = new Size(Math.Max((int)(440 * Zoom), field == null ? 0 : field.PreferredSize.Width), 0);
            input.Visible = field != null;
            progress.Visible = clock.Visible = working && cancel == null;
            clock.Text = "";
            while (buttons.Controls.Count != 0) buttons.Controls[0].Dispose();
            AcceptButton = CancelButton = null;
            for (int i = choices.Length - 1; i >= 0; i--)
            {
                var action = choices[i].Value;
                var button = new Button { Text = choices[i].Key, AutoSize = true, MinimumSize = new Size((int)(88 * Zoom), (int)(28 * Zoom)), Padding = new Padding((int)(8 * Zoom), 0, (int)(8 * Zoom), 0),
                                          Margin = new Padding((int)(8 * Zoom), 0, 0, 0), TabIndex = i, UseVisualStyleBackColor = true };
                button.Click += delegate { if (!Starting) action(); };
                buttons.Controls.Add(button);
                if (i == 0) AcceptButton = button;
                if (i == choices.Length - 1) CancelButton = button;
            }
            ResumeLayout(true);
            // The content can get narrower. The window follows only the second time.
            PerformLayout();
            // A list is one control. A table holds the fields.
            if (field != null) { if (!field.SelectNextControl(null, true, true, true, false)) field.Select(); }
            else if (AcceptButton != null) ((Button)AcceptButton).Select();
        }

        protected static KeyValuePair<string, Action> Choice(string name, Action action) { return new KeyValuePair<string, Action>(name, action); }

        // A sentence in which some words open something. Without such words it is only a text.
        internal static LinkLabel Link(string text, string words, Action open)
        {
            var link = new LinkLabel { AutoSize = true, UseMnemonic = false };
            Mark(link, text, words);
            link.LinkClicked += delegate { if (!Starting) open(); };
            return link;
        }
        internal static void Mark(LinkLabel link, string text, string words)
        {
            link.Text = text;
            link.LinkArea = words.Length == 0 ? new LinkArea(0, 0) : new LinkArea(text.LastIndexOf(words, StringComparison.Ordinal), words.Length);
            link.TabStop = words.Length != 0;
        }
        internal static LinkLabel WindowsFile(Action open) { return Link("If you need an ISO to install the VM, download it directly from Microsoft here.", "here", open); }

        protected void Tell(string body) { if (text.Text != body) text.Text = body; }
        // A running step reports what it does now.
        protected void Say(string body) { BeginInvoke(new Action(delegate { text.Text = body; })); }

        protected void Work<T>(string title, string body, Func<T> operation, Func<Exception, T> failed, Action<T> next)
        {
            working = true;
            Show(title, body);
            started = DateTime.Now;
            second.Start();
            // A step that follows another one starts on the thread of the window. The
            // default scheduler takes the work away from it.
            Task.Factory.StartNew(delegate
            {
                try { return operation(); }
                catch (Exception ex) { return failed(ex); }
            }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default).ContinueWith(delegate(Task<T> done)
            {
                working = false;
                second.Stop();
                // A task keeps an error to itself. The window would wait for ever.
                try { next(done.Result); } catch (Exception ex) { if (!IsDisposed) Broken(ex); }
            }, TaskScheduler.FromCurrentSynchronizationContext());
        }

        internal const string BrokenTitle = MainTitle + " made a mistake";
        internal static string BrokenText(Exception ex) { return "It reported: " + ex.GetBaseException().Message + "\n\nClose it and open it again. It then shows what is there."; }
        protected virtual void Broken(Exception ex) { Show(BrokenTitle, BrokenText(ex), Choice("Close", Close)); }

        protected void Failed(string title, string reason, Action again)
        {
            Show(title, reason, Choice("Try again", again), Choice("Close", Close));
        }

        // Without the first line Windows Forms keeps its rules from before 2017 for this program. In a
        // high contrast theme it then paints a button that Enter presses, or that has the keyboard or
        // the mouse, in the light colour of Windows, but leaves its words white.
        internal static void Prepare()
        {
            AppContext.SetSwitch("Switch.UseLegacyAccessibilityFeatures", false);
            SetProcessDPIAware();
            Application.EnableVisualStyles();
        }

        internal static void Refuse(string title, string reason) { MessageBox.Show(reason, title, MessageBoxButtons.OK, MessageBoxIcon.Information); }

        internal static void Run(Func<Form> window)
        {
            var thread = new Thread(delegate() { Application.Run(window()); });
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            thread.Join();
        }
    }
}
