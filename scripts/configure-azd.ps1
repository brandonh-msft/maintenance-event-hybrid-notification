#requires -Version 7.4
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($env:AZURE_ENV_NAME)) {
    throw 'Set AZURE_ENV_NAME in the selected azd environment before provisioning.'
}

$publicKey = $env:WORKER_SSH_PUBLIC_KEY
if ([string]::IsNullOrWhiteSpace($publicKey)) {
    $keyPath = Join-Path ([IO.Path]::GetTempPath()) "eg-queue-worker-$([guid]::NewGuid().ToString('N'))"
    try {
        & ssh-keygen -q -t rsa -b 3072 -N '' -C 'eg-queue-worker' -f $keyPath
        if ($LASTEXITCODE -ne 0) { throw 'Failed to generate the worker provisioning key.' }
        $publicKey = (Get-Content -LiteralPath "$keyPath.pub" -Raw).Trim()
        & azd env set WORKER_SSH_PUBLIC_KEY $publicKey
        if ($LASTEXITCODE -ne 0) { throw 'Failed to save the worker public key.' }
    } finally {
        foreach ($path in @($keyPath, "$keyPath.pub")) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        }
    }
}
$keyParts = $publicKey.Trim() -split '\s+'
if ($keyParts.Count -lt 2 -or $keyParts[0] -notin @('ssh-rsa', 'ssh-ed25519') -or
    $keyParts[1] -notmatch '^[A-Za-z0-9+/]+={0,2}$') {
    throw 'WORKER_SSH_PUBLIC_KEY must contain a supported OpenSSH public key.'
}
# azd substitutes this into JSON; discard optional machine/user comments.
$normalizedKey = $keyParts[0..1] -join ' '
if ($normalizedKey -ne $publicKey) {
    & azd env set WORKER_SSH_PUBLIC_KEY $normalizedKey
    if ($LASTEXITCODE -ne 0) { throw 'Failed to save the normalized worker public key.' }
}
$env:WORKER_SSH_PUBLIC_KEY = $normalizedKey

$now = [DateTimeOffset]::UtcNow
$daysUntilSunday = ([int][DayOfWeek]::Sunday - [int]$now.DayOfWeek + 7) % 7
$maintenanceStart = $now.UtcDateTime.Date.AddDays($daysUntilSunday).AddHours(2)
if ($maintenanceStart -lt $now.UtcDateTime.AddHours(6)) { $maintenanceStart = $maintenanceStart.AddDays(7) }
$maintenanceStartText = $maintenanceStart.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
& azd env set MAINTENANCE_START_DATE_TIME $maintenanceStartText
if ($LASTEXITCODE -ne 0) { throw 'Failed to save the maintenance-window start time.' }
$env:MAINTENANCE_START_DATE_TIME = $maintenanceStartText
