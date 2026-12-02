[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidateSet('Prepare', 'Install', 'Disable')][string]$Mode,
    [Parameter(Mandatory)][string]$ProbeResourceId,
    [string]$RunnerPath,
    [string]$ConfigurationPath,
    [string]$EncryptedCredentialsPath,
    [switch]$Enable
)
$ErrorActionPreference = 'Stop'
$directory = 'C:\ProgramData\AzureLocalWorkloadChecks'
$taskPath = '\AzureLocalWorkloadChecks\'
$taskName = 'PeerServices-5m'
$markerPath = Join-Path $directory 'ownership.json'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or ![Environment]::Is64BitProcess) {
    throw 'Installation requires an explicitly authorized 64-bit elevated guest session.'
}
if ($ProbeResourceId -inotmatch '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.HybridCompute/machines/([^/]+)$' -or
    $Matches[1] -ine $env:COMPUTERNAME) { throw 'Exact current probe ARM/computer identity required.' }
if (Test-Path -LiteralPath $directory) {
    if (!(Test-Path -LiteralPath $markerPath)) { throw 'Refusing to adopt an unowned existing directory.' }
    $owner = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
    if ($owner.schemaVersion -ne 1 -or $owner.probeResourceId -ine $ProbeResourceId) { throw 'Probe ownership mismatch.' }
    if ((Get-Item -LiteralPath $directory).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Reparse-point installation directory rejected.' }
} elseif ($Mode -ne 'Prepare') { throw 'Prepare the explicitly approved probe first.' }
if (!$PSCmdlet.ShouldProcess($ProbeResourceId, "$Mode owned five-minute peer checks")) { return }
if ($Mode -eq 'Disable') {
    $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction Stop
    if ($task.Description -cne "AzureLocalWorkloadChecks:$($ProbeResourceId.ToLowerInvariant())") { throw 'Unowned task.' }
    Disable-ScheduledTask -TaskPath $taskPath -TaskName $taskName | Out-Null
    return
}
if (!(Test-Path -LiteralPath $directory)) {
    $null = New-Item -ItemType Directory -Path $directory
    $owner = @{schemaVersion=1;probeResourceId=$ProbeResourceId.ToLowerInvariant();certificateThumbprint=''}
    $owner | ConvertTo-Json | Set-Content -LiteralPath $markerPath -Encoding UTF8
}
$acl = New-Object Security.AccessControl.DirectorySecurity
$acl.SetAccessRuleProtection($true, $false)
foreach ($spec in @(@('S-1-5-18','FullControl'),@('S-1-5-32-544','FullControl'),@('S-1-5-20','ReadAndExecute'))) {
    $sid = New-Object Security.Principal.SecurityIdentifier($spec[0])
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid,$spec[1],'ContainerInherit,ObjectInherit','None','Allow')))
}
Set-Acl -LiteralPath $directory -AclObject $acl
if (!$owner.certificateThumbprint) {
    $certificate = New-SelfSignedCertificate -Type DocumentEncryptionCert -Subject 'CN=AzureLocalWorkloadChecks' `
        -CertStoreLocation Cert:\LocalMachine\My -KeyLength 3072 -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddDays(90)
    $owner.certificateThumbprint = $certificate.Thumbprint
    $owner | ConvertTo-Json | Set-Content -LiteralPath $markerPath -Encoding UTF8
} else {
    $certificate = Get-Item -LiteralPath "Cert:\LocalMachine\My\$($owner.certificateThumbprint)"
    if ($certificate.Subject -cne 'CN=AzureLocalWorkloadChecks' -or !$certificate.HasPrivateKey -or
        $certificate.NotAfter.ToUniversalTime() -le [DateTime]::UtcNow) { throw 'Owned certificate missing/expired; explicit rotation is required.' }
}
$rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($certificate)
try {
    $keyPath = if ($rsa -is [Security.Cryptography.RSACng]) {
        Join-Path $env:ProgramData "Microsoft\Crypto\Keys\$($rsa.Key.UniqueName)"
    } elseif ($rsa -is [Security.Cryptography.RSACryptoServiceProvider]) {
        Join-Path $env:ProgramData "Microsoft\Crypto\RSA\MachineKeys\$($rsa.CspKeyContainerInfo.UniqueKeyContainerName)"
    } else { throw 'Unsupported certificate private-key provider.' }
    $keyAcl = Get-Acl -LiteralPath $keyPath
    $keyAcl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule(
        (New-Object Security.Principal.SecurityIdentifier('S-1-5-20')), 'Read', 'Allow')))
    Set-Acl -LiteralPath $keyPath -AclObject $keyAcl
} finally { if ($rsa) { $rsa.Dispose() } }
if ($Mode -eq 'Prepare') {
    @{
        probeResourceId=$ProbeResourceId
        thumbprint=$certificate.Thumbprint
        expiresAt=$certificate.NotAfter.ToUniversalTime().ToString('o')
        publicCertificate=[Convert]::ToBase64String($certificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Cert))
    } | ConvertTo-Json -Compress
    return
}
foreach ($file in @($RunnerPath,$ConfigurationPath,$EncryptedCredentialsPath)) {
    if (!$file -or !(Test-Path -LiteralPath $file -PathType Leaf)) { throw 'Explicit runner/config/encrypted-envelope inputs required.' }
}
. $RunnerPath -ConfigurationPath $ConfigurationPath
$configuration = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json
Assert-ServiceCheckConfiguration $configuration
if ($configuration.probeResourceId -ine $ProbeResourceId -or $configuration.certificateThumbprint -ine $certificate.Thumbprint) {
    throw 'Configuration does not match the owned probe/certificate.'
}
$destinationRunner = Join-Path $directory 'Invoke-ServiceChecks.ps1'
$destinationConfig = Join-Path $directory 'configuration.json'
foreach ($pair in @(@($RunnerPath,$destinationRunner),@($ConfigurationPath,$destinationConfig),@($EncryptedCredentialsPath,(Join-Path $directory 'credentials.cms')))) {
    if ([IO.Path]::GetFullPath($pair[0]) -ine [IO.Path]::GetFullPath($pair[1])) { Copy-Item -LiteralPath $pair[0] -Destination $pair[1] -Force }
}
$state = Join-Path $directory 'state'
if (!(Test-Path -LiteralPath $state)) { $null = New-Item -ItemType Directory -Path $state }
if ((Get-Item -LiteralPath $state).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Reparse-point state directory rejected.' }
$stateAcl = Get-Acl -LiteralPath $state
$stateAcl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule(
    (New-Object Security.Principal.SecurityIdentifier('S-1-5-20')), 'Modify','ContainerInherit,ObjectInherit','None','Allow')))
Set-Acl -LiteralPath $state -AclObject $stateAcl
$source = 'AzureLocal.WorkloadChecks'
if ([Diagnostics.EventLog]::SourceExists($source)) {
    if ([Diagnostics.EventLog]::LogNameFromSourceName($source,'.') -cne 'Application') { throw 'Existing event source is not owned Application source.' }
} else { New-EventLog -LogName Application -Source $source }
$existing = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
$description = "AzureLocalWorkloadChecks:$($ProbeResourceId.ToLowerInvariant())"
if ($existing -and $existing.Description -cne $description) { throw 'Refusing to overwrite an unowned task.' }
$scheduler = New-Object -ComObject 'Schedule.Service'
$scheduler.Connect()
try { $null = $scheduler.GetFolder($taskPath) }
catch [Runtime.InteropServices.COMException] {
    if ($_.Exception.ErrorCode -ne -2147024894) { throw }
    $null = $scheduler.GetFolder('\').CreateFolder('AzureLocalWorkloadChecks')
}
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -Argument "-NoLogo -NoProfile -NonInteractive -File `"$destinationRunner`" -ConfigurationPath `"$destinationConfig`""
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 5)
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 4) `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$taskPrincipal = New-ScheduledTaskPrincipal -UserId 'S-1-5-20' -LogonType ServiceAccount -RunLevel Limited
$null = Register-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
    -Principal $taskPrincipal -Description $description -Force
if (!$Enable) { Disable-ScheduledTask -TaskPath $taskPath -TaskName $taskName | Out-Null }
