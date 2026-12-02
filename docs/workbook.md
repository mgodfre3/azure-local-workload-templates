# Native multi-stamp fleet Workbook

This optional milestone adds an **Azure Monitor Workbook**, not a separately hosted application. It is generated locally and deployed separately from workloads. The existing VM launcher does not deploy it or change its own behavior.

The Workbook is an **at-a-glance fleet dashboard** with native clickable status/count tiles, control-plane inventory, stamp performance and detailed workload telemetry. It does not certify continuous service health, uptime or an SLA. No recurring probes are installed. The example contains fictional identifiers, two stamps, separate subscriptions/workspaces, and same-named machines to demonstrate exact identity isolation; it is not live data.

## What it shows

1. **Summary tiles:** Workloads, Stamps and Overall health show expected totals and failed/unknown counts. A stamp tile rolls up the stamp plus its declared workloads. Click a summary to choose member type, a stamp tile to choose its members, and a member row to choose resource evidence. Visible drilldown dropdowns let you clear each selection.
2. **Status:** red means at least one reported control-plane failure; gray means incomplete/unverified health; amber is a warning with otherwise complete evidence; green requires every expected member verified good for that dimension. Failure dominates Unknown; Unknown dominates Warning. Empty populations are Unknown. Provisioning/Arc success never makes service health green. Since recurring service and infrastructure health checks are not configured, these health tiles currently remain Unknown absent a reported control-plane failure. The separate ingestion tile can be green only for fresh Heartbeat at **every expected destination**.
3. **Platform/version:** native Azure Resource Graph (ARG) queries show control-plane fields, source timestamps, reported node/core/memory capacity, and solution-bundle version from the exact stamp's `updateSummaries/default.properties.currentVersion`. This is not guest OS, Arc agent or cluster OS-build version. Missing fields/resources/index coverage yield Unknown. Version last-updated and last-checked are exposed separately; query time is not a new platform measurement.
4. **Stamp CPU/memory/storage:** native Azure Monitor Metrics charts target `Microsoft.AzureStackHCI/clusters`, split by resource/node (storage also LUN), not workload guest counters. CPU is maximum percent per bucket; memory used/available and volume total/available are average bytes per bucket. No sum across time/nodes or replicated volumes is presented as capacity. Reported cores and installed memory in the inventory are capacity, not utilization. Source times/ages and chart timestamps expose age; no current utilization or good health is fabricated from absent/old series.
5. **Resource -> evidence:** tables retain exact expected resource/workspace rows and last Heartbeat, and show up to 200 latest collected Windows Event/Linux Syslog warnings/errors, with deployment markers explicitly labeled deployment-only. ARM IDs open native resource overview blades.

Stamp, resource, workspace and time-window parameters are native Workbook controls. Initial selection includes every configured stamp/resource/workspace. Filters are intersected, not inferred from resource-group names or prefixes. Counts are for the selected population, never a certification of hidden members. Stamp rows remain visible when narrowing the workload-resource population. Deselecting a workspace excludes its telemetry but **does not remove expected rows**: coverage becomes `Unknown: destination not selected`. Native metric scope is independently labeled and defaults to all declared stamps; choose the same stamp in that picker for metric drilldown. It is not affected by Logs workspace/resource filters. Clear resource drilldown when choosing a different stamp to avoid an empty intersection.

ARG queries seed their inventory from the declared identity array before a left join with `Resources`. A missing/unreadable/unindexed expected member stays in totals as Unknown rather than disappearing. Reported provisioning `Failed`/`Canceled`, Arc `Disconnected`/`Error`, or cluster connectivity `Disconnected` makes the reported-failure rollup red even if other members are unknown. This is **indexed control-plane state**, not an authenticated service probe. ARG is eventually consistent; `ReportedAt`/`LastSync` can be absent, and their absence does not become a fresh sample. Service health stays independently Unknown. No absence of OS warnings or ARM resources proves health.

Freshness defaults to 15 minutes (answer-file range 5-60), relative to **now**. Missing, stale, or implausibly future Heartbeat is Unknown. A historical window does not redefine stale telemetry as fresh. A fresh Heartbeat means only agent ingestion was observed, not that a guest or service is fully operational.

`Event` and `Syslog` are optional OS-specific tables. Their query uses `union isfuzzy=true` with a typed empty leg to tolerate absent OS tables, and labels no matching evidence as Unknown. **Do not dismiss partial-query warnings**: an empty or partially resolved event list does not prove a clean system or collection completeness. The separate Heartbeat query references every configured workspace strictly; authentication, invalid-workspace and unavailable-table errors remain errors, not a healthy fallback.

Inline `datatable(...)[]` expressions used as `union` operands must be enclosed in parentheses. The exporter applies this to each workspace's empty evidence leg; the standalone membership `let` datatable is not a union operand. If an earlier generated Workbook reports a parse error at `datatable`, regenerate it and replace its Gallery Template JSON rather than changing resource filters.

All configured workspaces are explicit query scopes even if some are deselected by display filters. Viewers need query access to all of them, resource-read access for ARG stamps/machines/update summaries, and metrics-read on chosen stamp resources. Errors are displayed, not converted to green/zero. Use a separate Workbook/answer file for a narrower security boundary. Filters are not authorization controls. ARG/platform views represent current indexed state and do not follow the historical Logs evidence window; metric charts follow the native time window.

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

Bounds: at most 20 stamps, 10 distinct workspaces, 500 distinct machines, 1,000 resource/destination rows and 500 KB serialized Workbook JSON. Split larger or differently authorized fleets. These are implementation/query-size bounds, not Azure scale certification.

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

The deployer needs scoped `Microsoft.Resources/deployments/write` and `Microsoft.Insights/workbooks/write` plus the normal read/deployment inspection permissions. Workbook readers need `Microsoft.Insights/workbooks/read`, ARG/resource-read on all declared stamp/machine/update-summary resources, `Microsoft.Insights/metrics/read` on the stamp metrics scopes, and query/read permissions for **every** configured workspace and relevant tables (for example appropriately scoped Workbook Reader and Log Analytics Reader/Monitoring Reader, subject to your RBAC design). Resource overview links also require resource read access. No permissions are granted by this project.

After an operator approves the exact intended resource, costs and permissions, the separate native commands are:

```powershell
# Replace placeholders from your reviewed private workbook-plan.json; no global subscription switch.
az deployment group what-if --subscription "<workbook-subscription>" --resource-group "<workbook-resource-group>" --name "workload-fleet-workbook" --template-file .\infra\workbook.bicep --parameters "@out\fleet-workbook\workbook.parameters.json"
az deployment group create --subscription "<workbook-subscription>" --resource-group "<workbook-resource-group>" --name "workload-fleet-workbook" --template-file .\infra\workbook.bicep --parameters "@out\fleet-workbook\workbook.parameters.json"
```

Nothing in this milestone invokes those commands automatically. After deployment open **Azure Monitor -> Workbooks**, locate the configured display name, and verify parameters, resource overview links, every workspace's access, missing/stale behavior and partial-query warnings. An operator can also load `workload-fleet.workbook.json` in a new Workbook's Advanced Editor for review. A local file is not a live preview. Auto-refresh is off by default and is a viewer choice, not a saved scheduler.

## Coverage limits and minimum follow-on

Existing `scripts\WorkloadConvergence.ps1` verifies local/peer services and emits `WorkloadFleet-<nonce>` only during a deployment. Existing `infra\modules\monitoring.bicep` collects Heartbeat and selected OS warnings/errors, not a recurring service check result. This Workbook deliberately says **service health unavailable / deployment-only** for all six profiles.

Cluster platform Metrics require the customer's existing `AzureEdgeTelemetryAndDiagnostics` extension. This dashboard only reads those standard platform metrics; it does not install extensions or enable collection. Missing/unauthorized series remain unavailable/Unknown with no invented zero, thresholds or completeness claim. Solution version depends on update-summary resource availability in ARG; lack of ARG indexing also yields Unknown. Native Azure Local **Insights** offers richer node/drive/volume health via its supported host DCR and `Microsoft-Windows-Health/Operational` plus `Microsoft-Windows-SDDC-Management/Operational` events. This project neither enables that paid Logs collection nor invents payload schemas for it. No Microsoft-internal SRE telemetry is a dashboard dependency.

The minimum follow-on for service availability is an explicitly approved recurring, authenticated service-check mechanism with timestamped structured results, exact stamp/resource identity, success/failure/unknown status, check cadence and expiry. It must define stale/missing-result behavior, credential handling, resource/cost/permission scope and whether checks are guest-local or external peer checks. Only then can new queries report current check outcomes. This milestone implements no scheduler, paid custom ingestion, hosted app, fault injection, alerting or inferred uptime.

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
