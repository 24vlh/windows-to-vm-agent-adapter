using System;
using System.Collections.Generic;
using System.IO;
using System.Management.Automation;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.ServiceProcess;
using Microsoft.Win32;

namespace WindowsToVm
{
    // The steps that need the approval of Windows, apart from Windows Installer: Hyper-V,
    // the VMs and a service that somebody switched off.
    internal static class Setup
    {
        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool WTSQuerySessionInformation(IntPtr server, int session, int kind, out IntPtr text, out int bytes);
        [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr memory);

        static string Session(int kind)
        {
            IntPtr text; int bytes;
            if (!WTSQuerySessionInformation(IntPtr.Zero, -1, kind, out text, out bytes)) return "";
            try { return Marshal.PtrToStringUni(text) ?? ""; } finally { WTSFreeMemory(text); }
        }

        // An approval with another account's password must not make that account
        // the owner of the test VM.
        internal static bool SameUser()
        {
            string user = Session(5), domain = Session(7);
            if (user.Length == 0) return false;
            return new NTAccount(domain, user).Translate(typeof(SecurityIdentifier)).Equals(WindowsIdentity.GetCurrent().User);
        }

        // Runs one step of Prepare.ps1.
        internal static System.Collections.Hashtable Step(string step, System.Collections.Hashtable given, PSCredential credential,
                                                          Action<string> tell, Func<string, PSCredential> ask)
        {
            return Engine.Prepare(step, given, credential, tell, ask, Repair);
        }

        static FileStream Hold(string room)
        {
            try { return File.Open(Path.Combine(room, "operation.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
            catch (IOException) { throw Coded("busy", "An agent uses a test VM at this moment. Let it finish, then try again."); }
        }

        // The user no longer wants this VM, or somebody deleted it. Hyper-V keeps it.
        internal static void Drop(string id)
        {
            var machine = new Machine { Key = new Guid(id).ToString("N") };
            if (!Directory.Exists(machine.Root)) return;
            using (Hold(machine.Root))
            {
                if (Engine.Reserved(machine)) throw Coded("busy", "An agent session has reserved " + machine.Name + ". Let it finish, then try again. If that session is gone, end the test in the test VM.");
                File.Delete(Path.Combine(machine.Root, "binding.json"));
            }
            Rights.Clear(machine.Root);
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool ChangeServiceConfig(SafeHandle service, uint type, uint start, uint error, string path, string group, IntPtr tag, string needs, string account, string password, string title);

        // Starts a service that is switched off, and gives it a right that it lacks. Its
        // files and its entry in Windows come from the package, which repairs them itself.
        static void Repair()
        {
            string path, account;
            using (var key = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\" + Engine.ServiceName))
            {
                path = key == null ? "" : key.GetValue("ImagePath") as string ?? "";
                account = key == null ? "" : key.GetValue("ObjectName") as string ?? "";
            }
            if (!Same(path, "\"" + Engine.Installed + "\" service") || !Same(account, Engine.Account) || !File.Exists(Engine.Installed)) throw Coded("damaged", "The Windows service or its program is missing.");
            bool added = Rights.Give(WindowsIdentity.GetCurrent().User.Value, false);
            try
            {
                using (var service = new ServiceController(Engine.ServiceName))
                {
                    const uint keep = 0xFFFFFFFF, automatic = 2;
                    if (service.StartType != ServiceStartMode.Automatic && !ChangeServiceConfig(service.ServiceHandle, keep, automatic, keep, null, null, IntPtr.Zero, null, null, null, null))
                        throw new System.ComponentModel.Win32Exception();
                    // A service gets the rights of its groups when it starts.
                    if (added && service.Status == ServiceControllerStatus.Running && service.CanStop)
                    {
                        service.Stop();
                        service.WaitForStatus(ServiceControllerStatus.Stopped, TimeSpan.FromSeconds(30));
                    }
                    if (service.Status == ServiceControllerStatus.Stopped) service.Start();
                    service.WaitForStatus(ServiceControllerStatus.Running, TimeSpan.FromSeconds(30));
                }
            }
            catch (Exception ex) { throw Coded("damaged", "The Windows service does not start. Windows reported: " + ex.GetBaseException().Message.Replace("%1", "cvm.exe")); }
        }

        static bool Same(string one, string other) { return String.Equals(one, other, StringComparison.OrdinalIgnoreCase); }

        // The window offers the next step for a code that it knows.
        static Exception Coded(string code, string text)
        {
            var error = new InvalidOperationException(text);
            error.Data["CvmCode"] = code;
            return error;
        }
    }
}
