#requires -Version 7.4
BeforeAll {
    $runbookPath = Join-Path $PSScriptRoot '..\runbooks\Receive-QueueMessage.ps1'
}

Describe 'Queue receiver' {
    BeforeEach {
        $queue = 'https://teststorage.queue.core.windows.net/events'
        $body = '{"id":"queue-test","data":{"message":"hello"}}'
        $wireBody = $body
        $queueState = @{ GetCount = 0 }
        Mock Invoke-RestMethod { [pscustomobject]@{ access_token = 'fake-storage-token' } }
        Mock Invoke-WebRequest {
            if ($Method -eq 'Delete') { return [pscustomobject]@{ StatusCode = 204 } }
            $queueState.GetCount++
            $xml = if ($queueState.GetCount -eq 1) {
                '<QueueMessagesList><QueueMessage><MessageId>message-id</MessageId><PopReceipt>receipt+/=</PopReceipt><MessageText>{0}</MessageText></QueueMessage></QueueMessagesList>' -f [Security.SecurityElement]::Escape($wireBody)
            } else {
                '<QueueMessagesList />'
            }
            [pscustomobject]@{
                RawContentStream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes("$([char]0xFEFF)$xml"))
            }
        }
    }

    It 'writes complete <Encoding> JSON and then removes the received message' -ForEach @(
        @{ Encoding = 'raw' }
        @{ Encoding = 'Base64' }
    ) {
        if ($Encoding -eq 'Base64') { $wireBody = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($body)) }
        $result = & $runbookPath -QueueEndpoint $queue
        $result | Should -BeExactly $body
        Should -Invoke Invoke-WebRequest -Times 1 -ParameterFilter {
            $Method -eq 'Delete' -and $Uri -eq "$queue/messages/message-id?popreceipt=receipt%2B%2F%3D"
        }
        Should -Invoke Invoke-RestMethod -Times 1 -ParameterFilter { $NoProxy -and $Headers.Metadata -eq 'true' }
    }

    It 'does not delete a message when output fails' {
        Mock Write-Output { throw 'Output unavailable' } -ParameterFilter { $InputObject -eq $body }
        { & $runbookPath -QueueEndpoint $queue } | Should -Throw '*Output unavailable*'
        Should -Invoke Invoke-WebRequest -Times 0 -ParameterFilter { $Method -eq 'Delete' }
    }

    It 'does not delete malformed message contents' {
        $wireBody = 'not-valid-base64!'
        { & $runbookPath -QueueEndpoint $queue } | Should -Throw
        Should -Invoke Invoke-WebRequest -Times 0 -ParameterFilter { $Method -eq 'Delete' }
    }

    It 'produces no output or deletes when the queue is empty' {
        $queueState.GetCount = 1
        $result = & $runbookPath -QueueEndpoint $queue
        $result | Should -BeNullOrEmpty
        Should -Invoke Invoke-WebRequest -Times 0 -ParameterFilter { $Method -eq 'Delete' }
    }

    It 'bounds the receive request and does not request another batch at its limit' {
        & $runbookPath -QueueEndpoint $queue -MaxMessages 1
        Should -Invoke Invoke-WebRequest -Times 1 -ParameterFilter {
            $Method -eq 'Get' -and $Uri -match 'numofmessages=1&visibilitytimeout=600$'
        }
    }

    It 'surfaces delete failures instead of claiming successful acknowledgement' {
        Mock Invoke-WebRequest { throw 'Queue delete failed' } -ParameterFilter { $Method -eq 'Delete' }
        { & $runbookPath -QueueEndpoint $queue -MaxMessages 1 } | Should -Throw '*Queue delete failed*'
    }

    It 'rejects non-Storage endpoints before requesting an identity token' {
        { & $runbookPath -QueueEndpoint 'https://other.example/events' } | Should -Throw
        Should -Invoke Invoke-RestMethod -Times 0
    }
}
