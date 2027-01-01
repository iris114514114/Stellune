param([string]$Output = "$PSScriptRoot\..\..\dist\Stellune.exe")
$ErrorActionPreference = 'Stop'
$runtime = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319"
$metadata = "$env:WINDIR\System32\WinMetadata"
$refs = @(
  "$runtime\System.Runtime.WindowsRuntime.dll"
  "$runtime\System.Runtime.dll"
  "$runtime\System.Runtime.InteropServices.WindowsRuntime.dll"
  "$metadata\Windows.Foundation.winmd"
  "$metadata\Windows.Devices.winmd"
  "$metadata\Windows.Storage.winmd"
  "$metadata\Windows.Networking.winmd"
  "$metadata\Windows.Media.winmd"
) | ForEach-Object { "/reference:$_" }
[IO.Directory]::CreateDirectory((Split-Path -Parent $Output)) | Out-Null
& "$runtime\csc.exe" /nologo /codepage:65001 /target:winexe "/win32icon:$PSScriptRoot\..\airwand.ico" /optimize+ /platform:x64 "/out:$Output" $refs "$PSScriptRoot\AirWandBLE.cs"
if ($LASTEXITCODE) { throw "AirWand BLE build failed" }
