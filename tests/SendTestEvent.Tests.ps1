#requires -Version 7.4
BeforeAll {
    $senderPath = Join-Path $PSScriptRoot '..\scripts\send-test-event.ps1'
}

Describe 'Dev/Test topic publisher' {
    BeforeEach {
        Mock Invoke-RestMethod { [pscustomobject]@{ access_token = 'fake-token' } }
        Mock Invoke-WebRequest {}
        Mock az {
            $global:LASTEXITCODE = 0
            'fake-token'
        }
    }

    It 'publishes with the signed-in Azure CLI identity' {
        & $senderPath -TopicEndpoint 'https://example-topic.example-region-1.eventgrid.azure.net/api/events' -Message 'public test'
        Should -Invoke az -Times 1 -ParameterFilter {
            ($args -join ' ') -match 'account get-access-token --resource https://eventgrid\.azure\.net/'
        }
        Should -Invoke Invoke-WebRequest -Times 1 -ParameterFilter {
            $events = ConvertFrom-Json -InputObject $Body -NoEnumerate
            $Authentication -eq 'Bearer' -and $events[0].data.message -eq 'public test'
        }
    }

    It 'publishes a schema array using the host managed identity' {
        & $senderPath -TopicEndpoint 'https://example-topic.example-region-1.eventgrid.azure.net/api/events' `
            -Message 'private test' -UseManagedIdentity
        Should -Invoke Invoke-RestMethod -Times 1 -ParameterFilter {
            $NoProxy -and $Headers.Metadata -eq 'true' -and $Uri -match 'eventgrid'
        }
        Should -Invoke Invoke-WebRequest -Times 1 -ParameterFilter {
            $events = ConvertFrom-Json -InputObject $Body -NoEnumerate
            $Authentication -eq 'Bearer' -and $Token -is [securestring] -and
            $Uri -eq 'https://example-topic.example-region-1.eventgrid.azure.net/api/events?api-version=2018-01-01' -and
            $Body.StartsWith('[') -and $events.Count -eq 1 -and
            $events[0].eventType -eq 'Debug.Message' -and $events[0].data.message -eq 'private test'
        }
    }

    It 'rejects arbitrary token destinations' {
        { & $senderPath -TopicEndpoint 'https://example.com/api/events' -UseManagedIdentity } | Should -Throw
        Should -Invoke Invoke-RestMethod -Times 0
    }

    It 'surfaces publishing failures' {
        Mock Invoke-WebRequest { throw 'Publishing denied' }
        { & $senderPath -TopicEndpoint 'https://example-topic.example-region-1.eventgrid.azure.net/api/events' -UseManagedIdentity } |
            Should -Throw '*Publishing denied*'
    }
}
