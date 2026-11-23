#requires -Version 7.4
BeforeAll {
    $scriptPath = Join-Path $PSScriptRoot '..\scripts\configure-event-subscriptions.ps1'
    $parameters = @{
        SubscriptionId = 'sample-subscription'
        ResourceGroupName = 'rg-example'
        TopicResourceId = '/subscriptions/sample-subscription/resourceGroups/rg-example/providers/Microsoft.EventGrid/topics/example-topic'
        MaintenanceSystemTopicResourceId = '/subscriptions/sample-subscription/resourceGroups/rg-example/providers/Microsoft.EventGrid/systemTopics/example-maintenance'
        StorageAccountName = 'examplesa'
    }
    $compiledPath = Join-Path $TestDrive 'subscriptions.json'
    az bicep build --file (Join-Path $PSScriptRoot '..\infra\event-subscriptions.bicep') --outfile $compiledPath
    if ($LASTEXITCODE -ne 0) { throw 'Event subscription Bicep compilation failed.' }
    $compiled = Get-Content -LiteralPath $compiledPath -Raw | ConvertFrom-Json -AsHashtable
}

Describe 'Event subscription template' {
    It 'retains both topic scopes, queue delivery, dead lettering and the pre-maintenance filter' {
        $destination = $compiled.variables.destinationProperties
        $destination.deliveryWithResourceIdentity.identity.type | Should -Be 'SystemAssigned'
        $destination.deliveryWithResourceIdentity.destination.properties.queueName | Should -Be 'events'
        $destination.deadLetterWithResourceIdentity.identity.type | Should -Be 'SystemAssigned'
        $destination.deadLetterWithResourceIdentity.deadLetterDestination.properties.blobContainerName | Should -Be 'deadletter'
        $destination.retryPolicy.maxDeliveryAttempts | Should -Be 30
        $compiled.resources.Count | Should -Be 2
        ($compiled.resources | Where-Object type -eq 'Microsoft.EventGrid/eventSubscriptions').scope | Should -Match 'topicName'
        ($compiled.resources | Where-Object type -eq 'Microsoft.EventGrid/systemTopics/eventSubscriptions').properties | Should -Match 'Microsoft\.Maintenance\.PreMaintenanceEvent'
    }
}

Describe 'Event subscription provisioning' {
    BeforeEach {
        $global:deploymentAttempts = 0
        $global:failureCode = 'Managed Identity Authorization Error'
        $global:failureType = 'Microsoft.EventGrid/systemTopics/eventSubscriptions'
        $global:failuresBeforeSuccess = 1
        $global:deploymentNames = @()
        Mock Start-Sleep {}
        Mock az {
            if ($args[1] -eq 'group' -and $args[2] -eq 'create') {
                $global:deploymentAttempts++
                $global:deploymentNames += $args[[array]::IndexOf($args, '--name') + 1]
                if ($global:deploymentAttempts -le $global:failuresBeforeSuccess) {
                    $global:LASTEXITCODE = 1
                    return 'Deployment failed'
                }
                $global:LASTEXITCODE = 0
                return '{}'
            }
            if ($args[1] -eq 'operation') {
                $global:LASTEXITCODE = 0
                return (ConvertTo-Json -Depth 10 -InputObject @(@{
                    properties = @{
                        provisioningState = 'Failed'
                        targetResource = @{ resourceType = $global:failureType }
                        statusMessage = @{ error = @{ code = $global:failureCode } }
                    }
                }))
            }
            throw "Unexpected az invocation: $args"
        }
    }
    AfterEach {
        Remove-Variable deploymentAttempts, deploymentNames, failureCode, failureType, failuresBeforeSuccess -Scope Global -ErrorAction SilentlyContinue
    }

    It 'retries the managed identity authorization failure and succeeds' {
        & $scriptPath @parameters
        $global:deploymentAttempts | Should -Be 2
        @($global:deploymentNames | Select-Object -Unique).Count | Should -Be 2
        Should -Invoke Start-Sleep -Times 1 -ParameterFilter { $Seconds -eq 10 }
        Should -Invoke az -Times 2 -ParameterFilter {
            $args -contains '--mode' -and $args -contains 'Incremental' -and $args -contains '--template-file'
        }
    }

    It 'surfaces unrelated deployment failures without retrying' {
        $global:failureCode = 'InvalidRequest'
        { & $scriptPath @parameters } | Should -Throw '*Event subscription deployment failed*'
        $global:deploymentAttempts | Should -Be 1
        Should -Invoke Start-Sleep -Times 0
    }

    It 'does not retry the same error from an unrelated resource' {
        $global:failureType = 'Microsoft.Storage/storageAccounts'
        { & $scriptPath @parameters } | Should -Throw '*Event subscription deployment failed*'
        $global:deploymentAttempts | Should -Be 1
    }

    It 'fails explicitly after bounded authorization retries' {
        $global:failuresBeforeSuccess = 20
        { & $scriptPath @parameters } | Should -Throw '*Event subscription deployment failed*'
        $global:deploymentAttempts | Should -Be 12
        Should -Invoke Start-Sleep -Times 11
    }

    It 'rejects resource IDs outside the selected deployment scope' {
        $other = $parameters.Clone()
        $other.TopicResourceId = '/subscriptions/other/resourceGroups/rg-example/providers/Microsoft.EventGrid/topics/example-topic'
        { & $scriptPath @other } | Should -Throw '*not in the selected subscription and resource group*'
        Should -Invoke az -Times 0
    }
}
