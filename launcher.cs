using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

internal static class Program
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct SHELLEXECUTEINFO
    {
        public int cbSize;
        public uint fMask;
        public IntPtr hwnd;
        [MarshalAs(UnmanagedType.LPWStr)] public string lpVerb;
        [MarshalAs(UnmanagedType.LPWStr)] public string lpFile;
        [MarshalAs(UnmanagedType.LPWStr)] public string lpParameters;
        [MarshalAs(UnmanagedType.LPWStr)] public string lpDirectory;
        public int nShow;
        public IntPtr hInstApp;
        public IntPtr lpIDList;
        [MarshalAs(UnmanagedType.LPWStr)] public string lpClass;
        public IntPtr hkeyClass;
        public uint dwHotKey;
        public IntPtr hIconOrMonitor;
        public IntPtr hProcess;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool ShellExecuteEx(ref SHELLEXECUTEINFO info);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern int SHParseDisplayName(string pszName, IntPtr pbc, out IntPtr ppidl, uint sfgaoIn, out uint psfgaoOut);

    [DllImport("shell32.dll")]
    private static extern int SHOpenFolderAndSelectItems(IntPtr pidlFolder, uint cidl, IntPtr apidl, uint dwFlags);

    [DllImport("shell32.dll")]
    private static extern void ILFree(IntPtr pidl);

    [DllImport("kernel32.dll")]
    private static extern uint SetErrorMode(uint mode);

    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);

    private static StringBuilder openLog = new StringBuilder();

    private static void LogProcessContext()
    {
        openLog.AppendLine("user=" + Environment.UserName + " session=" + Process.GetCurrentProcess().SessionId + " 64bit=" + Environment.Is64BitProcess);
        try
        {
            openLog.AppendLine("explorer_processes=" + Process.GetProcessesByName("explorer").Length);
        }
        catch (Exception ex)
        {
            openLog.AppendLine("explorer process check failed: " + ex.Message);
        }
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = "whoami.exe";
            psi.Arguments = "/groups";
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            using (Process proc = Process.Start(psi))
            {
                string output = proc.StandardOutput.ReadToEnd();
                proc.WaitForExit(3000);
                string[] lines = output.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < lines.Length; i++)
                {
                    string line = lines[i];
                    if (line.IndexOf("Mandatory Label", StringComparison.OrdinalIgnoreCase) >= 0 || line.IndexOf("S-1-5-32-544", StringComparison.OrdinalIgnoreCase) >= 0)
                        openLog.AppendLine("context: " + line.Trim());
                }
            }
        }
        catch (Exception ex)
        {
            openLog.AppendLine("whoami failed: " + ex.Message);
        }
    }

    private static int TryShellExecute(string path, string verb, uint mask)
    {
        SHELLEXECUTEINFO info = new SHELLEXECUTEINFO();
        info.cbSize = Marshal.SizeOf(typeof(SHELLEXECUTEINFO));
        info.fMask = mask;
        info.lpVerb = verb;
        info.lpFile = path;
        info.nShow = 1;
        uint oldMode = SetErrorMode(0x0003u | 0x8000u);
        try
        {
            bool ok = ShellExecuteEx(ref info);
            if (ok)
            {
                if (info.hProcess != IntPtr.Zero) CloseHandle(info.hProcess);
                return 0;
            }
            int err = Marshal.GetLastWin32Error();
            openLog.AppendLine("ShellExecuteEx verb=" + (verb ?? "<default>") + " mask=0x" + mask.ToString("X") + " -> error " + err);
            return err;
        }
        catch (Exception ex)
        {
            openLog.AppendLine("ShellExecuteEx verb=" + (verb ?? "<default>") + " mask=0x" + mask.ToString("X") + " -> exception " + ex.GetType().Name + ": " + ex.Message);
            return 1;
        }
        finally
        {
            SetErrorMode(oldMode);
        }
    }

    private static int TryOpenFolderAndSelect(string path)
    {
        uint oldMode = SetErrorMode(0x0003u | 0x8000u);
        try
        {
            IntPtr pidl;
            uint attrs;
            int hr = SHParseDisplayName(path, IntPtr.Zero, out pidl, 0, out attrs);
            if (hr != 0)
            {
                openLog.AppendLine("SHParseDisplayName -> HRESULT 0x" + hr.ToString("X8"));
                return hr == 0 ? 1 : hr;
            }
            try
            {
                hr = SHOpenFolderAndSelectItems(pidl, 0, IntPtr.Zero, 0);
                openLog.AppendLine("SHOpenFolderAndSelectItems -> HRESULT 0x" + hr.ToString("X8"));
                return hr == 0 ? 0 : hr;
            }
            finally
            {
                ILFree(pidl);
            }
        }
        catch (Exception ex)
        {
            openLog.AppendLine("SHOpenFolderAndSelectItems -> exception " + ex.GetType().Name + ": " + ex.Message);
            return 1;
        }
        finally
        {
            SetErrorMode(oldMode);
        }
    }

    private static int TryExplorerProcess(string path)
    {
        uint oldMode = SetErrorMode(0x0003u | 0x8000u);
        try
        {
            string explorer = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
            if (!File.Exists(explorer))
            {
                openLog.AppendLine("explorer.exe not found");
                return 2;
            }
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = explorer;
            psi.Arguments = "\"" + path + "\"";
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            Process proc = Process.Start(psi);
            if (proc == null)
            {
                openLog.AppendLine("explorer.exe start returned null");
                return 1;
            }
            bool exited = proc.WaitForExit(2500);
            if (!exited)
            {
                openLog.AppendLine("explorer.exe still running (probably opened a window)");
                return 0;
            }
            int code = proc.ExitCode;
            openLog.AppendLine("explorer.exe exited code " + code);
            return code == 0 ? 0 : 1;
        }
        catch (Exception ex)
        {
            openLog.AppendLine("explorer.exe -> exception " + ex.GetType().Name + ": " + ex.Message);
            return 1;
        }
        finally
        {
            SetErrorMode(oldMode);
        }
    }

    /// <summary>
    /// Open a folder without runtime compilation, COM or %TEMP%. Tries several
    /// shell mechanisms in order and suppresses UI error dialogs. A result log
    /// is written next to the exe. Returns 0 if any mechanism succeeds.
    /// </summary>
    private static int OpenFolderNoUi(string path)
    {
        openLog = new StringBuilder();
        openLog.AppendLine("time=" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"));
        LogProcessContext();
        openLog.AppendLine("path=" + path + " exists=" + Directory.Exists(path));
        if (!Directory.Exists(path)) return 3;

        int r = TryShellExecute(path, null, 0x00000400u | 0x00000100u);
        if (r == 0) return 0;
        r = TryShellExecute(path, "open", 0x00000400u | 0x00000100u);
        if (r == 0) return 0;
        r = TryOpenFolderAndSelect(path);
        if (r == 0) return 0;
        r = TryExplorerProcess(path);
        if (r == 0) return 0;
        int last = r;
        return last == 0 ? 1 : last;
    }

    private static void WriteOpenResult()
    {
        try
        {
            string logPath = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "open-folder-result.txt");
            File.WriteAllText(logPath, openLog.ToString(), new UTF8Encoding(false));
        }
        catch (Exception)
        {
            // Result logging is best-effort; never surface a secondary UI dialog.
        }
    }

    [STAThread]
    private static int Main(string[] args)
    {
        if (args.Length >= 2 && string.Equals(args[0], "/open", StringComparison.OrdinalIgnoreCase))
        {
            int code = 1;
            try { code = OpenFolderNoUi(args[1]); }
            catch (Exception ex)
            {
                openLog.AppendLine("fatal exception " + ex.GetType().Name + ": " + ex.Message);
                code = 1;
            }
            finally { WriteOpenResult(); }
            return code;
        }
        try
        {
            string dir = AppDomain.CurrentDomain.BaseDirectory;
            string script = Path.Combine(dir, "dsh-gui.ps1");
            if (!File.Exists(script))
            {
                MessageBox.Show("找不到 dsh-gui.ps1，请确保它与本程序在同一文件夹。", "DSH 搬家工具", MessageBoxButtons.OK, MessageBoxIcon.Error);
                return 1;
            }
            string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(ps)) ps = "powershell.exe";
            ProcessStartInfo info = new ProcessStartInfo();
            info.FileName = ps;
            info.Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"";
            info.UseShellExecute = false;
            info.CreateNoWindow = true;
            Process.Start(info);
            return 0;
        }
        catch (Exception ex)
        {
            MessageBox.Show("启动失败：" + ex.Message, "DSH 搬家工具", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}
