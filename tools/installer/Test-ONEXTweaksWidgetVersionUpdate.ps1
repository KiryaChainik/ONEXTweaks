#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
. (Join-Path $PSScriptRoot 'Update-ONEXTweaksWidgetVersion.ps1') -Action Inspect -OwnerSid 'S-1-5-21-1-2-3-4' -RuntimeManifest fixture -RuntimeManifestSha256 ('A' * 64)
. (Join-Path $PSScriptRoot 'Initialize-ONEXTweaksReleaseRuntime.ps1') -RuntimeManifest fixture -RuntimeManifestSha256 ('A' * 64)
. (Join-Path $PSScriptRoot 'Uninstall-ONEXTweaksRelease.ps1')

function Assert-UpdateTest([bool]$Passed, [string]$Message) {
    if (!$Passed) { throw $Message }
}

function Assert-ONEXTweaksProtectedItem([string]$Path) {
    Assert-UpdateTest (Test-Path -LiteralPath $Path) "Missing test fixture: $Path"
}

function Assert-UpdateRejected([scriptblock]$Operation, [string]$Expected) {
    try { & $Operation } catch {
        if ($_.Exception.Message -like $Expected) { return }
        throw
    }
    throw "Expected error matching '$Expected'."
}

function Get-ONEXTweaksComTask($Folder, [string]$Name) {
    Assert-UpdateTest ($Folder -ceq 'Task fixture' -and $Name -ceq 'ONEXTweaks-OneXConsoleHandoff') 'Unexpected task lookup.'
    [pscustomobject]@{ Xml=$taskReads.Dequeue(); Enabled=$true }
}
function Test-ONEXTweaksReleaseTaskAccess($Task, [string]$OwnerSid, [switch]$RequireOwnerAccess) { return $true }

try {
    $scheduler = [pscustomobject]@{ Tasks='Task fixture' }
    $registered = @'
<Task xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Triggers><LogonTrigger><UserId>OXP3\Kirya</UserId></LogonTrigger></Triggers>
  <Settings><Enabled>true</Enabled></Settings>
  <Actions><Exec><Command>powershell.exe</Command><Arguments>-File Owner.ps1</Arguments></Exec></Actions>
</Task>
'@
    $same = $registered.Replace('OXP3\Kirya','oxp3\kirya').Replace('<Enabled>true','<Enabled>false')
    $domainCase = $registered.Replace('OXP3\Kirya','oxp3\Kirya')
    $canonical = New-ONEXTweaksReleaseTaskReceipt 'ONEXTweaks-OneXConsoleHandoff' $registered
    $legacy = [pscustomobject]@{ Name=$canonical.Name; DefinitionSha256=$canonical.DefinitionSha256 }
    Assert-UpdateTest (!(Test-ONEXTweaksTaskDefinition $legacy $same)) 'The legacy receipt must require its original digest.'
    Assert-UpdateTest (Test-ONEXTweaksTaskDefinition $legacy $domainCase) 'Legacy verification rejected the alternate domain spelling.'
    Assert-UpdateTest (!(Test-ONEXTweaksTaskDefinition $legacy $domainCase.Replace('Owner.ps1','other.ps1'))) 'Legacy verification accepted a changed task action.'
    Assert-UpdateTest (Test-ONEXTweaksTaskDefinition $canonical $same) 'Account spelling or task enabled state invalidated a new receipt.'
    foreach ($changedXml in @($same.Replace('kirya','other'),$same.Replace('Owner.ps1','owner.ps1'))) {
        Assert-UpdateTest (!(Test-ONEXTweaksTaskDefinition $canonical $changedXml)) 'A different account or command was accepted.'
    }
    $taskReads = [Collections.Generic.Queue[string]]::new()
    $taskReads.Enqueue($same)
    $taskReads.Enqueue($registered)
    $verified = ''
    $matched = Get-ONEXTweaksHotfixTask $legacy ([ref]$verified)
    Assert-UpdateTest ($matched.Xml -ceq $registered -and $verified -ceq $registered -and !$taskReads.Count) 'Legacy upgrade did not retry and capture the verified definition.'
    $taskReads.Enqueue($same)
    $migrated = New-ONEXTweaksReleaseTaskReceipt $legacy.Name $verified
    $matched = Get-ONEXTweaksHotfixTask $migrated
    Assert-UpdateTest ($matched.Xml -ceq $same -and !$taskReads.Count) 'The migrated receipt did not verify on the first read.'

    [void][IO.Directory]::CreateDirectory($root)
    $launcher = Join-Path $root 'CompanionLauncher.exe'
    [IO.File]::WriteAllText($launcher,'owned launcher')
    $old = [pscustomobject]@{Path='CompanionLauncher.exe';Sha256=('A' * 64)}
    $receipt = [pscustomobject]@{Files=@($old);PowerStateOwned=$false;InstallId=[guid]::NewGuid().ToString()}
    $plan = [pscustomobject]@{Root=$root;Receipt=$receipt}
    $candidate = @{'CompanionLauncher.exe' = @{Row=$old}}
    Assert-UpdateTest (!(Get-ONEXTweaksRuntimeDifference $plan $candidate)) 'The same payload would cause a second update.'
    $candidate['PowerAgent\ONEXTweaks.PowerAgent.exe'] = @{Row=@{Path='PowerAgent\ONEXTweaks.PowerAgent.exe';Sha256=('B' * 64)}}
    Assert-UpdateTest (Get-ONEXTweaksRuntimeDifference $plan $candidate) 'The update skipped an installation without PowerAgent.'
    $candidate.Remove('PowerAgent\ONEXTweaks.PowerAgent.exe')
    $candidate['CompanionLauncher.exe'] = @{Row=@{Path=$old.Path;Sha256=('B' * 64)}}
    Assert-UpdateTest (Get-ONEXTweaksRuntimeDifference $plan $candidate) 'The update skipped replacement at the same package version.'
    $journal = Join-Path $root 'runtime-update-1110.json'
    Write-ONEXTweaksRuntimeRecord $journal @{Phase='Switching';Previous=$receipt}
    Write-ONEXTweaksRuntimeRecord $journal @{Phase='Staged';Previous=$receipt}
    $record = [IO.File]::ReadAllText($journal) | ConvertFrom-Json
    Assert-UpdateTest ($record.Phase -ceq 'Staged' -and $record.Previous.InstallId -ceq $receipt.InstallId) 'The runtime journal lost the original installation.'
    Assert-UpdateTest (!(Get-ChildItem -LiteralPath $root -Filter '*.tmp')) 'The journal left temporary files.'

    $runtimeFile = [pscustomobject]@{Path='CompanionLauncher.exe';Sha256=(Get-FileHash -LiteralPath $launcher).Hash}
    $previousPackage = 'ONEXTweaks.Widget_0.29.1110.2_x64__3a23eh8tyg7na'
    $package = 'ONEXTweaks.Widget_0.29.1111.0_x64__3a23eh8tyg7na'
    $supportedPackages = @($package,$previousPackage)
    $OwnerSid = 'S-1-5-21-1-2-3-4'
    $RuntimeManifestSha256 = 'A' * 64
    $previous = [pscustomobject]@{Path=$launcher;Sha256=$runtimeFile.Sha256;BlockMapSha256=('B' * 64)}
    $variants = @($previous, [pscustomobject]@{Path='not-selected';Sha256=('C' * 64);BlockMapSha256=('D' * 64)})
    Assert-UpdateTest ((Get-ONEXTweaksRollbackWidget $variants ('B' * 64) $true).Path -ceq $launcher) 'The update did not select the installed 1110 variant.'
    Assert-UpdateTest ((Get-ONEXTweaksRollbackWidget $variants $previous.Sha256 $false).Path -ceq $launcher) 'Recovery could not find the pinned package.'
    Assert-UpdateRejected { Get-ONEXTweaksRollbackWidget $variants ('E' * 64) $true } '*exact rollback package*'
    $upgrade = [pscustomobject]@{Schema=1;Id=('a' * 32);OwnerSid=$OwnerSid;Manifest=$RuntimeManifestSha256;Phase='RollingBack';
        Previous=[pscustomobject]@{OwnerSid=$OwnerSid;PackageFullName=$previousPackage};RollbackSha256=$previous.Sha256}
    Assert-ONEXTweaksUpdateJournal $upgrade
    $upgrade.RollbackSha256 = $null
    Assert-UpdateRejected { Assert-ONEXTweaksUpdateJournal $upgrade } '*original signed Setup*'
    Assert-ONEXTweaksRuntimeFiles @($runtimeFile) $root
    Assert-UpdateRejected { Assert-ONEXTweaksRuntimeFiles @($old) $root } 'Release file was replaced:*'
    [IO.File]::Delete($launcher)
    Assert-UpdateRejected { Assert-ONEXTweaksRuntimeFiles @($runtimeFile) $root } 'Runtime file missing:*'

    $manifestPath = Join-Path $root 'runtime-manifest.json'
    [IO.File]::WriteAllText($manifestPath, '{"Schema":1,"PackageFullName":"widget","Files":[]}')
    $manifestHash = (Get-FileHash -LiteralPath $manifestPath).Hash
    $bundle = Read-ONEXTweaksRuntimeManifest $manifestPath $manifestHash
    Assert-UpdateTest ($bundle.Contents.PackageFullName -ceq 'widget' -and $bundle.Directory -ceq $root) 'Verified manifest was not returned.'
    Assert-UpdateRejected { Read-ONEXTweaksRuntimeManifest $manifestPath ('A' * 64) } 'Runtime manifest hash differs*'
    [IO.File]::WriteAllBytes($manifestPath, [byte[]]::new(1048577))
    Assert-UpdateRejected { Read-ONEXTweaksRuntimeManifest $manifestPath $manifestHash } 'Expected a bounded runtime manifest.'
    'PASS runtime update comparison, task ownership, matching rollback media, recovery journal and strict file verification.'
} finally {
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root,$true) }
}
