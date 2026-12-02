#requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Root = Split-Path $PSScriptRoot -Parent

function Read-WorkbookMembership {
    param([string]$AnswerFile)
    $path = (Resolve-Path -LiteralPath $AnswerFile).Path
    $text = Get-Content -LiteralPath $path -Raw
    if (!(Test-Json -Json $text -SchemaFile (Join-Path $script:Root 'answers\workbook.schema.json') -ErrorAction Stop)) {
        throw 'Workbook answers do not match the schema.'
    }
    $answer = $text | ConvertFrom-Json -AsHashtable
    $inputPaths = @($path)
    $members = @()
    $performanceMembers = @()
    $hosts = @()
    $hostIds = @{}
    $stampIds = @{}
    $machineIds = @{}
    $workspaceIds = @{}
    foreach ($stamp in $answer.stamps) {
        $stampId = $stamp.clusterResourceId.ToLowerInvariant()
        if ($stampIds.ContainsKey($stampId)) { throw 'Duplicate stamp ARM identity; combine its membership in one stamp entry.' }
        $stampIds[$stampId] = $true
        $workspaces = @($stamp.workspaceResourceIds | ForEach-Object { $_.ToLowerInvariant() })
        if (@($workspaces | Sort-Object -Unique).Count -ne $workspaces.Count) { throw 'Duplicate workspace ARM identity.' }
        foreach ($id in @($stampId) + $workspaces) {
            $subscription = ($id -split '/')[2]
            if ($subscription -notmatch '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$') { throw 'Invalid subscription GUID in ARM identity.' }
        }
        foreach ($workspace in $workspaces) { $workspaceIds[$workspace] = $true }
        $workloads = @()
        if ($stamp.ContainsKey('workloadAnswerFiles')) {
            Import-Module (Join-Path $script:Root 'scripts\WorkloadDeployment.psm1')
            foreach ($file in $stamp.workloadAnswerFiles) {
                $filePath = if ([IO.Path]::IsPathRooted($file)) { $file } else { Join-Path (Split-Path $path -Parent) $file }
                $inputPaths += (Resolve-Path -LiteralPath $filePath).Path
                $deployment = Read-WorkloadAnswers $filePath
                if ($deployment.stamp.clusterResourceId -ine $stampId) { throw 'Workload answer stamp identity does not match the Workbook stamp.' }
                if ($deployment.logAnalyticsWorkspaceId -notin $workspaces) { throw 'Workload answer workspace is absent from the selected stamp destinations.' }
                foreach ($workload in $deployment.workloads) {
                    $workloads += @{
                        resourceId = "/subscriptions/$($deployment.subscriptionId)/resourceGroups/$($deployment.resourceGroup)/providers/Microsoft.HybridCompute/machines/$($workload.name)"
                        profile = $workload.profile
                        workspaceResourceIds = @($deployment.logAnalyticsWorkspaceId.ToLowerInvariant())
                    }
                }
            }
        } else { $workloads = @($stamp.workloads) }
        if (!$workloads.Count) { throw 'Every stamp must declare at least one enabled workload.' }
        foreach ($workload in $workloads) {
            $id = $workload.resourceId.ToLowerInvariant()
            if (($id -split '/')[2] -notmatch '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$') { throw 'Invalid subscription GUID in machine ARM identity.' }
            if ($machineIds.ContainsKey($id) -or $hostIds.ContainsKey($id)) { throw 'Duplicate or ambiguous machine membership across stamps/host roles.' }
            $machineIds[$id] = $true
            $telemetryDestinations = @(if ($workload.ContainsKey('workspaceResourceIds')) {
                $workload.workspaceResourceIds | ForEach-Object { $_.ToLowerInvariant() }
            } else { $workspaces })
            foreach ($field in @('workspaceResourceIds', 'performanceWorkspaceResourceIds')) {
                $destinations = @(if ($workload.ContainsKey($field)) {
                    $workload[$field] | ForEach-Object { $_.ToLowerInvariant() }
                } else { $telemetryDestinations })
                if (@($destinations | Sort-Object -Unique).Count -ne $destinations.Count) { throw "Duplicate workload destination in $field." }
                foreach ($workspace in $destinations) {
                    if ($workspace -notin $workspaces) { throw 'Workload destination is outside the selected stamp workspace scopes.' }
                    $row = [ordered]@{
                        StampId = $stampId; Stamp = $stamp.label; ResourceId = $id
                        Profile = $workload.profile; WorkspaceId = $workspace
                    }
                    if ($field -eq 'performanceWorkspaceResourceIds') { $performanceMembers += $row } else { $members += $row }
                }
            }
        }
        $nodeNames = @{}
        foreach ($hostNode in $(if ($stamp.ContainsKey('hosts')) { $stamp.hosts } else { @() })) {
            $id = $hostNode.resourceId.ToLowerInvariant()
            $nodeName = $hostNode.nodeName.ToLowerInvariant()
            if (($id -split '/')[2] -notmatch '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$') { throw 'Invalid subscription GUID in host ARM identity.' }
            if ($hostIds.ContainsKey($id) -or $machineIds.ContainsKey($id) -or $nodeNames.ContainsKey($nodeName)) { throw 'Duplicate or ambiguous host identity/node name.' }
            $hostIds[$id] = $true
            $nodeNames[$nodeName] = $true
            $destinations = @($hostNode.workspaceResourceIds | ForEach-Object { $_.ToLowerInvariant() })
            if (@($destinations | Sort-Object -Unique).Count -ne $destinations.Count) { throw 'Duplicate host workspace destination.' }
            foreach ($workspace in $destinations) {
                if ($workspace -notin $workspaces) { throw 'Host destination is outside the selected stamp workspace scopes.' }
                $hosts += [ordered]@{ StampId=$stampId; Stamp=$stamp.label; ResourceId=$id; NodeName=$nodeName; WorkspaceId=$workspace }
            }
        }
    }
    if ($workspaceIds.Count -gt 10) { throw 'Workbook supports at most ten distinct workspace query scopes; split larger fleets into separate workbooks.' }
    if ($machineIds.Count -gt 500 -or $members.Count -gt 1000 -or $performanceMembers.Count -gt 1000) { throw 'Workbook membership exceeds the 500-machine/1000-destination-row bound.' }
    if ($hosts.Count -gt 1000) { throw 'Host membership exceeds the 1000-destination-row bound.' }
    @{ answer = $answer; members = $members; performanceMembers = $performanceMembers; hosts=$hosts; workspaces = @($workspaceIds.Keys | Sort-Object); inputPaths = $inputPaths }
}

function ConvertTo-KqlString([string]$Value) {
    # JSON string quoting is also valid for KQL string literals.
    ConvertTo-Json -InputObject $Value -Compress
}

function New-WorkbookMembershipQuery {
    param([array]$Members, [switch]$HostNodes)
    $identityField = if ($HostNodes) { 'NodeName' } else { 'Profile' }
    $rows = foreach ($member in $Members) {
        @('StampId', 'Stamp', 'ResourceId', $identityField, 'WorkspaceId') | ForEach-Object { ConvertTo-KqlString $member[$_] }
    }
    $filter = if ($HostNodes) { "| where '{FocusStamp}' == '*' or StampId =~ '{FocusStamp}'" } else { '| where ResourceId in~ ({Resources})' }
    "let Membership = datatable(StampId:string, Stamp:string, ResourceId:string, ${identityField}:string, WorkspaceId:string)[`n" +
        ($rows -join ",`n") + "`n]`n| where StampId in~ ({Stamps})`n$filter`n;"
}

function New-WorkbookChoice {
    param([string]$Name, [string]$Label, [array]$Choices)
    @{
        id = $Name; name = $Name; label = $Label; type = 2; isRequired = $true
        multiSelect = $true; quote = "'"; delimiter = ','
        value = @($Choices | ForEach-Object { $_.value })
        jsonData = ConvertTo-Json -InputObject $Choices -Depth 10 -Compress
        typeSettings = @{ additionalResourceOptions = @(); showDefault = $false }
    }
}

function New-WorkbookQuery {
    param([string]$Name, [string]$Title, [string]$Query, [string]$Workspace)
    @{
        type = 3; name = $Name
        content = @{
            version = 'KqlItem/1.0'; title = $Title; query = $Query; queryType = 0; size = 0
            resourceType = 'microsoft.operationalinsights/workspaces'
            crossComponentResources = @($Workspace)
            timeContextFromParameter = 'TimeRange'; visualization = 'table'
            noDataMessage = 'Unknown / no matching evidence. Check filters, permissions, table coverage and ingestion; no service health is inferred.'
            gridSettings = @{
                filter = $true; rowLimit = 1000
                formatters = @(@{ columnMatch = 'ResourceId'; formatter = 7; formatOptions = @{ linkTarget = 'ResourceOverview'; linkIsContextBlade = $true } })
            }
        }
    }
}

function New-WorkbookStatusFormat {
    param([string]$Field = 'Status', [switch]$Colors)
    @{
        columnMatch=$Field; formatter=18
        formatOptions=@{ thresholdsOptions=$(if ($Colors) { 'colors' } else { 'icons' }); thresholdsGrid=@(
            @{operator='==';thresholdValue='Good';representation=$(if ($Colors) {'green'} else {'success'});text='Good'},
            @{operator='==';thresholdValue='Failed';representation=$(if ($Colors) {'red'} else {'critical'});text='Failed'},
            @{operator='==';thresholdValue='Warning';representation=$(if ($Colors) {'yellow'} else {'warning'});text='Warning'},
            @{operator='Default';thresholdValue=$null;representation=$(if ($Colors) {'gray'} else {'unknown'});text='Unknown'}
        )}
    }
}

function Set-WorkbookTiles {
    param([hashtable]$Item, [string]$Field, [string]$Parameter)
    $Item.content.visualization = 'tiles'
    $Item.content.tileSettings = @{
        titleContent = @{ columnMatch='Title'; formatter=1 }
        subtitleContent = @{ columnMatch='Subtitle'; formatter=1 }
        leftContent = @{ columnMatch='Total'; formatter=12 }
        rightContent = New-WorkbookStatusFormat
        secondaryContent = New-WorkbookStatusFormat -Colors
        showBorder=$true; size='auto'
    }
    $Item.content.exportedParameters = @(@{fieldName=$Field;parameterName=$Parameter;parameterType=2;defaultValue='*'})
    $Item
}

function Set-WorkbookStatusPanel {
    param([hashtable]$Item, [string]$Field='Status', [string]$Id='Title')
    $rules = (New-WorkbookStatusFormat -Field $Field -Colors).formatOptions.thresholdsGrid
    $Item.content.visualization = 'graph'
    $Item.content.Remove('tileSettings')
    $Item.content.graphSettings = @{
        type=2; nodeIdField=$Id; graphOrientation=3; showOrientationToggles=$false
        nodeSize=$null; staticNodeSize=140; hivesMargin=8
        topContent=@{columnMatch='Title';formatter=1}
        centerContent=@{columnMatch='Display';formatter=1}
        bottomContent=New-WorkbookStatusFormat -Field $Field
        colorSettings=@{nodeColorField=$Field;type=3;thresholdsGrid=$rules}
    }
    $Item
}

function New-WorkbookResourceQuery {
    param([string]$Name, [string]$Title, [string]$Query, [array]$Subscriptions)
    $item = New-WorkbookQuery $Name $Title $Query ''
    $item.content.queryType = 1
    $item.content.resourceType = 'microsoft.resourcegraph/resources'
    $item.content.crossComponentResources = $Subscriptions
    $item.content.Remove('timeContextFromParameter')
    $item
}

function Get-WorkbookRollup {
    # Unknown outranks warning; empty or unrecognized evidence must never produce green.
    'case(Failed > 0, "Failed", Unknown > 0 or Total == 0, "Unknown", Warning > 0, "Warning", Good == Total, "Good", "Unknown")'
}

function New-FleetWorkbook {
    param([hashtable]$Configuration)
    $members = $Configuration.members
    $workspaces = $Configuration.workspaces
    $answer = $Configuration.answer
    $expected = @()
    foreach ($stamp in $answer.stamps) {
        $expected += [ordered]@{ StampId=$stamp.clusterResourceId.ToLowerInvariant(); Stamp=$stamp.label
            ResourceId=$stamp.clusterResourceId.ToLowerInvariant(); Profile='Azure Local'; Kind='Stamp' }
    }
    foreach ($member in @($members | Sort-Object { $_['ResourceId'] } -Unique)) {
        $expected += [ordered]@{ StampId=$member.StampId; Stamp=$member.Stamp; ResourceId=$member.ResourceId; Profile=$member.Profile; Kind='Workload' }
    }
    $subscriptions = @($expected.ResourceId | ForEach-Object { "/subscriptions/$(($_ -split '/')[2])" } | Sort-Object -Unique)
    $controlPlane = (Get-Content (Join-Path $script:Root 'workbooks\queries\control-plane.kql') -Raw).
        Replace('__ALL_IDS__', (($expected.ResourceId | ForEach-Object { ConvertTo-KqlString $_ }) -join ',')).
        Replace('__EXPECTED__', (ConvertTo-Json -InputObject $expected -Depth 10 -Compress))
    $rollup = Get-WorkbookRollup
    $rollupCounts = 'Total=count(), Failed=countif(Status == "Failed"), Good=countif(Status == "Good"), Warning=countif(Status == "Warning"), Unknown=countif(Status !in ("Good","Failed","Warning"))'
    $capacity = (Get-Content (Join-Path $script:Root 'workbooks\queries\platform-version.kql') -Raw).
        Replace('__CONTROL_PLANE__', $controlPlane.Replace('__RESULT__', ''))
    $versionQuery = @{
        version='ARMEndpoint/1.0'; method='GET'; path='{VersionStamp}/updateSummaries/default?api-version=2024-01-01'
        data=$null; headers=@(); urlParams=@(); batchDisabled=$false
        transformers=@(@{type='jsonpath';settings=@{tablePath='$';columns=@(
            @{path='$.properties.currentVersion';columnid='PlatformVersion'},
            @{path='$.properties.lastChecked';columnid='VersionLastChecked'},
            @{path='$.properties.lastUpdated';columnid='VersionLastUpdated'},
            @{path='$.properties.healthState';columnid='UpdateReadiness'},
            @{path='$.properties.healthCheckDate';columnid='HealthCheckDate'},
            @{path='$.id';columnid='SourceResourceId'}
        )}})
    } | ConvertTo-Json -Depth 15 -Compress
    $versionTiles = New-WorkbookResourceQuery 'version-tiles' 'Solution version / update readiness - {VersionStamp:label}' $versionQuery $subscriptions
    $versionTiles.content.queryType = 12
    $versionTiles.content.resourceType = 'microsoft.resources/subscriptions'
    $versionTiles.content.visualization = 'tiles'
    $versionTiles.content.tileSettings = @{
        titleContent=@{columnMatch='UpdateReadiness';formatter=1}
        leftContent=@{columnMatch='PlatformVersion';formatter=1}
        subtitleContent=@{columnMatch='VersionLastChecked';formatter=1}
        rightContent=@{columnMatch='UpdateReadiness';formatter=18;formatOptions=@{thresholdsOptions='icons';thresholdsGrid=@(
            @{operator='==';thresholdValue='Failure';representation='critical';text='Reported update readiness: Failure'},
            @{operator='Default';thresholdValue=$null;representation='unknown';text='Inspect update health-check timestamp'}
        )}}
        showBorder=$true;size='auto'
    }
    $versionTiles.content.noDataMessage = 'Unknown: no update summary returned. Check the selected stamp, source timestamps and resource access. No version or health is inferred.'
    $membership = New-WorkbookMembershipQuery $members
    $heartbeatSources = foreach ($workspace in $workspaces) {
        $literal = ConvertTo-KqlString $workspace
        "(workspace($literal).Heartbeat | where TimeGenerated {TimeRange} | project WorkspaceId=$literal, ResourceId=tolower(_ResourceId), TimeGenerated)"
    }
    $logSources = foreach ($workspace in $workspaces) {
        $literal = ConvertTo-KqlString $workspace
        @'
(union isfuzzy=true workspace(__WORKSPACE__).Event, workspace(__WORKSPACE__).Syslog,
    (datatable(TimeGenerated:datetime, _ResourceId:string, Type:string)[])
| where TimeGenerated {TimeRange}
| extend Severity=iff(Type == 'Event', tostring(column_ifexists('EventLevelName','')), tostring(column_ifexists('SeverityLevel','')))
| where (Type == 'Event' and Severity in~ ('Warning','Error','Critical'))
    or (Type == 'Syslog' and Severity in~ ('warning','err','error','crit','critical','alert','emerg','emergency'))
| project WorkspaceId=__WORKSPACE__, ResourceId=tolower(_ResourceId), TimeGenerated, LogTable=Type, Severity,
    Message=iff(Type == 'Event', tostring(column_ifexists('RenderedDescription','')), tostring(column_ifexists('SyslogMessage',''))))
'@.Replace('__WORKSPACE__', $literal)
    }
    $freshness = if ($answer.ContainsKey('heartbeatFreshnessMinutes')) { $answer.heartbeatFreshnessMinutes } else { 15 }
    $heartbeat = (Get-Content (Join-Path $script:Root 'workbooks\queries\heartbeat.kql') -Raw).
        Replace('__MEMBERSHIP__', $membership).
        Replace('__HEARTBEAT_SOURCES__', ('union ' + ($heartbeatSources -join ",`n"))).
        Replace('__FRESHNESS__', [string]$freshness)
    $events = (Get-Content (Join-Path $script:Root 'workbooks\queries\events.kql') -Raw).
        Replace('__MEMBERSHIP__', $membership).
        Replace('__LOG_SOURCES__', ('union ' + ($logSources -join ",`n")))
    $perfSources = foreach ($workspace in $workspaces) {
        $literal = ConvertTo-KqlString $workspace
        @'
(union isfuzzy=true workspace(__WORKSPACE__).Perf,
    (datatable(TimeGenerated:datetime, _ResourceId:string, ObjectName:string, CounterName:string, InstanceName:string, CounterValue:real)[])
| project WorkspaceId=__WORKSPACE__, ResourceId=tolower(_ResourceId), TimeGenerated, ObjectName, CounterName, InstanceName, CounterValue)
'@.Replace('__WORKSPACE__', $literal)
    }
    $performance = (Get-Content (Join-Path $script:Root 'workbooks\queries\guest-performance.kql') -Raw).
        Replace('__MEMBERSHIP__', (New-WorkbookMembershipQuery $Configuration.performanceMembers)).
        Replace('__PERF_SOURCES__', ('union ' + ($perfSources -join ",`n"))).
        Replace('__FRESHNESS__', [string]$freshness)
    $hostStampRows = foreach ($stamp in $answer.stamps) {
        $id = $stamp.clusterResourceId.ToLowerInvariant()
        $count = @($Configuration.hosts | Where-Object { $_.StampId -eq $id } | ForEach-Object { $_.ResourceId } | Sort-Object -Unique).Count
        "$(ConvertTo-KqlString $id), $(ConvertTo-KqlString $stamp.label), $count"
    }
    $hostStamps = "let HostStamps = datatable(StampId:string, Stamp:string, ExpectedNodes:long)[`n" +
        ($hostStampRows -join ",`n") + "`n]`n| where StampId in~ ({Stamps})`n| where '{FocusStamp}' == '*' or StampId =~ '{FocusStamp}';"
    $hostSources = foreach ($workspace in $workspaces) {
        $literal = ConvertTo-KqlString $workspace
        @'
(union isfuzzy=true workspace(__WORKSPACE__).Event,
    (datatable(TimeGenerated:datetime, _ResourceId:string, EventLog:string, EventID:int, EventData:string, RenderedDescription:string)[])
| where TimeGenerated {TimeRange} and TimeGenerated >= ago(1d)
| project WorkspaceId=__WORKSPACE__, ResourceId=tolower(_ResourceId), TimeGenerated, EventLog, EventID, EventData, RenderedDescription)
'@.Replace('__WORKSPACE__', $literal)
    }
    $hostSnapshots = (Get-Content (Join-Path $script:Root 'workbooks\queries\host-snapshots.kql') -Raw).
        Replace('__HOST_MEMBERSHIP__', (New-WorkbookMembershipQuery $Configuration.hosts -HostNodes)).
        Replace('__HOST_STAMPS__', $hostStamps).
        Replace('__HOST_EVENT_SOURCES__', ('union ' + ($hostSources -join ",`n"))).
        Replace('__FRESHNESS__', [string]$freshness)
    $hostOverviewResult = @'
HostSummary
| mv-expand Metric=dynamic(["CPU","Memory","Storage"]) to typeof(string)
| extend Title=strcat(Stamp, " - ", Metric, " sample"),
    Complete=case(Metric == "CPU", CpuComplete, Metric == "Memory", MemoryComplete, StorageComplete),
    SampleTime=iff(Metric == "Storage", VolumeSnapshotTime, NodeSnapshotTime),
    WorkspaceId=iff(Metric == "Storage", VolumeWorkspaceId, NodeWorkspaceId),
    ReporterId=iff(Metric == "Storage", VolumeReporterId, NodeReporterId)
| extend Value=case(not(Complete) or isnull(Complete), "Unknown",
        Metric == "CPU", strcat(round(HostCpuPercent, 2), "%"),
        Metric == "Memory", strcat(round(MemoryUsedGiB, 2), " / ", round(MemoryTotalGiB, 2), " GiB used"),
        strcat(round(VolumeUsedTiB, 3), " / ", round(VolumeTotalTiB, 3), " TiB used")),
    CoverageStatus=iff(Complete, "Observed", "Unknown"),
    Coverage=case(Metric == "CPU", strcat(CpuNodes, " / ", ExpectedNodes, " nodes; logical-CPU weighted"),
        Metric == "Memory", strcat(MemoryNodes, " / ", ExpectedNodes, " nodes; physical memory"),
        strcat(ReportedVolumes, " reported logical volumes; not pool footprint"))
| extend Subtitle=strcat(Coverage, "; snapshot ", SampleTime, "; data coverage, not health")
| project Stamp, StampId, Metric, Title, Value, CoverageStatus, Subtitle, SampleTime, WorkspaceId, ReporterId,
    ExpectedNodes, CpuNodes, MemoryNodes, ReportedVolumes, HostCpuPercent, MemoryUsedGiB, MemoryTotalGiB, VolumeUsedTiB, VolumeTotalTiB
| order by Stamp asc, Metric asc
'@
    $hostOverview = Set-WorkbookTiles (New-WorkbookQuery 'host-overview' 'Stamp CPU / memory / logical storage - latest SDDC snapshots, not health' ($hostSnapshots.Replace('__RESULT__', $hostOverviewResult)) $workspaces[0]) 'StampId' 'FocusStamp'
    $hostOverview.content.exportedParameters += @{fieldName='StampId';parameterName='VersionStamp';parameterType=2}
    $hostOverview.content.tileSettings.leftContent = @{columnMatch='Value';formatter=1}
    $hostOverview.content.tileSettings.Remove('secondaryContent')
    $hostOverview.content.tileSettings.rightContent = @{
        columnMatch='CoverageStatus';formatter=18;formatOptions=@{thresholdsOptions='icons';thresholdsGrid=@(
            @{operator='==';thresholdValue='Observed';representation='success';text='Fresh data (not health)'},
            @{operator='Default';thresholdValue=$null;representation='unknown';text='Unknown / incomplete data'}
        )}
    }
    $operational = (Get-Content (Join-Path $script:Root 'workbooks\queries\operational-state.kql') -Raw).
        Replace('__HEARTBEAT__', $heartbeat.Replace('__RESULT__', '')).
        Replace('__HOST_SNAPSHOTS__', ($hostSnapshots.Replace('__RESULT__', '') -replace '\bMembership\b', 'HostMembership')).
        Replace('__ALL_IDS__', (($expected.ResourceId | ForEach-Object { ConvertTo-KqlString $_ }) -join ',')).
        Replace('__EXPECTED__', (ConvertTo-Json -InputObject $expected -Depth 10 -Compress))
    $operationalParents = @"
let StampRollups = OperationalRows | summarize $rollupCounts by StampId | extend Status=$rollup, Kind="Stamp";
let SummaryMembers = union
    (OperationalRows | where Kind == "Workload" | extend Titles=dynamic(["Workloads","Operations"])),
    (StampRollups | extend Titles=dynamic(["Stamps"])),
    (OperationalRows | where Kind == "Stamp" | extend Titles=dynamic(["Operations"]));
SummaryMembers
| mv-expand Title=Titles to typeof(string)
| summarize $rollupCounts by Title
| extend Status=$rollup, Display=strcat(Good, " / ", Total), ShowDetails="yes",
    Focus=iff(Title == "Workloads", "Workload", "*"),
    Subtitle=strcat(Good, "/", Total, " operational; ", Failed, " reported failures; ", Unknown, " unknown")
| extend DisplayOrder=case(Title == "Workloads", 0, Title == "Stamps", 1, 2)
| order by DisplayOrder asc
"@
    $parents = Set-WorkbookStatusPanel (Set-WorkbookTiles (New-WorkbookQuery 'health-tiles' 'Operations - connected and reporting, not service health' ($operational.Replace('__RESULT__', $operationalParents)) $workspaces[0]) 'Focus' 'FocusKind')
    $operationalStamps = @"
OperationalRows
| summarize $rollupCounts, SampleTime=min(SampleTime) by StampId, Stamp
| extend Status=$rollup, Title=Stamp, Display=strcat(Good, " / ", Total), ShowDetails="yes", Focus="*",
    Subtitle=strcat(Good, "/", Total, " operational members; ", Failed, " reported failures; ", Unknown, " unknown")
"@
    $stampTiles = Set-WorkbookStatusPanel (Set-WorkbookTiles (New-WorkbookQuery 'stamp-tiles' 'Stamp operations - stamp plus selected workloads' ($operational.Replace('__RESULT__', $operationalStamps)) $workspaces[0]) 'StampId' 'FocusStamp') -Id 'StampId'
    $stampTiles.content.exportedParameters += @{fieldName='StampId';parameterName='VersionStamp';parameterType=2}
    $stampTiles.content.exportedParameters += @(
        @{fieldName='Focus';parameterName='FocusKind';parameterType=2},
        @{fieldName='Focus';parameterName='FocusResource';parameterType=2}
    )
    $statusDetail = New-WorkbookQuery 'status-details' 'Members - operations and health coverage' ($operational.Replace('__RESULT__', @'
OperationalRows
| where '{FocusKind}' == '*' or Kind == '{FocusKind}'
| extend EvidenceResource=iff(Kind == "Workload", ResourceId, "*")
| project Stamp, StampId, Kind, ResourceId, EvidenceResource, Profile, Status, OperationalReason, ServiceHealth, HealthReason,
    Provisioning, Connectivity, ClusterConnectivity, SampleTime, ReportedAt, LastSync, QueryAsOf, Source
| order by Stamp asc, Kind asc, ResourceId asc
'@)) $workspaces[0]
    $statusDetail.content.exportedParameters = @(@{fieldName='EvidenceResource';parameterName='FocusResource';parameterType=2;defaultValue='*'})
    $statusDetail.content.gridSettings.formatters += @(
        @{columnMatch='EvidenceResource';formatter=5},
        (New-WorkbookStatusFormat),
        @{columnMatch='ServiceHealth';formatter=1},
        @{columnMatch='HealthReason';formatter=1}
    )
    foreach ($item in @($parents, $stampTiles)) {
        $item.content.exportedParameters += @{fieldName='ShowDetails';parameterName='ShowDetails';parameterType=2}
    }
    $stampTiles.customWidth='50'
    $versionTiles = Set-WorkbookStatusPanel $versionTiles -Field 'UpdateReadiness' -Id 'SourceResourceId'
    $versionTiles.content.graphSettings.topContent = @{columnMatch='PlatformVersion';formatter=1}
    $versionTiles.content.graphSettings.centerContent = @{columnMatch='UpdateReadiness';formatter=1}
    $versionTiles.content.graphSettings.bottomContent = @{columnMatch='HealthCheckDate';formatter=1}
    $versionTiles.content.graphSettings.colorSettings.thresholdsGrid = @(
        @{operator='==';thresholdValue='Failure';representation='red'},
        @{operator='==';thresholdValue='Warning';representation='yellow'},
        @{operator='Default';thresholdValue=$null;representation='gray'}
    )
    $versionTiles.content.graphSettings.leftContent = @{columnMatch='UpdateReadiness';formatter=18;formatOptions=@{thresholdsOptions='icons';thresholdsGrid=@(
        @{operator='==';thresholdValue='Failure';representation='critical';text='Reported readiness failure (not outage)'},
        @{operator='Default';thresholdValue=$null;representation='unknown';text='Readiness snapshot, not service health'}
    )}}
    $hostDials = foreach ($metric in @('CPU','Memory','Storage')) {
        $percent = switch ($metric) {
            CPU { 'HostCpuPercent' }
            Memory { '100.0 * MemoryUsedGiB / MemoryTotalGiB' }
            Storage { '100.0 * VolumeUsedTiB / VolumeTotalTiB' }
        }
        $complete = switch ($metric) { CPU {'CpuComplete'} Memory {'MemoryComplete'} Storage {'StorageComplete'} }
        $sampleTime = if ($metric -eq 'Storage') { 'VolumeSnapshotTime' } else { 'NodeSnapshotTime' }
        $coverage = if ($metric -eq 'Storage') { 'strcat(ReportedVolumes, " volumes")' } else { 'strcat(ExpectedNodes, "/", ExpectedNodes, " nodes")' }
        $dialResult = @"
HostSummary
| where StampId =~ '{VersionStamp}'
| where $complete
| extend UsedPercent=$percent, SampleTime=$sampleTime, SampleCoverage=$coverage
| where isfinite(UsedPercent) and UsedPercent between (0.0 .. 100.0)
| mv-expand Segment=dynamic(["Used","Available"]) to typeof(string)
| extend Percent=iff(Segment == "Used", UsedPercent, 100.0 - UsedPercent)
| project Segment=strcat(Segment, ": ", round(Percent, 1), "% | ", format_datetime(SampleTime, "MM-dd HH:mm"), "Z | ", SampleCoverage), Percent
"@
        $dial = New-WorkbookQuery "host-dial-$($metric.ToLowerInvariant())" "$metric % - {VersionStamp:label}" ($hostSnapshots.Replace('__RESULT__', $dialResult)) $workspaces[0]
        $dial.customWidth='33'
        $dial.content.visualization='piechart'
        $dial.content.chartSettings=@{xAxis='Segment';yAxis=@('Percent');showLegend=$true;showMetrics=$true}
        $dial.content.noDataMessage='Unknown - no fresh complete selected-stamp sample. Open details for the missing node, destination or timestamp.'
        $dial
    }
    $hostNodesResult = @'
NodeCoverage
| project Stamp, StampId, ResourceId, NodeName, CpuPercent, LogicalProcessors,
    MemoryUsedGiB=iff(MemoryValid, round(MemoryUsedBytes / 1073741824.0, 2), real(null)),
    MemoryTotalGiB=iff(MemoryValid, round(MemoryTotalBytes / 1073741824.0, 2), real(null)),
    MemoryAvailableGiB=iff(MemoryValid, round((MemoryTotalBytes - MemoryUsedBytes) / 1073741824.0, 2), real(null)),
    MemoryUsedBytes, MemoryTotalBytes,
    CpuCoverage, MemoryCoverage, ExpectedNodes, SnapshotNodes, NodeSnapshotTime, NodeSampleAge, NodeEventTime, NodeWorkspaceId, NodeReporterId
| order by Stamp asc, NodeName asc
'@
    $hostVolumesResult = @'
HostStamps
| join kind=leftouter VolumeSnapshots on StampId
| join kind=leftouter VolumeCoverage on StampId
| project Stamp, StampId, VolumeId, VolumeName, FileSystem,
    TotalGiB=iff(VolumeValid, round(TotalBytes / 1073741824.0, 3), real(null)),
    UsedGiB=iff(VolumeValid, round(UsedBytes / 1073741824.0, 3), real(null)),
    AvailableGiB=iff(VolumeValid, round((TotalBytes - UsedBytes) / 1073741824.0, 3), real(null)),
    TotalBytes, UsedBytes,
    StorageCoverage=iff(isempty(StorageCoverage), "Unknown: no valid volume snapshot", StorageCoverage),
    VolumeSnapshotTime, VolumeSampleAge, VolumeEventTime, VolumeWorkspaceId, VolumeReporterId
| order by Stamp asc, VolumeId asc
'@
    $summary = @'
Coverage
| summarize Destinations=count(), FreshDestinations=countif(Fresh) by StampId, Stamp, ResourceId
| summarize DeclaredWorkloads=count(), FreshAtAllExpectedDestinations=countif(Destinations == FreshDestinations),
    UnknownTelemetry=countif(Destinations != FreshDestinations) by StampId, Stamp
| extend ServiceHealth="Unavailable: no recurring synthetic checks"
| order by Stamp asc, StampId asc
'@
    $detail = @'
Coverage
| where '{FocusStamp}' == '*' or StampId =~ '{FocusStamp}'
| where '{FocusResource}' == '*' or ResourceId =~ '{FocusResource}'
| project Stamp, StampId, ResourceId, Profile, WorkspaceId, LastHeartbeat, Telemetry, ServiceHealth
| order by Stamp asc, ResourceId asc, WorkspaceId asc
'@
    $stampChoices = @($members | Sort-Object { $_['StampId'] } -Unique | ForEach-Object { [ordered]@{ value=$_.StampId; label=$_.Stamp; selected=$true } })
    $resourceChoices = @($members | Sort-Object { $_['ResourceId'] } -Unique | ForEach-Object { [ordered]@{ value=$_.ResourceId; label="$(($_.ResourceId -split '/')[-1]) [$($_.Profile)]"; selected=$true; group=$_.Stamp } })
    $workspaceChoices = @($workspaces | ForEach-Object { [ordered]@{ value=$_; label="$(($_ -split '/')[-1]) [$(($_ -split '/')[4])]"; selected=$true } })
    $allChoice = @{value='*';label='All (clear tile drilldown)';selected=$true}
    $focusParameters = foreach ($spec in @(
        @{name='FocusKind';label='Member type';choices=@(@{value='Stamp';label='Stamps'},@{value='Workload';label='Workloads'})},
        @{name='FocusStamp';label='Stamp drilldown';choices=$stampChoices},
        @{name='FocusResource';label='Resource evidence';choices=$resourceChoices}
    )) {
        @{id=$spec.name;name=$spec.name;label=$spec.label;type=2;isRequired=$true;isGlobal=$true
            value='*';jsonData=(ConvertTo-Json -InputObject (@($allChoice) + @($spec.choices | ForEach-Object { @{value=$_.value;label=$_.label} })) -Depth 10 -Compress)}
    }
    $parameters = @(
        @{ id='TimeRange'; name='TimeRange'; label='Evidence window'; type=4; isRequired=$true
            value=@{durationMs=86400000}; typeSettings=@{selectableValues=@(@{durationMs=3600000},@{durationMs=86400000},@{durationMs=604800000});allowCustom=$true} },
        (New-WorkbookChoice Stamps 'Stamps' $stampChoices),
        (New-WorkbookChoice Workspaces 'Workspaces' $workspaceChoices),
        (New-WorkbookChoice Resources 'Workloads' $resourceChoices)
    ) + @($focusParameters) + @(
        @{id='ShowDetails';name='ShowDetails';label='View';type=2;isRequired=$true;isGlobal=$true;value='no'
            jsonData='[{"value":"no","label":"Instrument panel"},{"value":"yes","label":"Instrument panel + drilldown"}]'},
        @{id='VersionStamp';name='VersionStamp';label='Stamp instruments'
            type=2;isRequired=$true;isGlobal=$true;value=$answer.stamps[0].clusterResourceId.ToLowerInvariant()
            jsonData=(ConvertTo-Json -InputObject @($answer.stamps | ForEach-Object {
                @{value=$_.clusterResourceId.ToLowerInvariant();label=$_.label}
            }) -Depth 10 -Compress)}
    )
    $telemetryTileResult = @'
Coverage
| where '{FocusStamp}' == '*' or StampId =~ '{FocusStamp}'
| summarize Destinations=count(), FreshDestinations=countif(Fresh) by StampId, Stamp, ResourceId
| summarize Total=count(), FreshAgents=countif(Destinations == FreshDestinations)
| extend Status="Unknown", Display=strcat("0 / ", Total), Title="Service checks", Focus="*",
    Subtitle=strcat(FreshAgents, "/", Total, " agents reporting; recurring service checks not configured")
'@
    $telemetryTiles = Set-WorkbookStatusPanel (Set-WorkbookTiles (New-WorkbookQuery 'telemetry-tiles' 'Service checks not configured; agent ingestion is separate' ($heartbeat.Replace('__RESULT__', $telemetryTileResult)) $workspaces[0]) 'Focus' 'FocusKind')
    $telemetryTiles.customWidth = '50'
    $versionTiles.customWidth = '50'
    $events = $events.Replace('| take 200', @'
| where '{FocusStamp}' == '*' or StampId =~ '{FocusStamp}'
| where '{FocusResource}' == '*' or ResourceId =~ '{FocusResource}'
| take 200
'@)
    $book = @{
        version = 'Notebook/1.0'; isLocked = $false
        '$schema' = 'https://github.com/microsoft/Application-Insights-Workbooks/blob/master/schema/workbook.json'
        fallbackResourceIds = @($workspaces[0])
        items = @(
            @{type=1;name='coverage-warning';content=@{json=@"
## Azure Local instruments
**Operations** = connected + reporting within $freshness min. **Service checks: not configured** (deployment-only). Select a status panel for details.
"@}},
            @{type=9;name='fleet-filters';content=@{version='KqlParameterItem/1.0';style='pills';parameters=$parameters}},
            $parents,
            $stampTiles,
            $versionTiles,
            $telemetryTiles,
            @{type=1;name='dashboard-contract';content=@{json=@'
**Good / Failed / Warning / Unknown.** Operations are not service health. Readiness is an aged snapshot, not an outage.

### Stamp utilization - {VersionStamp:label}
'@}},
            $hostDials[0],
            $hostDials[1],
            $hostDials[2],
            @{type=12;name='drilldown';conditionalVisibility=@{parameterName='ShowDetails';comparison='isEqualTo';value='yes'}
                content=@{version='NotebookGroup/1.0';groupType='editable';loadType='lazy';title='Selected member evidence';items=@(
            $statusDetail,
            (New-WorkbookResourceQuery 'platform-version' 'Reported stamp hardware capacity (inventory, not utilization)' $capacity $subscriptions),
            @{type=1;name='platform-metrics-contract';content=@{json=@'
### Stamp performance
**Existing Azure Local Insights SDDC snapshots, not workload guest counters.** Requires explicit expected host identities/names and existing Event 3000/3002 destinations. Stamp selection, stamp-tile drilldown, selected workspaces and time window apply; workload-resource filters do not hide expected hosts. Latest selected snapshot within 24h; the Heartbeat freshness setting also bounds snapshot age. Missing/invalid/stale/future data stays Unknown.

**CPU:** SDDC-reported node utilization, weighted by reported logical processors, only with every expected node present exactly once. **Memory:** physical bytes summed across every expected node, shown as GiB used/total. **Storage:** latest single cluster snapshot, each stable volume ID once, shown as TiB used/total; logical volumes, not physical pool capacity or replicated footprint. Duplicate/invalid volume entries invalidate the total. Source workspace, reporting node and timestamps are in the data views. These are latest samples, not time-window averages. Green here means fresh complete sample coverage, never healthy services; historical Health events do not prove current fault clearance.

**Version tile:** direct read of the selected stamp's update summary, independent of ARG indexing and the time window. The displayed timestamp is the version's **last checked**, not query time. **Update readiness is not overall stamp or workload health**; check its health-check timestamp in the tile's data view before acting. Choose the version stamp explicitly or click a stamp tile. Version is the solution bundle, not guest OS/agent version.
'@}},
            $hostOverview,
            (New-WorkbookQuery 'host-nodes' 'Expected stamp nodes - observed CPU / physical memory, timestamps and coverage' ($hostSnapshots.Replace('__RESULT__', $hostNodesResult)) $workspaces[0]),
            (New-WorkbookQuery 'host-volumes' 'Reported cluster logical volumes - one snapshot, no per-node duplicate totals' ($hostSnapshots.Replace('__RESULT__', $hostVolumesResult)) $workspaces[0]),
            @{type=1;name='guest-collection-contract';content=@{json=@'
### Workload guests
**Existing collection:** AMA Heartbeat + Windows System/Application levels 1-3 or selected Linux Warning+ syslog. A quiet warning log is not agent failure. **Guest performance:** existing `Perf` CPU, available-memory and disk-free samples below can use independently declared performance destinations. Windows bytes are normalized to MiB; Linux `total` and Windows `_Total` CPU instances are supported. Missing samples do not prove collection is disabled. VM power/provisioning and Arc connectivity come from ARM/ARG, not Event logs.

Opt-in guest Perf is **off by default** and adds ingestion/retention/query cost. Inspect inherited DCRs/VM Insights before enabling; no DCR, agent, access, host Insights or recurring service probe is changed by this Workbook. Authorization errors must be resolved separately from absent collection.
'@}},
            (New-WorkbookQuery 'guest-performance' 'Guest CPU / memory / disk - observed Perf samples, not stamp or service health' $performance $workspaces[0]),
            (New-WorkbookQuery 'fleet-overview' 'Fleet -> stamp: declared workload telemetry coverage' ($heartbeat.Replace('__RESULT__', $summary)) $workspaces[0]),
            (New-WorkbookQuery 'resource-coverage' 'Stamp -> resource: exact workload / selected destination coverage' ($heartbeat.Replace('__RESULT__', $detail)) $workspaces[0]),
            (New-WorkbookQuery 'resource-events' 'Resource evidence: latest 200 OS warnings/errors and deployment markers (not service health)' $events $workspaces[0])
            )}}
        )
    }
    foreach ($item in @($book.items) + @($book.items[-1].content.items)) {
        $item.styleSettings = @{ margin='4px 0'; padding='4px'; showBorder=$false }
        if ($item.type -eq 1) { $item.styleSettings.margin='12px 0 4px' }
    }
    $book
}

function Export-WorkloadWorkbook {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$AnswerFile, [Parameter(Mandatory)][string]$OutputDirectory, [switch]$Force)
    $configuration = Read-WorkbookMembership $AnswerFile
    $workbook = New-FleetWorkbook $configuration
    $serialized = ConvertTo-Json -InputObject $workbook -Depth 50 -Compress
    if ([Text.Encoding]::UTF8.GetByteCount($serialized) -gt 500000) { throw 'Generated Workbook exceeds the 500 KB safety bound; split the fleet.' }
    $settings = $configuration.answer.workbook
    $resourceId = "/subscriptions/$($settings.subscriptionId)/resourceGroups/$($settings.resourceGroup)/providers/Microsoft.Insights/workbooks/$($settings.id)"
    $parameters = @{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = @{
            workbookId=@{value=$settings.id}; displayName=@{value=$settings.displayName}
            location=@{value=$settings.location}; serializedData=@{value=$serialized}
        }
    }
    $plan = [ordered]@{
        operation = 'Offline export only; no Azure authentication, query, deployment or role assignment performed'
        workbookResourceId = $resourceId; template = 'infra\workbook.bicep'
        stampResourceIds = @($configuration.members.StampId | Sort-Object -Unique)
        workloadResourceIds = @($configuration.members.ResourceId | Sort-Object -Unique)
        workspaceResourceIds = $configuration.workspaces
        creates = @('One shared Microsoft.Insights/workbooks resource only')
        hostResourceIds = @($configuration.hosts | ForEach-Object { $_.ResourceId } | Sort-Object -Unique)
        coverage = 'Native status tiles + exact ARG membership/control-plane status + solution version + existing host SDDC CPU/memory/logical-volume snapshots + Heartbeat/Event/Syslog + observed guest Perf; recurring health unavailable'
        costs = 'No new agents, tables, ingestion, alerts or schedulers; existing Logs query/data-scan charges and retention costs may apply'
        permissions = 'Deployment: scoped deployments/write and workbooks/write; viewers: workbooks/read, resource/ARG read for every declared stamp/machine/update summary, query/read for every configured workspace. No grants are made.'
    }
    $files = @{
        'workload-fleet.workbook.json' = $serialized
        'workbook.parameters.json' = $parameters | ConvertTo-Json -Depth 60
        'workbook-plan.json' = $plan | ConvertTo-Json -Depth 15
    }
    foreach ($file in $files.Keys) {
        $target = [IO.Path]::GetFullPath((Join-Path $OutputDirectory $file))
        if ($target -in $configuration.inputPaths) { throw 'Output would overwrite an input answer file.' }
        if ((Test-Path -LiteralPath $target) -and !$Force) { throw 'Generated output already exists; choose an empty directory or explicitly pass -Force.' }
    }
    $null = New-Item -ItemType Directory -Path $OutputDirectory -Force
    foreach ($file in $files.Keys) {
        Set-Content -LiteralPath (Join-Path $OutputDirectory $file) -Value $files[$file] -Encoding utf8NoBOM
    }
    $plan
}

Export-ModuleMember -Function Export-WorkloadWorkbook
