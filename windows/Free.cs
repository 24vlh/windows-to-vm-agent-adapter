using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Security.Principal;
using System.Threading;
using System.Windows.Forms;

namespace WindowsToVm
{
    // The user's own way to end a run whose agent session is gone. It works
    // only after Windows administrator approval on this PC.
    internal sealed class FreeWindow : StepWindow
    {
        const string Title = "Free the test VM";
        string run = "";
        Machine machine;

        // The main window names the VM. A step that found one in use does not.
        readonly string wanted;
        internal bool Freed;

        internal FreeWindow(string id = "") : base(Title)
        {
            wanted = id.Length == 0 ? "" : new Guid(id).ToString("N");
            if (wanted.Length != 0) FormClosed += delegate { HandOver(); };
        }

        protected override void Begin() { Find(); }

        // Only a VM that a session has reserved can be freed.
        void Find()
        {
            var held = Machines.All().FindAll(delegate(Machine one) { return one.Owner.Length != 0 && (wanted.Length == 0 || one.Key == wanted); });
            if (held.Count == 0)
            {
                Show(wanted.Length == 0 ? "Every test VM is already free" : "This test VM is already free", "Nobody has reserved one. There is nothing to do.", Choice("Close", Close));
                return;
            }
            if (held.Count == 1) { machine = held[0]; Check(); return; }
            var list = new ListBox { Width = 440, AccessibleName = "Test VM" };
            foreach (var one in held) list.Items.Add(one.Name);
            list.SelectedIndex = 0;
            Show("Which test VM do you want to free?", "Agent sessions have reserved these.", list,
                 Choice("Continue", delegate { machine = held[list.SelectedIndex]; Check(); }), Choice("Cancel", Close));
        }

        // Hold the service's own lock, so no agent command runs in between.
        Reply Locked(Func<Reply> operation)
        {
            FileStream gate = null;
            for (int attempt = 0; gate == null; attempt++)
            {
                try { gate = File.Open(Path.Combine(machine.Root, "operation.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
                catch (IOException)
                {
                    if (attempt == 20) return Reply.Parse(Reply.Failure("busy", "The test VM is busy with a command. Most commands end within six minutes. Try again then."));
                    Thread.Sleep(500);
                }
            }
            using (gate) return operation();
        }

        void Work(string title, string body, Func<Reply> operation, Action<Reply> next)
        {
            Work<Reply>(title, body, operation, delegate(Exception ex) { return Reply.Parse(Reply.Failure("failed", "Windows reported " + ex.GetType().Name + ".")); }, next);
        }

        Reply Call(string action, string run = "", string destination = "")
        {
            return Reply.Parse(Engine.Run(machine, new Request { Action = action, Run = run, Destination = destination }));
        }

        void Check()
        {
            Work(Title, "Checking who is using it\u2026", delegate { return Call("free-check"); }, Checked);
        }

        void Checked(Reply reply)
        {
            if (!reply.ok) { Failed(machine.Name + " could not be checked", reply.message, Check); return; }
            if (!(bool)reply.result["reserved"])
            {
                Show(machine.Name + " is already free", "Nobody has reserved it. There is nothing to do.", Choice("Close", Close));
                return;
            }
            run = (string)reply.result["run"];
            string agent = (string)reply.result["agent"], since = (string)reply.result["since"];
            string who = (agent.Length != 0 ? "A " + agent + " session" : "An agent session") + " has reserved " + machine.Name +
                         (since.Length != 0 ? " since " + since : "") + ".";
            string body = who + "\n\nFreeing it closes every program in this VM and ends that session's test. Your PC and its programs are not affected.";
            if (!(bool)reply.result["files"])
            {
                Show("Free " + machine.Name + "?", body + "\n\nThis test has no files in the test VM.", Choice("Free the test VM", Clear), Choice("Cancel", Close));
                return;
            }
            string note = (string)reply.result["state"] == "Running"
                ? "The test's files can be saved to your Downloads folder first."
                : "The test's files can be saved to your Downloads folder first. The test VM is off, so it starts for about a minute.";
            Show("Free " + machine.Name + "?", body + "\n\n" + note, Choice("Save files and free", Save), Choice("Free without saving", Clear), Choice("Cancel", Close));
        }

        void Save()
        {
            string folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
            string name = machine.Name + " files " + DateTime.Now.ToString("yyyy-MM-dd HH.mm.ss", System.Globalization.CultureInfo.InvariantCulture) + ".zip";
            foreach (char no in Path.GetInvalidFileNameChars()) name = name.Replace(no, '-');
            Work("Saving the files\u2026", "This can take a few minutes. Keep this window open.", delegate
            {
                Directory.CreateDirectory(folder);
                return Locked(delegate
                {
                    var saved = Call("free-save", run, Path.Combine(folder, name));
                    if (!saved.ok) return saved;
                    var freed = Call("free", run);
                    if (!freed.ok) freed.message = "The files are saved in Downloads as " + name + ". " + freed.message;
                    return freed.ok ? saved : freed;
                });
            }, delegate(Reply reply)
            {
                if (!reply.ok)
                {
                    Show("The test VM is still reserved", reply.message, Choice("Try again", Check), Choice("Free without saving", Clear), Choice("Close", Close));
                    return;
                }
                int files = Convert.ToInt32(reply.result["files"]), skipped = Convert.ToInt32(reply.result["skipped"]);
                string body = files == 0 ? "There were no files to save."
                    : (files == 1 ? "1 file is" : files + " files are") + " in your Downloads folder, in \u201C" + name + "\u201D.";
                Freed = true;
                if (skipped != 0) body += "\n\n" + (skipped == 1 ? "1 item" : skipped + " items") + " could not be read and " + (skipped == 1 ? "was" : "were") + " left out.";
                Show("The test VM is free", body, Choice("Close", Close));
            });
        }

        void Clear()
        {
            Work("Freeing the test VM\u2026", "This takes up to two minutes. Keep this window open.", delegate
            {
                return Locked(delegate { return Call("free", run); });
            }, delegate(Reply reply)
            {
                if (!reply.ok) { Failed("The test VM is still reserved", reply.message, Check); return; }
                Freed = true;
                Show("The test VM is free", "Agents can use it again.", Choice("Close", Close));
            });
        }
    }
}
