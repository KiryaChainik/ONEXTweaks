#Requires -Version 5.1
param(
    [Parameter(Mandatory)][string]$OutputRoot,
    [ValidatePattern('^[0-9a-fA-F]{40}$')][string]$BetaCertificateThumbprint,
    [string[]]$RollbackWidget,
    [string]$FrameworkDirectory
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$null = New-Item -ItemType Directory -Path $OutputRoot
$dotnet = (Get-Command dotnet.exe).Source
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$msbuild = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Workload.Universal -find 'MSBuild\Current\Bin\MSBuild.exe' | Select-Object -First 1
$uwpSdks = Join-Path (Split-Path -Parent $dotnet) 'sdk\6.0.423\Sdks'
$sdkBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin\10.0.26100.0\x64'
$signTool = Join-Path $sdkBin 'signtool.exe'
if (!(Test-Path -LiteralPath $signTool)) { throw "SignTool is missing: $signTool" }
if ($BetaCertificateThumbprint -and (!$RollbackWidget.Count -or @($RollbackWidget | Where-Object { !(Test-Path -LiteralPath $_ -PathType Leaf) }).Count)) {
    throw 'Supply the signed previous-release MSIX packages for beta updates.'
}

& (Join-Path $root 'tools/Build-Widget.ps1') -Configuration Release -InstalledDistribution -Dotnet $dotnet -MSBuild $msbuild -UwpSdks $uwpSdks -Native:([bool]$BetaCertificateThumbprint)
$dependencyManager = Join-Path $root 'src/ONEXTweaks.DependencyManager/bin/Release/net48/ONEXTweaks.DependencyManager.exe'
$dependencyReport = Join-Path (Get-Item -LiteralPath $OutputRoot).FullName 'dependency-models.json'
$dependencyTest = Start-Process -FilePath $dependencyManager -ArgumentList @('--models', ('"{0}"' -f $dependencyReport)) -Wait -PassThru
if ($dependencyTest.ExitCode -ne 0 -or !(Test-Path -LiteralPath $dependencyReport -PathType Leaf)) {
    throw 'DependencyManager model checks did not complete.'
}
$dependencyResult = [IO.File]::ReadAllText($dependencyReport) | ConvertFrom-Json
if ($dependencyResult.passed -ne $true -or $dependencyResult.modelOnly -ne $true) {
    throw 'DependencyManager model checks failed.'
}
Write-Host "Passed $($dependencyResult.checks) DependencyManager model checks."
& (Join-Path $root 'tools/Build-PowerAgent.ps1')
$bridge = Join-Path $OutputRoot 'Bridge'
& $dotnet publish (Join-Path $root 'src/ONEXTweaks.WidgetBridge/ONEXTweaks.WidgetBridge.csproj') -c Release -r win-x64 --self-contained true -o $bridge
if ($LASTEXITCODE) { throw 'Bridge publish failed.' }
$bridgeImage = Join-Path $bridge 'ONEXTweaks.WidgetBridge.exe'
foreach ($verification in 'overlay-preset-model', 'controller-ds4-aux-model') {
    $report = Join-Path $OutputRoot "$verification.json"
    $check = Start-Process -FilePath $bridgeImage -ArgumentList @("--$verification-verify", ('"' + $report + '"')) -Wait -PassThru
    if ($check.ExitCode -ne 0 -or !(Test-Path -LiteralPath $report)) { throw "Bridge verification failed: $verification" }
    Get-Content -LiteralPath $report
}

$widgetRoot = Join-Path $root 'src/ONEXTweaks.Widget/XboxGamingBar'
$packages = @(Get-ChildItem -LiteralPath (Join-Path $widgetRoot 'AppPackages') -Recurse -File -Filter '*.msix')
if ($packages.Count -ne 1) { throw "Expected one widget MSIX, found $($packages.Count)." }
[xml]$manifest = Get-Content -LiteralPath (Join-Path $widgetRoot 'Package.appxmanifest') -Raw
$certificate = if ($BetaCertificateThumbprint) {
    Get-Item -LiteralPath "Cert:\CurrentUser\My\$BetaCertificateThumbprint"
} else {
    New-SelfSignedCertificate -Type CodeSigningCert -Subject $manifest.Package.Identity.Publisher -CertStoreLocation 'Cert:\CurrentUser\My' -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddHours(2)
}
try {
    & $signTool sign /fd SHA256 /sha1 $certificate.Thumbprint $packages[0].FullName
    if ($LASTEXITCODE) { throw 'CI package signing failed.' }
    $bundle = Join-Path $OutputRoot 'Bundle'
    $options = @()
    foreach ($rollback in $RollbackWidget) { $options += @('--rollback-widget', $rollback) }
    if ($FrameworkDirectory) { $options += @('--framework-dir', $FrameworkDirectory) }
    & python (Join-Path $root 'tools/installer/build_runtime_bundle.py') `
        --widget $packages[0].FullName --package-family ONEXTweaks.Widget_3a23eh8tyg7na --bridge $bridge `
        --launcher (Join-Path $root 'src/ONEXTweaks.CompanionLauncher/bin/Release/net48/ONEXTweaks.CompanionLauncher.exe') `
        --dependency-manager $dependencyManager `
        --power-agent (Join-Path $root 'artifacts/PowerAgent/ONEXTweaks.PowerAgent.exe') --output $bundle @options
    if ($LASTEXITCODE) { throw 'CI runtime bundle failed.' }
} finally {
    if (!$BetaCertificateThumbprint) { Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($certificate.Thumbprint)" }
}

$payload = Join-Path $OutputRoot 'Payload'
$mode = if ($BetaCertificateThumbprint) { '--beta' } else { '--development' }
& python (Join-Path $root 'tools/installer/setup/build_payload.py') $bundle $payload $mode
if ($LASTEXITCODE) { throw 'CI Setup payload failed.' }
$setupOptions = @{ OutputDirectory=(Join-Path $OutputRoot 'Setup') }
if ($BetaCertificateThumbprint) {
    $setupOptions.SignTool = $signTool
    $setupOptions.CertificateThumbprint = $BetaCertificateThumbprint
}
& (Join-Path $payload 'Build-ONEXTweaksSetup.ps1') @setupOptions
