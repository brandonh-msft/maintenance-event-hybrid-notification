# Private Networked Maintenance Event Handler

When maintenance events need to reach automation on a private network, a public webhook or inbound connection to a worker may not be acceptable. This solution uses a Storage queue between Event Grid and an Azure Automation Hybrid Worker: Event Grid delivers events to the queue, and the worker polls it over a private endpoint. The queue holds messages while the worker is unavailable, up to their expiry. Polling adds delay and delivery can occur more than once.

The deployment creates an example Azure Maintenance Configuration and an Event Grid system topic. After you assign a compatible machine to the configuration, its maintenance pre-events are delivered to the queue. The system topic uses a managed identity to deliver events and write failed deliveries to Blob Storage.

An Azure Automation Hybrid Worker runs a PowerShell 7.6 runbook about every five minutes. The runbook reads messages, writes each complete JSON body to the job output, and then deletes the message. It is an example handler; it does not perform maintenance actions. The configuration is not assigned to a machine by default.

## Architecture and network boundaries

```mermaid
flowchart LR
    subgraph VNET["Private VNet - no inbound access to worker"]
        Operator["VNet-connected operator"]
        QueuePE["Queue Private Endpoint"]
        BlobPE["Blob Private Endpoint"]
        AutomationPE["Automation Private Endpoint"]
        MonitorPE["Azure Monitor Private Endpoint"]
        Worker["Linux Hybrid Worker / PowerShell 7.6"]
        Worker -->|"VM identity / receive + delete"| QueuePE
        Worker -->|"Hybrid Worker control traffic"| AutomationPE
        Operator -->|"Inspect dead letters"| BlobPE
    end
    subgraph AZURE["Azure managed resources and service eventing"]
        Maintenance["Maintenance Configuration<br/>InGuestPatch / unassigned"]
        MaintenanceTopic["Maintenance Event Grid system topic"]
        Queue["Storage Queue: events"]
        Blob["Blob container: deadletter"]
        Automation["Automation / twelve hourly schedules"]
        Logs["Log Analytics / 30 days"]
        Dashboard["Shared Azure dashboard"]
        Maintenance -->|"PreMaintenanceEvent only"| MaintenanceTopic
        MaintenanceTopic -->|"Trusted-service exception / identity / Microsoft backbone"| Queue
        MaintenanceTopic -->|"Failed deliveries / trusted-service exception / identity"| Blob
        MaintenanceTopic -.->|"Diagnostics"| Logs
        Queue -.->|"Diagnostics"| Logs
        Blob -.->|"Diagnostics"| Logs
        Automation -.->|"Job logs and streams"| Logs
        Dashboard -.->|"Authenticated query / public or private"| Logs
    end
    QueuePE --> Queue
    BlobPE --> Blob
    AutomationPE --> Automation
    MonitorPE --> Logs
    Worker --> NAT["Outbound-only NAT Gateway"]
    NAT --> Dependencies["Package repositories / Azure agent dependencies"]
    style VNET stroke-dasharray: 6 4
    style AZURE stroke-dasharray: 6 4
```

**Not every connection uses Private Link.** Event Grid cannot push to Storage through a private endpoint, so storage disables public network access and uses a default-deny firewall with the `AzureServices` trusted-service exception. Event Grid uses its managed identity and HTTPS over Microsoft's backbone/public IP space to deliver and dead-letter events.

The worker accesses the queue and Automation through private endpoints; operators inspect blobs through a private endpoint.

The worker has **no public IP**. Its network security group (NSG) blocks all unsolicited inbound traffic, including SSH. A NAT Gateway allows outbound internet access for packages, VM agents, and management dependencies; it does not restrict outbound traffic to an allowlist. Use Azure VM Run Command to administer the worker. This deployment is not air-gapped: an administrator with Azure Resource Manager (ARM) permissions can run commands on the VM.

### Addressing and name resolution

These private address ranges are sample template defaults only. **Check for overlap with connected networks before use.**

| Network | Address space / behavior |
|---|---|
| VNet | `10.30.0.0/16` |
| Worker subnet | `10.30.0.0/24`; NAT Gateway attached; default outbound access disabled |
| Private endpoint subnet | `10.30.1.0/24`; private endpoint network policies disabled |
| Worker NIC | Dynamic private address; no public IP |
| Worker NSG | Explicit deny-all inbound rule, including traffic from the VNet |

The deployment links these private DNS zones to the VNet and associates each private endpoint with its zone:

| Service | Private DNS zone | Private Link group |
|---|---|---|
| Queue processing | `privatelink.queue.core.windows.net` | `queue` |
| Dead-letter inspection | `privatelink.blob.core.windows.net` | `blob` |
| Automation worker service | `privatelink.azure-automation.net` | `DSCAndHybridWorker` |
| Azure Monitor | `privatelink.monitor.azure.com`, `privatelink.oms.opinsights.azure.com`, `privatelink.ods.opinsights.azure.com`, `privatelink.agentsvc.azure-automation.net`, and the existing Blob zone | `azuremonitor` |

Clients using private endpoints still use the normal service hostnames. Private DNS resolves those names to private endpoint addresses. If a connected network uses custom DNS, configure it to forward these lookups. The deployment does not create a VPN, ExpressRoute gateway, workstation connection, or inbound administration endpoint.

## Resources and authorization

The deployment creates a virtual network (VNet), private DNS zones and endpoints, one Standard LRS StorageV2 account, an Automation account, a Log Analytics workspace, Azure Monitor alerts and dashboard, and a Trusted Launch Ubuntu 22.04 `Standard_B2s` VM. Storage shared-key authorization and anonymous Blob access are **disabled**. The VM uses a Standard SSD OS disk, Secure Boot, vTPM, and password-disabled Linux provisioning. The NAT public IP is a static Standard IP used only for egress.

| Principal | Role | Scope |
|---|---|---|
| Maintenance system topic identity | Storage Queue Data Message Sender | Storage account |
| Maintenance system topic identity | Storage Blob Data Contributor | Storage account |
| Worker VM system identity | Storage Queue Data Message Processor | `events` queue only |
| azd deployment principal | Automation Job Operator | Automation account |
| azd deployment principal | Log Analytics Reader | Log Analytics workspace |
| azd deployment principal | Reader | Shared dashboard |

Event Grid requires account-scoped destination permissions for this setup. Use a dedicated Storage account: the topic identity can send to other queues and manage blobs in the account. The worker's processing role cannot send queue messages or read dead letters. To inspect dead letters, grant an operator **Storage Blob Data Reader** on `deadletter`.

The worker's queue processor role also permits peeking at messages; no separate Queue Data Reader assignment is required for the worker.

The Automation account has no managed identity. The runbook uses the VM's Instance Metadata Service (IMDS) endpoint to get a token for the VM identity.

## Resource names and outputs

The deployment names resources using the azd environment name and a unique suffix where necessary:

| Component | Naming pattern |
|---|---|
| Resource group | `rg-<environment>` |
| Storage account | `st<suffix>` |
| Queue / Blob container | `events` / `deadletter` |
| Automation account | `aa-<suffix>` |
| Hybrid Worker VM | `worker-<suffix>` |
| Hybrid Worker group | `queue-workers` |
| Runbook / runtime | `Receive-QueueMessage` / `Queue-PowerShell76` |
| Maintenance Configuration | `maintenance-<suffix>` |
| Maintenance Event Grid system topic | `maintenance-topic-<suffix>` |
| Maintenance event subscription | `maintenance-premaintenance` |
| Log Analytics workspace | `logs-<suffix>` |
| Shared portal dashboard | `dashboard-<suffix>` |

You can get the generated resource IDs and data-plane endpoints from the selected environment with `azd env get-values --output json`.

## Repository contents

The main files are:

| File | Purpose |
|---|---|
| `azure.yaml` | Infrastructure-only azd project and provisioning hooks |
| `infra/main.bicep` | Subscription deployment, isolated resource group, exported outputs |
| `infra/main.parameters.json` | azd environment-to-Bicep parameter substitution |
| `infra/resources.bicep` | Storage, identities, RBAC, networking, Automation, VM, bootstrap |
| `infra/event-subscriptions.bicep` | Event Grid queue subscriptions and dead-letter destinations |
| `infra/monitoring.bicep` | Workspace, private ingestion, diagnostics, alerts, and shared dashboard |
| `infra/worker-bootstrap.sh` | Wait for cloud-init, install PowerShell 7.6, configure worker runtime path |
| `infra/wait-automation-private-link.sh` | Wait for private Automation DNS and HTTPS before worker activation |
| `scripts/configure-azd.ps1` | Validate environment settings and prepare the provisioning public key |
| `scripts/postprovision-azd.ps1` | Obtain an ARM token and invoke authenticated worker configuration |
| `scripts/configure-event-subscriptions.ps1` | Deploy Event Grid subscriptions with bounded authorization-propagation retries |
| `scripts/configure-queue-worker.ps1` | Register worker, install extension, publish runtime/runbook, bind schedules |
| `scripts/send-test-event.ps1` | Publish an Entra-authenticated sample event |
| `runbooks/Receive-QueueMessage.ps1` | Receive, validate, output, and delete queue messages |
| `tests/*.Tests.ps1` | Provisioning-key, worker/schedule, receiver, and publisher regression tests |
| `.gitignore` | Exclude local azd state, environment files, and generated test reports |


## Deploy with azd

Install Azure CLI, azd, PowerShell 7.4+, and OpenSSH `ssh-keygen`. Sign in with access to the target subscription. You need permission to deploy resources and assign Azure role-based access control (RBAC) roles. For example, use subscription-scoped Contributor plus Role Based Access Control Administrator, or Owner. Creating the resource group requires subscription-level access.

Deployment machine needs only ARM access, but not access to the private data endpoints, to provision the deployment. The `Microsoft.Compute`, `Microsoft.Network`, `Microsoft.Storage`, `Microsoft.EventGrid`, `Microsoft.Automation`, and `Microsoft.Maintenance` resource providers need to be registered beforehand.

Pester 5 is needed only if you want to run the local regression tests.

### 1. Sign in

```powershell
az login
```

The postprovision hook gets an ARM token through Azure CLI. The signed-in CLI account must have access to the target subscription.

### 2. Provision

```powershell
azd up
```

For a new deployment, follow the prompts to choose an environment name, subscription, and location. Use a new environment rather than reusing an older deployment. Incremental deployments do not remove old resources or stop their schedules. 

`azd up` and `azd provision` run hooks to prepare parameters and configure the worker. `azd provision --preview` skips those hooks, so it cannot preview a new environment until the generated parameters exist. You can preview an existing environment, but the next provision may regenerate its maintenance start time. The preview also excludes the Event Grid subscriptions, which the postprovision hook deploys.

Check permissions, regional VM capacity, quotas, and costs before provisioning. A failed deployment can leave resources that incur charges. Fix the error and rerun provisioning in the same environment.

There are no azd application services to package or deploy. The `postprovision` hook deploys the Event Grid subscriptions, registers the Hybrid Worker, publishes `Receive-QueueMessage` into the `Queue-PowerShell76` runtime, and connects it to the schedules. The `preup` and `preprovision` hooks generate a Linux provisioning key if needed, save only its public key in azd, and delete the temporary private key. The `preup` hook runs before `azd up` resolves infrastructure parameters. It does not open SSH access.

| Phase | Actions |
|---|---|
| `preup` / `preprovision` | Validate the environment name; generate or reuse the SSH public key; set the next Sunday 02:00 UTC maintenance-window start; remove optional key comments for safe JSON substitution |
| Bicep provisioning | Create `rg-<environment>`, managed services, RBAC, private endpoints/DNS, NAT, VM, and PowerShell bootstrap extension |
| `postprovision` | Deploy Event Grid subscriptions, register `queue-workers`, install the Hybrid Worker extension, create the runtime/runbook, publish content, and create twelve schedule bindings |

The deployment creates an unassigned InGuestPatch Maintenance Configuration and an Event Grid system topic. Its subscription filters for `Microsoft.Maintenance.PreMaintenanceEvent`, sends events to the `events` queue, and uses the `deadletter` container.

New role assignments may take time to take effect. The hook retries Event Grid managed-identity authorization errors with a limited backoff. Other deployment errors fail immediately. If access still has not propagated after the retries, provisioning fails with the underlying error.

The bootstrap waits up to ten minutes for cloud-init and keeps apt signature verification enabled. It installs the latest available `7.6.*` PowerShell package and sets `powershell_7_6_path=/usr/bin/pwsh` for the worker service.

The Hybrid Worker extension uses the Automation account's Hybrid Service URL. Before the postprovision hook installs the extension, the bootstrap waits for the private DNS links and zone groups. It then checks that the service hostname resolves only to the `10.30.1.0/24` private endpoint subnet and responds over HTTPS. The check makes up to 60 attempts, five seconds apart, with a ten-second limit per HTTPS request. It checks connectivity, not worker registration.

When runbook content has not changed, provisioning reuses the worker registration, runtime, twelve schedules, and binding IDs. If content has changed, the hook publishes it and restores the polling bindings. Publishing removes those bindings, so the hook avoids publishing unchanged content. It fails if it finds conflicting configuration. Existing schedule start times stay the same; new schedules start at least six minutes ahead.

On a new deployment, Event Grid can validate its destination before the RBAC roles take effect. If **Managed Identity Authorization Error** persists after the retries, check that the correct roles exist, allow time for propagation, and rerun provisioning. Do not broaden permissions or enable public Storage access to bypass the error.

### 3. Read deployment outputs

```powershell
$values = azd env get-values --output json |
    ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'Could not load deployment outputs.' }
$values | Select-Object AZURE_RESOURCE_GROUP, QUEUE_ENDPOINT,
    DEADLETTER_CONTAINER_ENDPOINT, AUTOMATION_ACCOUNT_RESOURCE_ID,
    WORKER_VM_RESOURCE_ID, WORKER_GROUP_NAME,
    MAINTENANCE_CONFIGURATION_RESOURCE_ID, MAINTENANCE_SYSTEM_TOPIC_RESOURCE_ID,
    LOG_ANALYTICS_WORKSPACE_RESOURCE_ID, DASHBOARD_RESOURCE_ID
```

| azd setting / output | Meaning |
|---|---|
| `AZURE_ENV_NAME` | Environment name, 3-40 characters; determines `rg-<environment>` |
| `AZURE_SUBSCRIPTION_ID` | Deployment subscription; also used by the ARM-token hook |
| `AZURE_LOCATION` | Resource group and workload region |
| `WORKER_SSH_PUBLIC_KEY` | Generated/reused RSA or Ed25519 public key; no private key is retained |
| `AZURE_RESOURCE_GROUP` | Isolated deployment resource group |
| `STORAGE_ACCOUNT_NAME`, `STORAGE_ACCOUNT_RESOURCE_ID` | Storage identifiers for operations and role scoping |
| `QUEUE_ENDPOINT`, `DEADLETTER_CONTAINER_ENDPOINT` | Private data-plane URLs |
| `AUTOMATION_ACCOUNT_RESOURCE_ID` | Automation account ARM ID |
| `WORKER_VM_RESOURCE_ID`, `WORKER_GROUP_NAME` | Worker VM ARM ID and runbook execution group |
| `MAINTENANCE_CONFIGURATION_RESOURCE_ID` | InGuestPatch configuration ID for an explicitly chosen future VM assignment |
| `MAINTENANCE_SYSTEM_TOPIC_RESOURCE_ID` | Event Grid system topic ARM ID |
| `LOG_ANALYTICS_WORKSPACE_RESOURCE_ID` | Log Analytics workspace ARM ID |
| `DASHBOARD_RESOURCE_ID` | Shared Azure portal dashboard ARM ID |

**Costs:**
- VM/disk
- NAT Gateway/public egress IP
- private endpoints
- Storage
- Event Grid
- Automation runtime
- Log Analytics ingestion/retention
- metric alerts
NAT Gateway and private endpoints have hourly charges even when idle. Storage request logs and runbook output can generate substantial Log Analytics volume.

## Dev/Test

The deployment also creates an Event Grid custom topic for testing without assigning a machine to the Maintenance Configuration. Its `queue-worker` subscription sends all event types to the same `events` queue and uses the same `deadletter` container. It does not forward events through the maintenance system topic. Both topic identities have account-scoped Storage permissions, so use a dedicated account.

The topic is always deployed as `topic-<suffix>`. The `TOPIC_RESOURCE_ID` and `TOPIC_ENDPOINT` azd outputs identify it and its publishing URL. Its private endpoint uses the `privatelink.eventgrid.azure.net` DNS zone and `topic` Private Link group. The deployment has five private endpoints in total, including this one.

| Principal | Role | Scope |
|---|---|---|
| Dev/Test topic system identity | Storage Queue Data Message Sender | Storage account |
| Dev/Test topic system identity | Storage Blob Data Contributor | Storage account |
| Worker VM system identity | EventGrid Data Sender | Dev/Test topic |
| azd deployment principal | EventGrid Data Sender | Dev/Test topic |

The dashboard and diagnostic settings include the custom topic. It also has alerts for delivery failures, dead letters, and dropped events. These alerts, the topic, and its private endpoint can incur charges.

### Publish a test event

Publishing requires an Entra token and **EventGrid Data Sender** on the Dev/Test topic. The topic accepts public connections, but not key authentication. The deployment grants the role to the identity used by azd. If Azure CLI uses a different identity, grant that identity the role separately. Subscription Owner alone does not grant permission to publish events.

A connected publisher can instead use the topic's private endpoint and private DNS. Reprovisioning with another azd identity adds a role assignment without removing earlier assignments. Remove access when a deployer no longer needs it.

From a workstation with Azure CLI signed in as the authorized publisher:

```powershell
$values = azd env get-values --output json |
    ConvertFrom-Json
.\scripts\send-test-event.ps1 -TopicEndpoint $values.TOPIC_ENDPOINT `
    -Message 'Event Grid to queue test'
```

On the provisioned worker, the same helper supports `-UseManagedIdentity`. For an ARM-only workstation, run the helper on the worker with Azure VM Run Command without opening ingress:

```powershell
$values = azd env get-values --output json |
    ConvertFrom-Json
$script = Get-Content .\scripts\send-test-event.ps1 -Raw
$command = "& {`n$script`n} -TopicEndpoint '$($values.TOPIC_ENDPOINT)' -UseManagedIdentity"
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
az vm run-command invoke --ids $values.WORKER_VM_RESOURCE_ID `
    --command-id RunShellScript `
    --scripts "pwsh -NoLogo -NoProfile -EncodedCommand $encoded"
if ($LASTEXITCODE -ne 0) { throw 'VM Run Command request failed.' }
```

Check the script's stdout and stderr as well as Run Command's request exit status. This sends a **real event**, not a dry run. The helper posts a one-element Event Grid schema array with type `Debug.Message`, a unique ID, UTC timestamp, and the supplied message. The queue subscription accepts all event types. If publishing returns HTTP 403, check the Entra token audience, EventGrid Data Sender assignment, and role propagation. For private clients, also check private DNS and connectivity.

To start the runbook immediately, run the following from the same PowerShell session. It uses the Azure CLI identity to create a job on the Hybrid Worker; it does not publish an event. The deployment grants the azd identity **Automation Job Operator** on the Automation account. If Azure CLI uses a different identity, grant it access separately. This role can create and manage jobs for **all runbooks** in the account and read their output. Reprovisioning with another azd identity does not remove earlier assignments.

```powershell
$valuesJson = azd env get-values --output json
if ($LASTEXITCODE -ne 0) { throw 'Could not load deployment outputs.' }
$values = $valuesJson | ConvertFrom-Json
$tokenText = az account get-access-token --subscription $values.AZURE_SUBSCRIPTION_ID `
    --resource https://management.azure.com/ --query accessToken --output tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($tokenText)) {
    throw 'Could not obtain an Azure Resource Manager token from Azure CLI.'
}
$token = ConvertTo-SecureString $tokenText.Trim() -AsPlainText -Force
Remove-Variable tokenText
$jobId = [guid]::NewGuid().ToString()
$jobPath = "https://management.azure.com$($values.AUTOMATION_ACCOUNT_RESOURCE_ID)/jobs/$jobId"
$jobUri = "$jobPath`?api-version=2024-10-23"
$body = @{
    properties = @{
        runbook = @{ name = 'Receive-QueueMessage' }
        runOn = $values.WORKER_GROUP_NAME
        parameters = @{ QueueEndpoint = $values.QUEUE_ENDPOINT }
    }
} | ConvertTo-Json -Depth 5
Invoke-RestMethod -Method Put -Uri $jobUri -Authentication Bearer -Token $token `
    -ContentType 'application/json' -Body $body -ErrorAction Stop |
    Select-Object name, @{ Name = 'Status'; Expression = { $_.properties.status } }
```

The job processes and deletes **real queue messages**. A scheduled job may consume the test event first. Run this in the same session to check the job status; once it is `Completed`, run the output command. An empty queue produces no Output. You can inspect failed or suspended jobs in the Automation account. The following command gets the status of the job that was kicked off by the previous:

```powershell
$job = Invoke-RestMethod -Method Get -Uri $jobUri -Authentication Bearer -Token $token -ErrorAction Stop
$job.properties | Select-Object status, exception
if ($job.properties.status -eq 'Completed') {
    (Invoke-WebRequest -Method Get -Uri "$jobPath/output?api-version=2024-10-23" `
        -Authentication Bearer -Token $token -ErrorAction Stop).Content
}
```

## Polling and delivery guarantees

Azure Automation's shortest native schedule interval is one hour. Twelve hourly UTC schedules, `queue-every5-00` through `queue-every5-55`, start jobs roughly five minutes apart. Platform or worker delays can change the actual start times. When the worker is unavailable, no messages are consumed.

Each scheduled run receives at most 128 messages in batches of up to 32. It stops fetching messages after three minutes and uses a ten-minute visibility timeout. It accepts raw JSON or Base64-encoded JSON and parses Storage's XML response from its byte stream, including a UTF-8 byte order mark (BOM). The runbook validates each body, writes it to Output, and deletes the message using its pop receipt. It requires `QueueEndpoint` and accepts `MaxMessages` (1-1,024; default 128). Scheduled bindings pass the queue endpoint and use the default limit.

Failures are reported, and undeleted messages become visible again. Delivery is **at least once**: if a run fails after Output but before deletion, another run can process the message again. Any side effects added to the runbook must handle duplicate messages safely.

## Dead letters

Each event subscription uses the topic's `SystemAssigned` identity for delivery and for dead lettering to the private account's `deadletter` Blob container. Storage Queue messages have a 64-KiB size limit; keep events comfortably below that limit, including Event Grid metadata and encoding overhead. Event Grid retries delivery for up to 30 attempts or 1,440 minutes (whichever is reached first), then dead-letters eligible failed deliveries. Some nonretryable errors are dead-lettered sooner. Dead-letter writes are asynchronous; if the dead-letter destination remains inaccessible, events can ultimately be dropped.

**Dead lettering only covers Event Grid delivery failures.** Once Storage accepts a message, Event Grid has finished delivery. If the runbook later fails, the message does not go to Blob. It stays in the queue until processing succeeds or its one-day time to live (TTL) expires and Storage deletes it. There is no automatic quarantine or replay for messages the runbook cannot process.

Inspect dead-letter blobs through Blob Private Link using an authorized operator. Files are JSON arrays under topic/subscription/date paths. In the observed delivery format, each entry contains the original event fields alongside `deadLetterReason`, `deliveryAttempts`, and `lastDeliveryOutcome`; there is no separate `event` wrapper. Fix the destination or permissions before replaying. Replay creates another delivery and may repeat side effects. No lifecycle deletion policy is configured for dead letters.

From a VNet-connected workstation, an operator with **Storage Blob Data Reader** on the container can list and download records using Entra authentication:

```powershell
$values = azd env get-values --output json |
    ConvertFrom-Json
az storage blob list --account-name $values.STORAGE_ACCOUNT_NAME `
    --container-name deadletter --auth-mode login --output table
if ($LASTEXITCODE -ne 0) { throw 'Dead-letter listing failed.' }
az storage blob download --account-name $values.STORAGE_ACCOUNT_NAME `
    --container-name deadletter --name '<blob-name-from-list>' `
    --file '.\deadletter.json' --auth-mode login
if ($LASTEXITCODE -ne 0) { throw 'Dead-letter download failed.' }
```

The worker's queue processor role does not grant Blob reads. The deployment does not grant an operator role automatically or retain a proof-only reader assignment.

## Maintenance pre-events

The deployment creates `maintenance-<suffix>` with the `InGuestPatch` scope and a recurring four-hour window starting Sunday at 02:00 UTC. It includes **Critical** and **Security** patches for Linux and Windows; the Maintenance service requires these classifications together. The reboot setting is **IfRequired**. The preprovision hook picks a Sunday start at least six hours away and saves it in the selected azd environment. Reprovisioning moves the start to the next suitable Sunday.

`maintenance-topic-<suffix>` is an Event Grid **system topic** for that Maintenance Configuration. Its `maintenance-premaintenance` subscription accepts only `Microsoft.Maintenance.PreMaintenanceEvent` and uses the system topic's managed identity to deliver messages to `events`. It uses the same identity to write failed deliveries to `deadletter`. The runbook outputs each complete event without changing its type.

**No VM is assigned to this Maintenance Configuration.** Creating the configuration and system topic does not patch a VM or generate a real pre-maintenance event. An operator must assign a compatible machine before maintenance can run. Assignment enables the configured Critical and Security guest patches and may reboot the machine when required. Do not assign a production VM just to test event delivery. The included worker VM is not assigned.

VM assignment is a separate operator decision. Use the `MAINTENANCE_CONFIGURATION_RESOURCE_ID` azd output to find the configuration when reviewing an assignment. The deployment does not select a target VM.

Maintenance events use the documented Event Grid schema, including `eventType`, `eventTime`, maintenance correlation/configuration IDs, and the scheduled start/end times. Azure raises `PreMaintenanceEvent` before a maintenance job starts. Verify the exact notification lead time and event behavior for the assigned resource type before using the event as a hard coordination deadline.

## Operations and troubleshooting

Open **Dashboard** in the Azure portal and select the shared **Maintenance queue monitoring** dashboard in the deployment resource group. Its tiles show the last 24 hours of runbook jobs and streams, Event Grid failures and delivery metrics, Storage requests, worker platform metrics, queue message counts and activity, and Hybrid Worker pings.

Use **Monitor > Alerts** to see fired alerts; the dashboard does not list them. The maintenance system topic has alerts for delivery failures, dead letters, and dropped events. Another alert covers failed or suspended queue receiver jobs. The rules check every five minutes, but have no action group or notification recipient. A delivery failure alert can fire during a retry that later succeeds.

The workspace keeps logs for **30 days**. Diagnostic settings export Event Grid publish and delivery logs, Storage Queue and Blob read/write/delete logs, Automation job logs and streams, NSG events and rule counters, and supported platform metrics. Event Grid and Storage use resource-specific tables; Automation uses `AzureDiagnostics`.

Automation Output contains the **complete event payload**, which is copied to the workspace. Anyone who can read the relevant workspace logs or dashboard tiles can read those payloads. Limit access and avoid publishing sensitive test data. Logs can be retained and billed after the source event is gone.

Dashboard viewers need both access to the dashboard and permission to query the workspace. The tiles query in workspace context, not resource context:

| Purpose | Role | Scope |
|---|---|---|
| View the shared dashboard | Reader | Dashboard resource |
| Run the dashboard's log queries | Log Analytics Reader | Log Analytics workspace |
| View alert rules and fired alerts | Monitoring Reader | Deployment resource group |

These are viewer permissions, not deployment permissions. An inherited role with the same permissions also works. The deployment assigns the first two roles to the azd identity using the automatically supplied `AZURE_PRINCIPAL_ID`. If you use a different identity in the portal, grant it access separately. Reprovisioning with another identity adds assignments without removing earlier ones. Remove access when a deployer no longer needs it. Workspace-wide log access includes complete runbook event payloads.

The workspace blocks public ingestion but allows authenticated public queries. This lets authorized users view dashboard tiles without a VNet connection. The public query endpoint still requires Entra authentication and Azure RBAC. Azure resource diagnostics use a Microsoft-managed channel.

The Azure Monitor Private Link Scope also allows private access from connected networks and uses Open mode for other Azure Monitor resources. Connected clients need private DNS and may need browser Local Network Access permission. The template does not connect your workstation to the VNet.

An HTTP 403 can indicate missing RBAC or network isolation. In particular, `NspValidationFailedError` indicates a network or security perimeter rejection; additional roles will not fix it. Organization policy can still block public queries even though this template enables them.

An empty tile does **not** mean the system is healthy. Data may not exist yet, ingestion may be delayed, or metric export may lag. The queue message count graph shows an account-wide depth metric sampled hourly or slower. It can be empty or miss a message that arrives and is processed between samples; it is not a five-minute backlog check. The separate queue activity graph counts successful `PutMessage` and `DeleteMessage` requests for the `events` queue from Storage logs. It shows activity, not queue depth, and can also lag.

VM platform metrics and Hybrid Worker pings do not include guest OS logs or an alert for missing heartbeats. Investigate stopped or queued jobs manually. The deployment does not configure Azure Monitor Agent, guest log collection, end-to-end traces, Application Insights, or subscription-wide Activity Log export. The Activity Log is still available in the portal. NAT Gateway and private endpoint platform metrics are available in Metrics Explorer, but diagnostic settings do not export them.

For example, list recent jobs through ARM without opening any data-plane endpoint:

```powershell
$values = azd env get-values --output json |
    ConvertFrom-Json
$jobsUrl = "https://management.azure.com$($values.AUTOMATION_ACCOUNT_RESOURCE_ID)/jobs?api-version=2024-10-23"
az rest --method get --url $jobsUrl `
    --query 'value[].{Job:name,Status:properties.status,Start:properties.startTime,Worker:properties.runOn}' `
    --output table
if ($LASTEXITCODE -ne 0) { throw 'Automation job listing failed.' }
```

ARM can return collections in pages; follow `nextLink` for the full history. Use **Automation account > Runbooks > Receive-QueueMessage > Jobs** for the full job Output/Error streams. A healthy empty-queue run completes without Output.

| Symptom | Check |
|---|---|
| Destination validation reports managed-identity authorization failure | Confirm the relevant topic's account-scoped sender/contributor roles, allow RBAC propagation, then rerun provisioning |
| Worker cannot read/delete messages | Queue hostname must resolve privately; verify the VM identity has queue-scoped Message Processor |
| Worker queue peek returns 403 | Check that the queue hostname resolves to the queue private endpoint, its DNS zone group is present, and `privatelink.queue.core.windows.net` is linked to the worker VNet. Check the VM identity's queue-scoped Message Processor role and allow time for role propagation. |
| Jobs remain queued or stop running | VM power state, Hybrid Worker extension status, `queue-workers` registration, twelve enabled schedules, and PowerShell runtime path |
| No maintenance pre-event appears | Confirm a compatible VM is assigned, its maintenance window is upcoming, the system topic is active, and the event subscription includes only `Microsoft.Maintenance.PreMaintenanceEvent` |
| Bootstrap extension fails during package installation | Cloud-init completion, NAT egress, repository availability, and extension logs; do not disable apt signature checks |
| Bootstrap reports Automation private DNS or HTTPS is not ready | Check the Automation private endpoint approval, DNS zone group, VNet link, and VM connectivity. Private Link changes can take time to take effect; retry the bootstrap after fixing the cause. |
| Hybrid Worker extension reports `No section: 'registration-metadata'` | An earlier failed activation may have left an empty `worker.conf`. See the troubleshooting guidance below; do not remove a nonempty registration. |
| Dead letter has not appeared | Event Grid retry backoff and asynchronous Blob writes; TTL expiry is checked at the next delivery attempt, not by an exact timer |
| Run Command request succeeds but the action did not | Inspect script stdout/stderr; ARM request success alone does not establish script success |
| A job fails on one message repeatedly | Correct the JSON/consumer failure before its one-day queue TTL; no consumer poison-message quarantine exists |

### Incomplete worker registration

If activation reports a missing `registration-metadata` section, inspect the Hybrid Worker extension logs and private DNS/HTTPS connectivity. An earlier failure may leave an empty `worker.conf`; do not remove a nonempty registration or change a running worker. After correcting the underlying issue, rerun `azd provision`. If the extension remains in a failed state, inspect its logs and follow the current Azure Automation recovery guidance before retrying.

This demo has one worker, so a VM outage stops consumption. It has no backup worker, automatic poison-message handling, replay service, backup policy, dead-letter retention policy, or application-side duplicate handling.

### Deployment verification

After provisioning, send a sample event using the [Dev/Test instructions](#devtest) and inspect the scheduled job output. Check private DNS resolution and verify that public Storage data-plane access is rejected. Test dead lettering separately if needed; the default retry policy can delay delivery to the dead-letter container.

## Local checks

Run these from the repository root with Pester 5 and Bash available (Git Bash on Windows):

```powershell
Invoke-Pester -Path .\tests -Output Detailed
az bicep build --file .\infra\main.bicep --stdout | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Bicep compilation failed.' }
git diff --check
```

Tests cover identity and token selection, message decoding, output-before-delete failure behavior, endpoint validation, publishing format, key normalization, and reuse of schedules and worker setup. They mock Azure operations: they do not deploy resources or publish real messages. The publisher examples above do send real events.

## Teardown

Deleting this environment's resource group removes its worker, schedules, queue messages, and dead letters. Review and export any data you need first. Stopping or deallocating the VM does not stop NAT Gateway or private endpoint charges. Old environments are not cleaned up automatically.

When you explicitly intend to destroy the selected deployment, use `azd down` and review its confirmation prompts. Keep local azd state until teardown or a deliberate handoff is complete. Do not delete another environment as part of redeploying this solution.

## References

- [Event Grid managed-identity delivery](https://learn.microsoft.com/azure/event-grid/deliver-events-using-managed-identity)
- [Destination and dead-letter identity setup](https://learn.microsoft.com/azure/event-grid/managed-service-identity)
- [Retry and dead-letter behavior](https://learn.microsoft.com/azure/event-grid/delivery-and-retry)
- [Automation schedules](https://learn.microsoft.com/azure/automation/shared-resources/schedules)
- [Maintenance Configuration event schema](https://learn.microsoft.com/azure/event-grid/event-schema-maintenance-configuration)
- [Azure Update Manager pre/post maintenance events](https://learn.microsoft.com/azure/update-manager/pre-post-events-schedule-maintenance-configuration)
- [Maintenance Configuration ARM resource](https://learn.microsoft.com/azure/templates/microsoft.maintenance/2023-04-01/maintenanceconfigurations)
- [Maintenance Configurations with Azure CLI](https://learn.microsoft.com/azure/virtual-machines/maintenance-configurations-cli)
