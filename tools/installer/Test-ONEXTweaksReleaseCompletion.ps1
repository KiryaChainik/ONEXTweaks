#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Complete-ONEXTweaksRelease.ps1')

$package = [pscustomobject]@{ PackageFullName='ONEXTweaks.Widget_0.29.1110.0_x64__0123456789abc';
    PackageFamilyName='ONEXTweaks.Widget_0123456789abc'; Architecture='X64'; Status='Ok' }
$plan = [pscustomobject]@{ Receipt=$package.PSObject.Copy(); Tasks=@{
    'ONEXTweaks-Startup'=$true; 'ONEXTweaks-WidgetBridge'=$true; 'ONEXTweaks-ControllerInputRecovery'=$true;
    'ONEXTweaks-RTSS'=$true; 'ONEXTweaks-PowerAgent'=$true } }
$runtime = [pscustomobject]@{ Backend='Healthy'; RtssTask='Ready'; RtssSession='Running' }
$components = @([pscustomobject]@{ Name='usbip'; Status='Installed' }, [pscustomobject]@{ Name='OEM'; Status='Not applicable' })

function Assert-Readiness($Expected, [bool]$Hardware = $true, [bool]$Restart = $false, [bool]$Verified = $true) {
    $actual = Get-ONEXTweaksReleaseReadiness $plan $package $runtime $components $Hardware $Restart $Verified
    if ($actual -cne $Expected) { throw "Expected '$Expected', got '$actual'" }
}
Assert-Readiness 'Ready'
Assert-Readiness 'Waiting for protected PowerAgent hardware readback' $true $false $false
$runtime.Backend = 'PowerAgent hardware readback unavailable'
Assert-Readiness $runtime.Backend
$runtime.Backend = 'Healthy'
$runtime.RtssTask = 'Missing'
Assert-Readiness 'RTSS startup task unconfirmed'
$runtime.RtssTask = 'Ready'
$runtime.RtssSession = 'Unavailable'
Assert-Readiness 'RTSS is not running in the widget owner session'
$runtime.RtssSession = 'Running'
Assert-Readiness 'Windows restart required' $true $true
$components[0].Status = 'Driver service reported error 577'
Assert-Readiness 'Prerequisite verification incomplete'
$components[0].Status = 'Installed'
$plan.Tasks.Remove('ONEXTweaks-PowerAgent')
Assert-Readiness 'Release task is not owned: ONEXTweaks-PowerAgent'
Assert-Readiness 'Ready' $false $false $false
$package.Status = 'Modified'
Assert-Readiness 'Widget registration unconfirmed' $false

$probeRoot = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$probePlan = [pscustomobject]@{ Root=$probeRoot; Receipt=[pscustomobject]@{ OwnerSid='S-1-5-21-1-2-3-4' } }
function Assert-ONEXTweaksProtectedItem($Path) {
    if (!$Path.StartsWith($probeRoot) -or !(Test-Path -LiteralPath $Path)) { throw "Unexpected fixture protection check: $Path" }
}
function Get-CimInstance($ClassName, $Filter) {
    if ($ClassName -ne 'Win32_Process') { throw "Unexpected fixture class: $ClassName" }
    if ($Filter -eq 'ProcessId=123') {
        return [pscustomobject]@{ ProcessId=123; SessionId=0; CreationDate=$boot.AddSeconds(1)
            ExecutablePath=(Join-Path $probeRoot 'PowerAgent\ONEXTweaks.PowerAgent.exe'); Sid='S-1-5-18' }
    }
    if ($Filter -eq "Name='explorer.exe' AND SessionId=1") {
        return [pscustomobject]@{ Sid=$probePlan.Receipt.OwnerSid }
    }
    throw "Unexpected fixture filter: $Filter"
}
function Invoke-CimMethod($InputObject, $MethodName) {
    if ($MethodName -ne 'GetOwnerSid') { throw "Unexpected fixture method: $MethodName" }
    return [pscustomobject]@{ Sid=$InputObject.Sid }
}
try {
    $probeDirectory = Join-Path $probeRoot 'PowerAgent'
    $null = [IO.Directory]::CreateDirectory($probeDirectory)
    if (Request-ONEXTweaksOemHardwareProbe $probePlan) { throw 'New hardware request must allow sampling before restart recovery.' }
    $requestPath = Join-Path $probeDirectory 'installer-hardware-probe.request'
    [IO.File]::SetLastWriteTimeUtc($requestPath, [datetime]::UtcNow.AddSeconds(-25))
    if (!(Request-ONEXTweaksOemHardwareProbe $probePlan)) { throw 'The hardware sampling window did not elapse.' }
    [IO.File]::SetLastWriteTimeUtc($requestPath, [datetime]::UtcNow.AddSeconds(-61))
    if (Request-ONEXTweaksOemHardwareProbe $probePlan) { throw 'Expired hardware request did not open a new sampling window.' }

    $boot = [datetime]::UtcNow.AddMinutes(-2)
    $proofPath = Join-Path $probeDirectory 'installer-hardware-ready.json'
    if (Test-ONEXTweaksOemHardwareProbe $probePlan $boot 1) { throw 'Accepted a missing PowerAgent proof.' }
    $proof = @{ schema=3; samples=3; fan=$true; tdp=$true; tdpWritable=$true; processId=123; ownerSession=1; utc=[datetime]::UtcNow.ToString('o') }
    [IO.File]::WriteAllText($proofPath, ($proof | ConvertTo-Json -Compress))
    if (!(Test-ONEXTweaksOemHardwareProbe $probePlan $boot 1)) { throw 'Rejected a fresh protected proof for the owner session.' }
    if (Test-ONEXTweaksOemHardwareProbe $probePlan $boot 2) { throw 'Accepted a protected proof for a different session.' }
    $proof.fan = $false
    [IO.File]::WriteAllText($proofPath, ($proof | ConvertTo-Json -Compress))
    if (!(Test-ONEXTweaksOemHardwareProbe $probePlan $boot 1)) { throw 'Rejected TDP proof because the fan capability was unavailable.' }
    $proof.tdpWritable = $false
    [IO.File]::WriteAllText($proofPath, ($proof | ConvertTo-Json -Compress))
    if (Test-ONEXTweaksOemHardwareProbe $probePlan $boot 1) { throw 'Accepted a proof without a verified capability.' }
    $proof.fan = $true
    $proof.utc = [datetime]::UtcNow.AddSeconds(-16).ToString('o')
    [IO.File]::WriteAllText($proofPath, ($proof | ConvertTo-Json -Compress))
    if (Test-ONEXTweaksOemHardwareProbe $probePlan $boot 1) { throw 'Accepted a stale PowerAgent proof.' }

    # A slow full Setup pass may end after both the request and its report expired.
    # A new completion call must collect the next proof without a second full pass.
    [IO.File]::SetLastWriteTimeUtc($requestPath, [datetime]::UtcNow.AddSeconds(-70))
    $absent = Wait-ONEXTweaksOemHardwareProbe $probePlan $boot 1 -TimeoutSeconds 0
    if ($absent.Verified -or $absent.WindowElapsed) { throw 'Accepted a stale proof or an expired request window.' }
    [IO.File]::Delete($proofPath)
    & {
        $counter = @{ Sleeps=0 }
        function Start-Sleep([int]$Milliseconds) {
            if ($Milliseconds -ne 750) { throw 'Unexpected probe poll interval.' }
            $counter.Sleeps++
            if ($counter.Sleeps -gt 2) { throw 'The ready proof was ignored.' }
            if ($counter.Sleeps -eq 2) {
                $proof.utc = [datetime]::UtcNow.ToString('o')
                [IO.File]::WriteAllText($proofPath, ($proof | ConvertTo-Json -Compress))
            }
        }
        $delayed = Wait-ONEXTweaksOemHardwareProbe $probePlan $boot 1
        if (!$delayed.Verified -or $counter.Sleeps -ne 2) { throw 'The completion call missed a delayed protected proof.' }
    }
} finally {
    if ([IO.Directory]::Exists($probeRoot)) { [IO.Directory]::Delete($probeRoot, $true) }
}
'PASS: release completion requires the owner widget, backend, RTSS, prerequisite files, restart clearance and protected hardware readback where applicable'
