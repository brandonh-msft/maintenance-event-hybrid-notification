#requires -Version 7.4
BeforeAll {
    $script:workerBootstrapScript = Join-Path $PSScriptRoot '..\infra\wait-automation-private-link.sh'
    if ($IsWindows) {
        $bash = $null
        foreach ($git in Get-Command git -All -CommandType Application) {
            $gitRoot = Split-Path -Parent (Split-Path -Parent $git.Source)
            $candidate = Join-Path $gitRoot 'bin\bash.exe'
            if (Test-Path -LiteralPath $candidate) {
                $bash = $candidate
                break
            }
        }
        if (-not $bash) { throw 'Git Bash is required for bootstrap tests.' }
    } else {
        $bash = (Get-Command bash -ErrorAction Stop).Source
    }

    $mockPath = Join-Path $TestDrive 'bootstrap-mocks.sh'
    $mockScript = @'
getent() {
    case "$BOOTSTRAP_DNS_MODE" in
        private) printf '%s\n' '10.30.1.4 STREAM worker.test' ;;
        public) printf '%s\n' '203.0.113.1 STREAM worker.test' ;;
        mixed) printf '%s\n' '10.30.1.4 STREAM worker.test' '203.0.113.1 STREAM worker.test' ;;
        delayed)
            local attempts=0
            if [[ -f "$BOOTSTRAP_COUNTER" ]]; then read -r attempts < "$BOOTSTRAP_COUNTER"; fi
            attempts=$((attempts + 1))
            printf '%s\n' "$attempts" > "$BOOTSTRAP_COUNTER"
            if (( attempts < 3 )); then return 2; fi
            printf '%s\n' '10.30.1.4 STREAM worker.test'
            ;;
        *) return 2 ;;
    esac
}
curl() {
    echo CURL_CALLED >&2
    echo "$BOOTSTRAP_HTTP_STATUS"
    return "$BOOTSTRAP_CURL_STATUS"
}
sleep() { :; }
'@
    [System.IO.File]::WriteAllText($mockPath, $mockScript.Replace("`r`n", "`n"))
    $script:mockEnvironment = if ($IsWindows) {
        (& $bash -c 'cygpath -u "$1"' -- $mockPath).Trim()
    } else {
        $mockPath
    }
    $script:counterPath = Join-Path $TestDrive 'bootstrap-counter'
    $script:mockCounter = if ($IsWindows) {
        (& $bash -c 'cygpath -u "$1"' -- $counterPath).Trim()
    } else {
        $counterPath
    }
}

Describe 'Automation private endpoint readiness' {
    BeforeEach {
        $script:originalBashEnv = $env:BASH_ENV
        $script:originalDnsMode = $env:BOOTSTRAP_DNS_MODE
        $script:originalCurlStatus = $env:BOOTSTRAP_CURL_STATUS
        $script:originalHttpStatus = $env:BOOTSTRAP_HTTP_STATUS
        $script:originalCounter = $env:BOOTSTRAP_COUNTER
        $env:BASH_ENV = $mockEnvironment
        $env:BOOTSTRAP_DNS_MODE = 'private'
        $env:BOOTSTRAP_CURL_STATUS = '0'
        $env:BOOTSTRAP_HTTP_STATUS = '200'
        $env:BOOTSTRAP_COUNTER = $mockCounter
    }

    AfterEach {
        $env:BASH_ENV = $originalBashEnv
        $env:BOOTSTRAP_DNS_MODE = $originalDnsMode
        $env:BOOTSTRAP_CURL_STATUS = $originalCurlStatus
        $env:BOOTSTRAP_HTTP_STATUS = $originalHttpStatus
        $env:BOOTSTRAP_COUNTER = $originalCounter
    }

    It 'continues when DNS resolves to the private endpoint subnet and HTTPS responds' {
        $output = (& $bash $workerBootstrapScript 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'Automation private DNS and HTTPS are ready'
    }

    It 'retries DNS until the private endpoint is available' {
        $env:BOOTSTRAP_DNS_MODE = 'delayed'
        $output = (& $bash $workerBootstrapScript 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'Automation private DNS and HTTPS are ready'
        Get-Content -LiteralPath $counterPath | Should -Be '3'
    }

    It 'rejects public, mixed, and missing DNS answers before contacting HTTPS' -TestCases @(
        @{ Mode = 'public' }
        @{ Mode = 'mixed' }
        @{ Mode = 'missing' }
    ) {
        param($Mode)
        $env:BOOTSTRAP_DNS_MODE = $Mode
        $output = (& $bash $workerBootstrapScript 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 1
        $output | Should -Match 'did not become ready'
        $output | Should -Not -Match 'CURL_CALLED'
    }

    It 'fails when the private endpoint cannot complete an HTTPS connection' {
        $env:BOOTSTRAP_CURL_STATUS = '7'
        $output = (& $bash $workerBootstrapScript 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 1
        $output | Should -Match 'CURL_CALLED'
        $output | Should -Match 'did not become ready'
    }

    It 'rejects an unauthorized HTTPS response' {
        $env:BOOTSTRAP_HTTP_STATUS = '401'
        $output = (& $bash $workerBootstrapScript 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 1
        $output | Should -Match 'did not become ready'
    }
}
