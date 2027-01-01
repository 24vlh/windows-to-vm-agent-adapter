using System;
using System.IO;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace WindowsToVm
{
    // The text is safe to show. It names what is wrong with the command.
    internal sealed class RequestException : Exception
    {
        internal RequestException(string message) : base(message) { }
    }

    internal sealed class Request
    {
        public string Action = "status", Owner = "", FileName = "", Hash = "", Agent = "", Machine = "";
        public bool Discard;
        public long Size;
        // Only local administrator code sets these. They never cross the pipe.
        public string Run = "", Destination = "";
        // Every agent says its own name. A plain terminal has none.
        internal static readonly Regex Names = new Regex(@"\A([\p{L}\p{N}][\p{L}\p{M}\p{N} ._()+&'-]{0,39})?\z", RegexOptions.CultureInvariant);
        static readonly string[] Actions = { "list", "status", "acquire", "restore", "restore-wsl", "start", "restart", "shutdown",
                                             "stop", "release", "reconcile", "push", "pull", "exec", "desktop", "screenshot", "desktop-check", "cancel", "waiting" };
        // The longest time that one question may wait in the service. A client asks again.
        internal const int Patience = 20000;
        // Only acquire -Wait and the native tools send these two. wait takes a place in line. stay
        // asks again and only keeps it, so that a session that gave up its place between two
        // questions does not get a new one.
        internal bool Waits { get { return Action == "wait" || Action == "stay"; } }

        public void Validate()
        {
            Guid owner;
            // Only the native tools send "ui". Its request follows separately.
            if (Array.IndexOf(Actions, Action) < 0 && Action != "ui" && !Waits)
                throw new RequestException("Unknown command. Use one of: " + String.Join(", ", Actions) + ".");
            if (((Action != "status" && Action != "list" && Action != "waiting") || Owner.Length != 0) &&
                (!Guid.TryParseExact(Owner, "D", out owner) || owner == Guid.Empty || Owner.Length != 36))
                throw new RequestException("No valid session ID was found. An agent that names no session, and a plain terminal, set CVM_OWNER to a new UUID first.");
            if (!Names.IsMatch(Agent)) throw new RequestException("The name of the agent in CVM_AGENT can have up to 40 letters, digits, spaces and plain signs.");
            if (Machine.Length > 100 || Regex.IsMatch(Machine, @"[|\p{C}]")) throw new RequestException("The name of the VM is too long or has characters that cannot be used here. Use its ID from list.");
            if ((Action == "list" || Action == "waiting") && Machine.Length != 0) throw new RequestException(Action + " shows every VM. Leave -VM out.");
            if (Discard && Action != "acquire" && Action != "wait" && Action != "restore" && Action != "restore-wsl" && Action != "stop" && Action != "shutdown")
                throw new RequestException("-Discard is only for acquire, restore, restore-wsl, stop and shutdown.");
            bool file = Action == "push" || Action == "pull" || Action == "exec" || Action == "desktop" || Action == "screenshot";
            if (file)
            {
                if (!Regex.IsMatch(FileName, @"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,119}\z") || FileName.EndsWith(".") ||
                    Regex.IsMatch(FileName, @"^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|$)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant))
                    throw new RequestException(FileName.Length == 0 ? Action + " needs a file name. Add -FileName NAME."
                        : "Use a plain file name of up to 120 letters, digits, dots, underscores or hyphens, without a folder.");
            }
            else if (FileName.Length != 0) throw new RequestException(Action + " does not take -FileName.");
            if (Action == "screenshot" && !FileName.EndsWith(".png", StringComparison.OrdinalIgnoreCase))
                throw new RequestException("The screenshot name must end in .png.");
            if (Action == "exec" || Action == "desktop")
            {
                if (!FileName.EndsWith(".ps1", StringComparison.OrdinalIgnoreCase))
                    throw new RequestException(Action + " runs a PowerShell file. The name must end in .ps1.");
                if (!Regex.IsMatch(Hash, @"\A[A-Fa-f0-9]{64}\z"))
                    throw new RequestException(Action + " needs the script's SHA-256. Add -Sha256 with the value that push returned.");
            }
            else if (Hash.Length != 0) throw new RequestException(Action + " does not take -Sha256.");
            // For these two it is their time in milliseconds.
            if (Waits && (Size < 0 || Size > Patience)) throw new RequestException("One question waits for up to " + Patience / 1000 + " seconds.");
            if (Size < 0 || Size > Wire.Limit || (Action != "push" && !Waits && Size != 0)) throw new RequestException("The file is larger than 1 GB.");
        }

        public string Header()
        {
            Validate();
            return String.Join("|", "3", Action, Owner, Agent, FileName, Hash, Discard ? "1" : "0",
                               Size.ToString(System.Globalization.CultureInfo.InvariantCulture), Machine);
        }

        public static Request Parse(string header)
        {
            string[] fields = header.Split('|');
            if (fields.Length != 9 || fields[0] != "3" || (fields[6] != "0" && fields[6] != "1"))
                throw new InvalidDataException();
            var value = new Request { Action = fields[1], Owner = fields[2], Agent = fields[3], FileName = fields[4], Hash = fields[5],
                                      Discard = fields[6] == "1", Size = Int64.Parse(fields[7], System.Globalization.CultureInfo.InvariantCulture), Machine = fields[8] };
            if (value.Header() != header) throw new InvalidDataException();
            return value;
        }
    }

    // One bounded request per connection. Never deserialize client objects.
    internal static class Wire
    {
        internal const long Limit = 1024L * 1024 * 1024;
        // One request to the helper, its answer, and its picture.
        internal const int AskLimit = 1048576, AnswerLimit = 8388608, PictureLimit = 134217728;
        static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);

        static void Read(PipeStream pipe, byte[] buffer, int count, int wait)
        {
            int offset = 0;
            while (offset != count)
            {
                var read = pipe.ReadAsync(buffer, offset, count - offset);
                if (!read.Wait(wait)) throw new TimeoutException("Timed out reading a pipe frame.");
                int n = read.Result;
                if (n == 0) throw new EndOfStreamException();
                offset += n;
            }
        }

        static void Write(PipeStream pipe, byte[] buffer, int count)
        {
            var write = pipe.WriteAsync(buffer, 0, count);
            if (!write.Wait(30000)) throw new TimeoutException("Timed out writing a pipe frame.");
        }

        internal static void Send(PipeStream pipe, string value) { Send(pipe, Utf8.GetBytes(value)); }

        internal static void Send(PipeStream pipe, byte[] data)
        {
            Write(pipe, BitConverter.GetBytes(data.Length), 4);
            Write(pipe, data, data.Length);
        }

        internal static string Receive(PipeStream pipe, bool request)
        {
            byte[] data = Receive(pipe, request ? 1024 : 1048576, request ? 10000 : 600000);
            if (data.Length == 0) throw new InvalidDataException();
            return Utf8.GetString(data);
        }

        internal static byte[] Receive(PipeStream pipe, int limit, int wait)
        {
            byte[] size = new byte[4];
            Read(pipe, size, size.Length, wait);
            int length = BitConverter.ToInt32(size, 0);
            if (length < 0 || length > limit) throw new InvalidDataException();
            byte[] data = new byte[length];
            Read(pipe, data, length, 10000);
            return data;
        }

        internal static string Decode(byte[] data) { return Utf8.GetString(data); }
        internal static byte[] Encode(string text) { return Utf8.GetBytes(text); }

        // The byte stream is also the receipt input. Rereading a large WSL
        // file after receiving the reply can outlive the server's ACK wait.
        internal static string Transfer(PipeStream pipe, FileStream file, long size, bool uploadToPipe, bool verify = false)
        {
            if (size < 0 || size > Limit) throw new InvalidDataException();
            byte[] bytes = new byte[65536];
            using (var sha = verify ? SHA256.Create() : null)
            {
                while (size > 0)
                {
                    int n = (int)Math.Min(size, bytes.Length);
                    if (uploadToPipe)
                    {
                        n = file.Read(bytes, 0, n);
                        if (n == 0) throw new EndOfStreamException();
                        Write(pipe, bytes, n);
                    }
                    else
                    {
                        Read(pipe, bytes, n, 30000);
                        file.Write(bytes, 0, n);
                    }
                    if (sha != null) sha.TransformBlock(bytes, 0, n, null, 0);
                    size -= n;
                }
                if (sha == null) return null;
                sha.TransformFinalBlock(bytes, 0, 0);
                return BitConverter.ToString(sha.Hash).Replace("-", "");
            }
        }

        internal static string Digest(FileStream stream)
        {
            stream.Position = 0;
            using (var sha = SHA256.Create())
                return BitConverter.ToString(sha.ComputeHash(stream)).Replace("-", "");
        }
    }
}
