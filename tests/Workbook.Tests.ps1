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
            function Get-Panel($Book, $Name) {
                @(Get-WorkbookItems $Book | Where-Object name -eq $Name)[0]
            }
            function Get-WorkbookItems($Book) {
                foreach ($item in $Book.items) {
                    $item
                    if ($item.type -eq 12) { Get-WorkbookItems $item.content }
                }
            }
            function Add-WorkbookHosts($Answer) {
                foreach ($stamp in $Answer.stamps) {
                    $prefix = $stamp.clusterResourceId -replace '/providers/Microsoft.AzureStackHCI/clusters/.*$', '/providers/Microsoft.HybridCompute/machines'
                    $stamp.hosts = @(1..2 | ForEach-Object {
                        @{resourceId="$prefix/node-$_";nodeName="node-$_";workspaceResourceIds=@($stamp.workspaceResourceIds[0])}
                    })
                }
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
            $book.items.Count | Should -Be 13
            $queries = @(Get-WorkbookItems $book | Where-Object { $_.type -eq 3 -and $_.content.queryType -eq 0 -and $_.name -notlike 'host-*' -and $_.name -notlike 'service-*' })
            foreach ($query in $queries) {
                $query.content.query | Should -Not -Match '__[A-Z_]+__'
                $query.content.query | Should -Match 'join kind=(leftouter|inner).*WorkspaceId, (ResourceId|ProbeId)'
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

        It 'binds opt-in service results to exact probe/stamp/workspace identities and never invents base applications' {
            $a=New-WorkbookAnswer
            $w=@($a.stamps[0].workloads|Where-Object profile -eq 'webServer')[0]
            $w.serviceCheck=@{checkId='web';checkType='HttpContent';probeResourceId=$w.resourceId;workspaceResourceId=$a.stamps[0].workspaceResourceIds[0]}
            $config=Read-WorkbookMembership (Write-WorkbookAnswer $a)
            $config.services.Count | Should -Be 1
            $book=New-FleetWorkbook $config
            $query=(Get-Panel $book 'service-check-details').content.query
            $query | Should -Match 'join kind=inner ServiceMembership on WorkspaceId, ProbeId'
            $query | Should -Match 'tolower\(tostring\(Payload.targetResourceId\)\) == ResourceId'
            $query | Should -Match 'tolower\(tostring\(Payload.stampResourceId\)\) == StampId'
            $query | Should -Match 'Stale probe result'
            $query | Should -Match 'ago\(12m\)'
            $query | Should -Match 'Variants != 1'
            (Get-Panel $book 'workload-cards').content.query | Should -Match 'ServiceStatus == "Failed", "Failed"'
            (Get-Panel $book 'resource-coverage').content.query | Should -Match 'Ingestion only; see application checks'
            (Get-Panel $book 'resource-coverage').content.query | Should -Not -Match 'deployment-only checks'
            $w.profile='linuxApp'
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*Service profile*'
        }

        It 'retains a configured service requirement when its separate destination is deselected' {
            $a=New-WorkbookAnswer
            $stamp=$a.stamps[0]
            $extra=$a.stamps[1].workspaceResourceIds[0]
            $stamp.workspaceResourceIds+= $extra
            $w=@($stamp.workloads|Where-Object profile -eq 'webServer')[0]
            $w.workspaceResourceIds=@($stamp.workspaceResourceIds[0])
            $w.serviceCheck=@{checkId='web';checkType='HttpContent';probeResourceId=$w.resourceId;workspaceResourceId=$extra}
            $book=New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer $a))
            foreach($name in 'service-check-details','workload-cards','stamp-tiles','health-tiles'){
                $query=(Get-Panel $book $name).content.query
                $expected=($query -split 'let ServiceMembership =',2)[1] -split 'let ServiceCandidates =',2
                $expected[0] | Should -Match ([regex]::Escape($extra.ToLowerInvariant()))
                $expected[0] | Should -Not -Match '\{Workspaces\}'
                $query | Should -Match 'where WorkspaceId in~ \(\{Workspaces\}\)'
                $query | Should -Match 'WorkspaceId !in~ \(\{Workspaces\}\), "Service destination not selected"'
                $query | Should -Match 'ServiceConfigured=true'
                if($name -ne 'service-check-details'){
                    $query | Should -Match 'ServiceConfigured and ServiceStatus != "Good", "Unknown"'
                }
            }
        }

        It 'preserves expected missing destinations and treats missing, stale or future evidence as Unknown rather than healthy' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            $query = (Get-Panel $book 'resource-coverage').content.query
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
            (Get-Panel $book 'fleet-overview').content.query | Should -Match 'summarize Destinations=count\(\).*by StampId, Stamp, ResourceId'
            $book.items[0].content.json | Should -Match 'Application services: unassessed'
            $events = (Get-Panel $book 'resource-events').content.query
            $events | Should -Match 'Deployment ingestion marker only'
            $events | Should -Match 'union isfuzzy=true workspace\(".*"\)\.Event, workspace\(".*"\)\.Syslog'
            $events | Should -Match "column_ifexists\('EventLevelName',''\)"
            $events | Should -Match "column_ifexists\('SeverityLevel',''\)"
            $events | Should -Match 'take 200'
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

        It 'keeps inherited performance destinations independent of expected ingestion destinations and validates their scope' {
            $a = New-WorkbookAnswer
            $primary = $a.stamps[0].workspaceResourceIds[0]
            $performance = $primary -replace 'logs-a$', 'logs-a-perf'
            $a.stamps[0].workspaceResourceIds += $performance
            foreach ($workload in $a.stamps[0].workloads) { $workload.workspaceResourceIds = @($primary) }
            $a.stamps[0].workloads[1].performanceWorkspaceResourceIds = @($performance)
            $config = Read-WorkbookMembership (Write-WorkbookAnswer $a)
            $id = $a.stamps[0].workloads[1].resourceId.ToLowerInvariant()
            @($config.members | Where-Object ResourceId -eq $id)[0].WorkspaceId | Should -Be $primary.ToLowerInvariant()
            @($config.performanceMembers | Where-Object ResourceId -eq $id)[0].WorkspaceId | Should -Be $performance.ToLowerInvariant()
            $book = New-FleetWorkbook $config
            $ingestion = ((Get-Panel $book 'resource-coverage').content.query -split 'let Heartbeats =')[0]
            $ingestion | Should -Not -Match ([regex]::Escape($performance.ToLowerInvariant()))
            $a.stamps[0].workloads[1].performanceWorkspaceResourceIds = @($performance -replace 'logs-a-perf$', 'unselected')
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*outside*workspace scopes*'
            $a.stamps[0].workloads[1].performanceWorkspaceResourceIds = @($performance, ($performance -replace 'logs-a-perf$', 'LOGS-A-PERF'))
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*Duplicate workload destination*'
        }

        It 'parenthesizes every inline datatable union operand in fully expanded single and multi-workspace evidence queries' {
            foreach ($single in @($true, $false)) {
                $a = New-WorkbookAnswer
                if ($single) { $a.stamps = @($a.stamps[0]) }
                $config = Read-WorkbookMembership (Write-WorkbookAnswer $a)
                $book = New-FleetWorkbook $config
                $query = (Get-Panel $book 'resource-events').content.query
                foreach ($parameter in $book.items[1].content.parameters) {
                    $value = if ($parameter.name -eq 'TimeRange') { '>= ago(24h)' } else {
                        if ($parameter['multiSelect']) { ($parameter.value | ForEach-Object { "'$_'" }) -join ',' } else { $parameter.value }
                    }

                    $query = $query.Replace("{$($parameter.name)}", $value)
                }
                $query | Should -Not -Match '\{(Stamps|Resources|Workspaces|TimeRange|FocusStamp|FocusResource)\}'
                # union accepts named tables or parenthesized tabular expressions, not bare datatable.
                $query | Should -Not -Match ',\s*datatable\s*\('
                @([regex]::Matches($query, '\(datatable\(TimeGenerated:datetime, _ResourceId:string, Type:string\)\[\]\)')).Count |
                    Should -Be $config.workspaces.Count
                $legacy = $query.Replace('(datatable(TimeGenerated:datetime, _ResourceId:string, Type:string)[])',
                    'datatable(TimeGenerated:datetime, _ResourceId:string, Type:string)[]')
                $legacy | Should -Match ',\s*datatable\s*\('
            }
        }

        It 'preserves expected control-plane members and never substitutes successful provisioning for service health' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            foreach ($name in @('platform-version')) {
                $query = (Get-Panel $book $name).content.query
                $query | Should -Not -Match '__[A-Z_]+__'
                $query | Should -Match 'summarize Anchor=count\(\)'
                $query | Should -Match 'mv-expand Expected limit 2000'
                $query | Should -Match 'join kind=leftouter'
                $query | Should -Match 'Kind == "Stamp" or ResourceId in~ \(\{Resources\}\)'
                $query | Should -Match 'Status=iff\(ReportedFailure, "Failed", "Unknown"\)'
                $query | Should -Not -Match 'datatable|workspace\(|ServiceHealth="Good"'
            }
            $query = (Get-Panel $book 'health-tiles').content.query
            $expected = [regex]::Match($query, 'let ExpectedMembers = print Expected=dynamic\((.+)\)').Groups[1].Value | ConvertFrom-Json
            $expected.Count | Should -Be 5
            @($expected | Where-Object Kind -eq 'Stamp').Count | Should -Be 2
            @($expected | Where-Object Kind -eq 'Workload').Count | Should -Be 3
            $query | Should -Match 'dynamic\(\["Workloads","Assessed members"\]\)'
            $query | Should -Match 'StampRollups = AssessedRows'
            $query | Should -Match 'arg\(""\)\.Resources'
            $query | Should -Match 'Provisioning =~ "Succeeded" and Connectivity =~ "Connected"'
            $query | Should -Match 'Destinations > 0 and FreshDestinations == Destinations'
            $query | Should -Match 'and CpuComplete and MemoryComplete'
            @([regex]::Matches($query, 'join kind=leftouter hint.remote=left ControlState')).Count | Should -Be 2
            $query | Should -Not -Match 'ServiceHealth="Good"|"Healthy"|uptime'
            $coverage = (Get-Panel $book 'telemetry-tiles').content.query
            $coverage | Should -Match 'FreshDestinations == Destinations'
            $coverage | Should -Match 'Profile !in \("windowsApp","linuxApp"\)'
            $coverage | Should -Match 'Unknown=countif\(ServiceHealth !in \("Good","Failed"\)\)'
            $coverage | Should -Match 'base guests excluded'
        }

        It 'evaluates the emitted rollup precedence for failed, missing, warning, all-good and empty populations' {
            $expression = Get-WorkbookRollup
            $parts = $expression.Substring(5, $expression.Length - 6) -split ', '
            foreach ($fixture in @(
                @{Total=3;Failed=1;Unknown=2;Warning=0;Good=0;Expected='Failed'},
                @{Total=3;Failed=0;Unknown=1;Warning=1;Good=1;Expected='Unknown'},
                @{Total=3;Failed=0;Unknown=0;Warning=1;Good=2;Expected='Warning'},
                @{Total=3;Failed=0;Unknown=0;Warning=0;Good=3;Expected='Good'},
                @{Total=0;Failed=0;Unknown=0;Warning=0;Good=0;Expected='Unknown'},
                @{Total=3;Failed=0;Unknown=0;Warning=0;Good=2;Expected='Unknown'}
            )) {
                $actual = $parts[-1].Trim('"')
                for ($i=0; $i -lt $parts.Count-1; $i+=2) {
                    $condition = $parts[$i] -replace '\bor\b', '-or' -replace '==', '-eq' -replace '>', '-gt'
                    foreach ($key in @('Total','Failed','Unknown','Warning','Good')) {
                        $condition = $condition -replace "\b$key\b", [string]$fixture[$key]
                    }
                    if (& ([scriptblock]::Create($condition))) { $actual=$parts[$i+1].Trim('"'); break }
                }
                $actual | Should -Be $fixture.Expected
            }
        }

        It 'exports native tile drilldowns and uses exact resource identities in dependent details' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            (Get-Panel $book 'health-tiles').content.exportedParameters[0].parameterName | Should -Be FocusKind
            (Get-Panel $book 'stamp-tiles').content.exportedParameters[0].parameterName | Should -Be FocusStamp
            (Get-Panel $book 'status-details').content.exportedParameters[0].parameterName | Should -Be FocusResource
            (Get-Panel $book 'host-overview').content.exportedParameters.parameterName | Should -Contain VersionStamp
            foreach ($name in @('resource-events','resource-coverage')) {
                $query = (Get-Panel $book $name).content.query
                $query | Should -Match "StampId =~ '\{FocusStamp\}'"
                $query | Should -Match "ResourceId =~ '\{FocusResource\}'"
            }
            $options = (Get-Panel $book 'health-tiles').content.tileSettings.rightContent.formatOptions.thresholdsGrid
            @($options | Where-Object thresholdValue -eq 'Failed')[0].representation | Should -Be critical
            @($options | Where-Object operator -eq 'Default')[0].representation | Should -Be unknown
        }

        It 'uses compact schema-supported spacing and semantic colors alongside icons and readable status text' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            foreach ($name in @('health-tiles','stamp-tiles','telemetry-tiles','workload-cards')) {
                $item = Get-Panel $book $name
                $item.styleSettings.padding | Should -Be '4px'
                $item.content.visualization | Should -Be tiles
                $settings = $item.content.tileSettings
                $settings.showBorder | Should -BeTrue
                $settings.rightContent.formatOptions.thresholdsOptions | Should -Be icons
                $settings.secondaryContent.formatOptions.thresholdsOptions | Should -Be colors
                $rules = $settings.secondaryContent.formatOptions.thresholdsGrid
                ($rules.representation -join ',') | Should -Be 'green,red,yellow,gray'
                ($rules.text -join ',') | Should -Be 'Good,Failed,Warning,Unknown'
            }
            (Get-Panel $book 'version-tiles').customWidth | Should -Be '50'
            (Get-Panel $book 'host-overview').content.tileSettings.leftContent.columnMatch | Should -Be Value
            ($book | ConvertTo-Json -Depth 50) | Should -Not -Match '<style|font-family|background-color'
            ($book | ConvertTo-Json -Depth 50) | Should -Not -Match 'graphSettings|hivesMargin|"visualization":\s*"graph"'
        }

        It 'keeps verbose evidence selection-driven and renders explicit health fields for both resource kinds' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            $group = Get-Panel $book 'drilldown'
            $group.type | Should -Be 12
            $group.conditionalVisibility.parameterName | Should -Be ShowDetails
            $group.conditionalVisibility.value | Should -Be yes
            foreach ($name in @('health-tiles','stamp-tiles')) {
                (Get-Panel $book $name).content.exportedParameters.parameterName | Should -Contain ShowDetails
            }
            $query = (Get-Panel $book 'status-details').content.query
            $query | Should -Match 'project Stamp, StampId, Kind, ResourceId'
            $query | Should -Match 'ServiceHealth="Not checked"'
            $query | Should -Match 'ServiceHealth="Not applicable"'
            $query | Should -Match 'HealthReason="No recurring application check configured"'
            $query | Should -Match 'HealthReason="Infrastructure fault clearance not assessed"'
            $formats = (Get-Panel $book 'status-details').content.gridSettings.formatters
            @($formats | Where-Object columnMatch -eq ServiceHealth)[0].formatter | Should -Be 1
            @($formats | Where-Object columnMatch -eq HealthReason)[0].formatter | Should -Be 1
        }

        It 'uses native circular used-versus-available charts with no false zero or multi-stamp percent summation' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            foreach ($metric in @('cpu','memory','storage')) {
                $panel = Get-Panel $book "host-dial-$metric"
                $panel.content.visualization | Should -Be piechart
                $panel.customWidth | Should -Be '33'
                $panel.content.query | Should -Match "StampId =~ '\{VersionStamp\}'"
                $panel.content.query | Should -Match 'where (Cpu|Memory|Storage)Complete'
                $panel.content.query | Should -Match '100.0 - UsedPercent'
                $panel.content.query | Should -Match 'format_datetime\(SampleTime'
                $panel.content.query | Should -Match 'SampleCoverage'
                $panel.content.query | Should -Not -Match 'coalesce|fill|summarize.*Percent|gauge'
                $panel.content.noDataMessage | Should -Match '^Unknown'
            }
            $settings = (Get-Panel $book 'version-tiles').content.tileSettings
            $settings.secondaryContent.columnMatch | Should -Be UpdateReadiness
            @($settings.secondaryContent.formatOptions.thresholdsGrid | Where-Object thresholdValue -eq Failure)[0].representation | Should -Be red
            $settings.subtitleContent.columnMatch | Should -Be HealthCheckDate
            ($settings.secondaryContent | ConvertTo-Json -Depth 8) | Should -Not -Match 'green'
        }

        It 'validates configurable utilization policy and explicit individual-disk expectations without changing ingestion membership' {
            $a = New-WorkbookAnswer
            $a.metricPolicy = @{cpuUsedPercent=@{warning=70.5;critical=90};memoryUsedPercent=@{warning=80;critical=95};diskUsedPercent=@{warning=75;critical=90}}
            $a.stamps[0].workloads[0].requiredDiskInstances = @('C:','E:')
            $config = Read-WorkbookMembership (Write-WorkbookAnswer $a)
            $config.disks.InstanceName | Should -Contain 'c:'
            $config.members.Count | Should -Be 3
            $book = New-FleetWorkbook $config
            $query = (Get-Panel $book 'workload-metric-details').content.query
            $query | Should -Match 'Metric == "CPU", real\(70.5\)'
            $query | Should -Match 'RequiredDisks = datatable'
            $a.metricPolicy.cpuUsedPercent.warning = 90
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*warning must be lower*'
            $a.metricPolicy.cpuUsedPercent.warning = 70
            $a.stamps[0].workloads[0].requiredDiskInstances = @('_Total')
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*individual logical disks*'
            $a.stamps[0].workloads[0].requiredDiskInstances = @('C:','c:')
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*distinct individual*'
        }

        It 'seeds every selected workload card and directly opens exact selected-resource policy and state details' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            $card = Get-Panel $book 'workload-cards'
            $card.content.visualization | Should -Be tiles
            $card.content.query | Should -Match 'AssessedRows\s*\| where Kind == "Workload"'
            $card.content.query | Should -Match 'join kind=leftouter MetricRollup on ResourceId'
            $card.content.query | Should -Match 'svc ", ServiceHealth'
            $card.content.query | Should -Match 'Title=strcat\(Stamp, " / "'
            $card.content.query | Should -Not -Match "ResourceId =~ '\{FocusResource\}'"
            foreach ($binding in @(@('ResourceId','FocusResource'),@('StampId','FocusStamp'),@('Focus','FocusKind'),@('ShowDetails','ShowDetails'))) {
                @($card.content.exportedParameters | Where-Object { $_.fieldName -eq $binding[0] -and $_.parameterName -eq $binding[1] }).Count | Should -Be 1
            }
            $group = Get-Panel $book 'selected-workload'
            $group.conditionalVisibility.parameterName | Should -Be FocusResource
            $group.conditionalVisibility.comparison | Should -Be isNotEqualTo
            $group.conditionalVisibility.value | Should -Be '*'
            foreach ($name in @('workload-metric-details','workload-state-details')) {
                (Get-Panel $book $name).content.query | Should -Match "ResourceId =~ '\{FocusResource\}'"
            }
        }

        It 'assesses latest individual guest measurements, preserves missing disks, and never derives physical memory from commit percentage or available bytes alone' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            $q = (Get-Panel $book 'workload-metric-details').content.query
            $q | Should -Not -Match '__[A-Z_]+__|Committed Bytes|CounterValue=0'
            $q | Should -Match 'CounterName =~ "% Used Memory"'
            $q | Should -Match 'memorySizeMB'
            $q | Should -Match 'FreeSpacePercentage'
            $q | Should -Match 'vm.azm.ms/mountId'
            $q | Should -Match 'isfinite\(MemoryTotalMiB\) and MemoryTotalMiB > 0'
            $q | Should -Match 'isnull\(CounterValue\) or not\(isfinite\(CounterValue\)\)'
            $q | Should -Match 'LatestMetricTimes.*summarize TimeGenerated=max\(TimeGenerated\) by ResourceId, Metric, InstanceName'
            $q | Should -Match 'Variants=count_distinct'
            $q | Should -Match 'ExpectedMetricKeys\s*\| join kind=leftouter LatestMetricValues'
            $q | Should -Match 'Stale sample|Future sample|Conflicting same-time copies'
            $q | Should -Match 'DiskUsed=maxif\(CounterValue, Metric == "Disk"'
            $q | Should -Match 'WarningPercent=Warning, CriticalPercent=Critical'
            $q | Should -Not -Match 'avg\(|sum\(CounterValue\)|coalesce'
        }

        It 'evaluates the emitted metric rollup with failure then warning then incomplete precedence' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            $q = (Get-Panel $book 'workload-metric-details').content.query
            $expression = [regex]::Match($q, 'MetricStatus=(case\([^\r\n]+\)),' ).Groups[1].Value
            $expression | Should -Not -BeNullOrEmpty
            $parts = $expression.Substring(5,$expression.Length-6) -split ', '
            foreach ($case in @(
                @{FailedMetrics=1;WarningMetrics=1;UnknownMetrics=1;Categories=3;Expected='Failed'},
                @{FailedMetrics=0;WarningMetrics=1;UnknownMetrics=1;Categories=3;Expected='Warning'},
                @{FailedMetrics=0;WarningMetrics=0;UnknownMetrics=1;Categories=3;Expected='Unknown'},
                @{FailedMetrics=0;WarningMetrics=0;UnknownMetrics=0;Categories=2;Expected='Unknown'},
                @{FailedMetrics=0;WarningMetrics=0;UnknownMetrics=0;Categories=3;Expected='Good'}
            )) {
                $actual=$parts[-1].Trim('"')
                for($i=0;$i -lt $parts.Count-1;$i+=2) {
                    $condition=$parts[$i] -replace '\bor\b','-or' -replace '!=','-ne' -replace '>','-gt'
                    foreach($key in @('FailedMetrics','WarningMetrics','UnknownMetrics','Categories')){$condition=$condition -replace "\b$key\b",[string]$case[$key]}
                    if(& ([scriptblock]::Create($condition))){$actual=$parts[$i+1].Trim('"');break}
                }
                $actual | Should -Be $case.Expected
            }
        }

        It 'keeps guest Perf separate with expected counter destinations, source time and absent/stale/future coverage' {
            $config = Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer))
            $book = New-FleetWorkbook $config
            $query = (Get-Panel $book 'guest-performance').content.query
            $query | Should -Match 'join kind=leftouter Samples on WorkspaceId, ResourceId, Metric'
            $query | Should -Match 'dynamic\(\["CPU","Available memory","Disk free"\]\)'
            $query | Should -Match 'arg_max\(TimeGenerated, CounterValue, ObjectName, CounterName\).*Metric, InstanceName'
            $query | Should -Match 'LogicalDisk", "Logical Disk'
            $query | Should -Match 'Available MBytes", "Available MBytes Memory'
            $query | Should -Match 'Processor", "Processor Information'
            $query | Should -Match 'InstanceName in~ \("_Total", "total"\)'
            $query | Should -Match 'CounterName =~ "Available Bytes", CounterValue / 1048576.0'
            $query | Should -Match 'TimeGenerated < ago\(15m\)'
            $query | Should -Match 'Unknown: destination not selected'
            $query | Should -Match 'Unknown: no matching Perf sample'
            $query | Should -Match 'Unknown: future sample'
            $query | Should -Match 'isnull\(CounterValue\)'
            $query | Should -Not -Match 'coalesce|fill|Healthy|CounterValue=0'
            $query | Should -Not -Match ',\s*datatable\s*\('
            foreach ($workspace in $config.workspaces) {
                $query | Should -Match ([regex]::Escape("workspace(`"$workspace`").Perf"))
            }
            (Get-Panel $book 'guest-collection-contract').content.json | Should -Match 'off by default'
        }

        It 'queries solution version and stamp hardware without passing off guest versions or metrics as stamp values' {
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            $version = Get-Panel $book 'version-tiles'
            $version.content.queryType | Should -Be 12
            $request = $version.content.query | ConvertFrom-Json -AsHashtable
            $request.method | Should -Be GET
            $request.path | Should -Be '{VersionStamp}/updateSummaries/default?api-version=2024-01-01'
            $request.headers.Count | Should -Be 0
            $request.transformers[0].settings.tablePath | Should -Be '$'
            $request.transformers[0].settings.columns.path | Should -Contain '$.properties.currentVersion'
            $request.transformers[0].settings.columns.path | Should -Contain '$.properties.healthCheckDate'
            $request.transformers[0].settings.columns.path | Should -Contain '$.properties.lastChecked'
            ($version.content.tileSettings.secondaryContent | ConvertTo-Json -Depth 10) | Should -Not -Match 'success|green'
            @($book.items[1].content.parameters | Where-Object name -eq 'VersionStamp')[0].value |
                Should -Be (New-WorkbookAnswer).stamps[0].clusterResourceId.ToLowerInvariant()
            (Get-Panel $book 'stamp-tiles').content.exportedParameters.parameterName | Should -Contain VersionStamp
            $query = (Get-Panel $book 'platform-version').content.query
            $query | Should -Match 'properties.reportedProperties.nodes'
            $query | Should -Match 'MissingCores > 0'
            $query | Should -Match 'MissingMemory > 0'
            $query | Should -Not -Match 'updateSummaries|SolutionVersion|__SUMMARY_IDS__'
            $query | Should -Not -Match 'properties.agentVersion|properties.osVersion|properties.reportedProperties.clusterVersion'
            $metrics = @($book.items | Where-Object type -eq 10)
            $metrics.Count | Should -Be 0
            (Get-Panel $book 'host-overview').content.query | Should -Match 'SDDC-Management/Operational'
        }

        It 'isolates explicit host identities, same-named nodes and destinations from workload membership and filters' {
            $a = New-WorkbookAnswer
            Add-WorkbookHosts $a
            $config = Read-WorkbookMembership (Write-WorkbookAnswer $a)
            $config.hosts.Count | Should -Be 4
            $config.members.Count | Should -Be 3
            @($config.hosts.NodeName | Sort-Object -Unique).Count | Should -Be 2
            $book = New-FleetWorkbook $config
            foreach ($name in @('host-overview','host-nodes','host-volumes')) {
                $query = (Get-Panel $book $name).content.query
                $query | Should -Not -Match '__[A-Z_]+__|\{Resources\}|\{FocusResource\}|\.Perf'
                $query | Should -Match 'StampId in~ \(\{Stamps\}\)'
                $query | Should -Match "StampId =~ '\{FocusStamp\}'"
                $query | Should -Match 'join kind=inner Membership on WorkspaceId, ResourceId'
                $query | Should -Match 'PayloadStampId == StampId'
                foreach ($id in $config.hosts.ResourceId) { $query | Should -Match ([regex]::Escape($id)) }
                foreach ($id in $config.members.ResourceId) { $query | Should -Not -Match ([regex]::Escape($id)) }
            }
            $a.stamps[1].hosts[0].resourceId = $a.stamps[0].hosts[0].resourceId
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*ambiguous host*'
        }

        It 'rejects ambiguous host names, role overlap and unselected or duplicate destination scopes' {
            $a = New-WorkbookAnswer
            Add-WorkbookHosts $a
            $a.stamps[0].hosts[1].nodeName = 'NODE-1'
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*ambiguous host*'
            $a.stamps[0].hosts[1].nodeName = 'node-2'
            $a.stamps[0].hosts[1].resourceId = $a.stamps[0].workloads[0].resourceId
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*ambiguous host*'
            $a = New-WorkbookAnswer
            Add-WorkbookHosts $a
            $a.stamps[0].hosts[0].workspaceResourceIds = @($a.stamps[1].workspaceResourceIds[0])
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*outside*workspace scopes*'
            $a.stamps[0].hosts[0].workspaceResourceIds = @($a.stamps[0].workspaceResourceIds[0], ($a.stamps[0].workspaceResourceIds[0] -replace 'logs-a$', 'LOGS-A'))
            { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw '*Duplicate host workspace*'
        }

        It 'gates host totals on complete fresh identities and retains one authoritative cluster snapshot instead of summing routes' {
            $a = New-WorkbookAnswer
            Add-WorkbookHosts $a
            $query = (Get-Panel (New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer $a))) 'host-overview').content.query
            $query | Should -Match 'arg_max\(TimeGenerated, EventData, RenderedDescription, WorkspaceId, ResourceId\) by StampId, EventID'
            $query | Should -Match 'SnapshotNodes == ExpectedNodes'
            $query | Should -Match 'DuplicateNodes == 0 and UnexpectedNodes == 0'
            $query | Should -Match 'WeightedCpu / CpuWeight'
            $query | Should -Match 'isnotnull\(LogicalProcessors\)'
            $query | Should -Match 'floor\(LogicalProcessors, 1.0\) == LogicalProcessors'
            $query | Should -Match 'CpuNodes == ExpectedNodes'
            $query | Should -Match 'MemoryNodes == ExpectedNodes'
            $query | Should -Match 'by StampId, VolumeId'
            $query | Should -Match 'Occurrences == 1'
            $query | Should -Match 'ValidVolumes == ReportedVolumes'
            $query | Should -Match 'Unknown: future snapshot'
            $query | Should -Match 'Unknown: stale snapshot'
            $query | Should -Match 'MemoryUsedBytes <= MemoryTotalBytes'
            $query | Should -Match 'UsedBytes <= TotalBytes'
            $query | Should -Not -Match 'coalesce|fill|Healthy|EventID == 8496|ServiceHealth="Good"'
            $query | Should -Not -Match ',\s*datatable\s*\('
            $withoutHosts = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer (New-WorkbookAnswer)))
            (Get-Panel $withoutHosts 'host-overview').content.query | Should -Match '"EXAMPLE stamp A", 0'
        }

        It 'budgets host snapshot cadence independently from guest and service freshness' {
            $a = New-WorkbookAnswer
            Add-WorkbookHosts $a
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer $a))
            (Get-Panel $book 'host-nodes').content.query | Should -Match 'NodeSnapshotTime >= ago\(20m\)'
            (Get-Panel $book 'host-volumes').content.query | Should -Match 'VolumeSnapshotTime >= ago\(20m\)'
            (Get-Panel $book 'resource-coverage').content.query | Should -Match 'ago\(15m\)'
            $a.hostSnapshotFreshnessMinutes = 25
            $a.heartbeatFreshnessMinutes = 7
            $book = New-FleetWorkbook (Read-WorkbookMembership (Write-WorkbookAnswer $a))
            (Get-Panel $book 'host-nodes').content.query | Should -Match 'NodeSnapshotTime >= ago\(25m\)'
            (Get-Panel $book 'resource-coverage').content.query | Should -Match 'ago\(7m\)'
            (Get-Panel $book 'service-check-details').content.query | Should -Match 'ago\(12m\)'
            foreach ($invalid in 14, 61) {
                $a.hostSnapshotFreshnessMinutes = $invalid
                { Read-WorkbookMembership (Write-WorkbookAnswer $a) } | Should -Throw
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
