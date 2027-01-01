using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace WindowsToVm
{
    // The package that installed this program. Windows Installer keeps it, repairs the
    // program with it and removes it.
    internal static class Product
    {
        // Names the product for ever. Windows finds every version by it.
        internal const string Family = "{6E46D1DE-4E37-45AC-83BB-E036465DC9A3}";

        [DllImport("msi.dll", CharSet = CharSet.Unicode)]
        static extern uint MsiEnumRelatedProducts(string family, uint reserved, uint index, StringBuilder product);

        // Lets Windows Installer "repair" or "uninstall" it. The user has chosen that in the
        // program, so no page asks again.
        internal static void Open(string way)
        {
            var product = new StringBuilder(39);
            if (MsiEnumRelatedProducts(Family, 0, 0, product) != 0)
            {
                StepWindow.Refuse(StepWindow.MainTitle, "Windows does not know this installation. Open the setup file of this version again. It can repair and uninstall the program.");
                return;
            }
            string words = way == "repair" ? "REINSTALL=ALL DOING=Repairing DID=repair" : "REMOVE=ALL DOING=Uninstalling DID=remove";
            using (Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "msiexec.exe"), "/i " + product + " " + words)
                { UseShellExecute = false, WorkingDirectory = Environment.SystemDirectory })) { }
        }
    }
}
