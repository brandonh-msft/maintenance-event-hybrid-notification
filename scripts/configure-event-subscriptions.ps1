#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$TopicResourceId,
    [Parameter(Mandatory)][string]$MaintenanceSystemTopicResourceId,
    [Parameter(Mandatory)][string]$StorageAccountName
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$resourcePrefix = '^/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft\.EventGrid/' -f `
    [regex]::Escape($SubscriptionId), [regex]::Escape($ResourceGroupName)
if ($TopicResourceId -notmatch "${resourcePrefix}topics/([^/]+)$") {
    throw 'The Dev/Test topic resource ID is not in the selected subscription and resource group.'
}
$topicName = $Matches[1]
if ($MaintenanceSystemTopicResourceId -notmatch "${resourcePrefix}systemTopics/([^/]+)$") {
    throw 'The maintenance system topic resource ID is not in the selected subscription and resource group.'
}
$systemTopicName = $Matches[1]
if ($StorageAccountName -notmatch '^[a-z0-9]{3,24}$') {
    throw 'Invalid storage account name.'
}

$template = Join-Path $PSScriptRoot '..\infra\event-subscriptions.bicep'
$delays = @(10, 20, 40, 60, 60, 60, 60, 60, 60, 60, 60)
for ($attempt = 0; $attempt -le $delays.Count; $attempt++) {
    $deploymentName = 'queue-events-{0}' -f [guid]::NewGuid().ToString('N')
    $result = & az deployment group create --subscription $SubscriptionId `
        --resource-group $ResourceGroupName --name $deploymentName --mode Incremental `
        --template-file $template --parameters "topicName=$topicName" `
        "maintenanceTopicName=$systemTopicName" "storageName=$StorageAccountName" `
        --only-show-errors --output json 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) { return }

    $operationsJson = & az deployment operation group list --subscription $SubscriptionId `
        --resource-group $ResourceGroupName --name $deploymentName --output json 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        throw "Event subscription deployment failed: $result`nCould not inspect deployment operations: $operationsJson"
    }
    $operations = @(ConvertFrom-Json -InputObject $operationsJson -AsHashtable)
    $failures = @($operations | Where-Object { $_.properties.provisioningState -eq 'Failed' })
    $retryable = $failures.Count -gt 0
    foreach ($failure in $failures) {
        $type = $failure.properties.targetResource.resourceType
        $message = $failure.properties.statusMessage
        if ($type -notin @('Microsoft.EventGrid/eventSubscriptions', 'Microsoft.EventGrid/systemTopics/eventSubscriptions') -or
            $message -isnot [System.Collections.IDictionary] -or
            -not $message.Contains('error') -or
            $message.error -isnot [System.Collections.IDictionary] -or
            -not $message.error.Contains('code') -or
            $message.error.code -ne 'Managed Identity Authorization Error') {
            $retryable = $false
        }
    }
    if (-not $retryable -or $attempt -eq $delays.Count) {
        throw "Event subscription deployment failed: $result"
    }
    $delay = $delays[$attempt]
    Write-Host "Event Grid has not accepted the managed identity permissions yet; retrying in $delay seconds."
    Start-Sleep -Seconds $delay
}
