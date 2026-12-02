[CmdletBinding()]
param(
    [ValidateSet('Run', 'Worker')][string]$Mode = 'Run',
    [string]$ConfigurationPath = 'C:\ProgramData\AzureLocalWorkloadChecks\configuration.json',
    [string]$CheckId
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-ServiceCheckConfiguration {
    param($Configuration)
    $rootKeys = @('schemaVersion','probeResourceId','stampResourceId','probeName','certificateThumbprint','targets')
    if (@($Configuration.PSObject.Properties.Name | Where-Object { $_ -notin $rootKeys }).Count -or
        $Configuration.schemaVersion -ne 1 -or $Configuration.probeName -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,14}$' -or
        $Configuration.certificateThumbprint -cnotmatch '^[A-Fa-f0-9]{40}$' -or
        $Configuration.targets -isnot [array] -or $Configuration.targets.Count -notin 1..8) { throw 'Invalid service-check configuration.' }
    $machine = '^/subscriptions/[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}/resourceGroups/[A-Za-z0-9_().-]+/providers/Microsoft\.HybridCompute/machines/([A-Za-z0-9_.-]+)$'
    if ($Configuration.probeResourceId -inotmatch $machine -or
        ($Configuration.probeResourceId -split '/')[-1] -ine $Configuration.probeName -or
        $Configuration.stampResourceId -inotmatch ($machine.Replace('Microsoft\.HybridCompute/machines/', 'Microsoft\.AzureStackHCI/clusters/'))) {
        throw 'Invalid probe/stamp ARM identity.'
    }
    $ids = @{}
    $resources = @{}
    foreach ($target in $Configuration.targets) {
        $keys = @('checkId','resourceId','profile','type','address','expectedSha256','credentialName','targetName','trustServerCertificate','shareName')
        if (@($target.PSObject.Properties.Name | Where-Object { $_ -notin $keys }).Count -or
            $target.checkId -cnotmatch '^[a-z][a-z0-9-]{0,39}$' -or $target.resourceId -inotmatch $machine -or
            $ids.ContainsKey($target.checkId) -or $resources.ContainsKey($target.resourceId)) { throw 'Invalid or duplicate check identity.' }
        $ids[$target.checkId] = $true
        $resources[$target.resourceId] = $true
        $ip = $null
        if (![Net.IPAddress]::TryParse($target.address, [ref]$ip) -or
            $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or $ip.ToString() -cne $target.address) {
            throw 'Service checks require canonical private IPv4 endpoints.'
        }
        $octets = $ip.GetAddressBytes()
        if (!($octets[0] -eq 10 -or ($octets[0] -eq 172 -and $octets[1] -in 16..31) -or
            ($octets[0] -eq 192 -and $octets[1] -eq 168))) { throw 'Public and loopback endpoints are not permitted.' }
        $profiles = @{HttpContent=@('iisServer','webServer');SqlQuery=@('sqlServer');SmbRead=@('fileServer')}
        if (!$profiles.ContainsKey($target.type) -or $target.profile -cnotin $profiles[$target.type]) { throw 'Check type does not match the service profile.' }
        if ($target.type -in 'HttpContent','SmbRead') {
            if ($target.expectedSha256 -cnotmatch '^[a-f0-9]{64}$') { throw 'Expected content hash required.' }
        }
        if ($target.type -in 'SqlQuery','SmbRead') {
            if ($target.credentialName -cnotmatch '^[a-z][a-z0-9-]{0,39}$' -or $target.targetName -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,14}$' -or
                ($target.resourceId -split '/')[-1] -ine $target.targetName) { throw 'Dedicated credential and exact target name required.' }
        }
        if ($target.type -eq 'SqlQuery' -and $target.trustServerCertificate -isnot [bool]) { throw 'Explicit SQL certificate trust policy required.' }
        if ($target.type -eq 'SmbRead' -and $target.shareName -cne 'WorkloadChecks') { throw 'Only the dedicated read-only test share is supported.' }
    }
}

function Get-ServiceContentHash {
    param([byte[]]$Bytes)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($hash.ComputeHash($Bytes))).Replace('-','').ToLowerInvariant() }
    finally { $hash.Dispose() }
}

function Read-ServiceBoundedBytes {
    param([IO.Stream]$Stream, [int]$Limit)
    $buffer = New-Object byte[] ($Limit + 1)
    $count = 0
    do {
        $read = $Stream.Read($buffer, $count, $buffer.Length - $count)
        $count += $read
    } while ($read -gt 0 -and $count -lt $buffer.Length)
    if ($count -gt $Limit) { throw 'ContentLimit' }
    $result = New-Object byte[] $count
    [Array]::Copy($buffer, $result, $count)
    ,$result
}

function Get-ServiceCredential {
    param($Configuration, [string]$Name, [string]$Directory)
    $certificate = Get-Item -LiteralPath "Cert:\LocalMachine\My\$($Configuration.certificateThumbprint)"
    if (!$certificate.HasPrivateKey -or $certificate.Subject -cne 'CN=AzureLocalWorkloadChecks' -or
        $certificate.NotAfter.ToUniversalTime() -le [DateTime]::UtcNow) { throw 'CredentialUnavailable' }
    $plaintext = $null
    try {
        $plaintext = Unprotect-CmsMessage -LiteralPath (Join-Path $Directory 'credentials.cms') -To $certificate
        $bundle = $plaintext | ConvertFrom-Json
        if ($bundle.probeResourceId -ine $Configuration.probeResourceId -or $bundle.stampResourceId -ine $Configuration.stampResourceId) {
            throw 'CredentialUnavailable'
        }
        $credential = @($bundle.credentials | Where-Object name -CEQ $Name)
        if ($credential.Count -ne 1 -or $credential[0].username -cne 'wlcheck' -or
            $credential[0].password -isnot [string] -or $credential[0].password.Length -lt 24) { throw 'CredentialUnavailable' }
        $credential[0]
    } finally { $plaintext = $null; $bundle = $null }
}

function Invoke-ServicePeerCheck {
    param($Target, $Configuration, [string]$Directory)
    $token = [IntPtr]::Zero
    $identity = $null
    $credential = $null
    try {
        if ($Target.type -eq 'HttpContent') {
            $request = [Net.HttpWebRequest]::Create("http://$($Target.address)/")
            $request.Proxy = $null
            $request.AllowAutoRedirect = $false
            $request.Timeout = 12000
            $request.ReadWriteTimeout = 12000
            $response = $null
            try {
                $response = $request.GetResponse()
                if ([int]$response.StatusCode -ne 200) { return @{status='Fail';reason='HttpStatus'} }
                $stream = $response.GetResponseStream()
                try { $bytes = Read-ServiceBoundedBytes $stream 65536 } finally { $stream.Dispose() }
                $normalized = [Text.Encoding]::UTF8.GetBytes([Text.Encoding]::UTF8.GetString($bytes).Trim())
                if ((Get-ServiceContentHash $normalized) -cne $Target.expectedSha256) { return @{status='Fail';reason='ContentMismatch'} }
            } finally { if ($response) { $response.Dispose() } }
        } else {
            try { $credential = Get-ServiceCredential $Configuration $Target.credentialName $Directory }
            catch { return @{status='Unknown';reason='ProbeCredentialUnavailable'} }
            if (!('ServiceCheckLogon' -as [type])) {
                Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ServiceCheckLogon {
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern bool LogonUser(string user,string domain,string password,int type,int provider,out IntPtr token);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr token);
}
'@
            }
            if (![ServiceCheckLogon]::LogonUser($credential.username, $Target.targetName, $credential.password, 9, 3, [ref]$token)) {
                return @{status='Unknown';reason='ProbeCredentialLogon'}
            }
            $identity = [Security.Principal.WindowsIdentity]::Impersonate($token)
            if ($Target.type -eq 'SqlQuery') {
                $builder = New-Object Data.SqlClient.SqlConnectionStringBuilder
                $builder['Data Source'] = "tcp:$($Target.address),1433"
                $builder['Initial Catalog'] = 'master'
                $builder['Integrated Security'] = $true
                $builder['Encrypt'] = $true
                $builder['TrustServerCertificate'] = $Target.trustServerCertificate
                $builder['Connect Timeout'] = 15
                $builder['Application Name'] = 'AzureLocalWorkloadChecks'
                $connection = New-Object Data.SqlClient.SqlConnection($builder.ConnectionString)
                try {
                    $connection.Open()
                    $command = $connection.CreateCommand()
                    try {
                        $command.CommandTimeout = 5
                        $command.CommandText = "SELECT CAST(1 AS int) AS Probe, ORIGINAL_LOGIN() AS LoginName, IS_SRVROLEMEMBER('sysadmin') AS AdminRole"
                        $reader = $command.ExecuteReader()
                        try {
                            if (!$reader.Read() -or $reader.GetInt32(0) -ne 1 -or
                                $reader.GetString(1) -ine "$($Target.targetName)\wlcheck" -or $reader.GetInt32(2) -ne 0) {
                                return @{status='Unknown';reason='UnexpectedSqlIdentityOrPrivilege'}
                            }
                        } finally { $reader.Dispose() }
                    } finally { $command.Dispose() }
                } finally { $connection.Dispose() }
            } else {
                # The dedicated share enforces SMB encryption; setup must attest EncryptData=True.
                $stream = [IO.File]::Open("\\$($Target.address)\WorkloadChecks\marker.txt", 'Open', 'Read', 'Read')
                try { $bytes = Read-ServiceBoundedBytes $stream 4096 } finally { $stream.Dispose() }
                if ((Get-ServiceContentHash $bytes) -cne $Target.expectedSha256) { return @{status='Fail';reason='ContentMismatch'} }
            }
        }
        @{status='Pass';reason='Verified'}
    } catch [Data.SqlClient.SqlException] {
        @{status='Fail';reason=$(if ($_.Exception.Number -eq 18456) {'AuthenticationRejected'} else {'SqlConnectionOrQueryFailed'})}
    } catch [Net.WebException] {
        @{status='Fail';reason='HttpRequestFailed'}
    } catch [UnauthorizedAccessException] {
        @{status='Fail';reason='AccessRejected'}
    } catch [IO.IOException] {
        @{status='Fail';reason='SmbReadFailed'}
    } catch {
        # Exception messages may contain endpoints or reflected credentials.
        @{status='Unknown';reason='ProbeExecutionError'}
    } finally {
        if ($identity) { $identity.Dispose() }
        if ($token -ne [IntPtr]::Zero) { $null = [ServiceCheckLogon]::CloseHandle($token) }
        $credential = $null
    }
}

function Invoke-ServiceCheckCycle {
    param($Configuration, [string]$Directory, [string]$RunnerPath, [string]$ConfigPath)
    $invocation = [guid]::NewGuid().ToString()
    foreach ($target in $Configuration.targets) {
        $start = [DateTime]::UtcNow
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $output = Join-Path $Directory "state\$invocation-$($target.checkId).json"
        $errorOutput = "$output.error"
        $child = $null
        try {
            $arguments = "-NoLogo -NoProfile -NonInteractive -File `"$RunnerPath`" -Mode Worker -ConfigurationPath `"$ConfigPath`" -CheckId $($target.checkId)"
            $child = Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden `
                -RedirectStandardOutput $output -RedirectStandardError $errorOutput
            # Windows PowerShell otherwise loses ExitCode after a fast child exits.
            $null = $child.Handle
            if (!$child.WaitForExit(20000)) {
                Stop-Process -Id $child.Id -Force -ErrorAction Stop
                $result = @{status='Unknown';reason='ProbeTimeout'}
            } elseif ($child.ExitCode -ne 0 -or (Get-Item $output).Length -gt 1024) {
                $result = @{status='Unknown';reason='ProbeWorkerFailed'}
            } else {
                $result = Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
                if ($result.status -notin 'Pass','Fail','Unknown' -or $result.reason -cnotmatch '^[A-Za-z]{1,48}$') {
                    throw 'Invalid worker result'
                }
            }
        } catch { $result = @{status='Unknown';reason='ProbeWorkerFailed'} }
        finally {
            if ($child) {
                if (!$child.HasExited) { Stop-Process -Id $child.Id -Force -ErrorAction Stop }
                $child.Dispose()
            }
            foreach ($file in @($output, $errorOutput)) { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force -ErrorAction Stop } }
        }
        $payload = [ordered]@{
            schemaVersion=1; invocationId=$invocation; checkId=$target.checkId
            probeResourceId=$Configuration.probeResourceId.ToLowerInvariant(); stampResourceId=$Configuration.stampResourceId.ToLowerInvariant()
            targetResourceId=$target.resourceId.ToLowerInvariant(); checkType=$target.type
            startedAt=$start.ToString('o'); completedAt=[DateTime]::UtcNow.ToString('o')
            durationMs=[long]$timer.ElapsedMilliseconds; status=$result.status; reason=$result.reason
        } | ConvertTo-Json -Compress
        if ([Text.Encoding]::UTF8.GetByteCount($payload) -gt 2048) { throw 'Result exceeds the event size bound.' }
        Write-EventLog -LogName Application -Source 'AzureLocal.WorkloadChecks' -EventId 42001 -EntryType Information -Message $payload
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-20' -or ![Environment]::Is64BitProcess) {
        throw 'Service checks require 64-bit Windows PowerShell as NETWORK SERVICE.'
    }
    $configuration = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json
    Assert-ServiceCheckConfiguration $configuration
    if ($env:COMPUTERNAME -ine $configuration.probeName) { throw 'Source computer does not match the declared probe.' }
    $directory = Split-Path $ConfigurationPath -Parent
    if ($Mode -eq 'Worker') {
        $target = @($configuration.targets | Where-Object checkId -CEQ $CheckId)
        if ($target.Count -ne 1) { throw 'Exact check identity required.' }
        Invoke-ServicePeerCheck $target[0] $configuration $directory | ConvertTo-Json -Compress
    } else {
        $lock = [IO.File]::Open((Join-Path $directory 'state\cycle.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
        try { Invoke-ServiceCheckCycle $configuration $directory $PSCommandPath $ConfigurationPath }
        finally { $lock.Dispose() }
    }
}
