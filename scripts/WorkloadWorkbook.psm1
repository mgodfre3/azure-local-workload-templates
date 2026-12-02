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
            if ($machineIds.ContainsKey($id)) { throw 'Duplicate or ambiguous machine membership across stamps.' }
            $machineIds[$id] = $true
            $destinations = @(if ($workload.ContainsKey('workspaceResourceIds')) {
                $workload.workspaceResourceIds | ForEach-Object { $_.ToLowerInvariant() }
            } else { $workspaces })
            if (@($destinations | Sort-Object -Unique).Count -ne $destinations.Count) { throw 'Duplicate workload destination.' }
            foreach ($workspace in $destinations) {
                if ($workspace -notin $workspaces) { throw 'Workload destination is outside the selected stamp workspace scopes.' }
                $members += [ordered]@{
                    StampId = $stampId; Stamp = $stamp.label; ResourceId = $id
                    Profile = $workload.profile; WorkspaceId = $workspace
                }
            }
        }
    }
    if ($workspaceIds.Count -gt 10) { throw 'Workbook supports at most ten distinct workspace query scopes; split larger fleets into separate workbooks.' }
    if ($machineIds.Count -gt 500 -or $members.Count -gt 1000) { throw 'Workbook membership exceeds the 500-machine/1000-destination-row bound.' }
    @{ answer = $answer; members = $members; workspaces = @($workspaceIds.Keys | Sort-Object); inputPaths = $inputPaths }
}

function ConvertTo-KqlString([string]$Value) {
    # JSON string quoting is also valid for KQL string literals.
    ConvertTo-Json -InputObject $Value -Compress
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

function New-FleetWorkbook {
    param([hashtable]$Configuration)
    $members = $Configuration.members
    $workspaces = $Configuration.workspaces
    $answer = $Configuration.answer
    $rows = foreach ($member in $members) {
        @('StampId', 'Stamp', 'ResourceId', 'Profile', 'WorkspaceId') | ForEach-Object { ConvertTo-KqlString $member[$_] }
    }
    $membership = "let Membership = datatable(StampId:string, Stamp:string, ResourceId:string, Profile:string, WorkspaceId:string)[`n" +
        ($rows -join ",`n") + @'

]
| where StampId in~ ({Stamps})
| where ResourceId in~ ({Resources})
;
'@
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
| project Stamp, StampId, ResourceId, Profile, WorkspaceId, LastHeartbeat, Telemetry, ServiceHealth
| order by Stamp asc, ResourceId asc, WorkspaceId asc
'@
    $stampChoices = @($members | Sort-Object { $_['StampId'] } -Unique | ForEach-Object { [ordered]@{ value=$_.StampId; label="$($_.Stamp) ($($_.StampId))"; selected=$true } })
    $resourceChoices = @($members | Sort-Object { $_['ResourceId'] } -Unique | ForEach-Object { [ordered]@{ value=$_.ResourceId; label=$_.ResourceId; selected=$true; group=$_.Stamp } })
    $workspaceChoices = @($workspaces | ForEach-Object { [ordered]@{ value=$_; label=$_; selected=$true } })
    $parameters = @(
        @{ id='TimeRange'; name='TimeRange'; label='Evidence window'; type=4; isRequired=$true
            value=@{durationMs=86400000}; typeSettings=@{selectableValues=@(@{durationMs=3600000},@{durationMs=86400000},@{durationMs=604800000});allowCustom=$true} },
        (New-WorkbookChoice Stamps 'Stamp ARM identities (multi-select)' $stampChoices),
        (New-WorkbookChoice Workspaces 'Selected workspace destinations' $workspaceChoices),
        (New-WorkbookChoice Resources 'Workload resources / drilldown' $resourceChoices)
    )
    @{
        version = 'Notebook/1.0'; isLocked = $false
        '$schema' = 'https://github.com/microsoft/Application-Insights-Workbooks/blob/master/schema/workbook.json'
        fallbackResourceIds = @($workspaces[0])
        items = @(
            @{type=1;name='coverage-warning';content=@{json=@"
# Azure Local workload fleet
**Declared membership, not live stamp inventory.** Filter one or multiple stamp ARM identities, then narrow the workload-resource filter for resource drilldown. Resource IDs open the native Azure resource overview. Timestamps follow the native Workbook display settings.

**Service health: Unavailable / deployment-only.** Heartbeat establishes agent ingestion, not SMB/HTTP/SQL/SSH availability. The launcher emits WorkloadFleet markers only during deployment acceptance; these are not recurring probes, uptime or an SLA. No recurring checks are installed by this Workbook.

Heartbeat freshness threshold: **$freshness minutes relative to now**, not relative to the selected historical window. Missing/stale/future Heartbeat is **Unknown**, never healthy. Deselected destinations remain in declared inventory with Unknown coverage, so filtering cannot erase a missing destination. OS logs are evidence, not service verdicts; no logs is not a clean bill of health. Query errors and partial-query warnings must be investigated, not interpreted as zero failures. All configured workspaces are query scopes even when display filters deselect some; viewers need access to all of them. Auto refresh is off unless the viewer enables it.
"@}},
            @{type=9;name='fleet-filters';content=@{version='KqlParameterItem/1.0';style='above';parameters=$parameters}},
            (New-WorkbookQuery 'fleet-overview' 'Fleet -> stamp: declared workload telemetry coverage' ($heartbeat.Replace('__RESULT__', $summary)) $workspaces[0]),
            (New-WorkbookQuery 'resource-coverage' 'Stamp -> resource: exact workload / selected destination coverage' ($heartbeat.Replace('__RESULT__', $detail)) $workspaces[0]),
            (New-WorkbookQuery 'resource-events' 'Resource evidence: latest 200 OS warnings/errors and deployment markers (not service health)' $events $workspaces[0])
        )
    }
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
        coverage = 'Declared membership + Heartbeat/Event/Syslog; continuous service health unavailable'
        costs = 'No new agents, tables, ingestion, alerts or schedulers; existing Logs query/data-scan charges and retention costs may apply'
        permissions = 'Deployment: scoped deployments/write and workbooks/write; viewers: workbooks/read plus query/read access to every configured workspace. No grants are made.'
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
