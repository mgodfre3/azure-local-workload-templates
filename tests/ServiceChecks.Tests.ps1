BeforeAll {
    $script:root = Split-Path $PSScriptRoot -Parent
    $script:runner = Join-Path $root 'guest\Invoke-ServiceChecks.ps1'
    $tokens=$null; $errors=$null
    $script:ast=[Management.Automation.Language.Parser]::ParseFile($runner,[ref]$tokens,[ref]$errors)
    $script:parseErrors=@($errors)
    foreach($definition in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)){
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    function New-CheckConfiguration {
        @{
            schemaVersion=1;probeResourceId='/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/example/providers/Microsoft.HybridCompute/machines/probe'
            stampResourceId='/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/example/providers/Microsoft.AzureStackHCI/clusters/stamp'
            probeName='probe';certificateThumbprint=('A'*40)
            targets=@(@{checkId='web';resourceId='/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/example/providers/Microsoft.HybridCompute/machines/web'
                profile='webServer';type='HttpContent';address='192.168.10.20';expectedSha256=('a'*64)})
        } | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    }
    function Write-EventLog { param($LogName,$Source,$EventId,$EntryType,$Message) }
}

Describe 'Opt-in recurring service checks' {
    It 'parses the runner and explicit installer' {
        $parseErrors.Count | Should -Be 0
        $t=$null;$e=$null
        $null=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'guest\Install-ServiceChecks.ps1'),[ref]$t,[ref]$e)
        @($e).Count | Should -Be 0
        $null=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'guest\Initialize-ServiceCheckTarget.ps1'),[ref]$t,[ref]$e)
        @($e).Count | Should -Be 0
    }
    It 'accepts an exact private service identity through schema and runtime validation' {
        $c=New-CheckConfiguration
        { Assert-ServiceCheckConfiguration $c } | Should -Not -Throw
        Test-Json -Json ($c|ConvertTo-Json -Depth 10) -SchemaFile (Join-Path $root 'answers\service-checks.schema.json') | Should -BeTrue
    }
    It 'rejects public, loopback and noncanonical endpoints' {
        foreach($address in '8.8.8.8','127.0.0.1','169.254.1.1','192.168.1.020','172.32.0.1'){
            $c=New-CheckConfiguration;$c.targets[0].address=$address
            { Assert-ServiceCheckConfiguration $c } | Should -Throw
        }
    }
    It 'rejects duplicate checks, targets and mismatched application profiles' {
        $c=New-CheckConfiguration;$c.targets+= $c.targets[0]
        { Assert-ServiceCheckConfiguration $c } | Should -Throw '*duplicate*'
        $c=New-CheckConfiguration;$c.targets[0].profile='linuxApp'
        { Assert-ServiceCheckConfiguration $c } | Should -Throw '*profile*'
    }
    It 'rejects plaintext credential properties' {
        $c=New-CheckConfiguration;$c|Add-Member password 'not-a-real-password'
        { Assert-ServiceCheckConfiguration $c } | Should -Throw
        Test-Json -Json ($c|ConvertTo-Json -Depth 10) -SchemaFile (Join-Path $root 'answers\service-checks.schema.json') -ErrorAction SilentlyContinue | Should -BeFalse
    }
    It 'rejects SQL without explicit certificate policy or exact account-domain identity' {
        $c=New-CheckConfiguration;$t=$c.targets[0]
        $t.type='SqlQuery';$t.profile='sqlServer'
        $t|Add-Member credentialName 'sql'
        $t|Add-Member targetName 'different-server'
        { Assert-ServiceCheckConfiguration $c } | Should -Throw
        $t.targetName='web'
        { Assert-ServiceCheckConfiguration $c } | Should -Throw
    }
    It 'builds supported SQL keywords with integrated identity and explicit certificate policy' {
        $statements=@($ast.FindAll({param($n)
            $n -is [Management.Automation.Language.AssignmentStatementAst] -and
                $n.Left.Extent.Text -match '^\$builder(?:\[|\.|$)'
        },$true)|ForEach-Object {$_.Extent.Text})
        foreach($trust in $false,$true){
            $Target=[pscustomobject]@{address='192.168.10.20';trustServerCertificate=$trust}
            . ([scriptblock]::Create(($statements -join "`n")))
            $builder.DataSource | Should -Be 'tcp:192.168.10.20,1433'
            $builder.InitialCatalog | Should -Be 'master'
            $builder.IntegratedSecurity | Should -BeTrue
            $builder.Encrypt | Should -BeTrue
            $builder.TrustServerCertificate | Should -Be $trust
            $builder.ConnectTimeout | Should -Be 15
            $builder.UserID | Should -BeNullOrEmpty
            $builder.Password | Should -BeNullOrEmpty
        }
    }
    It 'bounds content bytes instead of reading arbitrary response sizes' {
        $stream=[IO.MemoryStream]::new([byte[]](1,2,3,4))
        try { { Read-ServiceBoundedBytes $stream 3 } | Should -Throw 'ContentLimit' }
        finally { $stream.Dispose() }
        $stream=[IO.MemoryStream]::new([byte[]](1,2,3))
        try { @(Read-ServiceBoundedBytes $stream 3)[0].Length | Should -Be 3 }
        finally { $stream.Dispose() }
    }
    It 'reports unavailable probe credentials as Unknown without reflecting their error' {
        Mock Get-ServiceCredential { throw 'sensitive-fixture-must-not-leak' }
        $result=Invoke-ServicePeerCheck ([pscustomobject]@{type='SqlQuery';credentialName='sql'}) (New-CheckConfiguration) $TestDrive
        $result.status | Should -Be 'Unknown'
        ($result|ConvertTo-Json) | Should -Not -Match 'sensitive-fixture'
    }
    It 'emits an exact bounded result per check and unique cycle IDs, removing transient files' {
        $null=New-Item -ItemType Directory (Join-Path $TestDrive 'state') -Force
        $script:emitted=@()
        Mock Write-EventLog { $script:emitted+=($Message|ConvertFrom-Json) }
        Mock Start-Process {
            '{"status":"Pass","reason":"Verified"}'|Set-Content $RedirectStandardOutput
            ''|Set-Content $RedirectStandardError
            $script:workerHandleCached=$false
            $p=[pscustomobject]@{Id=987654;HasExited=$true}
            $p|Add-Member ScriptProperty Handle {$script:workerHandleCached=$true;[IntPtr]1}
            $p|Add-Member ScriptProperty ExitCode {if($script:workerHandleCached){0}else{$null}}
            $p|Add-Member ScriptMethod WaitForExit {param($timeout) $true}
            $p|Add-Member ScriptMethod Dispose {}
            $p
        }
        $c=New-CheckConfiguration
        1..2|ForEach-Object { Invoke-ServiceCheckCycle $c $TestDrive $runner (Join-Path $TestDrive 'configuration.json') }
        $emitted.Count | Should -Be 2
        @($emitted.invocationId|Sort-Object -Unique).Count | Should -Be 2
        $emitted[0].status | Should -Be 'Pass'
        $emitted[0].targetResourceId | Should -Be $c.targets[0].resourceId.ToLowerInvariant()
        @((Get-ChildItem (Join-Path $TestDrive 'state'))).Count | Should -Be 0
        Should -Invoke Write-EventLog -Times 2 -ParameterFilter {$EventId -eq 42001 -and $EntryType -eq 'Information'}
    }
    It 'keeps SQL connection setup inside the same hard worker deadline' {
        $null=New-Item -ItemType Directory (Join-Path $TestDrive 'state') -Force
        $script:emitted=@()
        Mock Write-EventLog { $script:emitted+=($Message|ConvertFrom-Json) }
        Mock Stop-Process {}
        Mock Start-Process {
            '{"status":"Pass","reason":"Verified"}'|Set-Content $RedirectStandardOutput
            ''|Set-Content $RedirectStandardError
            $p=[pscustomobject]@{Id=987654;HasExited=$true;Handle=[IntPtr]1;ExitCode=0;Duration=$script:simulatedRuntime}
            $p|Add-Member ScriptMethod WaitForExit {
                param($timeout)
                if($timeout -ne 20000){throw 'The hard worker limit changed.'}
                $this.Duration -lt $timeout
            }
            $p|Add-Member ScriptMethod Dispose {}
            $p
        }
        $c=New-CheckConfiguration
        $script:simulatedRuntime=16000
        Invoke-ServiceCheckCycle $c $TestDrive $runner (Join-Path $TestDrive 'configuration.json')
        $script:simulatedRuntime=21000
        Invoke-ServiceCheckCycle $c $TestDrive $runner (Join-Path $TestDrive 'configuration.json')
        $emitted[0].status | Should -Be 'Pass'
        $emitted[1].status | Should -Be 'Unknown'
        $emitted[1].reason | Should -Be 'ProbeTimeout'
        Should -Invoke Stop-Process -Times 1 -Exactly -ParameterFilter {$Id -eq 987654 -and $Force}
        @(Get-ChildItem (Join-Path $TestDrive 'state')).Count | Should -Be 0
    }
    It 'uses a five-minute nonoverlapping limited task, not a credential-bearing schedule' {
        $s=Get-Content (Join-Path $root 'guest\Install-ServiceChecks.ps1') -Raw
        $s | Should -Match 'RepetitionInterval \(New-TimeSpan -Minutes 5\)'
        $s | Should -Match 'MultipleInstances IgnoreNew'
        $s | Should -Match "UserId 'S-1-5-20'.*LogonType ServiceAccount -RunLevel Limited"
        $s | Should -Match 'ExecutionTimeLimit \(New-TimeSpan -Minutes 4\)'
        $s | Should -Not -Match 'Register-ScheduledTask[^\r\n]*-Password'
    }
    It 'keeps the actual target ownership marker within the local account description limit' {
        $t=$null;$e=$null
        $targetAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'guest\Initialize-ServiceCheckTarget.ps1'),[ref]$t,[ref]$e)
        $assignment=$targetAst.Find({param($n)
            $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$owner'
        },$true)
        $TargetResourceId=(New-CheckConfiguration).targets[0].resourceId
        $sha=[Security.Cryptography.SHA256]::Create()
        try {
            . ([scriptblock]::Create($assignment.Extent.Text))
            $first=$owner
            $owner.Length | Should -BeLessOrEqual 48
            $TargetResourceId=$TargetResourceId.ToUpperInvariant()
            . ([scriptblock]::Create($assignment.Extent.Text))
            $owner | Should -BeExactly $first
            $TargetResourceId+='-other'
            . ([scriptblock]::Create($assignment.Extent.Text))
            $owner | Should -Not -BeExactly $first
        } finally { $sha.Dispose() }
    }
    It 'creates only a missing scheduler folder without an invalid trailing-slash COM lookup' {
        $s=Get-Content (Join-Path $root 'guest\Install-ServiceChecks.ps1') -Raw
        $fragment=[regex]::Match($s,'(?s)\$scheduler = New-Object -ComObject.*?(?=\$action = New-ScheduledTaskAction)').Value
        $fragment | Should -Not -BeNullOrEmpty
        $taskPath='\AzureLocalWorkloadChecks\'
        $script:createdFolders=@()
        $script:existingFolders=@()
        $script:schedulerRoot=[pscustomobject]@{}
        $script:schedulerRoot|Add-Member ScriptMethod GetFolders {param($flags) $script:existingFolders}
        $script:schedulerRoot|Add-Member ScriptMethod CreateFolder {param($name) $script:createdFolders+= $name}
        $script:scheduler=[pscustomobject]@{}
        $script:scheduler|Add-Member ScriptMethod Connect {}
        $script:scheduler|Add-Member ScriptMethod GetFolder {
            param($path)
            if($path -cne '\'){throw 'Only the root COM lookup is valid in this fixture.'}
            $script:schedulerRoot
        }
        Mock New-Object {$script:scheduler} -ParameterFilter {$ComObject -eq 'Schedule.Service'}
        . ([scriptblock]::Create($fragment))
        $script:createdFolders | Should -Be @('AzureLocalWorkloadChecks')
        $script:createdFolders=@()
        $script:existingFolders=@([pscustomobject]@{Name='AzureLocalWorkloadChecks'})
        . ([scriptblock]::Create($fragment))
        $script:createdFolders.Count | Should -Be 0
    }
}
