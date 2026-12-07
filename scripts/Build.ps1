param()
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$cache = Join-Path $root '.build'
$dist = Join-Path $root 'dist'
$null = New-Item -ItemType Directory -Force $cache, $dist

function Get-VerifiedAsset([string]$Url, [string]$FileName, [string]$Sha256) {
    $file = Join-Path $cache $FileName
    if (-not (Test-Path -LiteralPath $file) -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $Sha256) {
        Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $file
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $Sha256) {
            throw "SHA-256 mismatch: $FileName"
        }
    }
    return $file
}

$presentMon = Get-VerifiedAsset `
    'https://github.com/GameTechDev/PresentMon/releases/download/v2.6.1/PresentMon-2.6.1-x64.exe' `
    'PresentMon-2.6.1-x64.exe' '809c339627136cb618b1c702a330045614d90bed42a9a4c74f0d817d8142845a'
$sensorArchive = Get-VerifiedAsset `
    'https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases/download/v0.9.6/LibreHardwareMonitor.zip' `
    'LibreHardwareMonitor-0.9.6.zip' '086d9f1b5a99e643edc2cfaaac16051685b551e4c5ac0b32a57c58c0e529c001'
$sensorDir = Join-Path $cache 'LibreHardwareMonitor-0.9.6'
Expand-Archive -LiteralPath $sensorArchive -DestinationPath $sensorDir -Force

$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$automationAssembly = [System.Management.Automation.PowerShell].Assembly.Location
$resources = @(
    "/resource:$root\src\AI-Resource-Widget.ps1,ResourceMonitor.Widget.ps1",
    "/resource:$presentMon,ResourceMonitor.PresentMon.exe",
    "/resource:$root\licenses\PresentMon-LICENSE.txt,ResourceMonitor.PresentMon.LICENSE",
    "/resource:$root\licenses\LibreHardwareMonitor-LICENSE.txt,ResourceMonitor.Sensor.LICENSE",
    "/resource:$root\licenses\LibreHardwareMonitor-NOTICES.txt,ResourceMonitor.Sensor.NOTICES"
)
$assemblies = 'LibreHardwareMonitorLib', 'System.Memory', 'RAMSPDToolkit-NDD', 'HidSharp',
    'DiskInfoToolkit', 'System.Runtime.CompilerServices.Unsafe', 'BlackSharp.Core',
    'System.Numerics.Vectors', 'System.Buffers'
foreach ($assembly in $assemblies) {
    $resources += "/resource:$sensorDir\$assembly.dll,ResourceMonitor.Sensor.$assembly.dll"
}
& $compiler /nologo /target:winexe "/out:$dist\ResourceMonitor.exe" "/win32icon:$root\assets\ResourceMonitor.ico" `
    "/reference:$automationAssembly" '/reference:System.Windows.Forms.dll' "/reference:$sensorDir\LibreHardwareMonitorLib.dll" `
    @resources "$root\src\ResourceMonitor.cs" "$root\src\NativeSensors.cs"
if ($LASTEXITCODE -ne 0) { throw 'Resource Monitor build failed.' }
Write-Output (Join-Path $dist 'ResourceMonitor.exe')
