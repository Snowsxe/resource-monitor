using System;
using System.IO;
using System.Collections.Generic;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("Resource Monitor")]
[assembly: AssemblyDescription("Windows CPU, RAM, GPU, VRAM, and process monitor")]
[assembly: AssemblyProduct("Resource Monitor")]
[assembly: AssemblyVersion("1.0.0.0")]

internal static class WidgetProgram
{
    [STAThread]
    private static int Main(string[] args)
    {
        try
        {
            Assembly executable = Assembly.GetExecutingAssembly();
            AppDomain.CurrentDomain.AssemblyResolve += ResolveEmbeddedAssembly;
            if (args.Length == 1 && args[0] == "--licenses")
            {
                ShowLicenses(executable);
                return 0;
            }
#if VERIFY
            if (args.Length == 1 && args[0] == "--check-native")
            {
                using (var probe = new NativeSensors())
                {
                    SensorNode readings = probe.Read();
                    if (readings == null || readings.Children.Count == 0) throw new InvalidOperationException("No hardware enumerated.");
                    foreach (SensorNode hardware in readings.Children)
                    {
                        Console.WriteLine(hardware.HardwareId + " " + hardware.Text);
                        foreach (SensorNode sensor in hardware.Children)
                            if (sensor.SensorId != null && sensor.SensorId.Contains("/temperature/"))
                                Console.WriteLine("  " + sensor.Text + ": " + sensor.RawValue);
                    }
                }
                return 0;
            }
#endif
            using (var sensors = new NativeSensors())
            using (FileStream frameTool = PrepareFrameTool(executable))
            using (Stream resource = executable.GetManifestResourceStream("ResourceMonitor.Widget.ps1"))
            using (var reader = new StreamReader(resource))
            using (Runspace runspace = RunspaceFactory.CreateRunspace())
            {
                runspace.ApartmentState = ApartmentState.STA;
                runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
                runspace.Open();
                Runspace.DefaultRunspace = runspace;
                runspace.SessionStateProxy.SetVariable("WidgetHostExecutable", executable.Location);
                runspace.SessionStateProxy.SetVariable("WidgetNativeSensors", sensors);
                if (frameTool != null)
                    runspace.SessionStateProxy.SetVariable("WidgetFrameTool", frameTool.Name);
                using (PowerShell widget = PowerShell.Create())
                {
                    widget.Runspace = runspace;
                    widget.AddScript(reader.ReadToEnd());
                    if (args.Length == 1 && args[0] == "--compact")
                        widget.AddParameter("StartCompact");
#if VERIFY
                    if (args.Length == 2 && args[0] == "--check-startup")
                        widget.AddParameter("CheckStartupPath", args[1]);
                    if (args.Length == 2 && args[0] == "--check-window" && frameTool == null)
                        throw new IOException("The embedded PresentMon engine could not be prepared.");
                    if (args.Length == 2 && args[0] == "--check-window")
                        widget.AddParameter("CheckWindow").AddParameter("CheckCompact").AddParameter("PreviewPath", args[1]);
                    if (args.Length == 2 && args[0] == "--check-full")
                        widget.AddParameter("CheckWindow").AddParameter("PreviewPath", args[1]);
#endif
                    var output = widget.Invoke();
                    if (widget.InvocationStateInfo.State == PSInvocationState.Failed)
                        throw widget.InvocationStateInfo.Reason;
#if VERIFY
                    foreach (var line in output) Console.WriteLine(line);
#endif
                }
            }
            return 0;
        }
        catch (Exception error)
        {
#if VERIFY
            Console.Error.WriteLine(error);
#else
            MessageBox.Show(error.Message, "Resource Monitor", MessageBoxButtons.OK, MessageBoxIcon.Error);
#endif
            return 1;
        }
    }

    private static readonly Dictionary<string, Assembly> EmbeddedAssemblies = new Dictionary<string, Assembly>(StringComparer.OrdinalIgnoreCase);

    private static Assembly ResolveEmbeddedAssembly(object sender, ResolveEventArgs request)
    {
        string name = new AssemblyName(request.Name).Name;
        lock (EmbeddedAssemblies)
        {
            Assembly loaded;
            if (EmbeddedAssemblies.TryGetValue(name, out loaded)) return loaded;
            using (Stream data = Assembly.GetExecutingAssembly().GetManifestResourceStream("ResourceMonitor.Sensor." + name + ".dll"))
            {
                if (data == null) return null;
                using (var buffer = new MemoryStream())
                {
                    data.CopyTo(buffer);
                    loaded = Assembly.Load(buffer.ToArray());
                    EmbeddedAssemblies[name] = loaded;
                    return loaded;
                }
            }
        }
    }

    private static void ShowLicenses(Assembly executable)
    {
        using (var form = new Form { Text = "Resource Monitor — Third-party licenses", Width = 850, Height = 620 })
        using (var text = new TextBox { Multiline = true, ReadOnly = true, Dock = DockStyle.Fill, ScrollBars = ScrollBars.Vertical })
        {
            var notice = new System.Text.StringBuilder();
            notice.AppendLine("LibreHardwareMonitor 0.9.6 — unmodified binaries. Source: https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/tree/v0.9.6");
            notice.AppendLine("PresentMon 2.6.1 — source: https://github.com/GameTechDev/PresentMon/tree/v2.6.1");
            foreach (string resource in new[] { "ResourceMonitor.Sensor.LICENSE", "ResourceMonitor.Sensor.NOTICES", "ResourceMonitor.PresentMon.LICENSE" })
            {
                using (var reader = new StreamReader(executable.GetManifestResourceStream(resource)))
                    notice.AppendLine().AppendLine(reader.ReadToEnd());
            }
            text.Text = notice.ToString();
            form.Controls.Add(text);
            form.ShowDialog();
        }
    }
    private static FileStream PrepareFrameTool(Assembly executable)
    {
        
        if (!Environment.Is64BitOperatingSystem) return null;
        try
        {
            bool elevated;
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
                elevated = new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);

            var root = elevated ? Environment.SpecialFolder.ProgramFiles : Environment.SpecialFolder.LocalApplicationData;
            FileStream engine = OpenFrameTool(executable, Environment.GetFolderPath(root));
            if (engine == null && !elevated)
                engine = OpenFrameTool(executable, Path.GetTempPath());
            return engine;
        }
        catch (UnauthorizedAccessException) { return null; }
    }

    private static FileStream OpenFrameTool(Assembly executable, string root)
    {
        const string expectedHash = "809C339627136CB618B1C702A330045614D90BED42A9A4C74F0D817D8142845A";
        if (String.IsNullOrEmpty(root)) return null;
        try
        {
            string directory = Path.Combine(root, "AIResourceWidget", "PresentMon");
            Directory.CreateDirectory(directory);
            string file = Path.Combine(directory, "PresentMon-2.6.1-x64.exe");
            string license = Path.Combine(directory, "PresentMon-LICENSE.txt");

            if (!File.Exists(file) || !File.Exists(license))
            {
                string stagedBinary = Path.Combine(directory, Path.GetRandomFileName());
                try
                {
                    CopyResource(executable, "ResourceMonitor.PresentMon.exe", stagedBinary);
                    if (!File.Exists(file)) File.Move(stagedBinary, file);
                    if (!File.Exists(license))
                        CopyResource(executable, "ResourceMonitor.PresentMon.LICENSE", license);
                }
                finally { File.Delete(stagedBinary); }
            }

            // Hold the verified engine open read-only for the widget lifetime.
            var engine = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read);
            try
            {
                using (var sha256 = SHA256.Create())
                {
                    string hash = BitConverter.ToString(sha256.ComputeHash(engine)).Replace("-", "");
                    if (hash == expectedHash) return engine;
                }
            }
            catch { engine.Dispose(); throw; }
            engine.Dispose();
        }
        catch (IOException) {}
        catch (UnauthorizedAccessException) {}
        return null;
    }

    private static void CopyResource(Assembly executable, string name, string destination)
    {
        using (Stream data = executable.GetManifestResourceStream(name))
        using (FileStream copy = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            data.CopyTo(copy);
    }}






