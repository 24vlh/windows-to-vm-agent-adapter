using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;

namespace WindowsToVm
{
    // What Windows Installer cannot give the service by itself: its private folder, the
    // user whom it answers and the right to use Hyper-V. The package starts these steps
    // from the program folder as the system. A repair uses the first one too.
    internal static class Rights
    {
        const string HyperVGroup = "S-1-5-32-578";

        [DllImport("Netapi32.dll", CharSet = CharSet.Unicode)]
        static extern int NetLocalGroupAddMembers(string server, string group, int level, ref IntPtr member, int entries);
        [DllImport("Netapi32.dll", CharSet = CharSet.Unicode)]
        static extern int NetLocalGroupDelMembers(string server, string group, int level, ref IntPtr member, int entries);

        // Windows makes the account of a service from its name. So it is known before the
        // service is installed and after it is gone.
        internal static SecurityIdentifier Account(string service)
        {
            using (var hash = SHA1.Create())
            {
                var part = hash.ComputeHash(Encoding.Unicode.GetBytes(service.ToUpperInvariant()));
                var id = new StringBuilder("S-1-5-80");
                for (int i = 0; i < part.Length; i += 4) id.Append('-').Append(BitConverter.ToUInt32(part, i));
                return new SecurityIdentifier(id.ToString());
            }
        }

        // True when this changed something.
        static bool SetMembership(bool add)
        {
            string name;
            // Without Hyper-V this group can be missing. The repair after Hyper-V is on finds it.
            try { name = new SecurityIdentifier(HyperVGroup).Translate(typeof(NTAccount)).Value; }
            catch (IdentityNotMappedException) { return false; }
            string group = name.Substring(name.IndexOf('\\') + 1);
            var service = Account(Engine.ServiceName);
            var bytes = new byte[service.BinaryLength];
            service.GetBinaryForm(bytes, 0);
            var handle = GCHandle.Alloc(bytes, GCHandleType.Pinned);
            try
            {
                IntPtr pointer = handle.AddrOfPinnedObject();
                int result = add ? NetLocalGroupAddMembers(null, group, 0, ref pointer, 1)
                                 : NetLocalGroupDelMembers(null, group, 0, ref pointer, 1);
                // Windows says so when the member is already there or already gone.
                if (result == (add ? 1378 : 1377)) return false;
                if (result != 0) throw new InvalidOperationException("Service group operation failed with Windows code " + result);
                return true;
            }
            finally { handle.Free(); }
        }

        // The passwords of the VMs lie in this folder. Nobody else may read it.
        static void MakeRoom()
        {
            var rules = new DirectorySecurity();
            rules.SetAccessRuleProtection(true, false);
            Action<IdentityReference, FileSystemRights> allow = delegate(IdentityReference who, FileSystemRights what)
            {
                rules.AddAccessRule(new FileSystemAccessRule(who, what, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            };
            allow(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null), FileSystemRights.FullControl);
            allow(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null), FileSystemRights.FullControl);
            allow(Account(Engine.ServiceName), FileSystemRights.Modify);
            if (!Directory.Exists(Engine.Data)) { Directory.CreateDirectory(Engine.Data, rules); return; }
            if (IsLink(Engine.Data)) throw new InvalidOperationException("Unexpected link in the installation path.");
            Directory.SetAccessControl(Engine.Data, rules);
        }

        // user: whom the service answers. An installation names its user, and an update or a
        // repair keeps the one who is there. True when the service has a right that it did not
        // have when it started.
        internal static bool Give(string user, bool own)
        {
            // Accounts of this PC, of a domain and of Microsoft Entra. Never the system or a group.
            if (!user.StartsWith("S-1-5-21-") && !user.StartsWith("S-1-12-1-")) throw new ArgumentException("This is no user.");
            MakeRoom();
            string file = Path.Combine(Engine.Data, "operator.sid");
            if (own || !File.Exists(file) || new FileInfo(file).Length == 0) File.WriteAllText(file, new SecurityIdentifier(user).Value);
            return SetMembership(true);
        }

        // Everything that the service had. The VMs and their files lie elsewhere.
        static void Take()
        {
            // Somebody can tell Windows Installer to go on although the service did not stop.
            try { using (var service = new ServiceController(Engine.ServiceName)) if (service.Status != ServiceControllerStatus.Stopped) throw new ApplicationException("The service is still running."); }
            catch (InvalidOperationException) { /* It is gone. */ }
            SetMembership(false);
            if (Directory.Exists(Engine.Data) && !IsLink(Engine.Data)) Clear(Engine.Data);
        }

        // A first installation that did not finish. Connections from before stay.
        static void Undo()
        {
            if (Machines.All().Count == 0) Take(); else SetMembership(false);
        }

        static bool IsLink(string path) { return (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0; }

        // Removes what the adapter made and nothing else: its files, the folder of each VM
        // and the copies of its runs. A link or a folder that somebody else made stays.
        internal static void Clear(string room)
        {
            foreach (string path in Directory.GetFileSystemEntries(room))
            {
                if (IsLink(path)) continue;
                if (!Directory.Exists(path)) { File.Delete(path); continue; }
                string name = Path.GetFileName(path);
                if (Machines.IsKey(name) || name == "Exchange") Clear(path);
            }
            if (Directory.GetFileSystemEntries(room).Length == 0) Directory.Delete(room);
        }

        // The log of Windows Installer shows the number that comes back.
        internal static int Run(string[] args)
        {
            try
            {
                string step = args.Length > 1 ? args[1] : "";
                if (args.Length == 3 && (step == "give" || step == "own")) Give(args[2], step == "own");
                else if (args.Length == 2 && step == "take") Take();
                else if (args.Length == 2 && step == "undo") Undo();
                else return 2;
                return 0;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine(ex.Message);
                return ex.GetBaseException().HResult;
            }
        }
    }
}
