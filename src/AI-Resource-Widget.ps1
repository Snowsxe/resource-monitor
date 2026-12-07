param([switch]$Check, [switch]$CheckWindow, [string]$PreviewPath, [string]$CheckPinsPath, [string]$CheckStartupPath, [switch]$CheckCompact, [switch]$StartCompact)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, Microsoft.VisualBasic, System.Windows.Forms, System.Drawing
$widgetExecutable = Get-Variable -Name WidgetHostExecutable -ValueOnly -ErrorAction SilentlyContinue
$nativeSensors = Get-Variable -Name WidgetNativeSensors -ValueOnly -ErrorAction SilentlyContinue
$frameTool = Get-Variable -Name WidgetFrameTool -ValueOnly -ErrorAction SilentlyContinue
if (-not $frameTool -and -not $widgetExecutable) {
    $installedFrameTool = Get-Command 'PresentMon*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($installedFrameTool) { $frameTool = $installedFrameTool.Source }
}

try {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;

public static class WidgetFirmware
{
    [DllImport("kernel32.dll")]
    private static extern uint GetSystemFirmwareTable(uint provider, uint table, [Out] byte[] buffer, uint size);

    public static string[] ReadMemoryDevices()
    {
        const uint RawSmbios = 0x52534D42;
        uint length = GetSystemFirmwareTable(RawSmbios, 0, null, 0);
        byte[] bytes = null;
        if (length >= 8 && length <= 1048576)
        {
            bytes = new byte[length];
            if (GetSystemFirmwareTable(RawSmbios, 0, bytes, length) != length) bytes = null;
        }
        if (bytes == null)
        {
            const string SmbiosKey = @"HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\mssmbios\Data";
            bytes = Microsoft.Win32.Registry.GetValue(SmbiosKey, "SMBiosData", null) as byte[];
        }
        if (bytes == null || bytes.Length < 8) return new string[0];

        int limit = (int)Math.Min(bytes.Length, 8L + BitConverter.ToUInt32(bytes, 4));
        var devices = new List<string>();
        var memoryTypes = new Dictionary<byte, string> {
            {18, "DDR"}, {19, "DDR2"}, {24, "DDR3"}, {26, "DDR4"},
            {27, "LPDDR"}, {28, "LPDDR2"}, {29, "LPDDR3"}, {30, "LPDDR4"},
            {34, "DDR5"}, {35, "LPDDR5"}
        };

        // Type 17 describes a memory device. Its string indexes are one-based.
        for (int offset = 8; offset + 4 <= limit;)
        {
            byte type = bytes[offset];
            int formattedLength = bytes[offset + 1];
            if (type == 127 || formattedLength < 4 || offset + formattedLength >= limit) break;

            int stringsStart = offset + formattedLength;
            int end = stringsStart;
            while (end + 1 < limit && (bytes[end] != 0 || bytes[end + 1] != 0)) end++;
            if (end + 1 >= limit) break;

            if (type == 17 && formattedLength >= 0x13 && BitConverter.ToUInt16(bytes, offset + 0x0C) != 0)
            {
                var strings = new List<string> { "" };
                int start = stringsStart;
                for (int i = stringsStart; i <= end; i++)
                {
                    if (bytes[i] != 0) continue;
                    strings.Add(Encoding.UTF8.GetString(bytes, start, i - start).Trim());
                    start = i + 1;
                }

                string memoryType;
                memoryTypes.TryGetValue(bytes[offset + 0x12], out memoryType);
                ushort speed = formattedLength >= 0x22 ? BitConverter.ToUInt16(bytes, offset + 0x20) : (ushort)0;
                int vendorIndex = formattedLength >= 0x18 ? bytes[offset + 0x17] : 0;
                int partIndex = formattedLength >= 0x1B ? bytes[offset + 0x1A] : 0;
                var details = new List<string>();
                if (!String.IsNullOrEmpty(memoryType)) details.Add(memoryType);
                if (speed > 0 && speed < UInt16.MaxValue) details.Add(speed + " MT/s");
                AddMemoryLabel(details, strings, vendorIndex);
                AddMemoryLabel(details, strings, partIndex);
                if (details.Count > 0) devices.Add(String.Join(" ", details.ToArray()));
            }
            offset = end + 2;
        }
        return devices.ToArray();
    }

    private static void AddMemoryLabel(List<string> details, List<string> strings, int index)
    {
        if (index <= 0 || index >= strings.Count) return;
        string label = strings[index];
        if (label.Length == 0 || label.Equals("Unknown", StringComparison.OrdinalIgnoreCase) ||
            label.Equals("To Be Filled By O.E.M.", StringComparison.OrdinalIgnoreCase)) return;
        details.Add(label);
    }
}

public static class WidgetDesktop
{
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern IntPtr GetShellWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out int processId);

    public static int ForegroundProcess()
    {
        IntPtr window = GetForegroundWindow();
        if (window == IntPtr.Zero || window == GetShellWindow()) return 0;
        int processId;
        GetWindowThreadProcessId(window, out processId);
        return processId;
    }
}

public sealed class WidgetFrameReader : IDisposable
{
    private sealed class FrameSeries
    {
        internal readonly Queue<double> Intervals = new Queue<double>();
        internal double Duration;
        internal long LastFrame;
    }

    private readonly Dictionary<string, FrameSeries> streams = new Dictionary<string, FrameSeries>();
    private readonly object gate = new object();
    private readonly string toolPath;
    private readonly string traceName;
    private Process collector;
    private int durationColumn = -1;
    private int swapChainColumn = -1;
    private bool permissionDenied;
    public string Error { get; private set; }

    public WidgetFrameReader(string tool, int widgetPid)
    {
        toolPath = tool;
        traceName = "ResourceMonitor-" + widgetPid;
    }

    public bool PermissionDenied { get { lock (gate) return permissionDenied; } }


    private ProcessStartInfo Command(string args)
    {
        return new ProcessStartInfo(toolPath, args + " --session_name " + traceName) {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true
        };
    }

    public void Start(int targetPid)
    {
        Stop();
        lock (gate)
        {
            streams.Clear();
            Error = null;
            permissionDenied = false;
            durationColumn = swapChainColumn = -1;
        }
        var process = new Process();
        try
        {
            process.StartInfo = Command("--process_id " + targetPid +
                " --output_stdout --v1_metrics --exclude_dropped --no_track_input --no_console_stats" +
                " --terminate_on_proc_exit --stop_existing_session");
            process.OutputDataReceived += delegate(object sender, DataReceivedEventArgs entry) {
                AcceptRow(entry.Data);
            };
            process.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs entry) {
                if (String.IsNullOrEmpty(entry.Data)) return;
                lock (gate)
                {
                    if (entry.Data.IndexOf("access denied", StringComparison.OrdinalIgnoreCase) >= 0)
                        permissionDenied = true;
                    if (entry.Data.StartsWith("error:", StringComparison.OrdinalIgnoreCase))
                        Error = entry.Data;
                }
            };
            process.Start();
            collector = process;
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();
        }
        catch
        {
            if (collector == process) Stop();
            else process.Dispose();
            throw;
        }
    }

    public void AcceptRow(string row)
    {
        if (String.IsNullOrEmpty(row)) return;
        string[] fields = row.Split(',');
        lock (gate)
        {
            if (fields[0].TrimStart('\uFEFF') == "Application")
            {
                durationColumn = Array.IndexOf(fields, "MsBetweenDisplayChange");
                swapChainColumn = Array.IndexOf(fields, "SwapChainAddress");
                return;
            }
            if (durationColumn < 0 || swapChainColumn < 0 ||
                fields.Length <= Math.Max(durationColumn, swapChainColumn)) return;

            double interval;
            if (!Double.TryParse(fields[durationColumn], NumberStyles.Float, CultureInfo.InvariantCulture, out interval) ||
                !(interval > 0) || interval > 2000) return;

            FrameSeries series;
            if (!streams.TryGetValue(fields[swapChainColumn], out series))
            {
                if (streams.Count >= 32) streams.Clear();
                series = new FrameSeries();
                streams.Add(fields[swapChainColumn], series);
            }
            series.Intervals.Enqueue(interval);
            series.Duration += interval;
            series.LastFrame = Stopwatch.GetTimestamp();
            while ((series.Duration - series.Intervals.Peek() >= 1000 || series.Intervals.Count > 8192) &&
                series.Intervals.Count > 1)
                series.Duration -= series.Intervals.Dequeue();
        }
    }

    public int ReadFps()
    {
        lock (gate)
        {
            long now = Stopwatch.GetTimestamp();
            double fastest = 0;
            foreach (FrameSeries series in streams.Values)
            {
                if (now - series.LastFrame > Stopwatch.Frequency * 2 || series.Intervals.Count < 2) continue;
                fastest = Math.Max(fastest, 1000.0 * series.Intervals.Count / series.Duration);
            }
            return (int)Math.Round(fastest);
        }
    }

    private void Stop()
    {
        if (collector == null) return;
        try
        {
            if (!collector.HasExited)
            {
                using (Process stopper = Process.Start(Command("--terminate_existing_session")))
                {
                    if (!collector.WaitForExit(350)) collector.Kill();
                    if (!stopper.WaitForExit(350)) stopper.Kill();
                }
            }
        }
        catch (System.ComponentModel.Win32Exception) {}
        catch (InvalidOperationException) {}
        finally
        {
            collector.Dispose();
            collector = null;
        }
    }

    public void Dispose() { Stop(); }
}
"@ -ErrorAction Stop
} catch {
    # CPU and installed RAM capacity are still available if firmware access is restricted.
}

$sample = {
    param($Previous, $Filter, [string[]]$PinnedNames, $TestSensorTree, $NativeSensors, [switch]$SkipSensorWeb)

    function Read-LhmTemperatures($Tree) {
        $result = @{ ByAdapter = @{}; Graphics = @{}; Cpu = $null; Ram = $null; Dimms = @{} }
        $cpuFallback = $null
        $queue = [Collections.Generic.Queue[hashtable]]::new()
        $queue.Enqueue(@{ Node = $Tree; Adapter = '' })
        while ($queue.Count) {
            $entry = $queue.Dequeue()
            $node = $entry.Node
            $adapter = $entry.Adapter
            if ($node.PSObject.Properties['HardwareId'] -and $node.HardwareId -match '^/gpu') {
                $adapter = [string]$node.Text
            }
            if ($node.PSObject.Properties['Children']) {
                foreach ($child in $node.Children) { $queue.Enqueue(@{ Node = $child; Adapter = $adapter }) }
            }
            if (-not $node.PSObject.Properties['SensorId'] -or -not $node.SensorId) { continue }

            $value = $null
            if ($node.PSObject.Properties['RawValue'] -and $node.RawValue -is [ValueType]) {
                $value = [double]$node.RawValue
            } elseif ($node.PSObject.Properties['Value'] -and $node.Value -match '^\s*(-?\d+(?:[.,]\d+)?)\s*°C\s*$') {
                $value = [double]::Parse($Matches[1].Replace(',', '.'), [Globalization.CultureInfo]::InvariantCulture)
            }
            if ($adapter -and $node.SensorId -match '^/gpu.+/(load|smalldata)/') {
                if ($null -ne $value -and $value -ge 0 -and -not [double]::IsInfinity($value)) {
                    if (-not $result.Graphics.ContainsKey($adapter)) {
                        $result.Graphics[$adapter] = @{ Load = $null; Used = $null; Total = $null }
                    }
                    $reading = $result.Graphics[$adapter]
                    switch -Regex ($node.Text) {
                        '^GPU Core$|^GPU D3D 3D$' {
                            if ($node.SensorId -match '/load/' -and $value -le 100) {
                                $reading.Load = [Math]::Max([double]$reading.Load, $value)
                            }
                        }
                        '^(GPU Memory Used|D3D Dedicated Memory Used)$' {
                            if ($node.SensorId -match '/smalldata/') { $reading.Used = $value * 1MB }
                        }
                        '^(GPU Memory Total|D3D Dedicated Memory Total)$' {
                            if ($node.SensorId -match '/smalldata/') { $reading.Total = $value * 1MB }
                        }
                    }
                }
                continue
            }
            if ($node.SensorId -notmatch '/temperature/') { continue }
            if ($null -eq $value -or $value -le 0 -or $value -gt 150 -or [double]::IsNaN($value)) { continue }

            if ($node.SensorId -match '^/memory/dimm/(\d+)/temperature/0$') {
                $dimm = 'DIMM #' + $Matches[1]
                $result.Dimms[$dimm] = $value
                $result.Ram = [Math]::Max([double]$result.Ram, $value)
            } elseif ($node.SensorId -match '^/(intelcpu|amdcpu)/') {
                if ($node.Text -match '^CPU Package$|Tctl/Tdie|^Core \(Tdie\)$') {
                    $result.Cpu = [Math]::Max([double]$result.Cpu, $value)
                } elseif ($node.Text -match 'Core|CCD') {
                    $cpuFallback = [Math]::Max([double]$cpuFallback, $value)
                }
            } elseif ($adapter -and $node.SensorId -match '^/gpu') {
                if (-not $result.ByAdapter.ContainsKey($adapter)) { $result.ByAdapter[$adapter] = @{ Gpu = $null; Vram = $null } }
                if ($node.Text -match '^GPU (Core|Temperature)$') {
                    $result.ByAdapter[$adapter].Gpu = $value
                } elseif ($node.Text -match '^GPU (Memory|VRAM)(?: Junction)?(?: Temperature)?$') {
                    $result.ByAdapter[$adapter].Vram = [Math]::Max([double]$result.ByAdapter[$adapter].Vram, $value)
                }
            }
        }
        if ($null -eq $result.Cpu) { $result.Cpu = $cpuFallback }
        return $result
    }

    $ErrorActionPreference = 'Stop'
    $now = [Diagnostics.Stopwatch]::GetTimestamp()
    $processes = @(Get-Process)
    $snapshot = @{}
    $models = [Collections.Generic.List[object]]::new()
    $candidates = [Collections.Generic.List[object]]::new()
    $cpuDelta = 0.0
    $elapsed = if ($Previous) { ($now - $Previous.Tick) / [Diagnostics.Stopwatch]::Frequency } else { 0 }
    $logical = [Environment]::ProcessorCount
    $names = '^(ollama.*|llama(?:[-_].*)?|lm[-_ ]?studio.*|lmstudio.*|llmster|lms|koboldcpp.*|oobabooga.*|comfyui.*|stable-diffusion.*|whisper(?:[-_].*)?|vllm.*|localai.*|jan(?:[-_].*)?|anythingllm.*|nexa.*|gpt4all.*|python(?:w|[0-9.]*)?)$'
    $gpuMemory = @{}
    $gpuByProcess = @{}
    $gpuEngines = @{}
    $engineRead = $false
    $memoryRead = $false

    try {
        $engines = Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -OperationTimeoutSec 2
        foreach ($engine in $engines) {
            if ($engine.Name -match '^pid_(\d+)_(.+)_engtype_') {
                $id = [int]$Matches[1]
                $key = $Matches[2]
                $load = [double]$engine.UtilizationPercentage
                $gpuEngines[$key] += $load
                $gpuByProcess[$id] = [Math]::Max([double]$gpuByProcess[$id], $load)
            }
        }
        $engineRead = $true
    } catch {}
    try {
        $memoryRows = Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory -OperationTimeoutSec 2
        foreach ($row in $memoryRows) {
            if ($row.Name -match '^pid_(\d+)_') { $gpuMemory[[int]$Matches[1]] += [double]$row.DedicatedUsage }
        }
        $memoryRead = $true
    } catch {}

    $filterTerms = @($Filter -split '[,; ]+' | Where-Object { $_ })
    foreach ($process in $processes) {
        try {
            $id = $process.Id
            $name = $process.ProcessName
            if ($id -eq 0) { continue }
            $seconds = $process.CPU
            $start = try { $process.StartTime.Ticks } catch { 0 }
            $key = "$id/$start"
            $snapshot[$key] = $seconds
            $usage = $null
            if ($null -ne $seconds -and $elapsed -gt 0 -and $Previous.Cpu.ContainsKey($key) -and $null -ne $Previous.Cpu[$key]) {
                $delta = [Math]::Max(0, $seconds - $Previous.Cpu[$key])
                $cpuDelta += $delta
                $usage = [Math]::Min(100, 100 * $delta / ($elapsed * $logical))
            }
            $entry = [pscustomobject]@{
                Name = $name; PID = $id; Cpu = $usage; Ram = $process.WorkingSet64; Matched = $false
                Pinned = $PinnedNames -contains $name
                Gpu = if ($engineRead) { [Math]::Min(100, [double]$gpuByProcess[$id]) } else { $null };
                Vram = if ($memoryRead) { [double]$gpuMemory[$id] } else { $null }
            }
            $candidates.Add($entry)
            $matchingTerm = $filterTerms | Where-Object {
                $name.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or "$id" -eq $_
            } | Select-Object -First 1
            $entry.Matched = [bool]$matchingTerm
            if ($entry.Pinned -or $name -match $names -or $entry.Matched) { $models.Add($entry) }
        } catch {} finally { $process.Dispose() }
    }

    $totalCpu = if ($elapsed -gt 0) { [Math]::Min(100, 100 * $cpuDelta / ($elapsed * $logical)) }
    try {
        $cpuCounter = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -OperationTimeoutSec 2
        if ($cpuCounter) { $totalCpu = [double]$cpuCounter.PercentProcessorTime }
    } catch {}
    $computer = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
    $ramTotal = $computer.TotalPhysicalMemory
    $ramUsed = $ramTotal - $computer.AvailablePhysicalMemory

    $hardware = if ($Previous) { $Previous.Hardware } else {
        $cpuNames = @(Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\*' -Name ProcessorNameString -ErrorAction SilentlyContinue |
            ForEach-Object { ([string]$_.ProcessorNameString).Trim() } | Where-Object { $_ } | Select-Object -Unique)
        $memoryDevices = @()
        try {
            $memoryDevices = @([WidgetFirmware]::ReadMemoryDevices() | Group-Object |
                ForEach-Object { if ($_.Count -gt 1) { "$($_.Count) × $($_.Name)" } else { $_.Name } })
        } catch {}
        $displayAdapters = @(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\*' -Name DriverDesc -ErrorAction SilentlyContinue |
            ForEach-Object { ([string]$_.DriverDesc).Trim() } | Where-Object { $_ } | Select-Object -Unique)
        @{
            Cpu = $cpuNames -join ' / '
            Memory = $memoryDevices -join ' / '
            DisplayAdapters = $displayAdapters -join ' / '
        }
    }

    $adapters = @()
    $includeMemoryTemp = $true
    $nativeGraphicsNeeded = $false
    $nvidia = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    if ($nvidia) {
        $query = New-Object Diagnostics.ProcessStartInfo
        $query.FileName = $nvidia.Source
        $includeMemoryTemp = -not $Previous -or $Previous.IncludeMemoryTemp
        $columns = 'name,utilization.gpu,memory.used,memory.total,temperature.gpu'
        if ($includeMemoryTemp) { $columns += ',temperature.memory' }
        $query.Arguments = "--query-gpu=$columns --format=csv,noheader,nounits"
        $query.UseShellExecute = $false
        $query.CreateNoWindow = $true
        $query.RedirectStandardOutput = $true
        $query.RedirectStandardError = $true
        $client = $null
        try {
            $client = [Diagnostics.Process]::Start($query)
            $stdout = $client.StandardOutput.ReadToEndAsync()
            $stderr = $client.StandardError.ReadToEndAsync()
            if ($client.WaitForExit(1500) -and $client.ExitCode -eq 0) {
                foreach ($line in ($stdout.GetAwaiter().GetResult() -split '\r?\n')) {
                    $parts = $line -split ',\s*'
                    if ($parts.Count -ge 5 -and $parts[1] -match '^\d+$' -and $parts[2] -match '^\d+$' -and $parts[3] -match '^\d+$') {
                        $adapters += [pscustomobject]@{
                            Name = $parts[0]; Load = [double]$parts[1]
                            Used = [double]$parts[2] * 1MB; Total = [double]$parts[3] * 1MB
                            GpuTemp = if ($parts[4] -match '^-?\d+(?:\.\d+)?$') {
                                [double]::Parse($parts[4], [Globalization.CultureInfo]::InvariantCulture)
                            } else { $null };
                            VramTemp = if ($parts.Count -ge 6 -and $parts[5] -match '^-?\d+(?:\.\d+)?$') {
                                [double]::Parse($parts[5], [Globalization.CultureInfo]::InvariantCulture)
                            } else { $null }
                        }
                    }
                }
            } elseif (-not $client.HasExited) {
                $client.Kill()
            } elseif ($includeMemoryTemp -and $stderr.GetAwaiter().GetResult() -match '(?i)temperature\.memory') {
                $includeMemoryTemp = $false
            }
        } catch {} finally { if ($client) { $client.Dispose() } }
    }
    if ($adapters.Count -eq 0) {
        $nativeGraphicsNeeded = $true
        $dedicated = $null
        try {
            $rows = @(Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUAdapterMemory -OperationTimeoutSec 2)
            if ($rows.Count) { $dedicated = ($rows | Measure-Object DedicatedUsage -Sum).Sum }
        } catch {}
        $load = if ($engineRead) { [Math]::Min(100, [double]($gpuEngines.Values | Measure-Object -Maximum).Maximum) } else { $null }
        $adapters += [pscustomobject]@{ Name = $hardware.DisplayAdapters; Load = $load; Used = $dedicated; Total = $null; GpuTemp = $null; VramTemp = $null }
    }
    $sensorTick = if ($Previous) { $Previous.SensorTick } else { 0 }
    $temperatureSensors = if ($Previous) { $Previous.TemperatureSensors } else { @{} }
    if ($sensorTick -eq 0 -or ($now - $sensorTick) / [Diagnostics.Stopwatch]::Frequency -ge 5) {
        $sensorTick = $now
        $temperatureSensors = @{ ByAdapter = @{}; Graphics = @{}; Cpu = $null; Ram = $null; Dimms = @{} }
        $sensorTree = $TestSensorTree
        if (-not $sensorTree -and -not $SkipSensorWeb) {
            try {
                $request = [Net.HttpWebRequest]::Create('http://127.0.0.1:8085/data.json')
                $request.Proxy = $null
                $request.AllowAutoRedirect = $false
                $request.Timeout = 800
                $request.ReadWriteTimeout = 800
                $response = $request.GetResponse()
                try {
                    $reader = [IO.StreamReader]::new($response.GetResponseStream())
                    try {
                        $buffer = New-Object char[] 2097152
                        $length = $reader.ReadBlock($buffer, 0, $buffer.Length)
                        if ($length -gt 0 -and $length -lt $buffer.Length) {
                            $sensorTree = [string]::new($buffer, 0, $length) | ConvertFrom-Json
                        }
                    } finally { $reader.Dispose() }
                } finally { $response.Dispose() }
            } catch {}
        }
        if (-not $sensorTree -and $NativeSensors) {
            $sensorTree = $NativeSensors.Read()
        }
        if ($sensorTree) { $temperatureSensors = Read-LhmTemperatures $sensorTree }
        foreach ($provider in 'LibreHardwareMonitor','OpenHardwareMonitor') {
            if ($sensorTree) { break }
            if (-not (Get-Process -Name $provider -ErrorAction SilentlyContinue)) { continue }
            try {
                $namespace = "root/$provider"
                $sensors = @(Get-CimInstance -Namespace $namespace -ClassName Sensor -Filter "SensorType='Temperature'" -OperationTimeoutSec 2 |
                    Where-Object { $null -ne $_.Value -and $_.Value -gt 0 -and $_.Value -le 150 })
                if (-not $sensors.Count) { continue }

                $cpu = @($sensors | Where-Object {
                    $_.Parent -match '^/(intelcpu|amdcpu)/' -and $_.Name -match 'Package|Tctl|Tdie'
                })
                if (-not $cpu.Count) {
                    $cpu = @($sensors | Where-Object { $_.Parent -match '^/(intelcpu|amdcpu)/' -and $_.Name -match 'Core|CCD' })
                }
                $ram = @($sensors | Where-Object {
                    $_.Parent -notmatch '^/(?:gpu|intelcpu|amdcpu)' -and
                    ($_.Identifier -match '^/memory/dimm/\d+/temperature/0$' -or $_.Name -match '^(DIMM|DRAM|Memory Module|SPD Hub)(?:\s*#?\d+)?$')
                })
                if ($cpu.Count) { $temperatureSensors.Cpu = ($cpu | Measure-Object Value -Maximum).Maximum }
                if ($ram.Count) {
                    $temperatureSensors.Ram = ($ram | Measure-Object Value -Maximum).Maximum
                    foreach ($module in $ram) { $temperatureSensors.Dimms[$module.Name] = $module.Value }
                }

                $video = @(Get-CimInstance -Namespace $namespace -ClassName Hardware -OperationTimeoutSec 2 |
                    Where-Object { $_.HardwareType -match '^Gpu' })
                foreach ($device in $video) {
                    $deviceSensors = @($sensors | Where-Object { $_.Parent -eq $device.Identifier })
                    $core = $deviceSensors | Where-Object { $_.Name -match '^(GPU Core|GPU Temperature)$' } | Select-Object -First 1
                    $memory = $deviceSensors | Where-Object { $_.Name -match '(?i)memory|vram' } | Measure-Object Value -Maximum
                    $temperatureSensors.ByAdapter[$device.Name] = @{
                        Gpu = if ($core) { $core.Value } else { $null };
                        Vram = $memory.Maximum
                    }
                }
                break
            } catch {}
        }
        if ($null -eq $temperatureSensors.Cpu) {
            try {
                $zones = @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -OperationTimeoutSec 2 |
                    Where-Object { $_.InstanceName -match '(?i)(CPU|CPUT|CPUZ|PECI)' -and $_.CurrentTemperature -ge 2732 -and $_.CurrentTemperature -le 4232 })
                if ($zones.Count) {
                    $temperatureSensors.Cpu = (($zones | Measure-Object CurrentTemperature -Maximum).Maximum / 10) - 273.15
                }
            } catch {}
        }
    }

    if ($nativeGraphicsNeeded -and $temperatureSensors.Graphics.Count) {
        $windowsAdapter = $adapters[0]
        $graphics = $temperatureSensors.Graphics
        $adapters = @(foreach ($name in $graphics.Keys | Sort-Object) {
            $reading = $graphics[$name]
            [pscustomobject]@{
                Name = $name
                Load = if ($null -ne $reading.Load) { $reading.Load } elseif ($graphics.Count -eq 1) { $windowsAdapter.Load } else { $null };
                Used = if ($null -ne $reading.Used) { $reading.Used } elseif ($graphics.Count -eq 1) { $windowsAdapter.Used } else { $null };
                Total = $reading.Total; GpuTemp = $null; VramTemp = $null
            }
        })
    }
    $savedModels = @($models | Where-Object Pinned | Sort-Object Name, PID)
    $savedNames = @($savedModels | ForEach-Object Name)
    foreach ($name in $PinnedNames) {
        if ($savedNames -notcontains $name) {
            $savedModels += [pscustomobject]@{
                Name = $name; PID = $null; Cpu = $null; Ram = $null
                Gpu = $null; Vram = $null; Pinned = $true
            }
        }
    }
    $otherModels = @($models | Where-Object { -not $_.Pinned } |
        Sort-Object -Property @{Expression='Matched';Descending=$true}, @{Expression='Gpu';Descending=$true}, @{Expression='Cpu';Descending=$true}, @{Expression='Ram';Descending=$true} | Select-Object -First 15)

    $rankings = @{}
    foreach ($metric in 'Gpu','Cpu','Ram') {
        $rankings[$metric] = @($candidates | Where-Object { $_.$metric -gt 0 } |
            Sort-Object -Property @{Expression=$metric;Descending=$true}, PID | Select-Object -First 10)
    }
    $top = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[int]]::new()
    for ($rank = 0; $rank -lt 10 -and $top.Count -lt 10; $rank++) {
        foreach ($metric in 'Gpu','Cpu','Ram') {
            if ($rank -ge $rankings[$metric].Count) { continue }
            $entry = $rankings[$metric][$rank]
            if ($seen.Add($entry.PID)) { $top.Add($entry) }
            if ($top.Count -eq 10) { break }
        }
    }
    [pscustomobject]@{
        Tick = $now; Cpu = $snapshot; CpuLoad = $totalCpu
        RamUsed = $ramUsed; RamTotal = $ramTotal; Adapters = $adapters; Hardware = $hardware
        SensorTick = $sensorTick; TemperatureSensors = $temperatureSensors; IncludeMemoryTemp = $includeMemoryTemp
        Top = $top.ToArray()
        Models = $savedModels + $otherModels
    }
}

$metricCells = foreach ($metric in 'Cpu','Ram','Gpu','Vram') {
    $bar = if ($metric -ne 'Vram') {
        "<ProgressBar Value='{Binding ${metric}Level}' Foreground='{StaticResource ${metric}Color}' Height='3' Margin='0,3,0,0'/>"
    }
    @"
        <GridViewColumn Width="98" Header="$($metric.ToUpperInvariant())">
          <GridViewColumn.CellTemplate><DataTemplate>
            <Border Width="84" Padding="6,3" CornerRadius="5">
              <Border.Style><Style TargetType="Border">
                <Setter Property="Background" Value="Transparent"/>
                <Style.Triggers><DataTrigger Binding="{Binding ${metric}Lead}" Value="True">
                  <Setter Property="Background" Value="{StaticResource ${metric}Tint}"/>
                </DataTrigger></Style.Triggers>
              </Style></Border.Style>
              <StackPanel>
                <TextBlock Text="{Binding $metric}" Foreground="{StaticResource ${metric}Color}" FontFamily="Consolas" FontSize="13"/>
                $bar
              </StackPanel>
            </Border>
          </DataTemplate></GridViewColumn.CellTemplate>
        </GridViewColumn>
"@
}

$pinColumn = @"
          <GridViewColumn Width="102" Header="Pinning">
            <GridViewColumn.CellTemplate><DataTemplate>
              <Button Content="{Binding PinAction}" Width="92" Height="23" FontSize="11"
                      Style="{StaticResource CaptionButton}" AutomationProperties.Name="{Binding PinAction}"/>
            </DataTemplate></GridViewColumn.CellTemplate>
          </GridViewColumn>
"@

$processTable = @"
      <ListView x:Name="PROCESS_TABLE_NAME">
        <ListView.View><GridView>
          <GridViewColumn Width="144" Header="Process">
            <GridViewColumn.CellTemplate><DataTemplate>
              <TextBlock Text="{Binding Name}" ToolTip="{Binding Name}" TextTrimming="CharacterEllipsis" FontWeight="SemiBold"/>
            </DataTemplate></GridViewColumn.CellTemplate>
          </GridViewColumn>
          <GridViewColumn Width="56" Header="PID" DisplayMemberBinding="{Binding PID}"/>
          $($metricCells -join [Environment]::NewLine)
          PROCESS_PIN_COLUMN
        </GridView></ListView.View>
      </ListView>
"@

$metricCharts = @{}
foreach ($metric in 'Cpu','Ram','Gpu','Vram') {
    $label = $metric.ToUpperInvariant()
    $metricCharts[$metric] = @"
          <Border Margin="0,8,0,0" Padding="4,2" Background="#121822" CornerRadius="5"
                  ToolTip="$label · usage over the last 10 minutes (0–100%)">
            <Viewbox Height="40" Stretch="Fill">
              <Canvas Width="120" Height="40">
                <Path Data="M 1,1 H 119 M 1,20 H 119 M 1,39 H 119 M 1,1 V 39 M 60,1 V 39 M 119,1 V 39"
                      Stroke="#283345" StrokeThickness="0.75"/>
                <Path x:Name="${metric}Chart" Stroke="{StaticResource ${metric}Color}" StrokeThickness="1.5"
                      StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"/>
              </Canvas>
            </Viewbox>
          </Border>
          <Grid Margin="0,3,0,0" TextBlock.Foreground="#A5B0C4" TextBlock.FontSize="9">
            <TextBlock Text="−10 min" HorizontalAlignment="Left"/>
            <TextBlock Text="−5" HorizontalAlignment="Center"/>
            <TextBlock Text="Now" HorizontalAlignment="Right"/>
          </Grid>
"@
}

[xml]$layout = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Resource Monitor" Width="760" Height="735" MinWidth="748" MinHeight="410"
        WindowStyle="None" ShowInTaskbar="False" AllowsTransparency="True" ResizeMode="CanResize" Background="#101319"
        Foreground="#F1F4FB" FontFamily="Segoe UI" FontSize="13">
  <WindowChrome.WindowChrome>
    <WindowChrome CaptionHeight="0" ResizeBorderThickness="6" GlassFrameThickness="0" CornerRadius="0"/>
  </WindowChrome.WindowChrome>
  <Window.Resources>
    <SolidColorBrush x:Key="CpuColor" Color="#73BFFF"/>
    <SolidColorBrush x:Key="RamColor" Color="#F9C477"/>
    <SolidColorBrush x:Key="GpuColor" Color="#BCA6FF"/>
    <SolidColorBrush x:Key="VramColor" Color="#75D9BC"/>
    <SolidColorBrush x:Key="CpuTint" Color="#233B52"/>
    <SolidColorBrush x:Key="RamTint" Color="#473824"/>
    <SolidColorBrush x:Key="GpuTint" Color="#392E54"/>
    <SolidColorBrush x:Key="VramTint" Color="#214037"/>
    <Style x:Key="HeaderSwitch" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#D2DBEA"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <StackPanel Orientation="Horizontal" Background="Transparent" Margin="0,3">
          <Border x:Name="SwitchTrack" Width="34" Height="20" CornerRadius="10"
                  Background="#303B4C" BorderBrush="#4C5B70" BorderThickness="1">
            <Ellipse x:Name="SwitchThumb" Width="14" Height="14" Margin="2,0"
                     HorizontalAlignment="Left" VerticalAlignment="Center" Fill="#171D27" Stroke="#8593A9" StrokeThickness="1"/>
          </Border>
          <ContentPresenter Margin="6,0,0,0" VerticalAlignment="Center" RecognizesAccessKey="True"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True">
            <Setter TargetName="SwitchTrack" Property="BorderBrush" Value="#95A9C6"/>
          </Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="SwitchTrack" Property="Background" Value="#3478CF"/>
            <Setter TargetName="SwitchTrack" Property="BorderBrush" Value="#5698EC"/>
            <Setter TargetName="SwitchThumb" Property="HorizontalAlignment" Value="Right"/>
          </Trigger>
          <Trigger Property="IsKeyboardFocused" Value="True">
            <Setter TargetName="SwitchTrack" Property="BorderBrush" Value="#D9E8FF"/>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="CaptionButton" TargetType="Button">
      <Setter Property="Width" Value="32"/><Setter Property="Height" Value="30"/>
      <Setter Property="Foreground" Value="#B4BED0"/><Setter Property="Background" Value="#1C222C"/>
      <Setter Property="FontSize" Value="17"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="ButtonSurface" CornerRadius="7" Background="{TemplateBinding Background}">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="ButtonSurface" Property="Background" Value="#323D4F"/></Trigger>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="ButtonSurface" Property="BorderBrush" Value="#73BFFF"/><Setter TargetName="ButtonSurface" Property="BorderThickness" Value="1"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="CornerRadius" Value="10"/><Setter Property="Background" Value="#1A202A"/>
      <Setter Property="BorderBrush" Value="#2C3544"/><Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="12,9"/><Setter Property="Margin" Value="0,0,7,0"/>
    </Style>
    <Style x:Key="MetricValue" TargetType="TextBlock">
      <Setter Property="FontWeight" Value="SemiBold"/><Setter Property="FontSize" Value="17"/>
      <Setter Property="Height" Value="23"/><Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Margin" Value="0,4,0,5"/><Setter Property="TextTrimming" Value="CharacterEllipsis"/>
    </Style>
    <Style TargetType="ProgressBar">
      <Setter Property="Height" Value="6"/><Setter Property="Background" Value="#30394A"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ProgressBar">
        <Grid>
          <Border x:Name="PART_Track" Background="{TemplateBinding Background}" CornerRadius="3"/>
          <Border x:Name="PART_Indicator" Background="{TemplateBinding Foreground}" HorizontalAlignment="Left" CornerRadius="3"/>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="TabItem">
      <Setter Property="Foreground" Value="#ADB9CE"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TabItem">
        <Border x:Name="TabSurface" CornerRadius="7" Margin="0,0,5,7" Padding="11,6" Background="Transparent">
          <ContentPresenter ContentSource="Header"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="TabSurface" Property="Background" Value="#252D3B"/></Trigger>
          <Trigger Property="IsSelected" Value="True">
            <Setter TargetName="TabSurface" Property="Background" Value="#303A4C"/><Setter Property="Foreground" Value="#FFFFFF"/>
          </Trigger>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="TabSurface" Property="BorderBrush" Value="#73BFFF"/><Setter TargetName="TabSurface" Property="BorderThickness" Value="1"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="GridViewColumnHeader">
      <Setter Property="Foreground" Value="#B4BED0"/><Setter Property="Background" Value="#202734"/>
      <Setter Property="FontWeight" Value="SemiBold"/><Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="GridViewColumnHeader">
        <Border Background="{TemplateBinding Background}" Padding="8,6">
          <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"/>
        </Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListView">
      <Setter Property="Background" Value="#171D27"/><Setter Property="Foreground" Value="#F1F4FB"/>
      <Setter Property="BorderThickness" Value="0"/><Setter Property="AlternationCount" Value="2"/>
      <Setter Property="ScrollViewer.HorizontalScrollBarVisibility" Value="Auto"/>
      <Setter Property="ItemContainerStyle"><Setter.Value><Style TargetType="ListViewItem">
        <Setter Property="Foreground" Value="#F1F4FB"/><Setter Property="Padding" Value="1,1"/>
        <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListViewItem">
          <Border x:Name="Row" Background="#171D27" Padding="{TemplateBinding Padding}">
            <GridViewRowPresenter VerticalAlignment="Center"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="ItemsControl.AlternationIndex" Value="1"><Setter TargetName="Row" Property="Background" Value="#1C2330"/></Trigger>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Row" Property="Background" Value="#253044"/></Trigger>
            <Trigger Property="IsSelected" Value="True"><Setter TargetName="Row" Property="Background" Value="#2D394D"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate></Setter.Value></Setter>
      </Style></Setter.Value></Setter>
    </Style>
  </Window.Resources>
  <Border BorderBrush="#343D4C" BorderThickness="1" Padding="16">
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <CheckBox x:Name="Compact" Content="Compact mode" AutomationProperties.Name="Compact mode" Style="{StaticResource HeaderSwitch}" Margin="0,0,13,0"
                    ToolTip="Show only the resource cards, charts, and FPS"/>
          <CheckBox x:Name="Startup" Content="Start with Windows" Style="{StaticResource HeaderSwitch}" Margin="0,0,13,0"
                    ToolTip="Start the widget when you sign in to Windows"/>
          <CheckBox x:Name="Pin" Content="Always on top" Style="{StaticResource HeaderSwitch}" Margin="0,0,13,0"/>
          <Button x:Name="Minimize" Content="−" AutomationProperties.Name="Minimize to tray" ToolTip="Minimize to tray" Style="{StaticResource CaptionButton}" Margin="0,0,5,0"/>
          <Button x:Name="CloseButton" Content="×" AutomationProperties.Name="Hide to tray" ToolTip="Hide to tray" Style="{StaticResource CaptionButton}"/>
        </StackPanel>
        <Border x:Name="TitleGrip" Background="Transparent">
          <TextBlock x:Name="HeaderTitle" Text="Resource Monitor" FontSize="24" FontWeight="SemiBold"/>
        </Border>
      </DockPanel>
      <UniformGrid Grid.Row="1" Columns="4" Margin="0,13,0,0">
        <Border Style="{StaticResource Card}"><StackPanel>
          <DockPanel>
            <TextBlock x:Name="CpuTemp" DockPanel.Dock="Right" Text="— °C" Foreground="#C3CEE1"
                       FontSize="13" FontFamily="Consolas" ToolTip="No temperature reading available"/>
            <TextBlock Text="CPU" Foreground="{StaticResource CpuColor}" FontWeight="SemiBold"/>
          </DockPanel>
          <TextBlock x:Name="CpuText" Text="—" Style="{StaticResource MetricValue}"/>
          <ProgressBar x:Name="CpuBar" Foreground="{StaticResource CpuColor}"/>
          $($metricCharts.Cpu)
        </StackPanel></Border>
        <Border Style="{StaticResource Card}"><StackPanel>
          <DockPanel>
            <TextBlock x:Name="RamTemp" DockPanel.Dock="Right" Text="— °C" Foreground="#C3CEE1"
                       FontSize="13" FontFamily="Consolas" ToolTip="No temperature reading available"/>
            <TextBlock Text="RAM" Foreground="{StaticResource RamColor}" FontWeight="SemiBold"/>
          </DockPanel>
          <TextBlock x:Name="RamText" Text="—" Style="{StaticResource MetricValue}" FontSize="13"/>
          <ProgressBar x:Name="RamBar" Foreground="{StaticResource RamColor}"/>
          $($metricCharts.Ram)
        </StackPanel></Border>
        <Border Style="{StaticResource Card}"><StackPanel>
          <DockPanel>
            <TextBlock x:Name="GpuTemp" DockPanel.Dock="Right" Text="— °C" Foreground="#C3CEE1"
                       FontSize="13" FontFamily="Consolas" ToolTip="No temperature reading available"/>
            <TextBlock Text="GPU" Foreground="{StaticResource GpuColor}" FontWeight="SemiBold"/>
          </DockPanel>
          <TextBlock x:Name="GpuValue" Text="—" Style="{StaticResource MetricValue}"/>
          <ProgressBar x:Name="GpuBar" Foreground="{StaticResource GpuColor}"/>
          $($metricCharts.Gpu)
        </StackPanel></Border>
        <Border Style="{StaticResource Card}" Margin="0"><StackPanel>
          <DockPanel>
            <TextBlock x:Name="VramTemp" DockPanel.Dock="Right" Text="— °C" Foreground="#C3CEE1"
                       FontSize="13" FontFamily="Consolas" ToolTip="No temperature reading available"/>
            <TextBlock Text="VRAM" Foreground="{StaticResource VramColor}" FontWeight="SemiBold"/>
          </DockPanel>
          <TextBlock x:Name="VramText" Text="—" Style="{StaticResource MetricValue}" FontSize="13"/>
          <ProgressBar x:Name="VramBar" Foreground="{StaticResource VramColor}"/>
          $($metricCharts.Vram)
        </StackPanel></Border>
      </UniformGrid>
      <DockPanel Grid.Row="2" Margin="0,6,0,0">
        <Button x:Name="Frames" Content="— FPS" Width="92" FontSize="13" Margin="9,0,0,0" DockPanel.Dock="Right"
                  Foreground="#75D9BC" Style="{StaticResource CaptionButton}"
                  ToolTip="Frame rate of the active application"/>
        <TextBlock x:Name="HardwareText" Foreground="#A5B0C4"
                   FontSize="12" TextWrapping="Wrap" VerticalAlignment="Center" Text="Detecting hardware…"/>
      </DockPanel>
      <DockPanel x:Name="ProcessTools" Grid.Row="3" Margin="0,11,0,9">
        <TextBlock DockPanel.Dock="Left" Text="Add process" Foreground="#C3CEE1" VerticalAlignment="Center" Margin="0,0,10,0"/>
        <TextBox x:Name="FilterBox" Padding="7,4" Background="#1B222D" Foreground="#F1F4FB" BorderBrush="#394455"
          CaretBrush="#F1F4FB" AutomationProperties.Name="Add processes by name or PID"
          ToolTip="Separate names or PIDs with commas. Matches appear in Model Processes."/>
      </DockPanel>
      <TabControl x:Name="ProcessTabs" Grid.Row="4" Background="#171D27" BorderThickness="0" Padding="0">
        <TabItem Header="Top 10 by Usage">$($processTable.Replace('PROCESS_TABLE_NAME','TopProcesses').Replace('PROCESS_PIN_COLUMN',''))</TabItem>
        <TabItem Header="Model Processes">$($processTable.Replace('PROCESS_TABLE_NAME','Processes').Replace('PROCESS_PIN_COLUMN',$pinColumn))</TabItem>
      </TabControl>
      <TextBlock x:Name="Status" Grid.Row="5" Margin="0,8,0,0" Text="Reading metrics…" Foreground="#A5B0C4" TextWrapping="Wrap" FontSize="12"/>
    </Grid>
  </Border>
</Window>
"@
function New-LoadChart($Samples, [string]$Metric, [double]$Latest, [double]$Frequency) {
    $geometry = New-Object Windows.Media.StreamGeometry
    $draw = $geometry.Open()
    try {
        $lastTick = $null
        $lastAdapter = $null
        foreach ($samplePoint in $Samples) {
            $value = $samplePoint[$Metric]
            if ($null -eq $value) {
                $lastTick = $null
                continue
            }
            $secondsAgo = ($Latest - $samplePoint.Tick) / $Frequency
            if ($secondsAgo -gt 600) { continue }

            $x = 119 - (118 * $secondsAgo / 600)
            $y = 38 - (36 * [Math]::Max(0, [Math]::Min(100, $value)) / 100)
            $point = [Windows.Point]::new($x, $y)
            $adapter = if ($Metric -in 'Gpu','Vram') { $samplePoint.Adapter }
            if ($null -eq $lastTick -or ($samplePoint.Tick - $lastTick) / $Frequency -gt 15 -or $adapter -ne $lastAdapter) {
                $draw.BeginFigure($point, $false, $false)
                $draw.LineTo([Windows.Point]::new($x - 0.1, $y), $true, $false)
            } else {
                $draw.LineTo($point, $true, $false)
            }
            $lastTick = $samplePoint.Tick
            $lastAdapter = $adapter
        }
    } finally { $draw.Dispose() }
    $geometry.Freeze()
    return $geometry
}

function Format-Temperature($Value) {
    if ($null -eq $Value -or $Value -lt 0 -or $Value -gt 150) { return '— °C' }
    ([double]$Value).ToString('0', [Globalization.CultureInfo]::InvariantCulture) + ' °C'
}

function Format-Load($Value) {
    if ($null -eq $Value) { return '—' }
    ([double]$Value).ToString('0', [Globalization.CultureInfo]::InvariantCulture) + '%'
}
function Format-Size($Value) {
    if ($null -eq $Value) { return '—' }
    if ($Value -ge 1000000000) { return (($Value / 1000000000).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + ' GB') }
    ($Value / 1000000).ToString('0', [Globalization.CultureInfo]::InvariantCulture) + ' MB'
}

function Set-WidgetStartup([string]$Path, [bool]$Enabled) {
    if (-not $Enabled) {
        [IO.File]::Delete($Path)
        return
    }

    $directory = [IO.Path]::GetDirectoryName($Path)
    $null = [IO.Directory]::CreateDirectory($directory)
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($Path)
    if ($widgetExecutable) {
        $shortcut.TargetPath = $widgetExecutable
        $shortcut.Arguments = ''
        $shortcut.WorkingDirectory = [IO.Path]::GetDirectoryName($widgetExecutable)
    } else {
        $shortcut.TargetPath = Join-Path $PSHOME 'powershell.exe'
        $shortcut.Arguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "' + $PSCommandPath + '"'
        $shortcut.WorkingDirectory = $PSScriptRoot
    }
    $shortcut.Description = 'Resource Monitor'
    $shortcut.Save()
}

function Read-PinnedModels([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        foreach ($name in (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)) { $name }
    }
}

function Save-PinnedModels([string]$Path, [string[]]$Names) {
    $directory = [IO.Path]::GetDirectoryName($Path)
    $null = [IO.Directory]::CreateDirectory($directory)
    $staging = [IO.Path]::Combine($directory, [IO.Path]::GetRandomFileName())
    try {
        $json = ConvertTo-Json -InputObject @($Names)
        [IO.File]::WriteAllText($staging, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($staging, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($staging, $Path)
        }
    } finally { [IO.File]::Delete($staging) }
}

$window = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($layout))
if ($CheckStartupPath) {
    Set-WidgetStartup $CheckStartupPath $true
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($CheckStartupPath)
    $correctTarget = if ($widgetExecutable) {
        $shortcut.TargetPath -eq $widgetExecutable -and -not $shortcut.Arguments
    } else {
        $shortcut.TargetPath -eq (Join-Path $PSHOME 'powershell.exe') -and
            $shortcut.Arguments.EndsWith('"' + $PSCommandPath + '"')
    }
    if (-not [IO.File]::Exists($CheckStartupPath) -or -not $correctTarget) {
        throw 'Startup shortcut target or arguments are incorrect.'
    }
    Set-WidgetStartup $CheckStartupPath $false
    if ([IO.File]::Exists($CheckStartupPath)) { throw 'Startup shortcut was not removed.' }
    if ((Format-Size 1000000000) -notmatch '^1[,.]0 GB$' -or (Format-Size 120000000) -ne '120 MB') {
        throw 'Decimal units are incorrect.'
    }
    'Startup shortcut and decimal units passed.'
    return
}

if ($CheckPinsPath) {
    $target = [Diagnostics.Process]::GetCurrentProcess()
    try { $testName = $target.ProcessName; $testPid = $target.Id } finally { $target.Dispose() }
    $searched = & $sample $null "$testPid"
    if (-not ($searched.Models | Where-Object { $_.PID -eq $testPid -and -not $_.Pinned })) {
        throw 'Search did not return the test process.'
    }
    Save-PinnedModels $CheckPinsPath @($testName, 'offline-test-model')
    $saved = @(Read-PinnedModels $CheckPinsPath)
    $cleared = & $sample $searched '' $saved
    if (-not ($cleared.Models | Where-Object { $_.PID -eq $testPid -and $_.Pinned })) {
        throw "Pinned test PID $testPid, names: $($saved -join ','); rows: $($cleared.Models | ConvertTo-Json -Compress)"
    }
    if (-not ($cleared.Models | Where-Object { $_.Name -eq 'offline-test-model' -and $_.Pinned -and $null -eq $_.PID })) {
        throw 'Pinned offline process disappeared.'
    }
    Save-PinnedModels $CheckPinsPath @()
    if (@(Read-PinnedModels $CheckPinsPath).Count -ne 0) { throw 'Unpin did not persist.' }
    'Search, pin, reload, offline display and unpin passed.'
    return
}

if ($Check) {
    $first = & $sample $null "powershell"
    Start-Sleep -Milliseconds 250
    $second = & $sample $first "powershell"
    if ($second.RamTotal -le 0 -or $null -eq $second.CpuLoad -or $second.Adapters.Count -eq 0 -or $second.Models.Count -eq 0 -or $second.Top.Count -ne 10 -or @($second.Top.PID | Select-Object -Unique).Count -ne 10) {
        throw 'Required metrics could not be collected.'
    }
    $second | Select-Object CpuLoad, RamTotal, Adapters, Top | ConvertTo-Json -Depth 4
    return
}

$controls = @{}
foreach ($name in 'Frames','Compact','Startup','Pin','TitleGrip','Minimize','CloseButton','HeaderTitle','CpuText','CpuBar','CpuTemp','RamTemp','GpuTemp','VramTemp','RamText','RamBar','HardwareText','GpuValue','GpuBar','VramText','VramBar','CpuChart','RamChart','GpuChart','VramChart','FilterBox','ProcessTools','ProcessTabs','Processes','TopProcesses','Status') {
    $controls[$name] = $window.FindName($name)
}
$area = [Windows.SystemParameters]::WorkArea
$window.Left = [Math]::Max($area.Left, $area.Right - $window.Width - 16)
$window.Top = $area.Top + 16
$window.Height = [Math]::Min($window.Height, [Math]::Max($window.MinHeight, $area.Height - 32))
$frameState = @{ Reader = $null; Target = 0; Name = ''; NeedsAccess = $false }
$frameTimer = New-Object Windows.Threading.DispatcherTimer
$frameTimer.Interval = [TimeSpan]::FromMilliseconds(500)
$frameTimer.Add_Tick({
    try {
        $foreground = [WidgetDesktop]::ForegroundProcess()
        if ($foreground -eq 0 -and $frameState.Target) {
            $frameState.Reader.Dispose()
            $frameState.Reader = [WidgetFrameReader]::new($frameTool, $PID)
            $frameState.Target = 0
            $frameState.Name = ''
        }
        if ($foreground -ne 0 -and $foreground -ne $PID -and $foreground -ne $frameState.Target) {
            try {
                $activeProcess = [Diagnostics.Process]::GetProcessById($foreground)
                try { $frameState.Name = $activeProcess.ProcessName } finally { $activeProcess.Dispose() }
                $frameState.Target = $foreground
                $frameState.Reader.Start($foreground)
            } catch [ArgumentException] { return }
        }
        $frameState.NeedsAccess = $frameState.Reader.PermissionDenied
        $measured = $frameState.Reader.ReadFps()
        $controls.Frames.Content = if ($measured -gt 0) { "$measured FPS" } elseif ($frameState.NeedsAccess) { 'Enable FPS' } else { '— FPS' }
        $controls.Frames.ToolTip = if ($frameState.NeedsAccess) {
            'FPS capture needs tracing permission. Click to reopen as administrator.'
        } elseif ($frameState.Reader.Error) {
            'PresentMon could not start capture.'
        } elseif ($frameState.Name) {
            "Displayed frames: $($frameState.Name)"
        } else { 'Switch to a game or 3D application.' }
    } catch {
        $controls.Frames.Content = '— FPS'
        $controls.Frames.ToolTip = 'Could not start FPS capture.'
    }
})
$controls.Frames.Add_Click({
    if (-not $frameState.NeedsAccess) { return }
    try {
        $runAs = @{ Verb = 'RunAs'; ErrorAction = 'Stop' }
        if ($widgetExecutable) {
            $runAs.FilePath = $widgetExecutable
            if ($controls.Compact.IsChecked) { $runAs.ArgumentList = '--compact' }
        } else {
            $runAs.FilePath = Join-Path $PSHOME 'powershell.exe'
            $runAs.ArgumentList = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "' + $PSCommandPath + '"'
            if ($controls.Compact.IsChecked) { $runAs.ArgumentList += ' -StartCompact' }
        }
        Start-Process @runAs
        $window.Close()
    } catch {
        $controls.Frames.ToolTip = 'Could not restart as administrator.'
    }
})

$expanded = @{ Height = $window.Height; MinHeight = $window.MinHeight; SwitchMargin = $controls.Compact.Margin }
$fullViewSections = 'HeaderTitle','Startup','Pin','Minimize','CloseButton','HardwareText','ProcessTools','ProcessTabs','Status'
$controls.Compact.Add_Checked({
    $expanded.Height = $window.ActualHeight
    foreach ($section in $fullViewSections) { $controls[$section].Visibility = 'Collapsed' }
    $controls.Compact.Content = $null
    $controls.Compact.ToolTip = 'Return to full view'
    $controls.Compact.Margin = [Windows.Thickness]::new(0)
    $window.MinHeight = 0
    $window.ResizeMode = 'NoResize'
    $window.SizeToContent = 'Height'
    $window.Opacity = 0.88
})
$controls.Compact.Add_Unchecked({
    $window.Opacity = 1
    $window.SizeToContent = 'Manual'
    $window.ResizeMode = 'CanResize'
    $window.MinHeight = $expanded.MinHeight
    $window.Height = [Math]::Max($window.MinHeight, $expanded.Height)
    $controls.Compact.Content = 'Compact mode'
    $controls.Compact.ToolTip = 'Show only the resource cards, charts, and FPS'
    $controls.Compact.Margin = $expanded.SwitchMargin
    foreach ($section in $fullViewSections) { $controls[$section].Visibility = 'Visible' }
})
if ($StartCompact) { $window.Add_ContentRendered({ $controls.Compact.IsChecked = $true }) }
if ($frameTool -and -not $CheckWindow) {
    $frameState.Reader = [WidgetFrameReader]::new($frameTool, $PID)
    $frameTimer.Start()
} else {
    $controls.Frames.ToolTip = 'PresentMon is unavailable.'
}
$startupDirectory = [Environment]::GetFolderPath('Startup')
if ($startupDirectory) {
    $startupPath = Join-Path $startupDirectory 'AI Resource Widget.lnk'
    $controls.Startup.IsChecked = [IO.File]::Exists($startupPath)
    if ($widgetExecutable -and $controls.Startup.IsChecked -and -not $CheckWindow) {
        try {
            $startupShell = New-Object -ComObject WScript.Shell
            $existingShortcut = $startupShell.CreateShortcut($startupPath)
            if ($existingShortcut.TargetPath -ne $widgetExecutable -or $existingShortcut.Description -ne 'Resource Monitor') {
                Set-WidgetStartup $startupPath $true
            }
        } catch { $controls.Startup.ToolTip = 'Could not update the startup shortcut.' }
    }
    $startupSwitch = @{ Reverting = $false }
    $changeStartup = [Windows.RoutedEventHandler]{
        param($sender, $eventArgs)
        if ($startupSwitch.Reverting) { return }
        try {
            Set-WidgetStartup $startupPath ([bool]$sender.IsChecked)
        } catch {
            $startupSwitch.Reverting = $true
            try { $sender.IsChecked = [IO.File]::Exists($startupPath) }
            finally { $startupSwitch.Reverting = $false }
            [void][Windows.MessageBox]::Show($window, 'Could not change the startup setting.', 'Start with Windows')
        }
    }
    $controls.Startup.Add_Checked($changeStartup)
    $controls.Startup.Add_Unchecked($changeStartup)
} else {
    $controls.Startup.IsEnabled = $false
    $controls.Startup.ToolTip = 'The Windows Startup folder is unavailable.'
}

$controls.Pin.Add_Checked({ $window.Topmost = $true })
$controls.Pin.Add_Unchecked({ $window.Topmost = $false })

$controls.TitleGrip.Add_MouseLeftButtonDown({ $window.DragMove() })
$controls.Minimize.Add_Click({ $window.Hide() })
$controls.CloseButton.Add_Click({ $window.Hide() })

$trayIcon = if ($widgetExecutable) { [Drawing.Icon]::ExtractAssociatedIcon($widgetExecutable) }
if (-not $trayIcon) { $trayIcon = [Drawing.SystemIcons]::Application.Clone() }
$trayMenu = New-Object Windows.Forms.ContextMenuStrip
$toggleWidget = $trayMenu.Items.Add('Hide widget')
$null = $trayMenu.Items.Add([Windows.Forms.ToolStripSeparator]::new())
$exitWidget = $trayMenu.Items.Add('Exit')
$tray = New-Object Windows.Forms.NotifyIcon
$tray.Text = 'Resource Monitor'
$tray.Icon = $trayIcon
$tray.ContextMenuStrip = $trayMenu

function Show-WidgetWindow {
    if (-not $window.IsVisible) { $window.Show() }
    if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
    $null = $window.Activate()
}
$tray.Add_MouseClick({
    param($sender, $eventArgs)
    if ($eventArgs.Button -eq [Windows.Forms.MouseButtons]::Left) { Show-WidgetWindow }
})
$trayMenu.Add_Opening({
    $toggleWidget.Text = if ($window.IsVisible) { 'Hide widget' } else { 'Show widget' }
})
$toggleWidget.Add_Click({
    if ($window.IsVisible) { $window.Hide() } else { Show-WidgetWindow }
})
$exitWidget.Add_Click({ $window.Close() })
$dispatcher = $window.Dispatcher
$window.Add_Closed({ $dispatcher.BeginInvokeShutdown([Windows.Threading.DispatcherPriority]::Background) })

$worker = [runspacefactory]::CreateRunspace()
$worker.Open()
$pinsPath = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'AIResourceWidget\pinned-models.json'
$pins = @{ Names = @(); ReadError = $false }
try { $pins.Names = @(Read-PinnedModels $pinsPath) } catch { $pins.ReadError = $true }

$history = [Collections.Generic.Queue[hashtable]]::new()
$frequency = [Diagnostics.Stopwatch]::Frequency

$state = @{ Previous = $null; Job = $null; Handle = $null; Next = [DateTime]::MinValue }
$controls.FilterBox.Add_TextChanged({
    if ($controls.FilterBox.Text.Trim()) { $controls.ProcessTabs.SelectedIndex = 1 }
    $state.Next = [DateTime]::MinValue
})
$controls.Processes.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($sender, $eventArgs)
    $name = $eventArgs.OriginalSource.DataContext.Name
    try {
        $saved = @(Read-PinnedModels $pinsPath)
        $next = if ($saved -contains $name) { @($saved | Where-Object { $_ -ne $name }) } else { $saved + $name }
        Save-PinnedModels $pinsPath @($next)
        $pins.Names = @($next)
        $pins.ReadError = $false
        $state.Next = [DateTime]::MinValue
    } catch {
        [void][Windows.MessageBox]::Show($window, 'Could not save pinned processes.', 'Pinning')
    }
    $eventArgs.Handled = $true
})

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(250)
$timer.Add_Tick({
    try {
        if ($state.Job -and $state.Handle.IsCompleted) {
            $result = @($state.Job.EndInvoke($state.Handle))
            if ($result.Count -ne 1) { throw ($state.Job.Streams.Error | Out-String) }
            $reading = $result[0]
            $state.Previous = $reading
            $controls.CpuText.Text = Format-Load $reading.CpuLoad
            $controls.CpuBar.Value = [double]$reading.CpuLoad
            $controls.RamText.Text = "$(Format-Size $reading.RamUsed) / $(Format-Size $reading.RamTotal)"
            $controls.RamBar.Value = 100 * $reading.RamUsed / $reading.RamTotal

            $adapter = $reading.Adapters | Sort-Object -Property Load -Descending | Select-Object -First 1
            $sensorTemperatures = $reading.TemperatureSensors.ByAdapter[$adapter.Name]
            $temperatures = @{
                Cpu = $reading.TemperatureSensors.Cpu
                Ram = $reading.TemperatureSensors.Ram
                Gpu = if ($null -ne $adapter.GpuTemp) { $adapter.GpuTemp } elseif ($sensorTemperatures) { $sensorTemperatures.Gpu };
                Vram = if ($null -ne $adapter.VramTemp) { $adapter.VramTemp } elseif ($sensorTemperatures) { $sensorTemperatures.Vram }
            }
            foreach ($metric in 'Cpu','Ram','Gpu','Vram') {
                $temperatureText = Format-Temperature $temperatures[$metric]
                $controls["${metric}Temp"].Text = $temperatureText
                $controls["${metric}Temp"].ToolTip = if ($temperatureText -eq '— °C') { 'No temperature reading available' } else { $null }
            }
            if ($reading.TemperatureSensors.Dimms.Count) {
                $controls.RamTemp.ToolTip = ($reading.TemperatureSensors.Dimms.GetEnumerator() | Sort-Object Name |
                    ForEach-Object { '{0}: {1:0.0} °C' -f $_.Key, $_.Value }) -join "`n"
            }
            $controls.GpuValue.Text = Format-Load $adapter.Load
            $controls.GpuBar.Value = [double]$adapter.Load
            $controls.VramText.Text = Format-Size $adapter.Used
            $controls.VramBar.Value = 0
            if ($adapter.Total -gt 0) {
                $controls.VramText.Text += " / $(Format-Size $adapter.Total)"
                $controls.VramBar.Value = 100 * $adapter.Used / $adapter.Total
            }
            $history.Enqueue(@{
                Tick = $reading.Tick; Adapter = $adapter.Name
                Cpu = $reading.CpuLoad; Ram = $controls.RamBar.Value; Gpu = $adapter.Load
                Vram = if ($adapter.Total -gt 0 -and $null -ne $adapter.Used) { $controls.VramBar.Value } else { $null }
            })
            while ($history.Count -and ($reading.Tick - $history.Peek().Tick) / $frequency -gt 600) {
                $null = $history.Dequeue()
            }
            foreach ($metric in 'Cpu','Ram','Gpu','Vram') {
                $controls["${metric}Chart"].Data = New-LoadChart $history $metric $reading.Tick $frequency
            }
            $gpuName = if ($adapter.Name) { $adapter.Name } else { 'unavailable' }
            $cpuName = if ($reading.Hardware.Cpu) { $reading.Hardware.Cpu } else { 'unavailable' }
            $ramInfo = Format-Size $reading.RamTotal
            if ($reading.Hardware.Memory) { $ramInfo += " $($reading.Hardware.Memory)" }
            $controls.HardwareText.Text = "GPU $gpuName · CPU $cpuName · RAM $ramInfo"
            $controls.HardwareText.ToolTip = @(
                "CPU: $cpuName"
                "RAM: $ramInfo"
                $reading.Adapters | ForEach-Object { "GPU: $($_.Name) · $(Format-Load $_.Load) · $(Format-Size $_.Used) VRAM" }
            ) -join "`n"
            $tables = @{ Processes = $reading.Models; TopProcesses = $reading.Top }
            foreach ($table in $tables.Keys) {
                $leaders = @{}
                foreach ($metric in 'Cpu','Ram','Gpu') {
                    $leader = $tables[$table] | Where-Object { $_.$metric -gt 0 } |
                        Sort-Object -Property @{Expression=$metric;Descending=$true}, PID | Select-Object -First 1
                    if ($leader) { $leaders[$metric] = $leader.PID }
                }
                $controls[$table].ItemsSource = @($tables[$table] | ForEach-Object {
                    [pscustomobject]@{
                        Name = $_.Name
                        PID = if ($null -eq $_.PID) { '—' } else { $_.PID };
                        PinAction = if ($_.Pinned) { 'Unpin' } else { 'Pin' };
                        Cpu = Format-Load $_.Cpu; CpuLevel = [double]$_.Cpu; CpuLead = $leaders['Cpu'] -eq $_.PID
                        Ram = Format-Size $_.Ram; RamLevel = 100 * $_.Ram / $reading.RamTotal; RamLead = $leaders['Ram'] -eq $_.PID
                        Gpu = Format-Load $_.Gpu; GpuLevel = [double]$_.Gpu; GpuLead = $leaders['Gpu'] -eq $_.PID
                        Vram = Format-Size $_.Vram; VramLead = $false
                    }
                })
            }
            $controls.Status.Text = "Updated $(Get-Date -Format 'HH:mm:ss') · Highlighted cells mark the highest usage."
            if ($pins.ReadError) { $controls.Status.Text += ' · Pinned processes could not be loaded.' }
            if (-not $reading.Models.Count) {
                $controls.Status.Text += ' · No model processes found. Enter a name or PID to find one.'
            }
            $state.Job.Dispose()
            $state.Job = $null
            $state.Next = [DateTime]::UtcNow.AddSeconds(2)
        }
        if (-not $state.Job -and [DateTime]::UtcNow -ge $state.Next) {
            $state.Job = [powershell]::Create()
            $state.Job.Runspace = $worker
            $null = $state.Job.AddScript($sample.ToString()).AddArgument($state.Previous).AddArgument($controls.FilterBox.Text).AddArgument($pins.Names).AddArgument($null).AddArgument($nativeSensors)
            $state.Handle = $state.Job.BeginInvoke()
        }
    } catch {
        if ($state.Job) { $state.Job.Dispose(); $state.Job = $null }
        if ($CheckWindow) { Write-Warning ($_ | Out-String) }
        $state.Next = [DateTime]::UtcNow.AddSeconds(4)
        $controls.Status.Text = 'Could not refresh metrics. Retrying…'
    }
})
if ($CheckWindow) {
    $deadline = [DateTime]::UtcNow.AddSeconds(12)
    $trayTest = @{ Passed = $false }
    $probe = New-Object Windows.Threading.DispatcherTimer
    $probe.Interval = [TimeSpan]::FromMilliseconds(250)
    $compactTest = @{ Height = $null; Passed = $false }
    $probe.Add_Tick({
        if (($controls.TopProcesses.Items.Count -eq 10 -and $controls.TopProcesses.Items[0].Cpu -ne '—' -and -not $state.Job) -or [DateTime]::UtcNow -gt $deadline) {
            if ($CheckCompact -and -not $compactTest.Height) {
                $compactTest.Height = $window.ActualHeight
                $controls.Compact.IsChecked = $true
                return
            }
            if ($CheckCompact) {
                $nativeOpacity = $window.Opacity
                $compactTest.Details = "compact=$($window.ActualHeight); full=$($compactTest.Height); alpha=$nativeOpacity"
                $compactTest.Passed = $window.ActualHeight -lt $compactTest.Height - 150 -and
                    $controls.ProcessTabs.Visibility -eq 'Collapsed' -and
                    $controls.HardwareText.Visibility -eq 'Collapsed' -and
                    $controls.HeaderTitle.Visibility -eq 'Collapsed' -and
                    $controls.Startup.Visibility -eq 'Collapsed' -and
                    $controls.Pin.Visibility -eq 'Collapsed' -and
                    $controls.Minimize.Visibility -eq 'Collapsed' -and
                    $controls.CloseButton.Visibility -eq 'Collapsed' -and
                    $controls.Compact.Visibility -eq 'Visible' -and
                    $null -eq $controls.Compact.Content -and
                    $controls.Frames.Visibility -eq 'Visible' -and
                    $window.AllowsTransparency -and $window.Opacity -eq 0.88
            }
            if ($PreviewPath -and $state.Previous) {
                $bitmap = New-Object Windows.Media.Imaging.RenderTargetBitmap ([int]$window.ActualWidth),([int]$window.ActualHeight),96,96,([Windows.Media.PixelFormats]::Pbgra32)
                $bitmap.Render($window)
                $encoder = New-Object Windows.Media.Imaging.PngBitmapEncoder
                $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
                $file = [IO.File]::Create($PreviewPath)
                try { $encoder.Save($file) } finally { $file.Dispose() }
            }
            if ($CheckCompact) {
                $controls.Compact.IsChecked = $false
                $window.UpdateLayout()
                $compactTest.Details += "; restored=$($window.ActualHeight); alpha=$($window.Opacity)"
                $compactTest.Passed = $compactTest.Passed -and
                    [Math]::Abs($window.ActualHeight - $compactTest.Height) -lt 2 -and
                    $controls.ProcessTabs.Visibility -eq 'Visible' -and
                    $controls.Frames.Visibility -eq 'Visible' -and
                    $controls.HardwareText.Visibility -eq 'Visible' -and
                    $controls.HeaderTitle.Visibility -eq 'Visible' -and
                    $controls.Compact.Content -eq 'Compact mode' -and
                    $window.Opacity -eq 1
            }
            if ($window.ShowInTaskbar -or -not $tray.Visible -or -not $tray.Icon) {
                $trayTest.Passed = $false
            } else {
                $toggleWidget.PerformClick()
                $hidden = -not $window.IsVisible -and $tray.Visible
                $toggleWidget.PerformClick()
                $trayTest.Passed = $hidden -and $window.IsVisible -and -not $window.ShowInTaskbar
            }
            $probe.Stop()
            $window.Close()
        }
    })
    $controls.FilterBox.Text = 'powershell'
    $probe.Start()
}
$timer.Start()
try {
    $tray.Visible = $true
    $window.Show()
    [Windows.Threading.Dispatcher]::Run()
} finally {
    $tray.Visible = $false
    $tray.Dispose()
    $trayMenu.Dispose()
    $trayIcon.Dispose()
    $frameTimer.Stop()
    if ($frameState.Reader) { $frameState.Reader.Dispose() }
    $timer.Stop()
    if ($state.Job) { $state.Job.Dispose() }
    $worker.Dispose()
}


if ($CheckWindow) {
    if (-not $trayTest.Passed) { throw 'Tray-only mode or hide/restore check failed.' }
    if (-not $state.Previous -or $controls.Processes.Items.Count -eq 0 -or $controls.TopProcesses.Items.Count -ne 10) {
        throw "Window rows: models=$($controls.Processes.Items.Count), top=$($controls.TopProcesses.Items.Count), status=$($controls.Status.Text)"
    }
    foreach ($metric in 'Cpu','Ram','Gpu','Vram') {
        if ($null -eq $controls["${metric}Chart"].Data) { throw "$metric chart did not update." }
    }
    $testPoints = @(
        @{Tick = 0; Cpu = 50}, @{Tick = 7; Cpu = 40}, @{Tick = 14; Cpu = $null},
        @{Tick = 21; Cpu = 70}, @{Tick = 28; Cpu = 80}, @{Tick = 628; Cpu = 100}
    )
    $testGraph = [Windows.Media.PathGeometry]::CreateFromGeometry((New-LoadChart $testPoints 'Cpu' 628 1))
    if ($testGraph.Figures.Count -ne 2 -or $testGraph.Figures[0].StartPoint.X -ne 1 -or $testGraph.Figures[1].StartPoint.X -ne 119) {
        throw "Chart window or gap mismatch: $($testGraph.Figures.Count) / $($testGraph.ToString())"
    }
    if ($CheckCompact -and -not $compactTest.Passed) { throw "Compact mode check failed: $($compactTest.Details)" }
    if ($controls.HardwareText.Text -notmatch 'GPU .+ · CPU .+ · RAM .+ GB') { throw 'Hardware summary was not populated.' }
    $fpsTest = [WidgetFrameReader]::new('', $PID)
    $fpsTest.AcceptRow('Application,SwapChainAddress,MsBetweenDisplayChange')
    for ($i = 0; $i -lt 4; $i++) {
        $fpsTest.AcceptRow('test-game.exe,0x12,16.6667')
        $fpsTest.AcceptRow('test-game.exe,0x34,33.3333')
    }
    if ($fpsTest.ReadFps() -ne 60) { throw 'FPS sample parsing did not return 60.' }
    $fpsTest.Dispose()
    if ($frameTool) {
        $captureTest = [WidgetFrameReader]::new($frameTool, $PID)
        try {
            $captureTest.Start($PID)
            for ($attempt = 0; $attempt -lt 12 -and -not $captureTest.Error; $attempt++) {
                Start-Sleep -Milliseconds 100
            }
            if ($captureTest.PermissionDenied) { 'PresentMon reports that Windows denied ETW access.' }
            elseif ($captureTest.Error) { throw $captureTest.Error }
            else { 'PresentMon started an ETW capture.' }
        } finally { $captureTest.Dispose() }
    }
    if ((Format-Temperature 47.09) -ne '47 °C' -or (Format-Temperature $null) -ne '— °C') {
        throw 'Temperature formatting failed.'
    }
    foreach ($metric in 'Cpu','Ram','Gpu','Vram') {
        $temperatureText = $controls["${metric}Temp"].Text
        if ($temperatureText -notmatch '^(?:—|\d+) °C$') { throw "$metric temperature was not displayed." }
        "${metric}: $temperatureText"
    }
    $testTree = @'
{"Children":[{"Text":"Samsung","HardwareId":"/memory/dimm/1","Children":[{"Text":"Temperatures","Children":[{"Text":"DIMM #1","SensorId":"/memory/dimm/1/temperature/0","Value":"48,3 °C"},{"Text":"Thermal Sensor Critical High Limit","SensorId":"/memory/dimm/1/temperature/5","RawValue":85}]}]},{"Text":"Samsung","HardwareId":"/memory/dimm/2","Children":[{"Text":"DIMM #2","SensorId":"/memory/dimm/2/temperature/0","RawValue":49.6}]},{"Text":"CPU Package","SensorId":"/intelcpu/0/temperature/12","RawValue":56},{"Text":"NVIDIA Test GPU","HardwareId":"/gpu-nvidia/0","Children":[{"Text":"GPU Memory Junction","SensorId":"/gpu-nvidia/0/temperature/2","RawValue":67}]}]}
'@
    $testReading = & $sample $null '' @() ($testTree | ConvertFrom-Json)
    if ($testReading.TemperatureSensors.Ram -ne 49.6 -or $testReading.TemperatureSensors.Dimms['DIMM #1'] -ne 48.3 -or
        $testReading.TemperatureSensors.Cpu -ne 56 -or $testReading.TemperatureSensors.ByAdapter['NVIDIA Test GPU'].Vram -ne 67) {
        throw 'LibreHardwareMonitor temperature extraction failed.'
    }
    if ($nativeSensors) {
        $nativeReading = & $sample $null '' @() $null $nativeSensors -SkipSensorWeb
        foreach ($name in $nativeReading.TemperatureSensors.ByAdapter.Keys) {
            $nativeGpu = $nativeReading.TemperatureSensors.ByAdapter[$name]
            "Embedded reader: $name | GPU $(Format-Temperature $nativeGpu.Gpu) | VRAM $(Format-Temperature $nativeGpu.Vram)"
        }
    }
    Write-Output $controls.HardwareText.Text
}
































