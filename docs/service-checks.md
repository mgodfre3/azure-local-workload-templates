# Opt-in five-minute service checks

This feature is separate from deployment acceptance, guest performance and Azure Local host snapshots. Nothing in the normal workload launcher or Workbook exporter enables it. Approve an exact execution host, permissions, credentials, ingestion and rollback plan before running the guest installers or deploying `infra/modules/service-checks.bicep`.

## Execution and coverage

Use an existing Windows Server guest in each stamp's private network. `guest/Install-ServiceChecks.ps1` creates an owned native Windows task with a five-minute repetition, `IgnoreNew`, a four-minute execution limit and the built-in NETWORK SERVICE identity. This is **Windows Task Scheduler installed through Azure Arc**, not Azure Automation: native Automation schedules have a one-hour minimum. No Hybrid Worker is assumed.

The runner starts an isolated worker process for each check, terminates it after 20 seconds, and removes its exact transient result files. A file lock also prevents concurrent direct invocations. At most eight targets are permitted per probe. It does not repair or restart services.

SQL connection setup allows 15 seconds, with a five-second query timeout. Both remain subject to the same **20-second total worker limit**, including process startup and credential handling; they are not additive promises of extra runtime. Exceeding the total limit produces `Unknown / ProbeTimeout`. An eight-second connection allowance can reject a working encrypted authenticated assertion before native client setup completes. A slow successful assertion is still reported with its actual duration, not as an availability or latency SLA.

| Profile | Peer assertion | Credential/access |
|---|---|---|
| iisServer, webServer | Existing private HTTP `/` returns 200 with the SHA256 of the UTF-8 trimmed expected reference page; redirects disabled; response at most 64 KiB | No authentication; this asserts reference-page reachability/content, not authenticated user access |
| sqlServer | Encrypted Windows-integrated connection; `SELECT 1`, expected original login, and non-sysadmin check | Dedicated local `wlcheck` account and SQL Windows login; CONNECT SQL, no application database access or server roles |
| fileServer | Read fixed `WorkloadChecks\marker.txt`, at most 4 KiB, matching the expected byte hash | Dedicated account with read-only share/NTFS access; setup verifies the dedicated share enforces encryption |
| windowsApp, linuxApp | Existing exact Arc/Heartbeat operational coverage only | Not applications; excluded from application-check denominator |

SMB setup creates one dedicated disposable marker, never accesses the production workload share, and recurring checks perform **no write or delete**. Share-enforced encryption is an installation invariant, not a separately measured per-cycle negotiated-dialect result.

HTTP currently supports private IPv4 endpoints on existing port 80. Public, loopback, link-local, noncanonical and non-IPv4 endpoints are rejected. Use validated service identities and a reviewed network design; do not expose endpoints to make probes work.

## Credentials and ownership

The three guest scripts require explicit approved identities. Prepare the probe's nonexportable 90-day encryption certificate first; grant only NETWORK SERVICE read access to that exact key. Encrypt a JSON credential bundle to its public certificate and supply **only the CMS envelope** to the probe installer. Bundle fields are probeResourceId, stampResourceId and credentials; each credential has name, username (`wlcheck`) and password. Never put this plaintext bundle in an answer file, process argument, public ARM setting, log or source repository.

Use `guest/Initialize-ServiceCheckTarget.ps1` only for approved SQL/SMB targets. Its Prepare mode returns a short-lived setup recipient's public certificate. Provision accepts an AES256 CMS envelope bound to the exact target and stamp, creates or rotates only its ownership-tagged nonadministrator account, sets only the described fixture/login permissions and deletes the temporary setup certificate/private key in `finally`. Certificate/user/share mismatches fail closed. It does not grant Azure permissions.

The probe directory is `C:\ProgramData\AzureLocalWorkloadChecks`. Administrator/SYSTEM own code/config; NETWORK SERVICE has read/execute, private-key read and Modify only on the transient `state` subdirectory. Do not retain deployment administrator credentials on the probe.

**Rotate before password or certificate expiry**, using an approved controlled credential rotation; this version has no automatic rotation scheduler. A new random password on an owned target must be coordinated with an updated encrypted probe envelope. Keep the prior encrypted recovery material and exact ownership evidence until verification completes. Never rerun target setup blindly after an uncertain response.

SQL defaults to certificate validation. `trustServerCertificate: true` is a separately approved private-pilot compatibility option for existing self-signed SQL certificates: encryption remains enabled, but CA/server-certificate validation is bypassed. Do not describe that option as identity-validated TLS. A production rollout should supply a trusted server certificate and suitable endpoint identity.

## Collection and Workbook contract

`answers/service-checks.schema.json` describes nonsecret runner configuration. Runtime validation additionally checks exact ARM/computer identities, duplicate targets, private addresses and profile/type agreement.

Each check emits one informational Application event, provider `AzureLocal.WorkloadChecks`, Event ID **42001**, including:

- schemaVersion, invocationId (UUID shared by one cycle), checkId and checkType;
- exact source probe, target machine and stamp ARM IDs;
- startedAt, completedAt, durationMs, Pass/Fail/Unknown and a bounded reason code.

Bodies, SQL results beyond assertions, credentials and exception messages are never emitted. A failed worker/credential decryption is Unknown, not a successful check or a fabricated service outage. Network/query/content/access failures are failed assertions. An event-write/probe/scheduler failure eventually produces stale/Unknown coverage.

Use a **dedicated** opt-in DCR/association and existing AMA. The Bicep module selects only that provider/ID at informational level and delivers Microsoft-Event to the chosen existing workspace. Audit inherited routes first to avoid duplicate ingestion. Preserve all existing DCRs, agents and associations. No new custom table is needed.

For each application workload, optional Workbook `serviceCheck` declares checkId, checkType, probeResourceId and workspaceResourceId. They must match the configured profile and stamp/workspace allowlist. Root `serviceFreshnessMinutes` defaults to 12 (10–30 allowed), independently of existing guest/host freshness. The Workbook verifies actual AMA `_ResourceId`, workspace, payload identities/type/schema, UUID, timing and result status. Missing, stale, future, malformed or conflicting results cannot become green. Duplicate invocation/check copies collapse; newer invalid attributable results do not fall back to older passing ones.

A configured service failure rolls the workload/parent red; a missing configured result prevents all-good. Operational/metric warnings retain precedence over incomplete evidence. Unconfigured services remain explicitly unassessed. Base guests keep their own operational/metric assessment, not an invented HTTP/SQL application.

Deselecting a service workspace filters observed results, not the declared requirement. The configured check remains Unknown with `Service destination not selected`, preventing its workload and parent from becoming green simply because that destination is hidden.

## Cost, acceptance and disable

Four targets at five minutes produce 1,152 events/day. A 2-KiB serialized payload limit is approximately 2.25 MiB/day before the Event envelope and billing overhead. Measure actual `_BilledSize` in the selected workspace; existing ingestion pricing, retention and query charges apply. This is sizing, not a price quote.

After approved deployment verify **two naturally scheduled cycles** five minutes apart, four exact results per cycle, original-login/nonadministrator assertions, no leftover worker files, credential/certificate cleanup, DCR destination, timestamp/freshness and the fully expanded Workbook query. Mock tests are not live service acceptance. No stopping services or fault injection is required.

Disable only the owned task with installer `-Mode Disable`. It preserves data and monitoring. Separately approved removal should delete only verified owned task/files/certificate, dedicated users/SQL login/test share/marker, setup run commands and dedicated DCR/association. Never remove the existing agent, inherited rules, workload data or ingested history. No automatic broad rollback is implemented.

References: [Task repetition](https://learn.microsoft.com/en-us/powershell/module/scheduledtasks/new-scheduledtasktrigger), [Automation schedule limits](https://learn.microsoft.com/en-us/azure/automation/shared-resources/schedules), [AMA Windows events](https://learn.microsoft.com/en-us/azure/azure-monitor/vm/data-collection-windows-events).
