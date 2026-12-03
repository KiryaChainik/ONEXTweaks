#Requires -Version 5.1
param(
    [Parameter(Mandatory)][ValidatePattern('^S-1-5-21(?:-[0-9]{1,10}){4}$')][string]$OwnerSid,
    [ValidateSet('Install','Register','RegisterPrevious','OpenWidget')][string]$Phase = 'Install',
    [ValidatePattern('^[A-F0-9]{64}$')][string]$PreviousWidgetHash
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$setup = Join-Path $PSScriptRoot 'Setup\Installer'
$metadata = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'test-bundle.json')) | ConvertFrom-Json
$packageFile = Join-Path $PSScriptRoot $metadata.WidgetFile
$widgetArguments = @{ WidgetPackage=$packageFile; WidgetSha256=$metadata.WidgetSha256; TargetUserSid=$OwnerSid }
$installWidget = Join-Path $setup 'Install-ONEXTweaksWidget.ps1'
$initialize = Join-Path $setup 'Initialize-ONEXTweaksReleaseRuntime.ps1'
$runtimeArguments = @{ RuntimeManifest=(Join-Path $PSScriptRoot 'Runtime\runtime-manifest.json'); RuntimeManifestSha256=$metadata.RuntimeManifestSha256 }
. (Join-Path $setup 'Uninstall-ONEXTweaksRelease.ps1')
. (Join-Path $setup 'GameBarPrerequisite.ps1')

function Write-SetupLine([string]$Kind, [string]$Message) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Kind + ' ' + $Message + [Environment]::NewLine)
    $setupOutput.Write($bytes, 0, $bytes.Length)
    $setupOutput.Flush()
}

function Write-SetupResult([string]$Status) { Write-SetupLine RESULT ($Status -replace '[\r\n]+',' ') }

function Invoke-DesktopPhase([string]$Action, [string]$PreviousHash) {
    if ((Get-ONEXTweaksInteractiveSid) -cne $OwnerSid) { throw 'The signed-in desktop changed during Setup.' }
    $scheduler = New-Object -ComObject Schedule.Service
    $scheduler.Connect()
    $folder = $scheduler.GetFolder('\')
    $name = 'ONEXTweaks-Setup-' + [guid]::NewGuid().ToString('N')
    $task = $scheduler.NewTask(0)
    $task.Principal.UserId = $OwnerSid
    $task.Principal.LogonType = 3
    $task.Principal.RunLevel = 0
    $task.Settings.DisallowStartIfOnBatteries = $false
    $task.Settings.StopIfGoingOnBatteries = $false
    $task.Settings.ExecutionTimeLimit = 'PT20M'
    $process = $task.Actions.Create(0)
    $process.Path = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    $process.Arguments = '-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "' +
        $PSCommandPath + '" -Phase ' + $Action + ' -OwnerSid ' + $OwnerSid
    if ($PreviousHash) { $process.Arguments += ' -PreviousWidgetHash ' + $PreviousHash }
    $process.WorkingDirectory = $PSScriptRoot
    $registered = $folder.RegisterTaskDefinition($name,$task,2,$OwnerSid,$null,3,$null)
    try {
        $before = $registered.LastRunTime
        $null = $registered.Run($null)
        $deadline = [datetime]::UtcNow.AddMinutes(20)
        do {
            Start-Sleep -Milliseconds 750
            $registered = $folder.GetTask($name)
            if ($registered.LastRunTime -ne $before -and $registered.State -notin 2,4) {
                return [int]$registered.LastTaskResult
            }
        } while ([datetime]::UtcNow -lt $deadline)
        throw "The $Action phase in the signed-in account timed out."
    } finally {
        if ($registered.State -in 2,4) { $registered.Stop(0) }
        $folder.DeleteTask($name,0)
    }
}

function Invoke-OwnerPhase {
    $current = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { if ($current.User.Value -cne $OwnerSid) { throw 'The widget setup task is running as the wrong account.' } }
    finally { $current.Dispose() }

    if ($Phase -eq 'OpenWidget') {
        Start-Process -FilePath "ms-gamebar://launchforeground/activate/$($metadata.PackageFamilyName)_App_GamingWidget"
        return 0
    }

    if ($Phase -ceq 'RegisterPrevious') {
        $previous = @($metadata.RollbackVariants | Where-Object Sha256 -ceq $PreviousWidgetHash)
        $installed = Get-AppxPackage -Name 'ONEXTweaks.Widget' -PackageTypeFilter Main
        if ($previous.Count -ne 1 -or $installed.PackageFullName -cne $previous[0].PackageFullName -or $installed.Status -ne 'Ok') {
            throw 'The previously verified ONEXTweaks 1110 registration changed before the dependency check.'
        }
        $widgetArguments.WidgetPackage = Join-Path $PSScriptRoot $previous[0].File
        $widgetArguments.WidgetSha256 = $previous[0].Sha256
    }
    $registration = & $installWidget @widgetArguments -Install -CloseActiveWidget -Confirm:$false
    if ($registration.RestartRequired) { return 3010 }
    if (!$registration.WidgetRegistered -or !$registration.PrerequisitesReady) {
        throw "Widget registration or dependencies did not finish. $($registration.Blockers -join ' ')"
    }
    return 0
}

if ($Phase -ne 'Install') {
    try { exit (Invoke-OwnerPhase) }
    catch {
        $log = Join-Path $env:LOCALAPPDATA 'ONEXTweaks\Setup\setup-entry-last.log'
        $null = [IO.Directory]::CreateDirectory((Split-Path -LiteralPath $log))
        [IO.File]::WriteAllText($log, ($_ | Out-String))
        exit 1
    }
}

$setupOutput = [Console]::OpenStandardOutput()
$stage = 'Preflight'
$upgrading = $false
$updater = Join-Path $setup 'Update-ONEXTweaksRuntime.ps1'
$versionedUpdate = [bool]$metadata.PSObject.Properties['RollbackVariants']
$updateArguments = $runtimeArguments.Clone()
$updateArguments.OwnerSid = $OwnerSid
try {
    if ((Get-ONEXTweaksInteractiveSid) -cne $OwnerSid) { throw 'Start Setup from the Windows account that will use ONEXTweaks.' }
    if (@(Get-CimInstance Win32_Processor | Where-Object Architecture -ne 9).Count) { throw 'This package requires x64 Windows hardware.' }
    if (!@(Get-ONEXTweaksGameBarWidgetHost $OwnerSid).Count) {
        throw 'Install or update Xbox Game Bar in Microsoft Store, then run this Setup again.'
    }
    $state = Get-ONEXTweaksReleaseStateDirectory
    $root = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'ONEXTweaks'
    $package = Get-AppxPackage -User $OwnerSid -Name 'ONEXTweaks.Widget' -PackageTypeFilter Main
    $legacyName = 'ONEXTweaks.Widget_0.29.1109.0_x64__3a23eh8tyg7na'
    if ($metadata.PSObject.Properties['RollbackFile'] -and
        ($package.PackageFullName -ceq $legacyName -or (Test-Path -LiteralPath (Join-Path $state 'upgrade-1109.json')))) {
        $current = [Security.Principal.WindowsIdentity]::GetCurrent()
        try { if ($current.User.Value -cne $OwnerSid) { throw 'The 1109 upgrade needs administrator rights for the signed-in account.' } }
        finally { $current.Dispose() }
        $upgrade = Join-Path $setup 'Update-ONEXTweaksRelease.ps1'
        if (Test-Path -LiteralPath (Join-Path $state 'upgrade-1109.json')) {
            $stage = '1109 update recovery'
            Write-SetupLine STEP 'Recovering the interrupted 1109 update...'
            $null = & $upgrade -Recover -Confirm:$false
            $package = Get-AppxPackage -User $OwnerSid -Name 'ONEXTweaks.Widget' -PackageTypeFilter Main
        }
        if ($package.PackageFullName -ceq $legacyName) {
            $stage = '1109 update and profile verification'
            Write-SetupLine STEP 'Updating 1109 and checking your profiles...'
            $previous = Join-Path $PSScriptRoot $metadata.RollbackFile
            $update = & $upgrade @runtimeArguments -Upgrade -WidgetPackage $packageFile -WidgetSha256 $metadata.WidgetSha256 `
                -RollbackPackage $previous -Confirm:$false
            if (!$update.SetupComplete) { throw 'The 1109 update did not report a working installation.' }
            Write-SetupResult 'ONEXTweaks was updated. Your profiles were kept.'
            exit 0
        }
    }

    $versionUpgrade = $versionedUpdate -and $package.PackageFullName -cin $metadata.RollbackVariants.PackageFullName
    if ($package -and $package.PackageFullName -cne $metadata.PackageFullName -and !$versionUpgrade) {
        throw 'A different ONEXTweaks package is installed. This Setup supports a clean installation or updating from its included previous version.'
    }
    $owned = Test-Path -LiteralPath (Join-Path $state 'owned-release.json')
    $runtimeUpdatePending = Test-Path -LiteralPath (Join-Path $state 'runtime-update-1110.json')
    $packageUpdatePending = Test-Path -LiteralPath (Join-Path $state 'widget-update.json')
    $firstInstallPending = Test-Path -LiteralPath (Join-Path $state 'fresh-runtime.json')
    if ($versionUpgrade -or $packageUpdatePending) {
        if (!$versionedUpdate -or !$owned -or !$package -or $runtimeUpdatePending -or $firstInstallPending -or
            (Test-Path -LiteralPath (Join-Path $state 'upgrade-1109.json'))) {
            throw 'Finish the previous installation with its signed Setup before updating the widget version.'
        }
        $updater = Join-Path $setup 'Update-ONEXTweaksWidgetVersion.ps1'
        $updateArguments.WidgetPackage = $packageFile
        $updateArguments.WidgetSha256 = $metadata.WidgetSha256
        $updateArguments.RollbackWidgets = @(foreach ($variant in $metadata.RollbackVariants) {
            [pscustomobject]@{Path=(Join-Path $PSScriptRoot $variant.File);Sha256=$variant.Sha256;
                BlockMapSha256=$variant.BlockMapSha256;PackageFullName=$variant.PackageFullName}
        })
        $stage = 'ONEXTweaks update'
        $updateStatus = & $updater @updateArguments -Action Inspect
        if ($updateStatus -ceq 'Rolled back') {
            Write-SetupResult 'The interrupted update was rolled back. Run this Setup again to retry.'
            exit 1
        }
        if ($updateStatus -ceq 'Update required') {
            Write-SetupLine STEP 'Checking dependencies for the update...'
            $blockMap = (Get-FileHash -LiteralPath (Join-Path $package.InstallLocation 'AppxBlockMap.xml')).Hash
            $variant = @($metadata.RollbackVariants | Where-Object BlockMapSha256 -CEQ $blockMap)
            if ($variant.Count -ne 1) { throw 'The installed 1110 package changed during the update.' }
            $ownerResult = Invoke-DesktopPhase RegisterPrevious $variant[0].Sha256
            if ($ownerResult -eq 3010) {
                Write-SetupResult 'Restart Windows, then run this same Setup to finish installing dependencies.'
                exit 3010
            }
            if ($ownerResult -ne 0) { throw 'Update dependencies failed. See %LOCALAPPDATA%\ONEXTweaks\Setup\setup-entry-last.log.' }
            Write-SetupLine STEP 'Updating ONEXTweaks while keeping the existing profiles...'
            $upgrading = $true
            $updateStatus = & $updater @updateArguments -Action Stage
        }
        $upgrading = $updateStatus -ceq 'Staged'
    } elseif ($owned -or $runtimeUpdatePending -or $firstInstallPending) {
        $stage = 'Installed release inspection'
        if ($firstInstallPending) {
            $enrollment = Join-Path $state 'desktop-enrollment.json'
            Assert-ONEXTweaksProtectedStateDirectory $state
            Assert-ONEXTweaksProtectedItem $enrollment
            $prepared = [IO.File]::ReadAllText($enrollment) | ConvertFrom-Json
            if ($prepared.OwnerSid -cne $OwnerSid -or $prepared.PackageFullName -cne $metadata.PackageFullName) {
                throw 'An earlier first installation must finish with its own signed Setup.'
            }
        } elseif ((& $updater @updateArguments -Action Assess) -ceq 'No update') {
            throw 'The existing installation could not be verified for this Windows account.'
        }
        $stage = 'Widget registration and dependencies'
        if (!$package -or $package.Status -ne 'Ok') { Write-SetupLine STEP 'Restoring the widget registration...' }
        else { Write-SetupLine STEP 'Checking widget dependencies...' }
        $ownerResult = Invoke-DesktopPhase Register
        if ($ownerResult -eq 3010) {
            Write-SetupResult 'Restart Windows, then run this same Setup to finish installing dependencies.'
            exit 3010
        }
        if ($ownerResult -ne 0) { throw 'Widget registration or dependency repair failed. See %LOCALAPPDATA%\ONEXTweaks\Setup\setup-entry-last.log.' }
        $registered = @(Get-AppxPackage -User $OwnerSid -Name 'ONEXTweaks.Widget' -PackageTypeFilter Main)
        if ($registered.Count -ne 1 -or $registered[0].PackageFullName -cne $metadata.PackageFullName -or
            $registered[0].Status -ne 'Ok') { throw 'Windows did not confirm the widget registration.' }
        if ($firstInstallPending) {
            $stage = 'Interrupted first installation'
            Write-SetupLine STEP 'Resuming the interrupted first installation...'
            $null = & $initialize @runtimeArguments -Confirm:$false
        }
        $updateStatus = & $updater @updateArguments -Action Inspect
        if ($updateStatus -cin @('Rolled back','Committed')) { $updateStatus = & $updater @updateArguments -Action Inspect }
        if ($updateStatus -cnotin @('Current','Update required','Staged')) { throw 'Could not confirm a stable installation after recovery.' }
        if ($updateStatus -ceq 'Update required') {
            Write-SetupLine STEP 'Repairing ONEXTweaks while keeping the existing profiles...'
            $upgrading = $true
            $updateStatus = & $updater @updateArguments -Action Stage
            if ($updateStatus -cnotin @('Current','Staged')) { throw 'Windows did not confirm the staged runtime.' }
        }
        $upgrading = $updateStatus -ceq 'Staged'
    }
    $plan = Get-ONEXTweaksUninstallPlan $state $root
    if (!$plan) {
        $null = & $initialize -Prepare -WidgetPackageFullName $metadata.PackageFullName -Confirm:$false
        $stage = 'Widget registration and dependency setup'
        Write-SetupLine STEP 'Registering the widget and checking its dependencies...'
        $ownerResult = Invoke-DesktopPhase Register
        if ($ownerResult -eq 3010) {
            Write-SetupResult 'Restart Windows, then run this same Setup to finish installing dependencies.'
            exit 3010
        }
        if ($ownerResult -ne 0) {
            throw 'Widget setup failed. See %LOCALAPPDATA%\ONEXTweaks\Setup\setup-entry-last.log in the signed-in account.'
        }
        $stage = 'Bridge and startup task installation'
        Write-SetupLine STEP 'Installing Bridge and the Windows startup tasks...'
        $null = & $initialize @runtimeArguments -Confirm:$false
        $plan = Get-ONEXTweaksUninstallPlan $state $root
    }
    if (!$plan -or $plan.Receipt.OwnerSid -cne $OwnerSid -or $plan.Receipt.PackageFullName -cne $metadata.PackageFullName) {
        throw 'The installed runtime belongs to a different release or user.'
    }

    $stage = 'ONEXTweaks startup'
    $complete = Get-ONEXTweaksVerifiedTool $plan 'Tools\Installer\Complete-ONEXTweaksRelease.ps1'
    $startup = Get-ONEXTweaksRemainingTask $plan 'ONEXTweaks-Startup'
    $startupTask = if ($startup.Settings.Enabled) { 'ONEXTweaks-Startup' } else { 'ONEXTweaks-WidgetBridge' }
    foreach ($name in $startupTask,'ONEXTweaks-RTSS') {
        $task = Get-ONEXTweaksRemainingTask $plan $name
        if (!$task -or !$task.Settings.Enabled) { throw "The required release task is missing or disabled: $name" }
        if ($task.State -notin 'Running','Queued') { Start-ScheduledTask -InputObject $task }
    }
    Write-SetupLine STEP 'Checking the connection between Game Bar and Bridge...'
    $stage = 'Opening ONEXTweaks in Game Bar'
    if ((Invoke-DesktopPhase OpenWidget) -ne 0) { throw 'Could not open the widget in the signed-in account.' }
    $stage = 'Game Bar, Bridge and OneXConsole readiness'
    $deadline = [datetime]::UtcNow.AddMinutes(5)
    do {
        $ready = & $complete -Complete -Confirm:$false
        if ($ready.RestartRequired -or $ready.Status -ceq 'Windows restart required') {
            Write-SetupResult 'Restart Windows, then run this same Setup to finish installation.'
            exit 3010
        }
        if ($ready.SetupComplete) {
            if ($upgrading) {
                $committed = & $updater @updateArguments -Action Commit
                if ($committed -cne 'Committed') { throw 'The staged runtime update could not be committed.' }
                $upgrading = $false
                Write-SetupResult 'ONEXTweaks was updated. Your profiles were kept.'
            } else { Write-SetupResult 'ONEXTweaks is installed. Open it from the Game Bar widgets menu.' }
            exit 0
        }
        Start-Sleep -Seconds 3
    } while ([datetime]::UtcNow -lt $deadline)
    throw "Setup is incomplete. $($ready.Status)"
} catch {
    $failure = $_
    $recovery = ''
    if ($upgrading) {
        try {
            if ((& $updater @updateArguments -Action Rollback) -ceq 'Rolled back') {
                $recovery = ' The previous installation was restored.'
            }
        } catch { $recovery = " Run the same Setup to resume recovery. $($_.Exception.Message)" }
    }
    $details = @(($failure | Out-String).Trim(), $failure.FullyQualifiedErrorId, $failure.ScriptStackTrace) -join [Environment]::NewLine
    $diagnostics = ''
    if ($state -and (Test-Path -LiteralPath $state -PathType Container)) {
        try {
            Assert-ONEXTweaksProtectedStateDirectory $state
            $log = Join-Path $state 'setup-failure.log'
            if (Test-Path -LiteralPath $log) { Assert-ONEXTweaksProtectedItem $log }
            [IO.File]::WriteAllText($log,$details)
            $diagnostics = " Setup log: $log"
        } catch { }
    }
    Write-SetupResult "$stage failed. $($failure.Exception.Message)$recovery$diagnostics"
    foreach ($line in ($details -split '\r?\n')) { Write-SetupLine ERROR $line }
    exit 1
}
