#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^https://[a-z0-9]{3,24}\.queue\.core\.(windows\.net|usgovcloudapi\.net|chinacloudapi\.cn)/[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$')]
    [string]$QueueEndpoint,
    [ValidateRange(1, 1024)]
    [int]$MaxMessages = 128
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Use the host identity, not an Automation account identity or a storage key.
$token = Invoke-RestMethod `
    -Uri 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fstorage.azure.com%2F' `
    -Headers @{ Metadata = 'true' } -NoProxy -TimeoutSec 20 -ErrorAction Stop
$headers = @{
    Authorization = "Bearer $($token.access_token)"
    'x-ms-version' = '2023-11-03'
}
$processed = 0
$elapsed = [Diagnostics.Stopwatch]::StartNew()
while ($processed -lt $MaxMessages -and $elapsed.Elapsed.TotalSeconds -lt 180) {
    $batchSize = [Math]::Min(32, $MaxMessages - $processed)
    $response = Invoke-WebRequest -Method Get `
        -Uri "$QueueEndpoint/messages?numofmessages=$batchSize&visibilitytimeout=600" `
        -Headers $headers -TimeoutSec 20 -ErrorAction Stop
    $document = [System.Xml.XmlDocument]::new()
    $response.RawContentStream.Position = 0
    $document.Load($response.RawContentStream)
    $messages = @($document.SelectNodes('/QueueMessagesList/QueueMessage'))
    if ($messages.Count -eq 0) { break }

    foreach ($message in $messages) {
        $body = $message.MessageText
        # REST exposes the wire text; accept raw JSON and SDK-style Base64 JSON.
        if ($body.TrimStart() -notmatch '^[\[{]') {
            $body = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($body))
        }
        $null = ConvertFrom-Json -InputObject $body -Depth 100 -ErrorAction Stop
        Write-Output -InputObject $body -ErrorAction Stop

        $messageId = [uri]::EscapeDataString($message.MessageId)
        $popReceipt = [uri]::EscapeDataString($message.PopReceipt)
        Invoke-WebRequest -Method Delete `
            -Uri "$QueueEndpoint/messages/$messageId`?popreceipt=$popReceipt" `
            -Headers $headers -TimeoutSec 20 -ErrorAction Stop | Out-Null
        $processed++
        if ($elapsed.Elapsed.TotalSeconds -ge 180) { break }
    }
}
