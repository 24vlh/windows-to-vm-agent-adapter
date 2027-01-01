using System;
using System.IO;
using System.Collections.Generic;
using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace WindowsToVm
{
    internal static class Release { internal const string Version = "1.0.1"; }

    // Starts Linux with the program's own code, as the second step of its own
    // window. The window stays hidden, and the test only looks.
    internal sealed class Start : StepWindow
    {
        string said = "";
        Start() : base("Start") { }
        protected override void Begin() { }

        void Go(string distro, Action done)
        {
            int window = System.Threading.Thread.CurrentThread.ManagedThreadId;
            Work("First", "", delegate { return 0; }, delegate { return 1; }, delegate
            {
                Work("Second", "", delegate
                {
                    if (System.Threading.Thread.CurrentThread.ManagedThreadId == window) said += "The work blocks the window.\n";
                    return LinuxPart.Run(distro, "check");
                }, delegate(Exception ex) { return new LinuxPart.Answer { error = ex.ToString() }; }, delegate(LinuxPart.Answer answer)
                {
                    if (answer.error != null || answer.agents == null) said += answer.error + "\n";
                    done();
                });
            });
        }

        // A trusted local build only. Ask for the exact Linux install request
        // without starting the program or sending the request to WSL.
        static void CheckPayload(string file, string source)
        {
            var image = Assembly.Load(File.ReadAllBytes(file));
            var linux = image.GetType("WindowsToVm.LinuxPart", true);
            var method = linux.GetMethod("Script", BindingFlags.Static | BindingFlags.NonPublic);
            string script = (string)method.Invoke(null, new object[] { "install", new string[0] });
            var match = Regex.Match(script, @"\nmain\('([A-Za-z0-9+/=]+)'\)\s*\z");
            if (!match.Success) throw new InvalidDataException("Missing Linux install request.");
            string json = Encoding.UTF8.GetString(Convert.FromBase64String(match.Groups[1].Value));
            var request = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(json);
            var files = (Dictionary<string, object>)request["payload"];
            string[] names = { "cvm", "src/client.py", "src/names.py" };
            if (files.Count != names.Length) throw new InvalidDataException("Incomplete or unexpected Linux payload.");
            foreach (string name in names)
                if (Convert.ToBase64String(File.ReadAllBytes(Path.Combine(source, name))) != (string)files[name])
                    throw new InvalidDataException("Different Linux file: " + name);
            if ((string)request["action"] != "install" || (string)request["version"] != Release.Version ||
                image.GetName().Version.ToString(3) != Release.Version)
                throw new InvalidDataException("Wrong action or version.");
        }

        [STAThread]
        static int Main(string[] args)
        {
            if (args.Length == 4)
            {
                try { CheckPayload(args[2], args[3]); }
                catch (Exception ex) { File.WriteAllText(args[0], ex.GetBaseException().Message); return 1; }
            }
            string wrong = LinuxPart.Run("NoSuchLinux", "check").error, said = "";
            if (wrong == null || !wrong.Contains("NoSuchLinux could not run the setup") || !wrong.Contains("It reported: "))
                said += "A missing Linux gave no reason: " + wrong + "\n";
            if (!LinuxPart.Distributions().Contains(args[1])) said += args[1] + " was not found.\n";
            // The names of sessions, as the main window asks for them. This Linux is on, and another name is not.
            if (!LinuxPart.Running(args[1]) || LinuxPart.Running("NoSuchLinux")) said += "The list of running Linux systems is wrong.\n";
            var names = LinuxPart.Run(args[1], "names", "no-such-session");
            if (names.names == null || names.names.Count != 0) said += "The names were not read: " + names.error + "\n";
            using (new System.Threading.Timer(delegate
            {
                File.WriteAllText(args[0], "The window waits forever for Linux.");
                Environment.Exit(1);
            }, null, 30000, -1))
            using (var window = new Start())
            {
                window.CreateControl();
                window.Go(args[1], Application.ExitThread);
                Application.Run();
                said += window.said;
            }
            File.WriteAllText(args[0], said.Length == 0 ? "ok" : said);
            return 0;
        }
    }
}
