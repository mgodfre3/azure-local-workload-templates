[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidateSet('Prepare', 'Provision')][string]$Mode,
    [Parameter(Mandatory)][ValidateSet('SqlQuery', 'SmbRead')][string]$CheckType,
    [Parameter(Mandatory)][string]$TargetResourceId,
    [Parameter(Mandatory)][string]$StampResourceId,
    [string]$CertificateThumbprint,
    [string]$EncryptedCredentialBase64,
    [string]$MarkerContent
)
$ErrorActionPreference='Stop'
if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-18' -or ![Environment]::Is64BitProcess) {
    throw 'Approved target setup requires 64-bit Windows PowerShell as SYSTEM.'
}
if ($TargetResourceId -inotmatch '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.HybridCompute/machines/([^/]+)$' -or
    $Matches[1] -ine $env:COMPUTERNAME -or $env:COMPUTERNAME -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,14}$' -or
    $StampResourceId -inotmatch '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.AzureStackHCI/clusters/[^/]+$') {
    throw 'Exact target/stamp identity required.'
}
$sha=[Security.Cryptography.SHA256]::Create()
try { $owner='AzureLocalWorkloadChecks:'+([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($TargetResourceId.ToLowerInvariant())))).Replace('-','').Substring(0,32) }
finally { $sha.Dispose() }
$user=Get-LocalUser -Name wlcheck -ErrorAction SilentlyContinue
if ($user -and $user.Description -cne $owner) { throw 'Refusing to adopt an existing unowned account.' }
if (!$PSCmdlet.ShouldProcess($TargetResourceId,"$Mode dedicated $CheckType account/check fixture")) { return }
if ($Mode -eq 'Prepare') {
    $cert=New-SelfSignedCertificate -Type DocumentEncryptionCert -Subject 'CN=AzureLocalWorkloadCheckSetup' `
        -CertStoreLocation Cert:\LocalMachine\My -KeyLength 3072 -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddHours(2)
    @{
        thumbprint=$cert.Thumbprint
        publicCertificate=[Convert]::ToBase64String($cert.Export([Security.Cryptography.X509Certificates.X509ContentType]::Cert))
    } | ConvertTo-Json -Compress
    return
}
if ($CertificateThumbprint -cnotmatch '^[A-Fa-f0-9]{40}$') { throw 'Exact setup certificate required.' }
$certPath="Cert:\LocalMachine\My\$CertificateThumbprint"
$cert=Get-Item -LiteralPath $certPath
if ($cert.Subject -cne 'CN=AzureLocalWorkloadCheckSetup' -or !$cert.HasPrivateKey -or
    $cert.NotAfter.ToUniversalTime() -le [DateTime]::UtcNow) { throw 'Unowned/expired setup certificate.' }
$credential=$null;$plaintext=$null
try {
    Add-Type -AssemblyName System.Security
    $cms=New-Object Security.Cryptography.Pkcs.EnvelopedCms
    $cms.Decode([Convert]::FromBase64String($EncryptedCredentialBase64))
    if ($cms.ContentEncryptionAlgorithm.Oid.Value -ne '2.16.840.1.101.3.4.1.42') { throw 'AES256 credential envelope required.' }
    $cms.Decrypt((New-Object Security.Cryptography.X509Certificates.X509Certificate2Collection($cert)))
    $plaintext=[Text.Encoding]::UTF8.GetString($cms.ContentInfo.Content)
    $credential=$plaintext|ConvertFrom-Json
    if ($credential.targetResourceId -ine $TargetResourceId -or $credential.stampResourceId -ine $StampResourceId -or
        $credential.username -cne 'wlcheck' -or $credential.password -isnot [string] -or $credential.password.Length -lt 24) {
        throw 'Invalid protected target credential.'
    }
    $secure=ConvertTo-SecureString $credential.password -AsPlainText -Force
    try {
        if ($user) { Set-LocalUser -Name wlcheck -Password $secure }
        else { $user=New-LocalUser -Name wlcheck -Password $secure -Description $owner -UserMayNotChangePassword }
    } finally { $secure.Dispose() }
    $user=Get-LocalUser -Name wlcheck
    $administrators=Get-LocalGroupMember -SID 'S-1-5-32-544'
    if (@($administrators|Where-Object SID -eq $user.SID).Count) { throw 'Probe account must not be an administrator.' }
    if ($CheckType -eq 'SqlQuery') {
        $connection=New-Object Data.SqlClient.SqlConnection('Server=localhost;Initial Catalog=master;Integrated Security=True;Encrypt=True;TrustServerCertificate=True;Connect Timeout=8;Application Name=AzureLocalWorkloadChecksSetup')
        try {
            $connection.Open()
            $command=$connection.CreateCommand()
            try {
                $command.CommandTimeout=15
                $login="$env:COMPUTERNAME\wlcheck"
                $command.CommandText=@"
IF IS_SRVROLEMEMBER('sysadmin') <> 1 THROW 51000, 'Existing approved setup identity is not sysadmin', 1;
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name=N'$login')
    CREATE LOGIN [$login] FROM WINDOWS;
IF EXISTS (SELECT 1 FROM sys.server_role_members m JOIN sys.server_principals p ON p.principal_id=m.member_principal_id WHERE p.name=N'$login')
    THROW 51000, 'Dedicated check login has unexpected role membership', 1;
GRANT CONNECT SQL TO [$login];
DENY VIEW ANY DATABASE TO [$login];
"@
                $null=$command.ExecuteNonQuery()
            } finally { $command.Dispose() }
        } finally { $connection.Dispose() }
    } else {
        if ($MarkerContent -cnotmatch '^[a-zA-Z0-9-]{16,100}$') { throw 'Bounded disposable marker required.' }
        $directory='E:\WorkloadChecks'
        $ownerFile=Join-Path $directory 'ownership.txt'
        if (Test-Path -LiteralPath $directory) {
            if ((Get-Item $directory).Attributes -band [IO.FileAttributes]::ReparsePoint -or
                !(Test-Path -LiteralPath $ownerFile) -or (Get-Content $ownerFile -Raw).Trim() -cne $owner) {
                throw 'Refusing to adopt an unowned fixture directory.'
            }
        } else {
            $null=New-Item -ItemType Directory -Path $directory
            [IO.File]::WriteAllText($ownerFile,$owner)
        }
        $acl=New-Object Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true,$false)
        foreach($entry in @(@('S-1-5-18','FullControl'),@('S-1-5-32-544','FullControl'),@($user.SID.Value,'ReadAndExecute'))){
            $sid=New-Object Security.Principal.SecurityIdentifier($entry[0])
            $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid,$entry[1],'ContainerInherit,ObjectInherit','None','Allow')))
        }
        Set-Acl -LiteralPath $directory -AclObject $acl
        $markerPath=Join-Path $directory 'marker.txt'
        if ((Test-Path $markerPath) -and [IO.File]::ReadAllText($markerPath) -cne $MarkerContent) { throw 'Existing owned marker differs; explicit fixture rotation required.' }
        if (!(Test-Path $markerPath)) { [IO.File]::WriteAllBytes($markerPath,[Text.Encoding]::UTF8.GetBytes($MarkerContent)) }
        $share=Get-SmbShare -Name WorkloadChecks -ErrorAction SilentlyContinue
        if ($share) {
            if ($share.Path -cne $directory -or $share.Description -cne $owner -or !$share.EncryptData) { throw 'Unowned/unencrypted test share.' }
            $access=@(Get-SmbShareAccess -Name WorkloadChecks)
            if (@($access|Where-Object {$_.AccountName -ine "$env:COMPUTERNAME\wlcheck" -or $_.AccessRight -ne 'Read' -or $_.AccessControlType -ne 'Allow'}).Count -or $access.Count -ne 1) {
                throw 'Unexpected dedicated share permissions.'
            }
        } else {
            $null=New-SmbShare -Name WorkloadChecks -Path $directory -Description $owner -EncryptData $true -ReadAccess "$env:COMPUTERNAME\wlcheck"
        }
    }
    @{configured=$true;checkType=$CheckType;account='wlcheck';administrator=$false;targetResourceId=$TargetResourceId}|ConvertTo-Json -Compress
} finally {
    $credential=$null;$plaintext=$null
    Remove-Item -LiteralPath $certPath -DeleteKey -ErrorAction Stop
}
