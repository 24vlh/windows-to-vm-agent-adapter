using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Net;
using System.Text.RegularExpressions;

namespace WindowsToVm
{
    // The pages that a window can open, and the question whether a newer version is out.
    // The program itself downloads nothing. The user does that in the browser.
    internal static class Web
    {
        internal const string Project = "https://github.com/24vlh/windows-to-vm-agent-adapter";
        internal const string Newest = Project + "/releases/latest";
        internal const string Connect = Project + "/blob/master/docs/Guide.md#connect-another-agent";
        internal const string WindowsFile = "https://www.microsoft.com/en-us/software-download/windows11";

        internal static Action<string> Browser = delegate(string page) { using (Process.Start(page)) { } };
        internal static void Open(string page)
        {
            try { Browser(page); }
            catch (Win32Exception) { StepWindow.Refuse(StepWindow.MainTitle, "Windows could not open a browser. The address is:\n" + page); }
        }

        // GitHub answers the address of the newest release with the address of its version.
        internal static string Ask()
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            var ask = (HttpWebRequest)WebRequest.Create(Newest);
            ask.Method = "HEAD";
            ask.AllowAutoRedirect = false;
            ask.UserAgent = Engine.ServiceName;
            ask.Timeout = 15000;
            using (var answer = ask.GetResponse()) return answer.Headers["Location"] ?? "";
        }

        // What to tell about the newest version: a text, and the words for the link to its page.
        internal static string[] Said(Func<string> ask, string mine)
        {
            string address;
            try { address = ask(); }
            catch (Exception ex) { return new[] { "GitHub did not answer: " + ex.GetBaseException().Message, "Try again" }; }
            var found = Regex.Match(address, @"\A" + Regex.Escape(Project) + @"/releases/tag/v(\d{1,5}\.\d{1,5}\.\d{1,5})\z");
            if (!found.Success) return new[] { "GitHub named no version.", "Open the page" };
            return new Version(found.Groups[1].Value) > new Version(mine) ? new[] { "Version " + found.Groups[1].Value + " is out.", "Open its page" } : new[] { "You have the newest version.", "" };
        }
    }
}
