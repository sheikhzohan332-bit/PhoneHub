// FS REMOTE launcher - starts PhoneHub.ps1 (downloads it first if this exe is on its own).
// The app updates itself from GitHub, so this exe never needs to change.
// Build: tools\build-exe.ps1
using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Reflection;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle("FS REMOTE")]
[assembly: AssemblyProduct("FS REMOTE")]
[assembly: AssemblyDescription("Run many Android phones on your PC")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

static class Launcher
{
    const string UpdateBase = "https://raw.githubusercontent.com/sheikhzohan332-bit/PhoneHub/main/";
    const string Title = "FS REMOTE";

    [STAThread]
    static int Main(string[] args)
    {
        try
        {
            string exeDir = AppDomain.CurrentDomain.BaseDirectory;
            string app = Path.Combine(exeDir, "PhoneHub.ps1");

            if (!File.Exists(app))
            {
                // Exe was copied on its own: keep the app in the user's AppData folder.
                string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "FS REMOTE");
                Directory.CreateDirectory(dir);
                app = Path.Combine(dir, "PhoneHub.ps1");
                if (!File.Exists(app))
                {
                    Download(app);
                }
            }

            var psi = new ProcessStartInfo();
            psi.FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(psi.FileName)) psi.FileName = "powershell.exe";
            psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + app + "\"";
            psi.WorkingDirectory = Path.GetDirectoryName(app);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            Process.Start(psi);
            return 0;
        }
        catch (Exception ex)
        {
            MessageBox.Show("Could not start FS REMOTE:\r\n\r\n" + ex.Message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    static void Download(string app)
    {
        ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072; // TLS 1.2
        string code;
        try
        {
            using (var wc = new WebClient())
            {
                wc.Encoding = Encoding.UTF8;
                wc.Headers[HttpRequestHeader.CacheControl] = "no-cache";
                code = wc.DownloadString(UpdateBase + "PhoneHub.ps1?t=" + DateTime.UtcNow.Ticks);
            }
        }
        catch (Exception ex)
        {
            throw new Exception("First start needs internet to download the app.\r\n(" + ex.Message + ")");
        }
        if (code.IndexOf("$AppVersion =", StringComparison.Ordinal) < 0)
            throw new Exception("The downloaded app file looks wrong. Try again later.");
        // UTF-8 with BOM so Windows PowerShell reads it correctly
        File.WriteAllText(app, code, new UTF8Encoding(true));
    }
}
