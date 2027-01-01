// Runs in the signed-in console of the test VM during one test run. The
// adapter service sends one request at a time through a local pipe. There is
// no network access, and the program ends when the VM shuts down.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace WindowsToVmGuest
{
    // The text is shown to the agent. It says what to do next.
    internal sealed class Refusal : Exception
    {
        internal readonly string Code;
        internal Refusal(string code, string text) : base(text) { Code = code; }
    }

    // Typed access to one request. A wrong value is a refusal, never a guess.
    internal sealed class Ask
    {
        readonly Dictionary<string, object> values;
        internal Ask(Dictionary<string, object> source) { values = source; }

        internal bool Has(string key) { object v; return values.TryGetValue(key, out v) && v != null; }

        internal string Text(string key)
        {
            object v;
            if (!values.TryGetValue(key, out v) || v == null) return "";
            if (v is string) return (string)v;
            throw new Refusal("invalid_request", key + " must be text.");
        }

        internal int Number(string key, int otherwise, int least, int most)
        {
            object v;
            if (!values.TryGetValue(key, out v) || v == null) return otherwise;
            double n;
            if (v is int) n = (int)v;
            else if (v is decimal) n = (double)(decimal)v;
            else if (v is double) n = (double)v;
            else throw new Refusal("invalid_request", key + " must be a number.");
            if (n != Math.Floor(n) || n < least || n > most)
                throw new Refusal("invalid_request", key + " must be a whole number from " + least + " to " + most + ".");
            return (int)n;
        }

        internal bool Flag(string key)
        {
            object v;
            if (!values.TryGetValue(key, out v) || v == null) return false;
            if (v is bool) return (bool)v;
            throw new Refusal("invalid_request", key + " must be true or false.");
        }
    }

    internal static class Helper
    {
        static byte[] Act(Ask q, Dictionary<string, object> a)
        {
            string op = q.Text("op");
            switch (op)
            {
                case "job": Jobs.Report(q, a); return null;
                case "unpack": Jobs.Unpack(q, a); return null;
                case "pack": Jobs.Pack(q, a); return null;
                case "unstage": Jobs.Unstage(q); return null;
            }
            string keys = op == "key" ? q.Text("keys").Trim() : "";
            if ((keys.Equals("Escape", StringComparison.OrdinalIgnoreCase) || keys.Equals("Esc", StringComparison.OrdinalIgnoreCase)) && Screen.Asks())
            {
                Screen.Deny();
                a["denied"] = true;
                return null;
            }
            Screen.Ready();
            switch (op)
            {
                case "ready":
                    a["width"] = Native.GetSystemMetrics(0);
                    a["height"] = Native.GetSystemMetrics(1);
                    return null;
                case "see": return Screen.See(q, a);
                case "front": a["front"] = Screen.InFront(); return null;
                case "save": Screen.Save(Jobs.Folder, q.Text("file")); return null;
                case "click": Input.Click(q, a); return null;
                case "type": Input.Type(q, a); return null;
                case "key": Input.Press(q, a); return null;
                case "window": Screen.Arrange(q, a); return null;
                case "run": Jobs.Start(q, a); return null;
                case "wait": Screen.Wait(q, a); return null;
            }
            throw new Refusal("invalid_request", "The helper does not know this request.");
        }

        static byte[] Read(Stream stream, int count)
        {
            var data = new byte[count];
            for (int i = 0; i < count; )
            {
                int n = stream.Read(data, i, count - i);
                if (n <= 0) throw new EndOfStreamException();
                i += n;
            }
            return data;
        }

        static void Serve(Stream pipe)
        {
            var json = new JavaScriptSerializer { MaxJsonLength = 8000000 };
            while (true)
            {
                int size = BitConverter.ToInt32(Read(pipe, 4), 0);
                if (size <= 0 || size > 1048576) return;
                string text = Encoding.UTF8.GetString(Read(pipe, size));
                var result = new Dictionary<string, object>();
                var answer = new Dictionary<string, object> { { "ok", true }, { "code", "ok" }, { "result", result } };
                byte[] picture = null;
                var watch = Stopwatch.StartNew();
                try { picture = Act(new Ask(json.Deserialize<Dictionary<string, object>>(text)), result); }
                catch (Refusal e)
                {
                    answer["ok"] = false;
                    answer["code"] = e.Code;
                    answer["message"] = e.Message;
                }
                catch (Exception e)
                {
                    answer["ok"] = false;
                    answer["code"] = "helper_error";
                    answer["message"] = "The test VM could not do this (" + e.GetType().Name + ": " + e.Message + ").";
                }
                result["ms"] = (int)watch.ElapsedMilliseconds;
                picture = picture ?? new byte[0];
                byte[] body = Encoding.UTF8.GetBytes(json.Serialize(answer));
                var all = new byte[8 + body.Length + picture.Length];
                BitConverter.GetBytes(body.Length).CopyTo(all, 0);
                BitConverter.GetBytes(picture.Length).CopyTo(all, 4);
                body.CopyTo(all, 8);
                picture.CopyTo(all, 8 + body.Length);
                pipe.Write(all, 0, all.Length);
                pipe.Flush();
            }
        }

        [MTAThread]
        static int Main(string[] args)
        {
            Guid name;
            if (args.Length != 2 || !Guid.TryParseExact(args[0], "N", out name) || !Directory.Exists(args[1])) return 2;
            // Pictures, control positions and clicks all use real pixels.
            Native.SetProcessDpiAwarenessContext(new IntPtr(-4));
            Jobs.Folder = args[1];
            var access = new PipeSecurity();
            access.SetAccessRuleProtection(true, false);
            access.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.NetworkSid, null),
                PipeAccessRights.FullControl, AccessControlType.Deny));
            access.AddAccessRule(new PipeAccessRule(WindowsIdentity.GetCurrent().User, PipeAccessRights.FullControl, AccessControlType.Allow));
            while (true)
            {
                using (var pipe = new NamedPipeServerStream("VmAgentHelper-" + args[0], PipeDirection.InOut, 1,
                    PipeTransmissionMode.Byte, PipeOptions.None, 65536, 1048576, access))
                {
                    pipe.WaitForConnection();
                    try { Serve(pipe); }
                    catch (IOException) { /* The service closed the connection. It can connect again. */ }
                }
            }
        }
    }
}
