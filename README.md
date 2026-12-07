<p align="center">
  <img src="docs/icon.png" width="56" alt="">
</p>

<h1 align="center">Resource Monitor</h1>

<p align="center">
  A portable Windows 11 desktop widget for watching what your PC is doing,
  from local AI workloads to games.
</p>

<p align="center">
  <a href="https://github.com/Snowsxe/resource-monitor/releases/latest/download/ResourceMonitor.exe"><strong>Download ResourceMonitor.exe</strong></a>
  · <a href="https://github.com/Snowsxe/resource-monitor/releases">Releases</a>
  · <a href="docs/README.ru.md">По-русски</a>
</p>

![Resource Monitor full view with demo data](docs/full-view.png)

| Monitoring | What you get |
|---|---|
| System load | CPU, RAM, GPU, and VRAM with rolling 10-minute graphs and live temperatures where available |
| Processes | Top 10 by GPU, CPU, and RAM usage, plus a separate model process list with persistent pins |
| Frame rate | Displayed FPS for the active game or 3D application, measured with PresentMon |
| Desktop controls | A translucent compact view, optional always-on-top and Windows startup, and a system tray icon |

<details>
<summary>Compact view</summary>

![Translucent compact view with demo data](docs/compact-view.png)

</details>

## Get started

1. Download `ResourceMonitor.exe` from the [latest release](https://github.com/Snowsxe/resource-monitor/releases/latest) and run it on **Windows 11 x64**. Keep it in the folder you want to use if enabling startup.
2. Use **Compact mode** for a smaller overlay. Click the switch in its top-right corner to expand it again.
3. The **−** and **×** buttons hide the window. Click the tray icon to restore it. To stop monitoring, right-click the icon and select **Exit**. Windows may put the icon in the tray overflow.
4. To keep track of a model process, search by name or PID, then select **Pin**. Pins are saved by process name, so they survive PID changes and widget restarts.

### Hardware and FPS

- The executable includes the sensor library and PresentMon. Basic monitoring runs without a separate monitor application.
- Temperature availability depends on the device, driver, and Windows permissions. The RAM card shows the hottest available module reading. Hover over it to see each available DIMM measurement. A dash means no reading is available.
- If LibreHardwareMonitor is already providing data at `127.0.0.1:8085`, Resource Monitor can also read that local endpoint. The widget does not start a server or send sensor data to a remote service.
- If **Enable FPS** appears, Windows requires additional tracing permissions. Select it to reopen the widget as administrator if you want to enable capture. A game or hardware-accelerated application needs to be active for a measurement.

The screenshots use demo data.

## Build from source

In Windows PowerShell 5.1, from the repository root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\Build.ps1
```

The build uses the Windows .NET Framework compiler, downloads pinned dependencies from their official releases, verifies their SHA-256 digests, and writes `dist\ResourceMonitor.exe`.

## Third-party components

Resource Monitor bundles [LibreHardwareMonitor 0.9.6](https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/tree/v0.9.6) and [PresentMon 2.6.1](https://github.com/GameTechDev/PresentMon/tree/v2.6.1). See [licenses/](licenses/) for the upstream license texts. To view the bundled notices, run `ResourceMonitor.exe --licenses`.
