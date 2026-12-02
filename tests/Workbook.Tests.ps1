BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot '..\scripts\WorkloadWorkbook.psm1') -Force
}

Describe 'Offline native fleet Workbook' {
    InModuleScope WorkloadWorkbook {
        BeforeAll {
            function New-WorkbookAnswer {
                Get-Content (Join-Path $script:Root 'answers\workbook.example.json') -Raw | ConvertFrom-Json -AsHashtable
            }
            function Write-WorkbookAnswer($Answer) {
                $path = Join-Path $TestDrive 'workbook.local.json'
                $Answer | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $path
                $path
            }
        }

        It 'retains distinct stamp identities, same-named machines and separate workspace scopes across subscriptions' {
            $config = Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer))
            $config.members.Count | Should -Be 3
            @($config.members.StampId | Sort-Object -Unique).Count | Should -Be 2
            @($config.members.ResourceId | Sort-Object -Unique).Count | Should -Be 3
            $config.workspaces.Count | Should -Be 2
            foreach ($member in $config.members) {
                ($member.WorkspaceId -split '/')[2] | Should -Be ($member.StampId -split '/')[2]
            }
            $book = New-FleetWorkbook $config
            $book.items.Count | Should -Be 5
            $queries = @($book.items | Where-Object type -eq 3)
            foreach ($query in $queries) {
                $query.content.query | Should -Not -Match '__[A-Z_]+__'
                $query.content.query | Should -Match 'join kind=(leftouter|inner).*WorkspaceId, ResourceId'
                foreach ($id in $config.workspaces + @($config.members.ResourceId)) {
                    $query.content.query | Should -Match ([regex]::Escape($id))
                }
            }
            $choices = $book.items[1].content.parameters
            @($choices | Where-Object name -eq 'Stamps')[0].value.Count | Should -Be 2
            @($choices | Where-Object name -eq 'Resources')[0].value.Count | Should -Be 3
            @($choices | Where-Object name -eq 'Workspaces')[0].value.Count | Should -Be 2
            ($choices | ConvertTo-Json -Depth 15) | Should -Not -Match 'Boston|ACX|migodfre'
        }

        It 'preserves expected missing destinations and treats missing, stale or future evidence as Unknown rather than healthy' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            $query = $book.items[3].content.query
            $query | Should -Match 'join kind=leftouter Heartbeats on WorkspaceId, ResourceId'
            $query | Should -Match 'ago\(15m\)'
            $query | Should -Match 'Unknown: no Heartbeat'
            $query | Should -Match 'Unknown: stale Heartbeat'
            $query | Should -Match 'Unknown: future Heartbeat'
            $query | Should -Match 'Unknown: destination not selected'
            $inventory = ($query -split 'let Heartbeats =')[0]
            $inventory | Should -Not -Match 'where WorkspaceId'
            $query | Should -Not -Match 'coalesce|Healthy|uptime|availabilityPercent'
            $query | Should -Match 'ServiceHealth="Unavailable: deployment-only checks"'
            $book.items[2].content.query | Should -Match 'summarize Destinations=count\(\).*by StampId, Stamp, ResourceId'
            $book.items[0].content.json | Should -Match 'deployment-only|not recurring'
            $book.items[4].content.query | Should -Match 'Deployment ingestion marker only'
            $book.items[4].content.query | Should -Match 'union isfuzzy=true workspace\(".*"\)\.Event, workspace\(".*"\)\.Syslog'
            $book.items[4].content.query | Should -Match "column_ifexists\('EventLevelName',''\)"
            $book.items[4].content.query | Should -Match "column_ifexists\('SeverityLevel',''\)"
            $book.items[4].content.query | Should -Match 'take 200'
        }

        It 'supports different destinations per workload and cannot silently add a destination outside the stamp scope' {
            $a = New-WorkbookAnswer
            $extra = $a.stamps[1].workspaceResourceIds[0]
            $a.stamps[0].workspaceResourceIds += $extra
            $a.stamps[0].workloads[0].workspaceResourceIds = @($a.stamps[0].workspaceResourceIds[0])
            $a.stamps[0].workloads[1].workspaceResourceIds = @($extra)
            $config = Read-WorkbookMembership (Write-WorkbookAnswer $a)
            $config.members.Count | Should -Be 3
            @($config.members | Where-Object Profile -eq 'webServer')[0].WorkspaceId | Should -Be $extra.ToLowerInvariant()
            $a.stamps[0].workloads[0].workspaceResourceIds = @($extra -replace 'logs-b$', 'unselected')
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*outside*workspace scopes*'
        }

        It 'parenthesizes every inline datatable union operand in fully expanded single and multi-workspace evidence queries' {
            foreach ($single in @($true, $false)) {
                $a = New-WorkbookAnswer
                if ($single) { $a.stamps = @($a.stamps[0]) }
                $config = Read-WorkbookMembership (Write-WorkbookAnswer $a)
                $book = New-FleetWorkbook $config
                $query = $book.items[4].content.query
                foreach ($parameter in $book.items[1].content.parameters) {
                    $value = if ($parameter.name -eq 'TimeRange') { '>= ago(24h)' } else {
                        ($parameter.value | ForEach-Object { "'$_'" }) -join ','
                    }
                    $query = $query.Replace("{$($parameter.name)}", $value)
                }
                $query | Should -Not -Match '\{(Stamps|Resources|Workspaces|TimeRange)\}'
                # union accepts named tables or parenthesized tabular expressions, not bare datatable.
                $query | Should -Not -Match ',\s*datatable\s*\('
                @([regex]::Matches($query, '\(datatable\(TimeGenerated:datetime, _ResourceId:string, Type:string\)\[\]\)')).Count |
                    Should -Be $config.workspaces.Count
                $legacy = $query.Replace('(datatable(TimeGenerated:datetime, _ResourceId:string, Type:string)[])',
                    'datatable(TimeGenerated:datetime, _ResourceId:string, Type:string)[]')
                $legacy | Should -Match ',\s*datatable\s*\('
            }
        }

        It 'rejects duplicate or ambiguous identities case-insensitively and rejects injection/unknown fields' {
            $a = New-WorkbookAnswer
            $a.stamps[1].clusterResourceId = $a.stamps[0].clusterResourceId
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*Duplicate stamp*'
            $a = New-WorkbookAnswer
            $a.stamps[1].workloads[0].resourceId = $a.stamps[0].workloads[0].resourceId -replace 'app-a$', 'APP-A'
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*ambiguous machine*'
            $a = New-WorkbookAnswer
            $a.stamps[0].workspaceResourceIds += $a.stamps[0].workspaceResourceIds[0] -replace 'logs-a', 'LOGS-A'
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*Duplicate workspace*'
            foreach ($field in @('plainTextPassword', 'scheduler')) {
                $a = New-WorkbookAnswer
                $a[$field] = 'not-allowed'
                { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw
            }
            $a = New-WorkbookAnswer
            $a.stamps[0].workloads[0].resourceId += '") | take 1 //'
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw
        }

        It 'bounds workspace fanout and validates subscription GUIDs embedded in resource identities' {
            $a = New-WorkbookAnswer
            $a.stamps[0].workspaceResourceIds = @(1..10 | ForEach-Object {
                $a.stamps[0].workspaceResourceIds[0] -replace 'logs-a$', "logs-$_"
            })
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*at most ten*'
            $a = New-WorkbookAnswer
            $a.stamps[0].workloads[0].resourceId = $a.stamps[0].workloads[0].resourceId.Replace('00000000-0000-0000-0000-000000000000', ('a' * 36))
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*Invalid subscription GUID*'
        }

        It 'rejects more than 500 machines before exporting any partial artifacts' {
            $a = New-WorkbookAnswer
            $stamp = $a.stamps[0]
            $a.stamps = @(1..6 | ForEach-Object {
                $i = $_
                @{
                    clusterResourceId=$stamp.clusterResourceId -replace 'stamp-a$', "stamp-$i"
                    label="EXAMPLE stamp $i"; workspaceResourceIds=$stamp.workspaceResourceIds
                    workloads=@(1..100 | ForEach-Object {
                        @{resourceId=$stamp.workloads[0].resourceId -replace 'app-a$', "app-$i-$_";profile='windowsApp'}
                    })
                }
            })
            $out = Join-Path $TestDrive 'too-large'
            { Export-WorkloadWorkbook (Write-WorkbookAnswer $a) $out } | Should -Throw '*500-machine*'
            Test-Path -LiteralPath $out | Should -BeFalse
        }

        It 'expands existing deployment answers locally without copying passwords, recovery options or image details' {
            $deploymentPath = Join-Path $TestDrive 'site.local.json'
            $deployment = Get-Content (Join-Path $script:Root 'answers\example.json') -Raw | ConvertFrom-Json -AsHashtable
            $deployment.namingPrefix = 'LAB'
            $deployment.workloads = @($deployment.workloads[0])
            $deployment.workloads[0].count = 2
            $deployment.workloads[0].privateIpAddresses = @('192.0.2.10', '192.0.2.11')
            $deployment.Remove('convergence')
            $deployment | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $deploymentPath
            $a = New-WorkbookAnswer
            $a.stamps = @($a.stamps[0])
            $a.stamps[0].clusterResourceId = $deployment.stamp.clusterResourceId
            $a.stamps[0].workspaceResourceIds = @($deployment.logAnalyticsWorkspaceId)
            $a.stamps[0].Remove('workloads')
            $a.stamps[0].workloadAnswerFiles = @('site.local.json')
            $config = Read-WorkbookMembership (Write-WorkbookAnswer $a)
            $config.members.Count | Should -Be 2
            $config.members[0].ResourceId | Should -Match '/machines/lab-.*-01$'
            $config.members[1].ResourceId | Should -Match '/machines/lab-.*-02$'
            @($config.members.WorkspaceId | Sort-Object -Unique).Count | Should -Be 1
            $book = New-FleetWorkbook $config
            ($book | ConvertTo-Json -Depth 50) | Should -Not -Match 'passwordSource|windowsPreparation|installerUri|sasToken|customLocationId'
            $wrongWorkspace = $a.stamps[0].workspaceResourceIds
            $a.stamps[0].workspaceResourceIds = @($wrongWorkspace[0] + '-different')
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*answer workspace*'
            $a.stamps[0].workspaceResourceIds = $wrongWorkspace
            $a.stamps[0].clusterResourceId += '-different'
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*stamp identity*'
        }

        It 'exports only a Workbook package, requires explicit overwrite and round-trips the native deployment payload' {
            $path = Write-WorkbookAnswer (New-WorkbookAnswer)
            $out = Join-Path $TestDrive 'generated'
            $plan = Export-WorkloadWorkbook $path $out
            $plan.workloadResourceIds.Count | Should -Be 3
            $plan.workspaceResourceIds.Count | Should -Be 2
            $plan.creates.Count | Should -Be 1
            $plan.operation | Should -Match 'Offline export only'
            $parameters = Get-Content (Join-Path $out 'workbook.parameters.json') -Raw | ConvertFrom-Json -AsHashtable
            $raw = Get-Content (Join-Path $out 'workload-fleet.workbook.json') -Raw
            $parameters.parameters.serializedData.value.Trim() | Should -Be $raw.Trim()
            ($raw | ConvertFrom-Json).version | Should -Be 'Notebook/1.0'
            { Export-WorkloadWorkbook $path $out } | Should -Throw '*already exists*'
            { Export-WorkloadWorkbook $path $out -Force } | Should -Not -Throw
            $selfInput = Join-Path $TestDrive 'workbook-plan.json'
            Copy-Item -LiteralPath $path -Destination $selfInput
            { Export-WorkloadWorkbook $selfInput $TestDrive -Force } | Should -Throw '*overwrite an input*'
        }
    }
}

Describe 'Workbook-only compiled resource boundary' {
    BeforeAll {
        $raw = & az bicep build --file (Join-Path $PSScriptRoot '..\infra\workbook.bicep') --stdout --only-show-errors
        if ($LASTEXITCODE -ne 0) { throw 'Workbook Bicep compilation failed.' }
        $template = ($raw -join "`n") | ConvertFrom-Json -AsHashtable
    }
    It 'creates one native shared Workbook and no agents, schedules, ingestion, workspaces or permissions' {
        $template.resources.Count | Should -Be 1
        $resource = $template.resources[0]
        $resource.type | Should -Be 'Microsoft.Insights/workbooks'
        $resource.apiVersion | Should -Be '2023-06-01'
        $resource.kind | Should -Be shared
        $resource.properties.sourceId | Should -Be 'azure monitor'
        $resource.properties.version | Should -Be 'Notebook/1.0'
        $resource.properties.serializedData | Should -Be "[parameters('serializedData')]"
        ($template | ConvertTo-Json -Depth 30) | Should -Not -Match 'roleAssignments|virtualMachine|scheduledQueryRules|dataCollectionRules|Microsoft.Web'
    }
}
