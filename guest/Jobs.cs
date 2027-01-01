using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace WindowsToVmGuest
{
    internal sealed class Job
    {
        internal int Id, Process;
        internal IntPtr Handle;
        internal string Name, Log;
        internal bool Stopped, Cancelled;
        // A script with a digest keeps its content until it has ended.
        internal FileStream Source;
        internal readonly Stopwatch Watch = Stopwatch.StartNew();
    }

    // Starts apps and scripts. They keep running while the agent does other
    // work, so a long one never blocks the connection.
    internal static class Jobs
    {
        internal static string Folder;
        static readonly List<Job> all = new List<Job>();

        static string Resolve(string file)
        {
            if (file.Length == 0) throw new Refusal("invalid_request", "Name a file to run.");
            string local = Path.Combine(Folder, file);
            if (File.Exists(local)) return Path.GetFullPath(local);
            if (Path.IsPathRooted(file)) throw new Refusal("file_missing", file + " is not in the test VM.");
            var places = new List<string>(Environment.GetEnvironmentVariable("PATH").Split(';'));
            foreach (string place in places)
                foreach (string ending in new[] { "", ".exe", ".cmd", ".bat" })
                {
                    try { string path = Path.Combine(place.Trim('"'), file + ending); if (File.Exists(path)) return path; }
                    catch (ArgumentException) { /* An invalid entry in PATH. */ }
                }
            throw new Refusal("file_missing", file + " is not in the test VM. Send it first, or give its full path there.");
        }

        internal static void Start(Ask q, Dictionary<string, object> a)
        {
            string path = Resolve(q.Text("file")), arguments = q.Text("arguments"), folder = q.Text("folder");
            string home = folder.Length == 0 ? Path.GetDirectoryName(path) : Path.Combine(Folder, folder);
            if (!Directory.Exists(home)) throw new Refusal("file_missing", "The folder " + folder + " is not in the test VM.");
            bool administrator = q.Flag("administrator");
            string system = Environment.SystemDirectory, command = "\"" + path + "\"" + (arguments.Length != 0 ? " " + arguments : "");
            switch (Path.GetExtension(path).ToLowerInvariant())
            {
                case ".exe": case ".com": break;
                case ".msi": command = "\"" + system + "\\msiexec.exe\" /i " + command; break;
                case ".cmd": case ".bat": command = "\"" + system + "\\cmd.exe\" /d /s /c \"chcp 65001>nul & " + command + "\""; break;
                case ".ps1":
                    command = "\"" + system + "\\cmd.exe\" /d /s /c \"chcp 65001>nul & \"" + system +
                        "\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File " + command + "\"";
                    break;
                default: throw new Refusal("invalid_request", "Run an .exe, .msi, .cmd, .bat or .ps1 file. To open another file, run its app with the file as an argument.");
            }
            string digest = q.Text("sha256");
            var source = digest.Length == 0 ? null : Hold(path, digest);
            string log = null;
            for (int n = 1; log == null || File.Exists(log); n++) log = Path.Combine(Folder, Path.GetFileName(path) + "." + n + ".txt");

            var before = Screen.Windows();
            var job = new Job { Id = all.Count + 1, Name = Path.GetFileName(path), Log = log, Source = source };
            if (source != null) File.Delete(Folder + ".cancel");
            try { Launch(job, command, home, administrator); }
            catch { if (source != null) source.Dispose(); throw; }
            all.Add(job);
            if (source != null) Record(job);
            // Answer when the app opens a window or ends, whichever is first.
            var watch = Stopwatch.StartNew();
            int limit = q.Number("ms", 8000, 0, 20000);
            var opened = new List<string>();
            for (bool ended = false; opened.Count == 0 && watch.ElapsedMilliseconds < limit; )
            {
                if (ended) Thread.Sleep(50);
                else if (Native.WaitForSingleObject(job.Handle, 50) == 0)
                {
                    // Notepad and other apps of Windows 11 start through a small program that ends
                    // at once. Their window comes a moment later.
                    int code;
                    if (!Windowed(path) || !Native.GetExitCodeProcess(job.Handle, out code) || code != 0) break;
                    ended = true;
                    limit = (int)Math.Min(limit, watch.ElapsedMilliseconds + 3000);
                }
                foreach (var w in Screen.Windows())
                    if (!w.Popup && !before.Exists(delegate(Win x) { return x.Handle == w.Handle; })) opened.Add(w.Label);
            }
            if (opened.Count != 0) a["opened"] = opened;
            Describe(job, 0, a);
        }

        // Whether Windows starts this program without a console. Its own header says so.
        static bool Windowed(string path)
        {
            if (!path.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) return false;
            try
            {
                using (var file = new BinaryReader(new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)))
                {
                    file.BaseStream.Position = 60;
                    file.BaseStream.Position = file.ReadUInt32() + 92;
                    return file.ReadUInt16() == 2;
                }
            }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        static FileStream Hold(string path, string digest)
        {
            var source = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            using (var sha = SHA256.Create())
                if (BitConverter.ToString(sha.ComputeHash(source)).Replace("-", "").Equals(digest, StringComparison.OrdinalIgnoreCase)) return source;
            source.Dispose();
            throw new Refusal("script_changed", "The script in the test VM has another SHA-256 than the one you gave. It was not started. Push the right file under a new name.");
        }

        // cancel finds the script with this, also when the connection is gone. One that has
        // already ended needs no record.
        static void Record(Job job)
        {
            try { using (var made = Process.GetProcessById(job.Process)) File.WriteAllText(Folder + ".job", job.Process + " " + made.StartTime.ToUniversalTime().Ticks); }
            catch (ArgumentException) { }
            catch (InvalidOperationException) { }
        }

        static void Launch(Job job, string command, string home, bool administrator)
        {
            var inherit = new Native.SECURITY_ATTRIBUTES { length = Marshal.SizeOf(typeof(Native.SECURITY_ATTRIBUTES)), inherit = 1 };
            IntPtr output = Native.CreateFile(job.Log, 0x40000000, 7, ref inherit, 1, 0x80, IntPtr.Zero);
            IntPtr input = Native.CreateFile("NUL", 0x80000000, 3, ref inherit, 3, 0, IntPtr.Zero);
            IntPtr shell = IntPtr.Zero, token = IntPtr.Zero, copy = IntPtr.Zero, block = IntPtr.Zero;
            try
            {
                if (output == new IntPtr(-1) || input == new IntPtr(-1)) throw new Win32Exception();
                var start = new Native.STARTUPINFO { cb = Marshal.SizeOf(typeof(Native.STARTUPINFO)), flags = 0x100, input = input, output = output, error = output };
                Native.PROCESS_INFORMATION made;
                var line = new StringBuilder(command, 32768);
                bool ok;
                if (administrator) ok = Native.CreateProcessW(null, line, IntPtr.Zero, IntPtr.Zero, true, 0x08000000, IntPtr.Zero, home, ref start, out made);
                else
                {
                    // An app that the user starts gets the desktop's normal
                    // rights. This helper itself has administrator rights.
                    var desktop = Process.GetProcessesByName("explorer");
                    int mine = Process.GetCurrentProcess().SessionId, id = 0;
                    foreach (var p in desktop) using (p) if (p.SessionId == mine && id == 0) id = p.Id;
                    if (id == 0) throw new Refusal("desktop_unavailable", "The Windows desktop is not ready. Wait a few seconds and try again.");
                    shell = Native.OpenProcess(0x400, false, id);
                    if (shell == IntPtr.Zero || !Native.OpenProcessToken(shell, 0x2, out token) ||
                        !Native.DuplicateTokenEx(token, 0x2000000, IntPtr.Zero, 2, 1, out copy) ||
                        !Native.CreateEnvironmentBlock(out block, copy, false)) throw new Win32Exception();
                    ok = Native.CreateProcessWithTokenW(copy, 0, null, line, 0x08000400, block, home, ref start, out made);
                }
                if (!ok)
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 740) throw new Refusal("needs_administrator", job.Name + " asks for administrator rights. Run it again with administrator set to true.");
                    throw new Refusal("launch_failed", "Windows did not start " + job.Name + ": " + new Win32Exception(error).Message + ".");
                }
                Native.CloseHandle(made.thread);
                job.Handle = made.process;
                job.Process = made.processId;
            }
            finally
            {
                if (block != IntPtr.Zero) Native.DestroyEnvironmentBlock(block);
                foreach (var handle in new[] { copy, token, shell, input, output })
                    if (handle != IntPtr.Zero && handle != new IntPtr(-1)) Native.CloseHandle(handle);
            }
        }

        internal static void Report(Ask q, Dictionary<string, object> a)
        {
            int id = q.Number("job", 0, 1, 100000);
            var job = all.Find(delegate(Job x) { return x.Id == id; });
            if (job == null) throw new Refusal("job_missing", "There is no job " + id + " in this run.");
            if (q.Flag("stop") && Native.WaitForSingleObject(job.Handle, 0) != 0)
            {
                using (var kill = Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "taskkill.exe"),
                    "/PID " + job.Process + " /T /F") { UseShellExecute = false, CreateNoWindow = true }))
                    kill.WaitForExit(15000);
                if (Native.WaitForSingleObject(job.Handle, 3000) != 0) throw new Refusal("stop_failed", "Windows did not stop " + job.Name + ".");
                job.Stopped = true;
            }
            Describe(job, q.Number("ms", 0, 0, 20000), a);
        }

        static void Describe(Job job, int wait, Dictionary<string, object> a)
        {
            bool ended = Native.WaitForSingleObject(job.Handle, (uint)wait) == 0;
            if (ended && job.Source != null)
            {
                job.Source.Dispose();
                job.Source = null;
                File.Delete(Folder + ".job");
                job.Cancelled = File.Exists(Folder + ".cancel");
                File.Delete(Folder + ".cancel");
            }
            a["job"] = job.Id;
            a["name"] = job.Name;
            a["state"] = !ended ? "running" : job.Cancelled ? "cancelled" : job.Stopped ? "stopped" : "ended";
            a["seconds"] = (int)job.Watch.Elapsed.TotalSeconds;
            if (ended)
            {
                int code;
                if (Native.GetExitCodeProcess(job.Handle, out code)) a["exitCode"] = code;
                job.Watch.Stop();
            }
            bool cut;
            string text = Tail(job.Log, out cut);
            if (text.Length == 0) return;
            a["output"] = text;
            a["outputFile"] = Path.GetFileName(job.Log);
            if (cut) a["truncated"] = true;
        }

        // The end of the text. Programs write UTF-8 or the Windows code page.
        static string Tail(string path, out bool cut)
        {
            byte[] data;
            using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                int size = (int)Math.Min(file.Length, 16384);
                cut = file.Length > size;
                file.Seek(-size, SeekOrigin.End);
                data = new byte[size];
                int count = 0, n;
                while (count < size && (n = file.Read(data, count, size - count)) > 0) count += n;
            }
            int skip = 0;
            while (cut && skip < 4 && skip < data.Length && (data[skip] & 0xC0) == 0x80) skip++;
            string text;
            try { text = new UTF8Encoding(false, true).GetString(data, skip, data.Length - skip); }
            catch (DecoderFallbackException) { text = Encoding.GetEncoding(System.Globalization.CultureInfo.CurrentCulture.TextInfo.OEMCodePage).GetString(data); }
            text = Regex.Replace(text.Replace("\r\n", "\n"), @"[\p{Cc}\p{Cf}-[\n\t]]", "").Trim();
            if (text.Length <= 4000) return text;
            cut = true;
            text = text.Substring(text.Length - 4000);
            return Char.IsLowSurrogate(text[0]) ? text.Substring(1) : text;
        }

        // A folder travels as one archive. Unpack it next to the other files.
        internal static void Unpack(Ask q, Dictionary<string, object> a)
        {
            string source = Path.Combine(Folder, Path.GetFileName(q.Text("file"))), name = q.Text("folder");
            string target = Path.Combine(Folder, name);
            if (name.Length == 0 || name != Path.GetFileName(name) || name.Trim('.', ' ').Length == 0) throw new Refusal("invalid_request", "Give the folder a plain name.");
            if (Directory.Exists(target) || File.Exists(target)) throw new Refusal("guest_file_exists", name + " is already in the test VM for this run. Send it under a new name.");
            // The library refuses entries that would leave the target folder.
            ZipFile.ExtractToDirectory(source, target);
            Keep();
            File.Delete(source);
            a["folder"] = target;
            a["files"] = Directory.GetFiles(target, "*", SearchOption.AllDirectories).Length;
        }

        // Puts everything on the disk of the VM at once, so that a cut of the power in the
        // next second leaves the files whole. One call is as quick for 5,000 files as for one.
        // They have arrived in any case, so nothing fails when Windows refuses this.
        static void Keep()
        {
            var none = new Native.SECURITY_ATTRIBUTES { length = Marshal.SizeOf(typeof(Native.SECURITY_ATTRIBUTES)) };
            IntPtr disk = Native.CreateFile(@"\\.\" + Path.GetPathRoot(Folder).TrimEnd('\\'), 0x40000000, 3, ref none, 3, 0, IntPtr.Zero);
            if (disk == new IntPtr(-1)) return;
            Native.FlushFileBuffers(disk);
            Native.CloseHandle(disk);
        }

        // The service copies one plain file from the run folder. Put anything
        // else there first, under a temporary name.
        internal static void Pack(Ask q, Dictionary<string, object> a)
        {
            string path = Path.GetFullPath(Path.Combine(Folder, q.Text("path"))).TrimEnd('\\'), name = Path.GetFileName(path);
            bool folder = Directory.Exists(path);
            if (!folder && !File.Exists(path)) throw new Refusal("guest_file_missing", q.Text("path") + " is not in the test VM. Names without a folder are in the run folder " + Folder + ".");
            string stage = "fetch-" + Guid.NewGuid().ToString("N");
            if (folder)
            {
                stage += ".zip";
                ZipFile.CreateFromDirectory(path, Path.Combine(Folder, stage), CompressionLevel.Fastest, false);
                a["name"] = name + ".zip";
                a["file"] = stage;
                return;
            }
            a["name"] = name;
            bool direct = String.Equals(Path.GetDirectoryName(path), Folder, StringComparison.OrdinalIgnoreCase) &&
                Regex.IsMatch(name, @"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,119}\z") && !name.EndsWith(".");
            if (!direct)
                using (var from = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (var to = new FileStream(Path.Combine(Folder, stage), FileMode.CreateNew)) from.CopyTo(to);
            a["file"] = direct ? name : stage;
        }

        internal static void Unstage(Ask q)
        {
            string name = q.Text("file");
            if (!Regex.IsMatch(name, @"\Afetch-[a-f0-9]{32}(\.zip)?\z")) throw new Refusal("invalid_request", "This is not a temporary copy.");
            File.Delete(Path.Combine(Folder, name));
        }
    }
}
