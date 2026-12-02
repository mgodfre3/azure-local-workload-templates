# Native multi-stamp fleet Workbook

This optional milestone adds an **Azure Monitor Workbook**, not a separately hosted application. It is generated locally and deployed separately from workloads. The existing VM launcher does not deploy it or change its own behavior.

The Workbook is an **at-a-glance fleet dashboard** with native clickable status/count tiles, control-plane inventory, stamp performance and detailed workload telemetry. It does not certify continuous service health, uptime or an SLA. No recurring probes are installed. The example contains fictional identifiers, two stamps, separate subscriptions/workspaces, and same-named machines to demonstrate exact identity isolation; it is not live data.

## What it shows

1. **Instrument panel:** native bordered rectangular summary cards and one clickable card per expected selected workload, including missing members. Cards show name/profile, latest CPU / RAM / worst individual logical-disk used percentages, status icon/color, oldest contributing metric timestamp and a separate service-coverage badge. Selecting a workload opens its metric/policy/reason, operational state and any declared peer-check evidence immediately below the cards; no separate View selection is needed. Summary/stamp clicks open broader evidence. Clear Resource evidence to close the selected-workload details. Stamp rollups include their selected workload assessments.
2. **Operations versus policy versus health:** operational evidence requires indexed successful provisioning, Arc `Connected`, and fresh Heartbeat at **every expected destination**. A stamp requires connected cluster state and complete fresh CPU/memory samples from every declared host. Workload card status additionally assesses all required guest CPU/memory/disk measurements against explicit operator policy and any explicitly configured peer check. **Failed > Warning > Unknown > Good**: known critical/control-plane/check failure is red; known warning is amber even alongside missing evidence; otherwise missing/stale/invalid/incomplete evidence prevents green. Green means the declared assertions passed, **not continuous availability, VM power-state verification or infrastructure fault clearance**. Each actual member is counted once; propagating a workload failure to its stamp does not add another actual member. The application indicator excludes windowsApp/linuxApp base guests. Without an explicit service route, service coverage remains unassessed; stamp infrastructure fault clearance is independently unassessed.
3. **Platform/version:** native Azure Resource Graph (ARG) queries show control-plane fields, source timestamps and reported node/core/memory capacity. The version tile uses a native **read-only ARM GET**, not ARG, for the selected stamp's `updateSummaries/default.properties.currentVersion`: update summaries need not be ARG-indexed. The explicit version-stamp selector defaults to the first declared stamp; clicking a stamp tile also updates it. Its scope is labeled separately from fleet/workload filters. This is the solution bundle, not guest OS, Arc agent or cluster OS-build version. Last-checked, last-updated, update-health-check date and exact source resource are retained in the tile's data view. Missing fields stay absent/Unknown, HTTP errors remain errors, and query time is not a new measurement. **Reported update readiness is not overall stamp or service health**; a success snapshot is not colored green without a freshness/completeness assessment.
4. **Stamp CPU/memory/storage:** three native circular used-versus-available charts follow the explicit version/performance stamp selector (also set by stamp-panel clicks). This is the closest supported circular visualization, **not a needle speedometer**; no unsupported `gauge` renderer or custom CSS is serialized. Percentages, UTC sample time and node/volume completeness accompany the segments. Selecting multiple stamps never adds their percentages into one dial. Missing/invalid/stale/future samples show Unknown/no chart, never a false zero. Detail tables retain the actual GiB/TiB totals and source identity. These views read existing customer Azure Local Insights `Event` 3000/3002, not guest counters or an unverified Metrics endpoint. CPU is logical-processor-weighted across every expected node. Memory is total physical bytes used/total across those nodes. Logical storage deduplicates stable volume IDs from **one latest cluster snapshot**, not per-node CSV mounts or physical pool/replica footprint. No utilization health thresholds are invented. Snapshot generation time, Event `TimeGenerated`, source workspace/reporter and age remain in drilldown.
5. **Resource -> evidence:** tables retain exact expected resource/workspace rows and last Heartbeat, and show up to 200 latest collected Windows Event/Linux Syslog warnings/errors, with deployment markers explicitly labeled deployment-only. ARM IDs open native resource overview blades.
6. **Guest performance:** an optional-data `Perf` table shows latest observed CPU-total percent, available memory in MiB and logical-disk-free percent, retaining each instance, exact stamp/resource identity, expected performance destination/counter category, source object/counter, sample timestamp and age. Windows `Processor`/`Processor Information` with `_Total` and Linux `Processor` with `total` are supported; per-core rows are not summed. Windows `Available Bytes` is divided by 1,048,576, while existing MiB counters are unchanged. Windows `LogicalDisk` and Linux `Logical Disk` instances remain separate. Performance destinations can differ from expected Heartbeat/log destinations, allowing reuse of inherited collection without enabling duplicate ingestion. Missing/stale/future samples stay Unknown, not zero or proof that collection is disabled. Disk instances and routes are not added into a misleading capacity total. These are guest samples, never stamp utilization or service availability.

The compact layout uses native portal typography, rectangular bordered cards, three side-by-side circular charts and selection-driven detail groups. Long collection contracts, hardware inventory, raw guest Perf and OS evidence are not on the default overview. Update-readiness Failure has a red status treatment and original health-check timestamp; the version number itself is not a failure, and aged readiness is not a current workload outage. **Documented rectangular tile settings support threshold-colored content/icons, not a verified data-driven whole-card background.** No unsupported background property, custom CSS, graph/hexagonal renderer or font override is emitted. Azure controls own final theme/contrast rendering; verify the imported result in your portal/theme.

Renderer references: [native rectangular tiles](https://learn.microsoft.com/en-us/azure/azure-monitor/visualize/workbooks-tile-visualizations), [chart visualizations](https://learn.microsoft.com/en-us/azure/azure-monitor/visualize/workbooks-chart-visualizations) and [conditional groups](https://learn.microsoft.com/en-us/azure/azure-monitor/visualize/workbooks-groups). Schema validity and successful query execution do not verify actual portal layout, native labels, accessibility or click behavior.

Stamp, resource, workspace and time-window parameters are native Workbook controls. Initial selection includes every configured stamp/resource/workspace. Filters are intersected, not inferred from resource-group names or prefixes. Counts are for the selected population, never a certification of hidden members. Stamp rows remain visible when narrowing the workload-resource population. Deselecting a workspace excludes its telemetry but **does not remove expected rows**: workload coverage becomes `Unknown: destination not selected`. Host snapshots follow the stamp selection, stamp-tile drilldown, selected workspaces and time window; workload-resource filters do not hide expected hosts. Clear resource drilldown when choosing a different stamp to avoid an empty intersection.

ARG inventory queries seed declared identities before a left join with `Resources`. Operational queries similarly seed expected rows and combine strict Logs evidence with the customer-accessible `arg("").Resources` function. Their control-plane joins explicitly use `hint.remote=left`; pushing the composed query into ARG can produce HTTP 200 **partial-query failures**, which are failures, not successful validation. A missing/unreadable/unindexed expected member stays Unknown in the denominator. Reported provisioning `Failed`/`Canceled`, Arc `Disconnected`/`Error`, or cluster `Disconnected` makes its matching operational rollup red even with other unknown members. This is **indexed control-plane state**, not a service probe; ARG is eventually consistent and source timestamps may be absent. Service/infrastructure health remain independently unassessed. No absence of OS warnings proves health.

Freshness defaults to 15 minutes (answer-file range 5-60), relative to **now**. Missing, stale, or implausibly future Heartbeat is Unknown. A historical window does not redefine stale telemetry as fresh. A fresh Heartbeat means only agent ingestion was observed, not that a guest or service is fully operational.

`Event` and `Syslog` are optional OS-specific tables. Their query uses `union isfuzzy=true` with a typed empty leg to tolerate absent OS tables, and labels no matching evidence as Unknown. **Do not dismiss partial-query warnings**: an empty or partially resolved event list does not prove a clean system or collection completeness. The separate Heartbeat query references every configured workspace strictly; authentication, invalid-workspace and unavailable-table errors remain errors, not a healthy fallback.

Inline `datatable(...)[]` expressions used as `union` operands must be enclosed in parentheses. The exporter applies this to each workspace's empty evidence leg; the standalone membership `let` datatable is not a union operand. If an earlier generated Workbook reports a parse error at `datatable`, regenerate it and replace its Gallery Template JSON rather than changing resource filters.

All configured workspaces are explicit query scopes even if deselected by display filters. Viewers need query access to all of them and resource-read access for ARG stamps/machines/update summaries, including ARG-in-Logs for the operational panels. Errors and partial-query warnings must be investigated, never converted to green/zero. Use a separate Workbook/answer file for a narrower security boundary; filters are not authorization controls. ARG reflects current indexed state, not the historical Logs window. Host snapshots follow the evidence window and hard 24-hour bound; freshness remains relative to now.

## Multi-stamp data contract

Copy `answers\workbook.example.json` to an ignored `answers\fleet-workbook.local.json`. Replace every fictional ID and the example Workbook GUID before any deployment.

| Field | Contract |
| --- | --- |
| `workbook` | Stable operator-selected Workbook GUID, display name, deployment subscription/resource group/location. Choose an existing target group. Reusing the GUID updates that Workbook, so inspect existing ownership first. |
| `stamps[].clusterResourceId` | Full stable `Microsoft.AzureStackHCI/clusters` ARM ID, not a display name, resource group, custom location or inferred prefix. |
| `stamps[].label` | Nonsecret display label; never used as identity. |
| `stamps[].workspaceResourceIds` | Explicit allowlist of customer-selected existing Log Analytics workspace ARM IDs for this stamp. Stamps can use separate, shared or multiple workspaces in different subscriptions. Same-tenant Azure public cloud access is required. |
| `stamps[].workloads[]` | Exact `Microsoft.HybridCompute/machines` IDs plus one of the six catalog profiles. A machine may belong to exactly one stamp; duplicate membership fails. |
| `workloads[].workspaceResourceIds` | Optional subset of that stamp's workspace list: these are the workload's **expected** destinations. Omitted means every workspace in that stamp's list. Listing a workspace does not configure collection there. |
| `workloads[].performanceWorkspaceResourceIds` | Optional allowlisted subset for existing `Perf` and VM Insights `InsightsMetrics` collection. Defaults to that workload's Heartbeat/log destinations. Declare both when CPU and memory/disk measurements use separate inherited routes. This does **not** add expected Heartbeat destinations or alter collection. |
| `workloads[].requiredDiskInstances` | Optional individual logical disk/mount inventory, for example `["C:","E:"]` or `["/","/data"]`. Declared missing disks remain Unknown. Windows instances are case-insensitive; Linux paths are case-sensitive. Aggregate `total` instances are rejected. Additional observed individual disks are assessed too. |
| `metricPolicy` | Optional complete operator policy: `cpuUsedPercent`, `memoryUsedPercent`, `diskUsedPercent`, each with numeric `warning` and `critical` in 0-100 and warning strictly below critical. Export defaults: CPU 80/95, memory 85/95, disk 80/90 percent used. These are initial project policy choices, not Microsoft defaults or measured SLA. Thresholds are inclusive and shown in selected-workload details. |
| `stamps[].hosts[]` | Optional explicit expected host inventory, independent of workloads: each node has an exact Arc `resourceId`, exact SDDC payload `nodeName`, and explicit existing `workspaceResourceIds` within that stamp's allowlist. Verify the Arc machine's `properties.parentClusterResourceId` and existing Insights DCR routes before declaring it. Host ARM IDs cannot overlap workloads or other stamps; payload node names are unique case-insensitively within a stamp but may repeat across stamps. Without this declaration, host views remain Unknown. |
| `stamps[].workloadAnswerFiles[]` | Alternative to explicit `workloads`, never both. Paths are absolute or relative to the Workbook answer file. The existing deployment reader validates and expands counts/prefixes locally. Disabled workloads are excluded. Stamp ID must match and each answer's selected workspace must be allowlisted. Each imported workload expects its deployment answer's destination only. |

Example of deriving membership from existing private deployment answers:

```json
{
  "clusterResourceId": "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/example-infra/providers/Microsoft.AzureStackHCI/clusters/stamp-a",
  "label": "EXAMPLE stamp A",
  "workspaceResourceIds": [
    "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/example-monitor/providers/Microsoft.OperationalInsights/workspaces/logs-a"
  ],
  "workloadAnswerFiles": ["site-a.local.json", "site-a-extra.local.json"]
}
```

Private answer files remain operator inputs. Only the derived identity/profile/destination matrix is serialized; credentials, image locations, SQL/recovery settings, usernames and network configuration are not copied. The reader does not authenticate, resolve secrets, discover resources, or alter Azure contexts. Explicit memberships are operator attestations, **not verification that the machine is physically on that stamp**.

The snapshot must be regenerated when fleet membership changes. Increasing/decreasing counts does not automatically update an existing Workbook. Count decreases do not delete VMs in the existing launcher; review retained VMs and choose explicit membership if they should remain visible. Missing Heartbeat does not distinguish an offline machine, deleted resource, collection outage, permission problem or an incorrect manifest.

Bounds: at most 20 stamps, 10 distinct workspaces, 500 distinct workloads, 16 hosts per stamp, 1,000 workload/destination rows, 1,000 host/destination rows and 500 KB serialized Workbook JSON. Split larger or differently authorized fleets. These are implementation/query-size bounds, not Azure scale certification.

### Workload metric assessment contract

CPU uses the latest total `Perf` processor sample, never a per-core sum or historical average. Linux physical-memory assessment uses the directly reported `Memory / % Used Memory` counter. Windows uses VM Insights `Memory / AvailableMB` and **that same record's** `vm.azm.ms/memorySizeMB` tag: `100 * (1 - available / total)`. Total must be finite/positive and available within its bounds. Available bytes alone and `% Committed Bytes In Use` cannot establish physical-memory-used percent; without a valid measured percentage/total, memory stays unassessed. Linux and Windows memory counters retain their source-specific OS accounting.

Disk assessment uses individual `Perf` logical-disk `% Free Space` or VM Insights `LogicalDisk / FreeSpacePercentage` plus its exact `vm.azm.ms/mountId`; used percent is `100 - free`. Aggregate `_Total`/`total` disks cannot conceal a full individual volume. All declared disk instances and additional individual instances observed in the bounded lookback are assessed; the card shows their worst fresh valid used percentage. A stale/missing/invalid required instance still prevents green even if another disk is fresh. Without explicit required instances, coverage is only the observed set, **not a verified complete guest disk inventory**. RAW/unmounted/unreported physical disks and future inventory changes are not certified; update private membership when disks change.

Latest samples are selected per exact resource/metric/instance across allowed **selected** performance destinations. Identical same-time route copies count once; conflicting copies are Unknown. Stale/future/newer invalid samples do not fall back to older good measurements. CPU, memory and disk categories must all be assessed; a known warning/critical result still dominates another missing metric. Source times, routes, percentages, policy thresholds, per-instance reasons and available/total memory (where reported) remain in the selected-resource tables. `Perf`/`InsightsMetrics` are optional data sources; a missing table is not proof an agent is broken. Source errors and partial-query warnings must never be treated as a complete good assessment.

VM Insights field examples: [supported InsightsMetrics queries](https://learn.microsoft.com/en-us/azure/azure-monitor/reference/queries/insightsmetrics). Exporting only reads existing configured sources and enables no collection.

### Existing host snapshot contract

For example, add this optional field to the fictional stamp entry above, replacing the IDs/names in private answers:

```json
"hosts": [
  {
    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/example-infra/providers/Microsoft.HybridCompute/machines/node-1",
    "nodeName": "node-1",
    "workspaceResourceIds": [
      "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/example-monitor/providers/Microsoft.OperationalInsights/workspaces/logs-a"
    ]
  }
]
```

Declare **all** expected stamp nodes, not just the current snapshot exporter. A supported cluster snapshot can arrive from one node on behalf of the entire stamp; an event per node is not required. The query accepts only exact declared reporting-host/workspace pairs and validates `parse_xml(EventData).DataItem.UserData.EventData.ArmId` against the declared cluster ARM ID. It chooses the latest **whole event per stamp/EventID across routes/exporters before parsing members**; it never falls back to an older valid snapshot to conceal a malformed newest snapshot.

The parser follows Microsoft's [first-party Azure Local Insights Workbook](https://github.com/microsoft/Application-Insights-Workbooks/blob/master/Workbooks/Azure%20Stack%20HCI/SingleClusterAMA/Cluster.workbook) and [supported Insights collection](https://learn.microsoft.com/en-us/azure/azure-local/manage/monitor-single-23h2):

| Event | Payload fields and units | Completeness |
| --- | --- | --- |
| SDDC 3000 | `RenderedDescription.m_servers`: `m_name`, `m_totalProcessorsUsedPercentage` (percent), `m_totalLogicalProcessors` (CPU weight), `m_totalPhysicalMemoryInBytes`, `m_usedPhysicalMemoryInBytes` (bytes) | Exact expected node names, no duplicate/unexpected nodes; finite/range-checked numbers; all expected nodes required independently for CPU and memory totals |
| SDDC 3002 | `RenderedDescription.VolumeList`: `m_Id`, `m_Label`, `m_FileSystem`, `m_Size`, `m_SizeUsed` (bytes) | One nonempty cluster snapshot; stable nonempty unique volume IDs and valid used/total ranges; totals cover only the volumes reported in that snapshot |
| Both | XML `DataItem["@time"]` (snapshot generation) and Event `TimeGenerated`, source `_ResourceId` and explicit workspace | Separate `hostSnapshotFreshnessMinutes` (default 20, allowed 15-60), no more than two minutes in the future; malformed/missing timestamps are Unknown |

The 20-minute host budget accommodates a 15-minute snapshot cadence plus ingestion delay. It changes query assessment only, not collection cadence. `heartbeatFreshnessMinutes` still defaults to 15 for guest ingestion/metrics, and `serviceFreshnessMinutes` to 12 for declared five-minute checks. A host snapshot older than its own budget remains Unknown; completeness and identity checks are unchanged.

Memory and storage subtraction uses reported totals minus used bytes; negative or missing inputs are not clamped to zero. Replicated routes, exporter copies, per-node mounted CSVs and guest logical disks are not additional capacity. A malformed/duplicate entry makes the storage total Unknown; the deduplicated detail row is retained with that qualification. Host sample availability is not fault clearance, physical-storage redundancy, sustained utilization, hypervisor-vs-root-partition attribution, or service availability. Health 8496 events are not interpreted as current fault-free state without verified lifecycle/expiry semantics.

## Generate, inspect, then deploy separately

**Offline; no Azure access or mutations:**

```powershell
.\Export-WorkloadWorkbook.ps1 -AnswerFile .\answers\fleet-workbook.local.json -OutputDirectory .\out\fleet-workbook
```

The exporter writes:

- `workload-fleet.workbook.json`: Notebook/1.0 content for the native Advanced Editor.
- `workbook.parameters.json`: native deployment parameters containing the same serialized content.
- `workbook-plan.json`: exact intended Workbook ID and stamp/resource/workspace scopes, resource creation boundary, cost and permission implications.

Existing files are not overwritten unless `-Force` is explicit. Keep real inputs/outputs private: ARM IDs and log scopes can reveal customer infrastructure. `answers\*.local.json` and `out\` are already ignored. The generic example is deliberately committed; real fleet inventory is not.

**Before any live deployment**, inspect the plan, existing target GUID/ownership, native template, generated KQL and authorization boundary. Deployment creates/updates **one shared `Microsoft.Insights/workbooks@2023-06-01` resource** only. It creates no VMs, agents, DCRs, workspaces, tables, identities, role assignments, schedules, alerts or new ingestion. It does not modify stamps, networking or existing monitoring routes. Existing Logs query/data-scan charges and retention costs may apply; broader windows, more viewers and manual auto-refresh increase query load. No fixed price is asserted.

The deployer needs scoped `Microsoft.Resources/deployments/write` and `Microsoft.Insights/workbooks/write` plus the normal read/deployment inspection permissions. Workbook readers need `Microsoft.Insights/workbooks/read`, ARG/resource-read on all declared stamp/machine/update-summary resources, and query/read permissions for **every** configured workspace and relevant tables (for example appropriately scoped Workbook Reader and Log Analytics Reader/Monitoring Reader, subject to your RBAC design). Resource overview links also require resource read access. No permissions are granted by this project.

After an operator approves the exact intended resource, costs and permissions, the separate native commands are:

```powershell
# Replace placeholders from your reviewed private workbook-plan.json; no global subscription switch.
az deployment group what-if --subscription "<workbook-subscription>" --resource-group "<workbook-resource-group>" --name "workload-fleet-workbook" --template-file .\infra\workbook.bicep --parameters "@out\fleet-workbook\workbook.parameters.json"
az deployment group create --subscription "<workbook-subscription>" --resource-group "<workbook-resource-group>" --name "workload-fleet-workbook" --template-file .\infra\workbook.bicep --parameters "@out\fleet-workbook\workbook.parameters.json"
```

Nothing in this milestone invokes those commands automatically. After deployment open **Azure Monitor -> Workbooks**, locate the configured display name, and verify parameters, resource overview links, every workspace's access, missing/stale behavior and partial-query warnings. An operator can also load `workload-fleet.workbook.json` in a new Workbook's Advanced Editor for review. A local file is not a live preview. Auto-refresh is off by default and is a viewer choice, not a saved scheduler.

## Coverage limits and minimum follow-on

Existing `scripts\WorkloadConvergence.ps1` verifies local/peer services and emits `WorkloadFleet-<nonce>` only during a deployment. Default `infra\modules\monitoring.bicep` collects Heartbeat and selected OS warnings/errors, not recurring results. Without the separately approved opt-in [service-check mechanism](service-checks.md), application coverage remains unassessed; two base profiles are not applications.

Native Azure Local **Insights** exposes host snapshots through the customer's supported host DCR and `Microsoft-Windows-SDDC-Management/Operational` events. The dashboard reads this existing collection; it does not enable it. Cluster platform Metrics discovery can be unsupported without implying a permission failure or absent Logs data; the unverified Metrics charts have been replaced by these explicit existing-data views. Solution version uses the exact update-summary ARM resource directly, independently of ARG indexing. This project enables no paid host Logs collection or extensions. No Microsoft-internal SRE telemetry is a dashboard dependency.

The optional peer mechanism supplies timestamped exact-source assertions, defined stale/missing behavior, protected credentials and separately approved execution/collection. Exporting a Workbook never installs that scheduler or collection. Neither mechanism provides inferred uptime, fault injection or automatic remediation.

## Optional guest performance collection

The **default** owned per-machine DCR collects Windows System/Application levels 1-3 (`Microsoft-Event` -> `Event`) or Linux facilities `auth`, `authpriv`, `daemon`, `syslog`, `user` at Warning+ (`Microsoft-Syslog` -> `Syslog`). AMA also emits `Heartbeat`. It does not collect every event, information-level application access logs, Security auditing, SQL internals or recurring HTTP/SMB/SQL health. A quiet warnings panel is not proof of agent failure.

| Detail | Source and prerequisite | What an empty result means |
| --- | --- | --- |
| Agent ingestion | `Heartbeat`, each expected resource/workspace | Unknown; check access, time, agent and association |
| OS warning/error evidence | Filtered `Event` / `Syslog` above | Possibly no qualifying events; not a health verdict |
| Guest CPU/memory/disk | Opt-in `performanceCounters` -> `Microsoft-Perf` -> `Perf` (or an independently managed existing source) | Unknown; could be unconfigured, inaccessible, mismapped or stale |
| VM provisioning/power and Arc connectivity | Azure Local VM-instance ARM fields and Arc machine ARM/ARG, not guest Event logs | DCR changes do not fix ARM access or indexing; this dashboard displays provisioning/Arc connectivity, not a separately verified VM power state |
| Host/stamp CPU/memory/logical volumes | Existing Azure Local Insights Event 3000/3002 + explicit expected hosts/destinations | Unknown without a complete fresh identity-matched snapshot; guest Perf cannot replace it |
| Solution version | Native read-only ARM GET of the exact selected update summary, `properties.currentVersion` | Can be unreadable/absent; ARG indexing is not required; not a guest counter |
| Rich stamp health/Insights | Separately configured supported host AMA/DCR + Health/SDDC events | Not enabled by this project |
| Workload service checks | Explicitly declared approved peer observations | Optional; one-time deployment markers are insufficient; base guests excluded |

After reviewing existing routes, costs and change scope, this **deployment-answer** option enables guest counters for every enabled workload (it is not a Workbook-answer field):

```json
"monitoring": {
  "guestPerformance": {
    "enabled": true,
    "samplingFrequencyInSeconds": 60
  }
}
```

Omit it or use `enabled: false` to preserve logs-only behavior. Supported cadences are **60 seconds** (default when explicitly enabled) or **300 seconds**. The unchanged generic example remains logs-only to prevent accidental paid collection. Offline `Deploy-Workloads.ps1 -Mode Validate` previews the intended DCR updates, selected destination, sampling and cost model without Azure access. No live change follows from merely exporting/importing the Workbook.

The opt-in updates each **existing owned `<machine>-collection` DCR** and preserves its `workload-logs` association, OS log sources, tags, region and selected workspace. It does not add another agent/association, grant roles, enable host Insights or install service probes. Monitoring is mutable separately from VM/disk configuration: the immutable VM ownership hash is unchanged. Normal launcher ownership and collision gates still apply. Deploy mode is an explicit workload deployment, not a monitoring-only repair command; review its full plan and ARM what-if before approving it for existing VMs. Direct Bicep users must perform the same route review themselves.

To roll back after an approved trial, set `enabled: false` (or remove the option), review the full deployment again and explicitly apply it: the owned DCR returns to its logs-only sources/flow, leaving existing stored `Perf` records under the workspace's retention policy. It does not delete data or modify independently managed routes. Removing a panel/importing another Workbook alone never stops ingestion.

| OS-specific counter specifiers | Meaning |
| --- | --- |
| Windows `\Processor(_Total)\% Processor Time`; Linux `Processor(_Total)\% Processor Time` | Guest total CPU % |
| Windows `\Memory\Available MBytes`; Linux `Memory\Available MBytes Memory` | Available guest memory MiB, not used % |
| Windows `\LogicalDisk(*)\% Free Space`; Linux `Logical Disk(*)\% Free Space` | Free % per exposed logical-disk instance (including totals if emitted); not physical storage capacity |

Rules remain explicitly Windows/Linux-kind with only that OS's syntax. `Microsoft-Perf` has the standard `TimeGenerated`, `_ResourceId`, `ObjectName`, `CounterName`, `InstanceName`, `CounterValue` schema; there is no custom table or metrics-preview destination. Actual counter/instance availability depends on the guest. The Workbook does not convert an unavailable counter into zero.

Preflight enumerates **all readable machine DCR associations**, then reads referenced rules before enabling this option on existing VMs. Any independent performance source, VM Insights source or Perf/InsightsMetrics stream blocks opt-in rather than silently duplicating or removing collection. Unreadable routes fail preflight; absence cannot be inferred from denied access. New VMs have no preexisting routes at preflight, so staged convergence repeats the check immediately before enabling owned monitoring. Policy can create routes later; this point-in-time check is not a continuous duplicate detector or assurance against policy races. Reuse an existing suitable route instead of adding these counters when it already provides coverage. Default logs-only deployments do not incur the additional discovery calls.

**Cost preview:** with `s` seconds between samples and `d_i` exposed logical-disk instances on VM `i`, nominal rows/day are `(86400 / s) * sum(2 + d_i)` if every configured series emits one row/sample. At 60s the multiplier is 1,440; at 300s it is 288. This is a planning formula, not measured volume, a guaranteed record count or a price quote; agent aggregation/availability and disk cardinality can differ. Estimate GiB from measured `_BilledSize`/billable rows after an approved bounded trial and apply your region/tier/retention prices. Ingestion, retention and query/data-scan charges may increase. No collection was enabled while implementing this option.

**Verification before green:** authorized operators must inspect current DCR JSON/associations and query exact-resource `Perf`, `Event`, `Syslog` and `Heartbeat` with sample/source timestamps. `InsightsMetrics` may be populated by an inherited VM Insights route, but this Workbook's optional guest view targets `Perf`; it does not pretend those schemas are interchangeable. An HTTP403 is an identity/RBAC boundary, not evidence that the customer is not collecting data. Do not retry denied queries or enable duplicates to mask it.

## Validation and sources

`.\scripts\Test.ps1` includes offline Workbook tests: multi-stamp/workspace identity isolation, expected destinations and Unknown paths, invalid/duplicate inputs, existing answer expansion, no credential-field serialization, generated Notebook/parameters round-trip and Bicep resource boundaries. It does not deploy a Workbook or execute Log Analytics queries.

- [Native Workbook ARM automation](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-automate)
- [Workbook resource schema, API 2023-06-01](https://learn.microsoft.com/azure/templates/microsoft.insights/2023-06-01/workbooks)
- [Official Notebook JSON schema](https://github.com/microsoft/Application-Insights-Workbooks/blob/master/schema/workbook.json)
- [Native dropdown/multiselect formatting](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-dropdowns)
- [Workbook sharing, query access and auto-refresh](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-manage)
- [Cross-workspace Log Analytics queries and limits](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query)
- [Native tiles](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-tile-visualizations) and [selection exports](https://github.com/microsoft/Application-Insights-Workbooks/blob/master/Documentation/Interactivity.md)
- [ARG supported query language and leftouter joins](https://learn.microsoft.com/azure/governance/resource-graph/concepts/query-language)
- [Update-summary solution version and timestamps](https://learn.microsoft.com/rest/api/stackhci/update-summaries/get?view=rest-stackhci-2024-01-01)
- [Cluster reported nodes, cores and memory](https://learn.microsoft.com/rest/api/stackhci/clusters/get?view=rest-stackhci-2024-01-01)
- [Customer Azure Local platform Metrics and prerequisites](https://learn.microsoft.com/azure/azure-local/manage/monitor-cluster-with-metrics)
- [First-party native metric identifiers/dimensions](https://github.com/microsoft/Application-Insights-Workbooks/blob/master/Workbooks/Azure%20Stack%20HCI/PerformanceMetrics/SingleCluster/Single%20cluster%20Performance%20Metrics.workbook)
- [Azure Local Insights supported host collection](https://learn.microsoft.com/azure/azure-local/manage/monitor-single-23h2)
- [AMA performance data and duplicate OS counter warning](https://learn.microsoft.com/azure/azure-monitor/vm/data-collection-performance)
- [DCR performance source/stream examples](https://learn.microsoft.com/azure/azure-monitor/data-collection/data-collection-rule-samples#performance-counters)
- [Linux counter-name reference (legacy agent documentation; names only, not installation guidance)](https://learn.microsoft.com/previous-versions/azure/azure-monitor/agents/data-sources-performance-counters#linux-performance-counters)
- [Standard Perf table schema](https://learn.microsoft.com/azure/azure-monitor/reference/tables/perf)
- [Workbook native step styling schema](https://github.com/microsoft/Application-Insights-Workbooks/blob/master/schema/workbook.json)

## Optional recurring service evidence

See [service-checks.md](service-checks.md) for the separately approved five-minute probe, secure credential/ownership model and collection contract. A per-workload `serviceCheck` binds an existing exact probe/check/workspace route; it does not deploy one. Configured service failures affect workload/parent status; missing or stale results prevent green. Application-check counts exclude windowsApp/linuxApp base guests. `serviceFreshnessMinutes` is independent of both guest and host snapshot freshness.
