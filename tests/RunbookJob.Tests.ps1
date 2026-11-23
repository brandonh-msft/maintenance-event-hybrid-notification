#requires -Version 7.4
BeforeAll {
    $readme = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\README.md') -Raw
    $startMatch = [regex]::Match($readme, '(?s)```powershell\r?\n(\$valuesJson = azd env get-values --output json.*?)\r?\n```')
    $statusMatch = [regex]::Match($readme, '(?s)```powershell\r?\n(\$job = Invoke-RestMethod -Method Get -Uri \$jobUri.*?)\r?\n```')
    if (-not $startMatch.Success -or -not $statusMatch.Success) {
        throw 'Runbook job examples are missing from the README.'
    }
    $startExample = [scriptblock]::Create($startMatch.Groups[1].Value)
    $statusExample = [scriptblock]::Create($statusMatch.Groups[1].Value)
}

Describe 'README on-demand runbook job' {
    BeforeEach {
        $values = @{
            AZURE_SUBSCRIPTION_ID = 'test-subscription'
            AUTOMATION_ACCOUNT_RESOURCE_ID = '/subscriptions/test/resourceGroups/test/providers/Microsoft.Automation/automationAccounts/test'
            WORKER_GROUP_NAME = 'queue-workers'
            QUEUE_ENDPOINT = 'https://storage.queue.core.windows.net/events'
        }
        Mock azd {
            $global:LASTEXITCODE = 0
            ConvertTo-Json $values -Compress
        }
        Mock az {
            $global:LASTEXITCODE = 0
            'fake-token'
        }
        Mock Invoke-RestMethod {
            if ($Method -eq 'Put') { return @{ name = 'job'; properties = @{ status = 'New' } } }
            return @{ properties = @{ status = 'Completed'; exception = $null } }
        }
        Mock Invoke-WebRequest { @{ Content = 'event output' } }
    }

    It 'starts the correct runbook on the worker and reads completed output' {
        . $startExample
        . $statusExample
        Should -Invoke Invoke-RestMethod -Times 1 -ParameterFilter {
            $payload = $Body | ConvertFrom-Json
            $Method -eq 'Put' -and
            $Uri -match '/jobs/[0-9a-f-]+\?api-version=2024-10-23$' -and
            $Authentication -eq 'Bearer' -and
            $payload.properties.runbook.name -eq 'Receive-QueueMessage' -and
            $payload.properties.runOn -eq 'queue-workers' -and
            $payload.properties.parameters.QueueEndpoint -eq 'https://storage.queue.core.windows.net/events'
        }
        Should -Invoke Invoke-WebRequest -Times 1 -ParameterFilter {
            $Uri -match '/jobs/[0-9a-f-]+/output\?api-version=2024-10-23$'
        }
    }

    It 'does not read output while the job is running' {
        Mock Invoke-RestMethod {
            if ($Method -eq 'Put') { return @{ name = 'job'; properties = @{ status = 'New' } } }
            return @{ properties = @{ status = 'Running'; exception = $null } }
        }
        . $startExample
        . $statusExample
        Should -Invoke Invoke-WebRequest -Times 0
    }

    It 'stops before creating a job when Azure CLI cannot provide a token' {
        Mock az { $global:LASTEXITCODE = 1 }
        { . $startExample } | Should -Throw '*Could not obtain an Azure Resource Manager token*'
        Should -Invoke Invoke-RestMethod -Times 0
    }
}
