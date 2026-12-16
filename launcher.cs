using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        try
        {
            string dir = AppDomain.CurrentDomain.BaseDirectory;
            string script = Path.Combine(dir, "dsh-gui.ps1");
            if (!File.Exists(script))
            {
                MessageBox.Show("找不到 dsh-gui.ps1，请确保它与本程序在同一文件夹。", "DSH 搬家工具", MessageBoxButtons.OK, MessageBoxIcon.Error);
                return;
            }
            string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(ps)) ps = "powershell.exe";
            ProcessStartInfo info = new ProcessStartInfo();
            info.FileName = ps;
            info.Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"";
            info.UseShellExecute = false;
            info.CreateNoWindow = true;
            Process.Start(info);
        }
        catch (Exception ex)
        {
            MessageBox.Show("启动失败：" + ex.Message, "DSH 搬家工具", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }
}
