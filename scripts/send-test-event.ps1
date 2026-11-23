#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^https://[a-z0-9-]+\.[a-z0-9-]+\.eventgrid\.azure\.net/api/events$')]
    [string]$TopicEndpoint,
    [string]$Message = 'Hello from the private queue variant',
    [switch]$UseManagedIdentity
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($UseManagedIdentity) {
    $token = Invoke-RestMethod `
        -Uri 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Feventgrid.azure.net%2F' `
        -Headers @{ Metadata = 'true' } -NoProxy -TimeoutSec 20 -ErrorAction Stop
    $accessToken = ConvertTo-SecureString $token.access_token -AsPlainText -Force
} else {
    $tokenText = & az account get-access-token --resource https://eventgrid.azure.net/ --query accessToken --output tsv
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($tokenText)) {
        throw 'Could not obtain an Event Grid token from Azure CLI.'
    }
    $accessToken = ConvertTo-SecureString $tokenText.Trim() -AsPlainText -Force
    Remove-Variable tokenText
}

$eventId = [guid]::NewGuid().ToString()
$events = @(
    @{
        id = $eventId
        eventType = 'Debug.Message'
        subject = 'private-queue/smoke'
        eventTime = [DateTimeOffset]::UtcNow.ToString('o')
        dataVersion = '1.0'
        data = @{ message = $Message }
    }
)
Invoke-WebRequest -Method Post -Uri "$TopicEndpoint`?api-version=2018-01-01" `
    -Authentication Bearer -Token $accessToken -ContentType 'application/json' `
    -Body (ConvertTo-Json -InputObject $events -Depth 10 -Compress) `
    -TimeoutSec 30 -ErrorAction Stop | Out-Null
Write-Output "Published event $eventId"
