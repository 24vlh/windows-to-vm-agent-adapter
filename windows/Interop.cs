// Build tool only. Writes typed declarations for the accessibility interface
// of Windows, so the helper needs no extra file in the test VM.
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;

internal sealed class Interop : ITypeLibImporterNotifySink
{
    [DllImport("oleaut32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void LoadTypeLibEx(string file, int how, [MarshalAs(UnmanagedType.Interface)] out object library);

    public void ReportEvent(ImporterEventKind kind, int code, string message) { }
    public Assembly ResolveRef(object library) { return null; }

    static int Main(string[] args)
    {
        if (args.Length != 1) return 2;
        Environment.CurrentDirectory = args[0];
        object library;
        LoadTypeLibEx(Path.Combine(Environment.SystemDirectory, "UIAutomationCore.dll"), 2, out library);
        const string name = "Interop.UIAutomationClient";
        new TypeLibConverter().ConvertTypeLibToAssembly(library, name + ".dll", TypeLibImporterFlags.None, new Interop(), null, null, name, null).Save(name + ".dll");
        return 0;
    }
}
