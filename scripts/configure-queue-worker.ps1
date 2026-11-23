#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$AutomationAccountResourceId,
    [Parameter(Mandatory)][string]$QueueEndpoint,
    [Parameter(Mandatory)][string]$WorkerVmResourceId,
    [Parameter(Mandatory)][string]$WorkerGroupName,
    [Parameter(Mandatory)][securestring]$ArmAccessToken
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Invoked by postprovision-azd.ps1 after its authenticated ARM helper is available.
function Get-ArmCollection {
    param([Parameter(Mandatory)][string]$Path)
    do {
        $page = Invoke-ArmJson -Method GET -Path $Path
        foreach ($item in $page['value']) { $item }
        $Path = if ($page['nextLink']) { ([uri]$page['nextLink']).PathAndQuery } else { '' }
    } while ($Path)
}

if ($AutomationAccountResourceId -notmatch '^/subscriptions/[^/]+/resourceGroups/([^/]+)/providers/Microsoft\.Automation/automationAccounts/([^/]+)$') {
    throw 'Invalid Automation Account resource ID.'
}
$api = 'api-version=2024-10-23'
$account = Invoke-ArmJson -Method GET -Path "$AutomationAccountResourceId`?$api"
$groupPath = "$AutomationAccountResourceId/hybridRunbookWorkerGroups/$WorkerGroupName"
$group = Invoke-ArmJson -Method GET -Path "$groupPath`?$api" -AllowNotFound
if ($null -eq $group) {
    Invoke-ArmJson -Method PUT -Path "$groupPath`?$api" -Body @{ properties = @{} } | Out-Null
}
$workers = @(Get-ArmCollection -Path "$groupPath/hybridRunbookWorkers?$api")
if (@($workers | Where-Object { $_['properties']['vmResourceId'] -eq $WorkerVmResourceId }).Count -eq 0) {
    $workerId = [guid]::NewGuid().ToString()
    Invoke-ArmJson -Method PUT -Path "$groupPath/hybridRunbookWorkers/$workerId`?$api" -Body @{
        properties = @{ vmResourceId = $WorkerVmResourceId }
    } | Out-Null
}

$extensionPath = "$WorkerVmResourceId/extensions/HybridWorker?api-version=2024-07-01"
$extension = Invoke-ArmJson -Method GET -Path $extensionPath -AllowNotFound
$serviceUrl = $account['properties']['automationHybridServiceUrl']
if ([string]::IsNullOrWhiteSpace($serviceUrl)) { throw 'Automation did not expose its Hybrid Worker service URL.' }
if ($null -eq $extension) {
    $vm = Invoke-ArmJson -Method GET -Path "$WorkerVmResourceId`?api-version=2024-07-01"
    Invoke-ArmJson -Method PUT -Path $extensionPath -Body @{
        location = $vm['location']
        properties = @{
            publisher = 'Microsoft.Azure.Automation.HybridWorker'
            type = 'HybridWorkerForLinux'
            typeHandlerVersion = '1.1'
            autoUpgradeMinorVersion = $true
            enableAutomaticUpgrade = $true
            settings = @{ AutomationAccountURL = $serviceUrl }
        }
    } | Out-Null
} elseif ($extension['properties']['publisher'] -ne 'Microsoft.Azure.Automation.HybridWorker' -or
    $extension['properties']['type'] -ne 'HybridWorkerForLinux' -or
    $extension['properties']['settings']['AutomationAccountURL'] -ne $serviceUrl) {
    throw 'The existing worker extension targets a different Automation account or worker type.'
}
for ($attempt = 0; $attempt -lt 60; $attempt++) {
    $extension = Invoke-ArmJson -Method GET -Path $extensionPath
    $extensionState = $extension['properties']['provisioningState']
    if ($extensionState -eq 'Succeeded') { break }
    if ($extensionState -in @('Failed', 'Canceled')) { throw "Hybrid Worker extension provisioning $extensionState. Inspect its VM extension logs." }
    Start-Sleep -Seconds 10
}
if ($extensionState -ne 'Succeeded') { throw 'Hybrid Worker extension did not finish provisioning within ten minutes.' }

$runtimeName = 'Queue-PowerShell76'
$runtimePath = "$AutomationAccountResourceId/runtimeEnvironments/$runtimeName`?$api"
$runtime = Invoke-ArmJson -Method GET -Path $runtimePath -AllowNotFound
if ($null -eq $runtime) {
    Invoke-ArmJson -Method PUT -Path $runtimePath -Body @{
        location = $account['location']
        properties = @{ runtime = @{ language = 'PowerShell'; version = '7.6' }; defaultPackages = @{} }
    } | Out-Null
} elseif ($runtime['properties']['runtime']['language'] -ne 'PowerShell' -or
    $runtime['properties']['runtime']['version'] -ne '7.6') {
    throw 'The queue runtime exists with a different language or version.'
}
$runbookName = 'Receive-QueueMessage'
$runbookPath = "$AutomationAccountResourceId/runbooks/$runbookName"
# Az.Automation's legacy import API cannot update a custom-runtime runbook.
$existingRunbook = Invoke-ArmJson -Method GET -Path "$runbookPath`?$api" -AllowNotFound
if ($null -eq $existingRunbook) {
    Invoke-ArmJson -Method PUT -Path "$runbookPath`?$api" -Body @{
        location = $account['location']
        properties = @{
            runbookType = 'PowerShell'
            runtimeEnvironment = $runtimeName
            logVerbose = $false
            logProgress = $false
        }
    } | Out-Null
} elseif ($existingRunbook['properties']['runbookType'] -ne 'PowerShell' -or
    $existingRunbook['properties']['runtimeEnvironment'] -ne $runtimeName) {
    throw 'The queue runbook exists with a different type or runtime environment.'
}
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\runbooks\Receive-QueueMessage.ps1') -Raw
$publishedSource = $null
if ($null -ne $existingRunbook -and $existingRunbook['properties']['state'] -eq 'Published') {
    $response = Invoke-WebRequest -Method Get -Uri "https://management.azure.com$runbookPath/content?$api" `
        -Authentication Bearer -Token $ArmAccessToken -TimeoutSec 60 -ErrorAction Stop
    $reader = [System.IO.StreamReader]::new($response.RawContentStream)
    try { $publishedSource = $reader.ReadToEnd() } finally { $reader.Dispose() }
}
# Publishing resets schedule bindings; leave unchanged published content alone.
if ($publishedSource -cne $source) {
    Invoke-WebRequest -Method Put -Uri "https://management.azure.com$runbookPath/draft/content?$api" `
        -Authentication Bearer -Token $ArmAccessToken -ContentType 'text/plain; charset=utf-8' `
        -Body $source -TimeoutSec 60 -ErrorAction Stop | Out-Null
    Invoke-ArmJson -Method POST -Path "$runbookPath/publish?$api" | Out-Null
    for ($attempt = 0; $attempt -lt 12; $attempt++) {
        $runbook = Invoke-ArmJson -Method GET -Path "$runbookPath`?$api"
        if ($runbook['properties']['state'] -eq 'Published') { break }
        Start-Sleep -Seconds 5
    }
    if ($runbook['properties']['state'] -ne 'Published') { throw 'The queue runbook did not finish publishing within 60 seconds.' }
}

$schedules = @(Get-ArmCollection -Path "$AutomationAccountResourceId/schedules?$api")
$links = @(Get-ArmCollection -Path "$AutomationAccountResourceId/jobSchedules?$api")
$earliest = [DateTimeOffset]::UtcNow.AddMinutes(6)
$hour = [DateTimeOffset]::new($earliest.Year, $earliest.Month, $earliest.Day, $earliest.Hour, 0, 0, [TimeSpan]::Zero)
foreach ($offset in 0..11) {
    $scheduleName = 'queue-every5-{0:d2}' -f ($offset * 5)
    $existing = @($schedules | Where-Object { $_['name'] -eq $scheduleName })
    if ($existing.Count -eq 0) {
        $start = $hour.AddMinutes($offset * 5)
        if ($start -lt $earliest) { $start = $start.AddHours(1) }
        Invoke-ArmJson -Method PUT -Path "$AutomationAccountResourceId/schedules/$scheduleName`?$api" -Body @{
            properties = @{
                frequency = 'Hour'
                interval = 1
                isEnabled = $true
                startTime = $start.ToString('o')
                timeZone = 'UTC'
                description = 'One of twelve hourly offsets providing a five-minute queue polling cadence.'
            }
        } | Out-Null
    } elseif ($existing[0]['properties']['frequency'] -ne 'Hour' -or
        $existing[0]['properties']['interval'] -ne 1 -or
        -not $existing[0]['properties']['isEnabled'] -or
        [DateTimeOffset]::Parse($existing[0]['properties']['startTime']).Minute -ne ($offset * 5) -or
        $existing[0]['properties']['timeZone'] -notin @('UTC', 'Etc/UTC')) {
        throw "Schedule '$scheduleName' exists with a different cadence or is disabled."
    }

    $existingLinks = @($links | Where-Object {
        $_['properties']['runbook']['name'] -eq $runbookName -and
        $_['properties']['schedule']['name'] -eq $scheduleName
    })
    if ($existingLinks.Count -gt 1) { throw "Schedule '$scheduleName' has duplicate polling runbook links." }
    if ($existingLinks.Count -eq 1) {
        # List responses omit parameters; fetch the individual binding before comparing.
        $linkId = $existingLinks[0]['properties']['jobScheduleId']
        $link = Invoke-ArmJson -Method GET -Path "$AutomationAccountResourceId/jobSchedules/$linkId`?$api"
        $properties = $link['properties']
        if ($properties['runOn'] -ne $WorkerGroupName -or $properties['parameters']['QueueEndpoint'] -ne $QueueEndpoint) {
            throw "Schedule '$scheduleName' targets a different worker group or queue."
        }
    } else {
        $linkId = [guid]::NewGuid().ToString()
        Invoke-ArmJson -Method PUT -Path "$AutomationAccountResourceId/jobSchedules/$linkId`?$api" -Body @{
            properties = @{
                schedule = @{ name = $scheduleName }
                runbook = @{ name = $runbookName }
                runOn = $WorkerGroupName
                parameters = @{ QueueEndpoint = $QueueEndpoint }
            }
        } | Out-Null
    }
}
