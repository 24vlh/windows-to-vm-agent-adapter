using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace WindowsToVm
{
    // This program once more, after the approval of Windows, for one step.
    internal sealed class Approved
    {
        readonly Task<int> ended;

        Approved(Process process)
        {
            ended = Task.Factory.StartNew((Func<int>)delegate { using (process) { process.WaitForExit(); return process.ExitCode; } },
                                          CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        }

        // Opens the approved window. It fails when the user does not approve. Only the
        // installed file gets an approval, because no program of the user can change that one.
        internal static Approved Start(string words)
        {
            // The approved window gets a fresh environment, so it is told where to look for a
            // Windows file and where new VMs go.
            if (words.StartsWith("--new")) words += " " + Program.From(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), Environment.GetEnvironmentVariable("HYPERV_ISO_DIR"));
            StepWindow.Starting = true;
            try { return new Approved(Process.Start(new ProcessStartInfo(Engine.Window, words) { UseShellExecute = true, Verb = "runas", WorkingDirectory = Environment.SystemDirectory })); }
            finally { StepWindow.Starting = false; }
        }

        // What to tell when Start failed: a title and a text.
        internal static string[] Problem(Exception ex)
        {
            var refusal = ex as Win32Exception;
            return refusal == null || refusal.NativeErrorCode != 1223
                ? new[] { "Windows could not continue", "Windows reported: " + ex.Message }
                : new[] { "Windows did not get your approval", "Nothing was changed. Try again and choose Yes when Windows asks." };
        }

        // 0 done, 1 closed, 3 Windows has to restart, 4 the program is damaged, 5 stopped and removed.
        internal int Wait()
        {
            try { return ended.Result; }
            catch (AggregateException) { return 1; }
        }
    }

    // While the approved window creates a VM out of sight, it tells the main window
    // here how far it is. It takes only the word "stop" back. Before that it can ask the
    // main window for the page with the Windows file.
    internal sealed class Report : IDisposable
    {
        const int Longest = 2000;
        readonly PipeStream pipe;
        readonly object writing = new object();
        Report(PipeStream pipe) { this.pipe = pipe; }

        // The main window opens the pipe before it starts the approved one.
        internal static Report Listen(string name, Action<string[]> heard)
        {
            var rules = new PipeSecurity();
            rules.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.NetworkSid, null), PipeAccessRights.FullControl, AccessControlType.Deny));
            rules.AddAccessRule(new PipeAccessRule(WindowsIdentity.GetCurrent().User, PipeAccessRights.FullControl, AccessControlType.Allow));
            var server = new NamedPipeServerStream(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 0, 0, rules);
            var report = new Report(server);
            report.Read(delegate { server.WaitForConnection(); }, heard, delegate { });
            return report;
        }

        // The approved side. Any program of the user could own a pipe, so it gets no
        // right to act with this approval. Without an answer the window stays visible.
        internal static Report Open(string name, Action<string[]> heard, Action ended)
        {
            var client = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous, TokenImpersonationLevel.Anonymous);
            try { client.Connect(5000); }
            catch (Exception ex)
            {
                client.Dispose();
                if (ex is IOException || ex is TimeoutException || ex is UnauthorizedAccessException) return null;
                throw;
            }
            var report = new Report(client);
            report.Read(delegate { }, heard, ended);
            return report;
        }

        void Read(Action begin, Action<string[]> heard, Action ended)
        {
            new Thread(delegate()
            {
                try
                {
                    begin();
                    var line = new MemoryStream();
                    for (int one; (one = pipe.ReadByte()) >= 0; )
                    {
                        if (one != '\n') { if (line.Length == Longest) break; line.WriteByte((byte)one); continue; }
                        heard(Encoding.UTF8.GetString(line.ToArray()).Split('\t'));
                        line.SetLength(0);
                    }
                }
                // The other side is gone, or the window was closed.
                catch (IOException) { } catch (InvalidOperationException) { } catch (OperationCanceledException) { }
                ended();
            }) { IsBackground = true }.Start();
        }

        internal void Send(params string[] parts)
        {
            for (int i = 0; i < parts.Length; i++) parts[i] = parts[i].Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' ');
            var line = Encoding.UTF8.GetBytes(String.Join("\t", parts) + "\n");
            try { lock (writing) pipe.Write(line, 0, line.Length); }
            catch (IOException) { } catch (InvalidOperationException) { }
        }

        public void Dispose() { pipe.Dispose(); }
    }
}
