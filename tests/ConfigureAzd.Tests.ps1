#requires -Version 7.4
BeforeAll {
    $configurePath = Join-Path $PSScriptRoot '..\scripts\configure-azd.ps1'
}

Describe 'Worker provisioning key configuration' {
    BeforeEach {
        $savedEnvironment = @{}
        $global:azdCalls = @()
        foreach ($name in @('AZURE_ENV_NAME', 'AZURE_LOCATION', 'AZURE_SUBSCRIPTION_ID', 'WORKER_SSH_PUBLIC_KEY', 'MAINTENANCE_START_DATE_TIME')) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, 'test', 'Process')
        }

        Mock azd {
            $global:azdCalls += ,($args -join ' ')
            $global:LASTEXITCODE = 0
        }
        Mock ssh-keygen { throw 'An existing key must not be replaced.' }
    }

    AfterEach {
        foreach ($name in $savedEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
        }
        Remove-Variable azdCalls -Scope Global -ErrorAction SilentlyContinue
    }

    It 'preserves public key material but strips Windows comments before JSON substitution' {
        $env:WORKER_SSH_PUBLIC_KEY = 'ssh-rsa QUJDRA== DOMAIN\worker'
        & $configurePath
        $env:WORKER_SSH_PUBLIC_KEY | Should -BeExactly 'ssh-rsa QUJDRA=='
        Should -Invoke azd -Times 1 -ParameterFilter {
            ($args -join ' ') -eq 'env set WORKER_SSH_PUBLIC_KEY ssh-rsa QUJDRA=='
        }
        Should -Invoke ssh-keygen -Times 0
    }

    It 'does not rewrite an unchanged provisioning key' {
        $env:WORKER_SSH_PUBLIC_KEY = 'ssh-rsa QUJDRA=='
        & $configurePath
        Should -Invoke azd -Times 0 -ParameterFilter {
            ($args -join ' ') -like 'env set WORKER_SSH_PUBLIC_KEY*'
        }
        Should -Invoke ssh-keygen -Times 0
    }

    It 'prepares generated parameters before azd prompts for subscription and location' {
        $env:AZURE_LOCATION = $null
        $env:AZURE_SUBSCRIPTION_ID = $null
        $env:WORKER_SSH_PUBLIC_KEY = 'ssh-rsa QUJDRA=='
        & $configurePath
        $env:MAINTENANCE_START_DATE_TIME | Should -Not -BeNullOrEmpty
    }

    It 'requires a selected azd environment' {
        $env:AZURE_ENV_NAME = $null
        { & $configurePath } | Should -Throw '*AZURE_ENV_NAME*'
        Should -Invoke azd -Times 0
    }

    It 'rejects malformed saved public keys before provisioning' {
        $env:WORKER_SSH_PUBLIC_KEY = 'not-a-public-key'
        { & $configurePath } | Should -Throw '*supported OpenSSH public key*'
        Should -Invoke azd -Times 0
    }

    It 'sets a future Sunday 02:00 UTC maintenance window start' {
        $env:WORKER_SSH_PUBLIC_KEY = 'ssh-rsa QUJDRA=='
        & $configurePath
        $call = $azdCalls | Where-Object { $_ -match '^env set MAINTENANCE_START_DATE_TIME ' }
        $call | Should -Not -BeNullOrEmpty
        $match = [regex]::Match($call, '^env set MAINTENANCE_START_DATE_TIME (.+)$')
        $start = [DateTimeOffset]::ParseExact(
            $match.Groups[1].Value,
            'yyyy-MM-dd HH:mm',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal
        )
        $start.DayOfWeek | Should -Be ([DayOfWeek]::Sunday)
        $start.Hour | Should -Be 2
        $start.Minute | Should -Be 0
        $start | Should -BeGreaterThan ([DateTimeOffset]::UtcNow.AddHours(5))
    }
}

Describe 'azd up hook' {
    It 'populates generated parameters in a new environment before provisioning' {
        $projectPath = Join-Path $TestDrive 'hook-project'
        $scriptPath = Join-Path $projectPath 'scripts'
        New-Item -ItemType Directory -Path $scriptPath -Force | Out-Null
        Copy-Item (Join-Path $PSScriptRoot '..\azure.yaml') $projectPath
        Copy-Item $configurePath $scriptPath

        & azd env new sample-hook-check --cwd $projectPath --no-prompt | Out-Null
        $LASTEXITCODE | Should -Be 0
        & azd env set WORKER_SSH_PUBLIC_KEY 'ssh-rsa QUJDRA==' --cwd $projectPath --no-prompt | Out-Null
        $LASTEXITCODE | Should -Be 0
        & azd hooks run preup --cwd $projectPath --no-prompt | Out-Null
        $LASTEXITCODE | Should -Be 0
        $values = & azd env get-values --cwd $projectPath --output json --no-prompt | ConvertFrom-Json
        $LASTEXITCODE | Should -Be 0
        $values.WORKER_SSH_PUBLIC_KEY | Should -BeExactly 'ssh-rsa QUJDRA=='
        $values.MAINTENANCE_START_DATE_TIME | Should -Not -BeNullOrEmpty
    }
}
