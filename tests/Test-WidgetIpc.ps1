#Requires -Version 5.1
param(
    [ValidateSet('GameBar','Standalone')][string]$Mode = 'GameBar',
    [string]$ExpectedBridgePath = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'ONEXTweaks\WidgetBridge\ONEXTweaks.WidgetBridge.exe'),
    [ValidateRange(1,180)][int]$TimeoutSeconds = 45
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$session = (Get-Process -Id $PID).SessionId
if ($session -eq 0 -or ![Environment]::UserInteractive) {
    throw 'Run this test in the interactive desktop of the registered widget owner.'
}
$packages = @(Get-AppxPackage -Name 'ONEXTweaks.Widget' -PackageTypeFilter Main)
if ($packages.Count -ne 1 -or $packages[0].Status -ne 'Ok') {
    throw 'Install and register the candidate ONEXTweaks widget in this Windows account.'
}
$package = $packages[0]
$expected = (Get-Item -LiteralPath $ExpectedBridgePath).FullName
$local = Join-Path $env:LOCALAPPDATA ('Packages\' + $package.PackageFamilyName + '\LocalState')
$null = [IO.Directory]::CreateDirectory($local)
$arm = Join-Path $local 'onex-widget-ipc-probe.arm'
$reportPath = Join-Path $local 'onex-widget-ipc-probe.json'
$run = [guid]::NewGuid().ToString('N')

if ($Mode -eq 'Standalone' -and !('OnexWidgetIpcActivation' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class OnexWidgetIpcActivation
{
    [ComImport, Guid("2E941141-7F97-4756-BA1D-9DECDE894A3D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IApplicationActivationManager
    {
        void ActivateApplication([MarshalAs(UnmanagedType.LPWStr)] string appId,
            [MarshalAs(UnmanagedType.LPWStr)] string arguments, uint options, out uint processId);
    }

    public static void Launch(string appId)
    {
        var type = Type.GetTypeFromCLSID(new Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C"), true);
        object instance = Activator.CreateInstance(type);
        try
        {
            uint processId;
            ((IApplicationActivationManager)instance).ActivateApplication(appId, "--onex-ipc-probe", 0, out processId);
        }
        finally { Marshal.ReleaseComObject(instance); }
    }
}
'@
}

$marker = [IO.File]::Open($arm, 'CreateNew', 'Write', 'None')
try {
    try {
        $bytes = [Text.Encoding]::ASCII.GetBytes($run)
        $marker.Write($bytes, 0, $bytes.Length)
    } finally { $marker.Dispose() }

    if ($Mode -eq 'Standalone') {
        [OnexWidgetIpcActivation]::Launch($package.PackageFamilyName + '!App')
    } else {
        Start-Process ('ms-gamebar://launchforeground/activate/' + $package.PackageFamilyName + '_App_GamingWidget')
    }

    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $report = $null
    do {
        if ([IO.File]::Exists($reportPath)) {
            $candidate = $null
            try {
                $candidate = [IO.File]::ReadAllText($reportPath) | ConvertFrom-Json -ErrorAction Stop
            } catch {
                # The widget can replace and write the report between polls.
            }
            if ($candidate -and $candidate.run -ceq $run -and $candidate.mode -ceq $Mode) { $report = $candidate; break }
        }
        Start-Sleep -Milliseconds 250
    } while ([datetime]::UtcNow -lt $deadline)
    if (!$report) { throw "No fresh $Mode IPC report. Close any existing widget window and repeat with the candidate package." }
    if ($report.pipeError -ne 0 -or !$report.serverPid) {
        throw "The packaged widget connected, but GetNamedPipeServerProcessId failed with Win32 error $($report.pipeError)."
    }

    $server = Get-Process -Id ([int]$report.serverPid)
    $widget = Get-Process -Id ([int]$report.widgetPid)
    $expectedWidget = Join-Path $package.InstallLocation 'XboxGamingBar.exe'
    if ($server.SessionId -ne $session -or $server.Path -ine $expected -or
        $widget.SessionId -ne $session -or $widget.Path -ine $expectedWidget) {
        throw 'The packaged widget or its named pipe server differs from the expected process or session.'
    }
    [pscustomobject]@{
        passed = $true
        mode = $Mode
        package = $package.PackageFullName
        widgetPid = $widget.Id
        bridgePid = $server.Id
        serverQueryAvailableInAppContainer = $report.processError -eq 0
        processError = $report.processError
    } | ConvertTo-Json -Compress
} finally {
    [IO.File]::Delete($arm)
}
