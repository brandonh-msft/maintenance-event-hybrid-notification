#requires -Version 7.4
BeforeAll {
    $setupPath = Join-Path $PSScriptRoot '..\scripts\configure-queue-worker.ps1'
    function Invoke-ArmJson {
        param($Method, $Path, $Body, [switch]$AllowNotFound)
        throw 'ARM must be mocked.'
    }
}

Describe 'Queue worker and scheduling setup' {
    BeforeEach {
        $arguments = @{
            AutomationAccountResourceId = '/subscriptions/test/resourceGroups/test/providers/Microsoft.Automation/automationAccounts/test'
            QueueEndpoint = 'https://storage.queue.core.windows.net/events'
            WorkerVmResourceId = '/subscriptions/test/resourceGroups/test/providers/Microsoft.Compute/virtualMachines/queue-worker'
            WorkerGroupName = 'queue-workers'
            ArmAccessToken = ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force
        }
        $state = @{ Schedules = @{}; Links = @{}; Workers = @{}; Extension = $null; Runtime = $null; Group = $null; Runbook = $null; Content = '' }
        Mock Start-Sleep {}
        Mock Invoke-WebRequest {
            if ($Method -eq 'Put') { $state.Content = $Body; return }
            return @{ RawContentStream = [System.IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($state.Content)) }
        }
        Mock Invoke-ArmJson {
            if ($Path -match '/automationAccounts/test\?') {
                return @{ location = 'example-region'; properties = @{ automationHybridServiceUrl = 'https://private.agentsvc.test' } }
            }
            if ($Path -match '/virtualMachines/queue-worker\?') { return @{ location = 'example-region' } }
            if ($Path -match '/extensions/HybridWorker\?') {
                if ($Method -eq 'PUT') { $state.Extension = $Body; $state.Extension.properties.provisioningState = 'Succeeded' }
                return $state.Extension
            }
            if ($Path -match '/runtimeEnvironments/') {
                if ($Method -eq 'PUT') { $state.Runtime = $Body }
                return $state.Runtime
            }
            if ($Path -match '/runbooks/Receive-QueueMessage\?') {
                if ($Method -eq 'PUT') {
                    $state.Runbook = $Body
                    $state.Runbook.properties.state = 'Published'
                }
                return $state.Runbook
            }
            if ($Path -match '/runbooks/Receive-QueueMessage/publish\?') {
                $state.Links.Clear()
                return @{}
            }
            if ($Path -match '/hybridRunbookWorkers\?') { return @{ value = @($state.Workers.Values) } }
            if ($Path -match '/hybridRunbookWorkers/([^?]+)\?') {
                $state.Workers[$Matches[1]] = $Body
                return $Body
            }
            if ($Path -match '/hybridRunbookWorkerGroups/[^/?]+\?') {
                if ($Method -eq 'PUT') { $state.Group = $Body }
                return $state.Group
            }
            if ($Path -match '/schedules\?') { return @{ value = @($state.Schedules.Values) } }
            if ($Path -match '/schedules/([^?]+)\?') {
                $state.Schedules[$Matches[1]] = @{ name = $Matches[1]; properties = $Body.properties }
                $state.Schedules[$Matches[1]].properties.isEnabled = $true
                $state.Schedules[$Matches[1]].properties.timeZone = 'Etc/UTC'
                return $Body
            }
            if ($Path -match '/jobSchedules\?') {
                return @{ value = @($state.Links.Values | ForEach-Object {
                    @{ properties = @{
                        jobScheduleId = $_.properties.jobScheduleId
                        schedule = $_.properties.schedule
                        runbook = $_.properties.runbook
                        runOn = $_.properties.runOn
                        parameters = $null
                    } }
                }) }
            }
            if ($Path -match '/jobSchedules/([^?]+)\?') {
                if ($Method -eq 'PUT') {
                    $Body.properties['jobScheduleId'] = $Matches[1]
                    $state.Links[$Matches[1]] = $Body
                }
                return $state.Links[$Matches[1]]
            }
            return @{}
        }
    }

    It 'creates twelve hourly offsets targeting only the isolated worker and reuses them on redeploy' {
        & $setupPath @arguments
        $state.Content | Should -BeExactly (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\runbooks\Receive-QueueMessage.ps1') -Raw)
        $state.Schedules.Count | Should -Be 12
        $state.Links.Count | Should -Be 12
        $minutes = @($state.Schedules.Values | ForEach-Object { [DateTimeOffset]::Parse($_.properties.startTime).Minute } | Sort-Object)
        ($minutes -join ',') | Should -Be '0,5,10,15,20,25,30,35,40,45,50,55'
        foreach ($link in $state.Links.Values) {
            $link.properties.runOn | Should -Be 'queue-workers'
            $link.properties.runbook.name | Should -Be 'Receive-QueueMessage'
            $link.properties.parameters.QueueEndpoint | Should -Be $arguments.QueueEndpoint
        }
        $linkIds = @($state.Links.Keys | Sort-Object) -join ','
        & $setupPath @arguments
        (@($state.Links.Keys | Sort-Object) -join ',') | Should -Be $linkIds
        $state.Workers.Count | Should -Be 1
        Should -Invoke Invoke-ArmJson -Times 1 -ParameterFilter {
            $Method -eq 'PUT' -and $Path -match '/runbooks/' -and
            $Body.properties.runbookType -eq 'PowerShell' -and
            $Body.properties.runtimeEnvironment -eq 'Queue-PowerShell76'
        }
        Should -Invoke Invoke-WebRequest -Times 1 -ParameterFilter {
            $Method -eq 'Put' -and $Uri -match '/draft/content\?' -and $Body -match 'visibilitytimeout=600'
        }
        Should -Invoke Invoke-ArmJson -Times 12 -ParameterFilter { $Method -eq 'PUT' -and $Path -match '/schedules/' }
        Should -Invoke Invoke-ArmJson -Times 1 -ParameterFilter { $Method -eq 'PUT' -and $Path -match '/extensions/' }
    }

    It 'refuses a pre-existing schedule with a conflicting cadence' {
        & $setupPath @arguments
        $state.Schedules['queue-every5-00'].properties.interval = 2
        { & $setupPath @arguments } | Should -Throw '*different cadence*'
    }

    It 'publishes changed content and restores all twelve polling bindings' {
        & $setupPath @arguments
        $state.Content = '# obsolete content'
        & $setupPath @arguments
        $state.Content | Should -Match 'visibilitytimeout=600'
        $state.Schedules.Count | Should -Be 12
        $state.Links.Count | Should -Be 12
        Should -Invoke Invoke-WebRequest -Times 2 -ParameterFilter {
            $Method -eq 'Put' -and $Uri -match '/draft/content\?'
        }
    }

    It 'refuses an existing runbook with a conflicting runtime without replacing it' {
        & $setupPath @arguments
        $state.Runbook.properties.runtimeEnvironment = 'OtherRuntime'
        { & $setupPath @arguments } | Should -Throw '*different type or runtime*'
        $state.Links.Count | Should -Be 12
        Should -Invoke Invoke-ArmJson -Times 1 -ParameterFilter {
            $Method -eq 'PUT' -and $Path -match '/runbooks/'
        }
    }

    It 'refuses an existing schedule link pointing to another worker group' {
        & $setupPath @arguments
        ($state.Links.Values | Select-Object -First 1).properties.runOn = 'other-workers'
        { & $setupPath @arguments } | Should -Throw '*different worker group or queue*'
    }

    It 'surfaces worker extension failures before creating schedules' {
        $state.Extension = @{
            properties = @{
                publisher = 'Microsoft.Azure.Automation.HybridWorker'
                type = 'HybridWorkerForLinux'
                settings = @{ AutomationAccountURL = 'https://private.agentsvc.test' }
                provisioningState = 'Failed'
            }
        }
        { & $setupPath @arguments } | Should -Throw '*extension provisioning Failed*'
        $state.Schedules.Count | Should -Be 0
    }
}
