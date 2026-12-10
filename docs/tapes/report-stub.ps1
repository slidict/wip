# Stub upstream for the wip-sandbox-relay take: stands in for Herdr on a local named pipe.
# On Windows, `wip sandbox relay --upstream NAME` sends one request line per connection to
# the named pipe NAME and reads one reply line. The stub answers the way Herdr does and
# appends one readable line per report to the log the take displays.
param([string] $PipeName, [string] $LogPath, [string] $ReadyPath)
$utf8 = New-Object Text.UTF8Encoding $false
$reply = $utf8.GetBytes('{"id":"","result":{"type":"ok"}}' + "`n")
$max = [IO.Pipes.NamedPipeServerStream]::MaxAllowedServerInstances
function New-Instance {
    New-Object IO.Pipes.NamedPipeServerStream $PipeName, ([IO.Pipes.PipeDirection]::InOut), $max, ([IO.Pipes.PipeTransmissionMode]::Byte)
}
$server = New-Instance
[IO.File]::WriteAllText($ReadyPath, 'ready')
while ($true) {
    $server.WaitForConnection()
    # Listen again before answering, so a report sent right after this one finds the pipe.
    $next = New-Instance
    try {
        $reader = New-Object IO.StreamReader $server, $utf8, $false, 4096, $true
        $line = $reader.ReadLine()
        if ($null -ne $line) {
            $params = ($line | ConvertFrom-Json).params
            $entry = '{0}  {1}  {2}  {3,-8} {4}' -f $params.pane_id, $params.source, $params.agent, $params.state, $params.message
            [IO.File]::AppendAllText($LogPath, $entry + "`n", $utf8)
            $server.Write($reply, 0, $reply.Length)
            $server.Flush()
            # Wait for the relay to hang up after reading the reply, so closing cannot cut it short.
            $drain = New-Object byte[] 256
            while ($true) {
                $read = $server.ReadAsync($drain, 0, $drain.Length)
                if (-not $read.Wait(10000) -or $read.Result -le 0) { break }
            }
        }
    }
    catch { }
    finally { $server.Dispose() }
    $server = $next
}
