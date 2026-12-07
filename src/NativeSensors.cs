using System;
using System.Collections.Generic;
using LibreHardwareMonitor.Hardware;

internal sealed class NativeSensors : IDisposable
{
    private Computer computer;
    private bool unavailable;

    public SensorNode Read()
    {
        if (unavailable) return null;
        try
        {
            if (computer == null)
            {
                computer = new Computer {
                    IsCpuEnabled = true, IsGpuEnabled = true, IsMemoryEnabled = true
                };
                computer.Open();
            }

            var root = new SensorNode { Text = "Computer" };
            foreach (IHardware hardware in computer.Hardware)
                root.Children.Add(ReadHardware(hardware));
            return root;
        }
        catch
        {
            unavailable = true;
            return null;
        }
    }

    private static SensorNode ReadHardware(IHardware hardware)
    {
        var node = new SensorNode { Text = hardware.Name, HardwareId = hardware.Identifier.ToString() };
        try
        {
            hardware.Update();
            foreach (ISensor sensor in hardware.Sensors)
            {
                if (!sensor.Value.HasValue) continue;
                if (sensor.SensorType != SensorType.Temperature && sensor.SensorType != SensorType.Load &&
                    sensor.SensorType != SensorType.SmallData) continue;

                node.Children.Add(new SensorNode {
                    Text = sensor.Name,
                    SensorId = sensor.Identifier.ToString(),
                    RawValue = sensor.Value.Value
                });
            }
        }
        catch
        {
            // An inaccessible device should not hide readings from another one.
        }

        foreach (IHardware child in hardware.SubHardware)
            node.Children.Add(ReadHardware(child));
        return node;
    }

    public void Dispose()
    {
        if (computer == null) return;
        try { computer.Close(); }
        catch { }
        computer = null;
    }
}

public sealed class SensorNode
{
    public string Text { get; set; }
    public string HardwareId { get; set; }
    public string SensorId { get; set; }
    public float? RawValue { get; set; }
    public List<SensorNode> Children { get; private set; }

    public SensorNode()
    {
        Children = new List<SensorNode>();
    }
}
