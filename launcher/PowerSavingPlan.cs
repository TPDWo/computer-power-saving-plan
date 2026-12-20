using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;

[assembly: AssemblyTitle("PowerSavingPlan")]
[assembly: AssemblyDescription("PowerSavingPlan command-line launcher")]
[assembly: AssemblyProduct("PowerSavingPlan")]
[assembly: AssemblyCompany("PowerSavingPlan")]
#if !CUSTOM_VERSION
[assembly: AssemblyVersion("1.0.2.0")]
[assembly: AssemblyFileVersion("1.0.2.0")]
[assembly: AssemblyInformationalVersion("1.0.2")]
#endif

internal static class Program
{
    private const string ControlUiScriptName = "PowerControlUi.ps1";
    private const string WorkerScriptName = "PowerSavingWorker.ps1";

    private static int Main(string[] args)
    {
        try
        {
            bool hasOn = false;
            bool hasOff = false;
            bool hasProtocolUri = false;
            for (int i = 0; i < args.Length; i++)
            {
                string raw = args[i];
                if (string.IsNullOrWhiteSpace(raw)) { continue; }
                string arg = raw.Trim();
                if (string.Equals(arg, "-On", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(arg, "/On", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(arg, "--on", StringComparison.OrdinalIgnoreCase))
                {
                    hasOn = true;
                }
                else if (string.Equals(arg, "-Off", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(arg, "/Off", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(arg, "--off", StringComparison.OrdinalIgnoreCase))
                {
                    hasOff = true;
                }
                else if (arg.IndexOf("://", StringComparison.Ordinal) <= 0)
                {
                    return 2;
                }
                else
                {
                    hasProtocolUri = true;
                }
            }
            if (hasOn && hasOff) { return 2; }
            // 协议激活只允许打开界面，忽略 URI 中夹带的 -On / -Off，防止经协议注入 CLI 开关。
            if (hasProtocolUri) { hasOn = false; hasOff = false; }

            string baseDir = AppDomain.CurrentDomain.BaseDirectory;
            string powerShellExe = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            string scriptPath;
            string arguments;
            bool waitForExit;
            if (hasOn || hasOff)
            {
                scriptPath = Path.Combine(baseDir, WorkerScriptName);
                arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File " +
                    QuoteArgument(scriptPath) + (hasOn ? " -On" : " -Off");
                waitForExit = true;
            }
            else
            {
                scriptPath = Path.Combine(baseDir, ControlUiScriptName);
                arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File " +
                    QuoteArgument(scriptPath) + " -ShowRequest";
                waitForExit = false;
            }
            if (!File.Exists(scriptPath)) { return 3; }
            if (!File.Exists(powerShellExe)) { return 4; }

            ProcessStartInfo startInfo = new ProcessStartInfo();
            startInfo.FileName = powerShellExe;
            startInfo.Arguments = arguments;
            startInfo.WorkingDirectory = baseDir;
            startInfo.UseShellExecute = false;
            startInfo.CreateNoWindow = true;
            startInfo.WindowStyle = ProcessWindowStyle.Hidden;
            using (Process process = Process.Start(startInfo))
            {
                if (process == null) { return 5; }
                if (waitForExit)
                {
                    process.WaitForExit();
                    return process.ExitCode;
                }
                return 0;
            }
        }
        catch
        {
            return 5;
        }
    }

    private static string QuoteArgument(string value)
    {
        StringBuilder builder = new StringBuilder();
        builder.Append('"');
        int backslashes = 0;
        for (int i = 0; i < value.Length; i++)
        {
            char c = value[i];
            if (c == '\\')
            {
                backslashes++;
            }
            else if (c == '"')
            {
                builder.Append('\\', backslashes * 2 + 1);
                builder.Append('"');
                backslashes = 0;
            }
            else
            {
                if (backslashes > 0)
                {
                    builder.Append('\\', backslashes);
                    backslashes = 0;
                }
                builder.Append(c);
            }
        }
        if (backslashes > 0) { builder.Append('\\', backslashes * 2); }
        builder.Append('"');
        return builder.ToString();
    }
}