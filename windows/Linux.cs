using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Microsoft.Win32;

namespace WindowsToVm
{
    // Only the ordinary process starts Linux. The approved process gets a fixed
    // word, never a path, a script or an answer from Linux.
    internal static class LinuxPart
    {
        // The agents that the program connects itself, because it knows their own commands for
        // that. Linux.py has the same two. Every other agent takes the tools by hand.
        internal const string Automatic = "Codex and Claude Code";
        static readonly string Wsl = Path.Combine(Environment.SystemDirectory, "wsl.exe");
        static readonly string[] Files = { "cvm", "src/client.py", "src/names.py" };

        internal class Answer
        {
            public string version { get; set; }
            public string error { get; set; }
            public Dictionary<string, string> agents { get; set; }
            // What the user calls each session.
            public Dictionary<string, string> names { get; set; }
        }

        // The Linux that the user named on a PC with more than one.
        internal static string Chosen
        {
            get { using (var key = Registry.CurrentUser.OpenSubKey(Place)) return key == null ? "" : key.GetValue("Linux") as string ?? ""; }
            set
            {
                if (value.Length == 0) { Registry.CurrentUser.DeleteSubKey(Place, false); return; }
                using (var key = Registry.CurrentUser.CreateSubKey(Place)) key.SetValue("Linux", value);
            }
        }
        const string Place = @"Software\Windows to VM Agent Adapter";

        static byte[] Resource(string name)
        {
            using (var stream = typeof(LinuxPart).Assembly.GetManifestResourceStream(name))
            using (var buffer = new MemoryStream()) { stream.CopyTo(buffer); return buffer.ToArray(); }
        }

        internal static List<string> Distributions()
        {
            var result = new List<string>();
            if (!File.Exists(Wsl)) return result;
            using (var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Lxss"))
            {
                if (key == null) return result;
                foreach (string id in key.GetSubKeyNames())
                    using (var sub = key.OpenSubKey(id))
                    {
                        string name = sub.GetValue("DistributionName") as string;
                        if (Object.Equals(sub.GetValue("Version"), 2) && name != null && Regex.IsMatch(name, @"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z") &&
                            !name.StartsWith("docker-desktop", StringComparison.OrdinalIgnoreCase)) result.Add(name);
                    }
            }
            result.Sort(StringComparer.OrdinalIgnoreCase);
            return result;
        }

        // One stream of plain characters carries everything, so no name can
        // change the command.
        static string Script(string action, string[] sessions)
        {
            var payload = new Dictionary<string, string>();
            if (action == "install") foreach (string name in Files) payload.Add(name, Convert.ToBase64String(Resource(name)));
            string request = new JavaScriptSerializer { MaxJsonLength = 16777216 }.Serialize(new { action = action, version = Release.Version, payload = payload, sessions = sessions });
            return Encoding.UTF8.GetString(Resource("Linux.py")) + "\nmain('" + Convert.ToBase64String(Encoding.UTF8.GetBytes(request)) + "')\n";
        }

        // The name of a session is no reason to start a Linux that is off.
        internal static bool Running(string distro)
        {
            var start = new ProcessStartInfo(Wsl, "--list --running --quiet") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, StandardOutputEncoding = Encoding.UTF8 };
            start.EnvironmentVariables["WSL_UTF8"] = "1";
            using (var task = Process.Start(start))
            {
                var output = task.StandardOutput.ReadToEndAsync();
                if (!task.WaitForExit(20000)) { task.Kill(); return false; }
                return output.Wait(3000) && Array.Exists(output.Result.Split('\r', '\n'), delegate(string one) { return one.Trim() == distro; });
            }
        }

        // Codex in Windows keeps the names of its sessions in the profile of the user.
        internal static void Name(Dictionary<string, string> names, List<string> sessions)
        {
            string home = Environment.GetEnvironmentVariable("CODEX_HOME");
            string file = Path.Combine(String.IsNullOrEmpty(home) ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex") : home, "session_index.jsonl");
            if (sessions.Count == 0 || !File.Exists(file)) return;
            using (var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            using (var reader = new StreamReader(stream))
                for (string line; (line = reader.ReadLine()) != null; )
                {
                    if (!sessions.Exists(delegate(string one) { return line.Contains(one); })) continue;
                    try
                    {
                        var said = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(line);
                        object id, name;
                        if (said.TryGetValue("id", out id) && said.TryGetValue("thread_name", out name) && sessions.Contains(id as string) && !String.IsNullOrEmpty(name as string)) names[(string)id] = (string)name;
                    }
                    catch (ArgumentException) { } catch (InvalidOperationException) { }
                }
        }

        internal static Answer Run(string distro, string action, params string[] sessions)
        {
            // WSL takes quotes as a part of the name. Its own names have no spaces.
            var start = new ProcessStartInfo(Wsl, "--distribution " + distro + " --cd / --exec python3 -IB -") {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
                RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
            };
            start.EnvironmentVariables["WSL_UTF8"] = "1";
            string said = "";
            using (var task = Process.Start(start))
            {
                var output = task.StandardOutput.ReadToEndAsync();
                var error = task.StandardError.ReadToEndAsync();
                var input = task.StandardInput.BaseStream;
                var data = Encoding.ASCII.GetBytes(Script(action, sessions));
                var writing = Task.Run(delegate { try { input.Write(data, 0, data.Length); input.Close(); } catch (IOException) { } });
                if (!task.WaitForExit(240000))
                {
                    task.Kill();
                    return new Answer { error = distro + " did not answer in four minutes. Restart this PC, then try again." };
                }
                if (output.Wait(3000) && writing.Wait(3000) && task.ExitCode == 0)
                {
                    // The shell of the user can print a greeting first.
                    var lines = output.Result.Trim().Split('\n');
                    try
                    {
                        var answer = new JavaScriptSerializer().Deserialize<Answer>(lines[lines.Length - 1]);
                        if (answer != null && (answer.error != null || answer.agents != null || answer.names != null)) return answer;
                    }
                    catch (ArgumentException) { }
                }
                if (error.Wait(3000)) said = error.Result.Trim();
                // WSL writes its own errors to the ordinary output.
                if (said.Length == 0 && output.IsCompleted) said = output.Result.Trim();
            }
            if (said.Length > 400) said = said.Substring(said.Length - 400);
            return new Answer { error = distro + " could not run the setup. Open " + distro + " once and check that it starts and has Python 3, then try again." +
                                        (said.Length != 0 ? "\n\nIt reported: " + said : "") };
        }
    }
}
