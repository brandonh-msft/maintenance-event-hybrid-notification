#requires -Version 7.4
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($name in @('AZURE_SUBSCRIPTION_ID', 'AZURE_RESOURCE_GROUP', 'TOPIC_RESOURCE_ID', 'MAINTENANCE_SYSTEM_TOPIC_RESOURCE_ID', 'STORAGE_ACCOUNT_NAME', 'AUTOMATION_ACCOUNT_RESOURCE_ID', 'QUEUE_ENDPOINT', 'WORKER_VM_RESOURCE_ID', 'WORKER_GROUP_NAME')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
        throw "Required azd output '$name' is missing."
    }
}

& (Join-Path $PSScriptRoot 'configure-event-subscriptions.ps1') `
    -SubscriptionId $env:AZURE_SUBSCRIPTION_ID `
    -ResourceGroupName $env:AZURE_RESOURCE_GROUP `
    -TopicResourceId $env:TOPIC_RESOURCE_ID `
    -MaintenanceSystemTopicResourceId $env:MAINTENANCE_SYSTEM_TOPIC_RESOURCE_ID `
    -StorageAccountName $env:STORAGE_ACCOUNT_NAME

$tokenText = & az account get-access-token --subscription $env:AZURE_SUBSCRIPTION_ID `
    --resource https://management.azure.com/ --query accessToken --output tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($tokenText)) {
    throw 'Could not obtain an Azure Resource Manager token from Azure CLI.'
}
$armAccessToken = ConvertTo-SecureString $tokenText.Trim() -AsPlainText -Force
Remove-Variable tokenText

function Invoke-ArmJson {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [object]$Body,
        [switch]$AllowNotFound
    )

    $parameters = @{
        Method = $Method
        Uri = "https://management.azure.com$Path"
        Authentication = 'Bearer'
        Token = $armAccessToken
        TimeoutSec = 120
        SkipHttpErrorCheck = $true
        ErrorAction = 'Stop'
    }
    if ($null -ne $Body) {
        $parameters.ContentType = 'application/json'
        $parameters.Body = ConvertTo-Json -InputObject $Body -Depth 30 -Compress
    }
    $response = Invoke-WebRequest @parameters
    if ($AllowNotFound -and $response.StatusCode -eq 404) { return $null }
    if ($response.StatusCode -lt 200 -or $response.StatusCode -ge 300) {
        throw "ARM $Method $Path returned HTTP $($response.StatusCode): $($response.Content)"
    }
    if (-not [string]::IsNullOrWhiteSpace($response.Content)) {
        return ConvertFrom-Json -InputObject $response.Content -AsHashtable -Depth 30
    }
}

& (Join-Path $PSScriptRoot 'configure-queue-worker.ps1') `
    -AutomationAccountResourceId $env:AUTOMATION_ACCOUNT_RESOURCE_ID `
    -QueueEndpoint $env:QUEUE_ENDPOINT `
    -WorkerVmResourceId $env:WORKER_VM_RESOURCE_ID `
    -WorkerGroupName $env:WORKER_GROUP_NAME `
    -ArmAccessToken $armAccessToken
