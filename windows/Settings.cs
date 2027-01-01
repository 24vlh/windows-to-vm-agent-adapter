using System;
using System.IO;
using System.Threading;

namespace WindowsToVm
{
    // The settings of a VM are always replaced as a whole. While Windows does
    // that, the file is locked or looks missing for a moment.
    public static class Settings
    {
        public static string Read(string path)
        {
            for (int left = 50; ; left--)
            {
                try
                {
                    using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    using (var reader = new StreamReader(file)) return reader.ReadToEnd();
                }
                catch (IOException) { if (left == 0) throw; }
                catch (UnauthorizedAccessException) { if (left == 0) throw; }
                Thread.Sleep(10);
            }
        }
    }
}
