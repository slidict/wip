# Dot-source from run-e2e.ps1; Invoke-Wip/Invoke-Wslc and the assertion helpers belong to the
# caller. Every network, container and image here is a dedicated temporary fixture of this run.
#
# The unit suite proves wip refuses a gateway whose image, privileges, attachments or rules
# differ from what it rendered, and that it starts no sandbox before the gateway is verified.
# It cannot prove the rules block anything, because a fake backend has no packets. That is what
# this file is for: an egress sandbox behind a gateway built from gateway/, the allowed path
# shown to work, every forbidden one shown not to, and no egress at all while the gateway is
# down, starting late, or blocked by a failing discovery.
function Invoke-EgressGatewayE2E([string] $Namespace) {
    $sandboxes = New-Object 'Collections.Generic.List[string]'
    $builtImages = New-Object 'Collections.Generic.List[string]'
    $peer = $null
    $squat = $null
    $gatewayContext = Join-Path $script:Workspace 'egress-gateway-build'
    $buildDirectory = Join-Path $script:Workspace 'egress-delayed-build'
    $previousOverride = $env:WIP_EGRESS_GATEWAY_IMAGE

    # The same deadline network-isolation.ps1 puts on every call, for the same measured
    # reason: a container-side process holding the output handle otherwise hangs the job
    # until its timeout, and a killed job keeps no log. See that file for the full account.
    # A job is a separate process that inherits this one's environment when it starts, which
    # is how WIP_EGRESS_GATEWAY_IMAGE reaches wip.
    function Invoke-Bounded([string] $Exe, [string[]] $Arguments, [int] $TimeoutSeconds = 180) {
        $job = Start-EgressJob $Exe $Arguments
        try {
            if (-not (Wait-Job $job -Timeout $TimeoutSeconds)) {
                throw "timed out after ${TimeoutSeconds}s: $Exe $($Arguments -join ' ')"
            }
            return Receive-EgressJob $job $Exe $Arguments
        }
        finally {
            Remove-Job $job -Force -ErrorAction SilentlyContinue
        }
    }

    function Start-EgressJob([string] $Exe, [string[]] $Arguments) {
        return Start-Job -ScriptBlock {
            param($exe, $argv, $cwd)
            try { Set-Location -LiteralPath $cwd -ErrorAction Stop }
            catch { return [pscustomobject]@{ SetupError = "cannot enter ${cwd}: $_" } }
            $text = & $exe @argv 2>&1 | Out-String
            [pscustomobject]@{ Code = $LASTEXITCODE; Output = $text }
        } -ArgumentList $Exe, $Arguments, $script:Workspace
    }

    function Receive-EgressJob($Job, [string] $Exe, [string[]] $Arguments) {
        if ($Job.State -eq 'Failed') {
            throw "job failed before running $Exe $($Arguments -join ' '): $($Job.ChildJobs[0].JobStateInfo.Reason)"
        }
        # As in sandbox-security.ps1: an expected non-zero exit can arrive as an error record,
        # so records are collected rather than raised, and silence never reads as a result.
        $jobErrors = @()
        $result = Receive-Job $Job -ErrorAction SilentlyContinue -ErrorVariable jobErrors
        if ($null -ne $result -and $result.PSObject.Properties['SetupError']) {
            throw "job setup failed, $Exe was not run: $($result.SetupError)"
        }
        if ($null -eq $result) { throw "no result from: $Exe $($Arguments -join ' ')$(if ($jobErrors) { " -- $($jobErrors -join '; ')" })" }
        if ($null -eq $result.Code) { throw "no exit status from: $Exe $($Arguments -join ' ')" }
        $output = [string]$result.Output
        Write-Host "`$ $Exe $($Arguments -join ' ')  -> exit $($result.Code)"
        if ($output.Trim()) { Write-Host $output.TrimEnd() }
        return [pscustomobject]@{ Code = $result.Code; Output = $output }
    }

    function Invoke-WipHere([string[]] $Arguments, [int] $TimeoutSeconds = 180) {
        return Invoke-Bounded -Exe $script:WipPath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    }

    function Invoke-WslcHere([string[]] $Arguments, [int] $TimeoutSeconds = 120) {
        return Invoke-Bounded -Exe $script:WslcPath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    }

    # The names wip derives, computed the way NetworkLifecycle and EgressGateway do.
    function Get-DerivedName([string] $Prefix, [string] $Identity) {
        $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Identity))
        return $Prefix + ([Convert]::ToHexString($hash).Substring(0, 40).ToLowerInvariant())
    }

    function Get-GatewayName([string] $Network) { return Get-DerivedName 'wip-g-' "${Namespace}:gateway:${Network}" }
    function Get-SandboxNetworkName([string] $Network) { return Get-DerivedName 'wip-n-' "${Namespace}:network:${Network}" }
    function Get-UplinkName([string] $Network) { return Get-DerivedName 'wip-n-' "${Namespace}:uplink:${Network}" }

    function Get-SandboxId([string] $Sandbox) {
        $status = Invoke-WipHere @('sandbox', 'status', $Sandbox)
        Assert-Exit $status 0 "status of $Sandbox"
        $identity = [regex]::Match($status.Output, "(?m)^$([regex]::Escape($Sandbox))\s+\S+\s+wip-s-[a-f0-9]+\s+(\S+)\s*$")
        if (-not $identity.Success -or $identity.Groups[1].Value -eq '-') { throw "cannot read $Sandbox's container ID from: $($status.Output.Trim())" }
        return $identity.Groups[1].Value
    }

    function Get-Inspected([string] $Container) {
        $inspected = Invoke-WslcHere @('inspect', '--type', 'container', '--format', 'json', $Container)
        Assert-Exit $inspected 0 "inspect $Container"
        return @(Read-WslcRecords $inspected.Output)[0]
    }

    function Test-ContainerExists([string] $Name) {
        $listed = Invoke-WslcHere @('list', '--all', '--format', 'json')
        Assert-Exit $listed 0 'wslc list --all'
        return [bool](@(Read-WslcRecords $listed.Output) | Where-Object { (Get-RecordNames $_) -contains $Name -and $_.State -ne 'deleted' -and $_.State -ne 4 })
    }

    function Test-NetworkExists([string] $Name) {
        $listed = Invoke-WslcHere @('network', 'list', '--format', 'json')
        Assert-Exit $listed 0 'wslc network list'
        return [bool](@(Read-WslcRecords $listed.Output) | Where-Object { $_.Name -eq $Name })
    }

    function Build-Image([string] $Tag, [string] $Context) {
        $builtImages.Add($Tag)
        Assert-Exit (Invoke-WslcHere @('build', '-t', $Tag, $Context) -TimeoutSeconds 600) 0 "build $Tag"
        $inspected = Invoke-WslcHere @('inspect', '--type', 'image', '--format', 'json', $Tag)
        Assert-Exit $inspected 0 "inspect image $Tag"
        $id = [string](@(Read-WslcRecords $inspected.Output)[0].Id)
        if ($id -notmatch '^sha256:[0-9a-f]{64}$') { throw "image $Tag has no sha256 ID: '$id'" }
        return $id
    }

    # BusyBox's answer when an applet or an option does not exist, as in network-isolation.ps1:
    # a probe that never ran exits non-zero too, and must not read as a blocked path.
    $unsupported = 'unrecognized option|invalid option|applet not found|: not found|(?m)^Usage:|BusyBox v'

    function Add-ProbeMarker([string] $Probe) {
        return $Probe + '; printf "\nWIP_EGRESS_PROBE_EXIT=%s\n" "$?"'
    }

    function Read-ProbeResult($Result, [string] $What) {
        Assert-Exit $Result 0 "$What exec completed"
        if ($Result.Output -match $unsupported) {
            throw "$What uses an unsupported probe: $($Result.Output.Trim())"
        }
        $markers = [regex]::Matches($Result.Output, '(?m)^WIP_EGRESS_PROBE_EXIT=([0-9]{1,3})\r?$')
        if ($markers.Count -ne 1) {
            throw "$What did not report a single probe exit status: $($Result.Output.Trim())"
        }
        return [pscustomobject]@{ Code = [int]$markers[0].Groups[1].Value; Output = $Result.Output }
    }

    function Invoke-Probe([string] $Sandbox, [string] $Probe) {
        $result = Invoke-WipHere @('sandbox', 'exec', $Sandbox, '--', 'sh', '-c', (Add-ProbeMarker $Probe))
        return Read-ProbeResult $result $Probe
    }

    function Assert-ProbeWorks([string] $Sandbox, [string] $Probe, [string] $What) {
        Assert-Exit (Invoke-Probe $Sandbox $Probe) 0 "$What works"
    }

    function Assert-Reachable([string] $Sandbox, [string] $Probe, [string] $What) {
        Assert-Exit (Invoke-Probe $Sandbox $Probe) 0 "$What is reachable"
    }

    # Blocked means the probe failed and nothing answered: a refused connection is an answer
    # from the destination, which would mean the packet got through and merely found no
    # listener.
    function Assert-BlockedResult($Result, [string] $What) {
        Assert-NonZero $Result "$What is blocked"
        if ($Result.Output -match 'Connection refused') {
            throw "$What answered, so the path is open: $($Result.Output.Trim())"
        }
    }

    function Assert-Blocked([string] $Sandbox, [string] $Probe, [string] $What) {
        Assert-BlockedResult (Invoke-Probe $Sandbox $Probe) $What
    }

    # A probe straight through wslc, for when wip refuses to exec: that refusal is the point,
    # and what the container could reach meanwhile has to be read without wip's guard.
    function Assert-BlockedDirect([string] $ContainerId, [string] $Probe, [string] $What) {
        $result = Invoke-WslcHere @('exec', $ContainerId, 'sh', '-c', (Add-ProbeMarker $Probe))
        Assert-BlockedResult (Read-ProbeResult $result $What) $What
    }

    # Polled for up to 60 seconds, because a gateway that has just restarted holds a new MAC
    # address and the sandbox regains egress only once its ARP entry for the old one expires
    # (measured at about 14 seconds; the gateway sends no gratuitous ARP, which would need
    # NET_RAW).
    function Assert-EventuallyReachable([string] $Sandbox, [string] $Probe, [string] $What) {
        $deadline = [DateTime]::UtcNow.AddSeconds(60)
        do {
            $result = Invoke-Probe $Sandbox $Probe
            if ($result.Code -eq 0) { return }
            Start-Sleep -Seconds 3
        } while ([DateTime]::UtcNow -lt $deadline)
        throw "$What is not reachable within 60 seconds: $($result.Output.Trim())"
    }

    function Read-GatewayState([string] $Gateway) {
        $state = Invoke-WslcHere @('exec', $Gateway, 'cat', '/run/wip-egress/state')
        Assert-Exit $state 0 "read $Gateway's state"
        return $state.Output
    }

    function Release-Gateway([string] $Gateway) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        do {
            $release = Invoke-WslcHere @('exec', $Gateway, 'touch', '/run/wip-egress-release') -TimeoutSeconds 10
            if ($release.Code -eq 0) { return }
            Start-Sleep -Seconds 1
        } while ($timer.Elapsed.TotalSeconds -lt 40)
        Assert-Exit $release 0 "release delayed gateway $Gateway"
    }

    function Wait-GatewayState([string] $Gateway) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        do {
            $state = Invoke-WslcHere @('exec', $Gateway, 'cat', '/run/wip-egress/state') -TimeoutSeconds 10
            if ($state.Code -eq 0 -and $state.Output -match '(?m)^status=active\s*$') { return }
            Start-Sleep -Seconds 1
        } while ($timer.Elapsed.TotalSeconds -lt 40)
        throw "delayed gateway $Gateway did not report active state: $($state.Output.Trim())"
    }

    try {
        Write-Step 'egress sandboxes reach the internet only through a verified gateway'

        # ------------------------------------------------------------ the gateway image
        $gatewaySource = Join-Path $PSScriptRoot '..\..\gateway'
        if (-not (Test-Path -LiteralPath (Join-Path $gatewaySource 'Dockerfile'))) { throw "no gateway Dockerfile at $gatewaySource" }
        Copy-Item -LiteralPath $gatewaySource -Destination $gatewayContext -Recurse -ErrorAction Stop
        $gatewayTag = "wip-egress-gateway:${Namespace}"
        $gatewayImage = Build-Image $gatewayTag $gatewayContext
        New-Item -ItemType Directory -Path $buildDirectory -Force | Out-Null
        $delayed = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Dockerfile.egress-delayed'))
        if ($delayed -notmatch '(?m)^FROM egress-gateway-tag\s*$') { throw 'Dockerfile.egress-delayed has no FROM placeholder' }
        # The local tag, not the image ID: BuildKit resolves a bare `FROM sha256:<id>` against a
        # registry and fails (measured: "pull access denied"). wip itself is still given IDs.
        [IO.File]::WriteAllText((Join-Path $buildDirectory 'Dockerfile'), ($delayed -replace '(?m)^FROM egress-gateway-tag', "FROM $gatewayTag"))
        $delayedImage = Build-Image "wip-egress-gateway-delayed:${Namespace}" $buildDirectory
        $env:WIP_EGRESS_GATEWAY_IMAGE = $gatewayImage

        $gateway = Get-GatewayName 'egress-web'
        $sandboxNetwork = Get-SandboxNetworkName 'egress-web'
        $uplinkNetwork = Get-UplinkName 'egress-web'

        $sandboxes.Add('egress-agent')
        Assert-Exit (Invoke-WipHere @('sandbox', 'create', 'egress-agent') -TimeoutSeconds 300) 0 'create egress-agent'
        $agent = Get-SandboxId 'egress-agent'

        # ------------------------------------------------------------ what WSLC holds
        $network = Invoke-WslcHere @('network', 'inspect', '--format', 'json', $sandboxNetwork)
        Assert-Exit $network 0 'inspect the sandbox network'
        $networkRecord = @(Read-WslcRecords $network.Output)[0]
        if ($networkRecord.Options.'com.docker.network.bridge.inhibit_ipv4' -ne 'true') { throw "$sandboxNetwork does not inhibit IPv4 on the bridge" }
        if ($networkRecord.Options.'com.docker.network.bridge.enable_ip_masquerade' -ne 'false') { throw "$sandboxNetwork masquerades" }

        $agentRecord = Get-Inspected $agent
        $attached = @($agentRecord.NetworkSettings.Networks.PSObject.Properties.Name)
        if ($attached.Count -ne 1 -or $attached[0] -ne $sandboxNetwork) { throw "egress-agent is attached to [$($attached -join ', ')], expected only $sandboxNetwork" }
        $dropped = @($agentRecord.HostConfig.CapDrop)
        if (-not ($dropped -contains 'ALL' -or ($dropped -contains 'NET_ADMIN' -and $dropped -contains 'NET_RAW'))) {
            throw "egress-agent CapDrop is [$($dropped -join ', ')], expected NET_ADMIN and NET_RAW"
        }

        $gatewayRecord = Get-Inspected $gateway
        if ((@($gatewayRecord.HostConfig.CapAdd) -join ',') -ne 'NET_ADMIN') { throw "gateway CapAdd is [$(@($gatewayRecord.HostConfig.CapAdd) -join ', ')]" }
        if ((@($gatewayRecord.HostConfig.CapDrop) -join ',') -ne 'ALL') { throw "gateway CapDrop is [$(@($gatewayRecord.HostConfig.CapDrop) -join ', ')]" }

        # ------------------------------------------------------------ the probes themselves
        Assert-ProbeWorks 'egress-agent' 'command -v nc' 'nc'
        Assert-ProbeWorks 'egress-agent' 'command -v nslookup' 'nslookup'
        Assert-ProbeWorks 'egress-agent' 'command -v ip' 'ip'
        Assert-ProbeWorks 'egress-agent' 'nohup nc -l -p 9191 </dev/null >/dev/null 2>&1 & sleep 1; nc -z -w 3 127.0.0.1 9191' 'nc against a local listener'

        # ------------------------------------------------------------ the allowed paths
        Assert-Reachable 'egress-agent' 'nc -z -w 5 1.1.1.1 443' 'an internet address over TCP'
        Assert-Reachable 'egress-agent' 'nslookup example.com 1.1.1.1' 'the declared resolver'

        # ------------------------------------------------------------ the forbidden paths
        Assert-Blocked 'egress-agent' 'nslookup example.com 8.8.8.8' 'a resolver that was not declared'
        Assert-Blocked 'egress-agent' 'nc -z -w 3 8.8.8.8 53' 'TCP port 53 on a resolver that was not declared'
        Assert-Blocked 'egress-agent' 'nc -z -w 3 169.254.169.254 80' 'the cloud metadata endpoint'

        # The uplink gateway, which wip declares as the first host of uplink_subnet and the
        # gateway routes through: the host side of WSLC's bridge.
        $route = Invoke-WslcHere @('exec', $gateway, 'ip', '-4', 'route', 'show', 'default')
        Assert-Exit $route 0 "read $gateway's default route"
        Assert-Match $route '(?m)^default via 10\.231\.1\.1 dev wipout\s*$' 'the gateway routes through the declared uplink gateway'
        $uplinkGateway = [regex]::Match($route.Output, 'default via (\d+\.\d+\.\d+\.\d+)')
        foreach ($port in 22, 53, 80, 443) {
            Assert-Blocked 'egress-agent' "nc -z -w 3 $($uplinkGateway.Groups[1].Value) $port" "the uplink gateway on port $port"
        }

        # The host's own addresses, read here rather than written down: they differ per machine.
        $hostAddresses = @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object { $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -ne 'Loopback' } |
            ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
            Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } |
            ForEach-Object { $_.Address.ToString() })
        if ($hostAddresses.Count -eq 0) { throw 'the host reports no IPv4 address to probe' }
        foreach ($address in $hostAddresses) {
            Assert-Blocked 'egress-agent' "nc -z -w 3 $address 445" "the host address $address"
        }

        # The gateway's own ports on the sandbox side: its INPUT chain accepts nothing from it.
        foreach ($port in 22, 53, 80) {
            Assert-Blocked 'egress-agent' "nc -z -w 3 10.231.0.1 $port" "the gateway's own port $port"
        }
        Assert-Blocked 'egress-agent' 'nslookup example.com 10.231.0.1' "the gateway as a resolver"

        # A container on another network, listening, and shown to be listening.
        $peer = "wip-e2e-egress-peer-$($Namespace.Substring(4, 8))"
        Assert-Exit (Invoke-WslcHere @('run', '-d', '--name', $peer, 'wip-e2e:latest', 'sh', '-c', 'nc -lk -p 9090 -e /bin/echo peer-reached')) 0 'start a peer on the default network'
        $peerAddress = [string](@((Get-Inspected $peer).NetworkSettings.Networks.PSObject.Properties.Value)[0].IPAddress)
        if ($peerAddress -notmatch '^\d+\.\d+\.\d+\.\d+$') { throw "cannot read the peer's address: '$peerAddress'" }
        Assert-Exit (Invoke-WslcHere @('exec', $peer, 'nc', '-z', '-w', '3', $peerAddress, '9090')) 0 'the peer listens on its own address'
        Assert-Blocked 'egress-agent' "nc -z -w 3 $peerAddress 9090" "a container on another network"

        # The discovered public address: in the state file, in WIP-PUBLIC, and unreachable.
        $state = Read-GatewayState $gateway
        if ($state -notmatch '(?m)^status=active\s*$') { throw "the gateway is not active: $state" }
        $public = [regex]::Match($state, '(?m)^public=(.+)$').Groups[1].Value.Trim() -split '\s+' | Where-Object { $_ }
        if (@($public).Count -eq 0) { throw "discovery reported no address: $state" }
        $filter = Invoke-WslcHere @('exec', $gateway, 'iptables-save', '-t', 'filter')
        Assert-Exit $filter 0 'dump the gateway filter table'
        foreach ($address in $public) {
            Assert-Match $filter "(?m)^-A WIP-PUBLIC -d $([regex]::Escape($address))/32 -j REJECT --reject-with icmp-admin-prohibited\s*$" "WIP-PUBLIC rejects $address"
            Assert-Blocked 'egress-agent' "nc -z -w 3 $address 443" "the discovered public address $address"
        }

        # ------------------------------------------------------------ the sandbox cannot reroute
        foreach ($probe in 'ip route replace default via 10.231.0.9', 'ip addr add 10.231.0.200/24 dev eth0') {
            $result = Invoke-Probe 'egress-agent' $probe
            Assert-NonZero $result $probe
            Assert-Match $result 'Operation not permitted' "$probe is denied for want of permission"
        }

        # ------------------------------------------------------------ the gateway stopped
        Write-Step 'no egress while the gateway is stopped, and across a restart'
        Assert-Exit (Invoke-WslcHere @('stop', $gateway)) 0 'stop the gateway behind wip'
        $refused = Invoke-WipHere @('sandbox', 'exec', 'egress-agent', '--', 'true')
        Assert-NonZero $refused 'sandbox exec with the gateway stopped'
        Assert-Match $refused 'gateway is not running' 'exec names the stopped gateway'
        Assert-BlockedDirect $agent 'nc -z -w 3 1.1.1.1 443' 'the internet with the gateway stopped'

        Assert-Exit (Invoke-WipHere @('sandbox', 'create', 'egress-agent') -TimeoutSeconds 300) 0 'restart through sandbox create'
        Assert-EventuallyReachable 'egress-agent' 'nc -z -w 5 1.1.1.1 443' 'the internet after a gateway restart'
        Assert-Blocked 'egress-agent' 'nc -z -w 3 169.254.169.254 80' 'the cloud metadata endpoint after a restart'

        Assert-Exit (Invoke-WipHere @('sandbox', 'stop', 'egress-agent')) 0 'sandbox stop'
        $gatewayState = (Get-Inspected $gateway).State
        if ($gatewayState.PSObject.Properties['Status']) { $gatewayState = $gatewayState.Status }
        if ([string]$gatewayState -notin @('exited', '3')) { throw "sandbox stop left the gateway in state $gatewayState" }
        Assert-Exit (Invoke-WipHere @('sandbox', 'create', 'egress-agent') -TimeoutSeconds 300) 0 'resume after sandbox stop'
        Assert-EventuallyReachable 'egress-agent' 'nc -z -w 5 1.1.1.1 443' 'the internet after a resume'

        # ------------------------------------------------------------ the gateway starting late
        Write-Step 'no egress while a delayed gateway has not applied its rules'
        Assert-Exit (Invoke-WipHere @('sandbox', 'destroy', 'egress-agent')) 0 'destroy egress-agent'
        if ((Test-ContainerExists $gateway) -or (Test-NetworkExists $sandboxNetwork) -or (Test-NetworkExists $uplinkNetwork)) {
            throw 'destroy left the gateway or an egress network behind'
        }
        $env:WIP_EGRESS_GATEWAY_IMAGE = $delayedImage
        $createArgs = @('sandbox', 'create', 'egress-agent')
        $creating = Start-EgressJob $script:WipPath $createArgs
        try {
            Release-Gateway $gateway
            if (-not (Wait-Job $creating -Timeout 300)) { throw 'create behind the delayed gateway timed out' }
            Assert-Exit (Receive-EgressJob $creating $script:WipPath $createArgs) 0 'create egress-agent behind the delayed gateway'
        }
        finally {
            Remove-Job $creating -Force -ErrorAction SilentlyContinue
        }
        $agent = Get-SandboxId 'egress-agent'
        Assert-Exit (Invoke-WslcHere @('stop', $gateway)) 0 'stop the delayed gateway'
        Assert-Exit (Invoke-WslcHere @('start', $gateway)) 0 'start the delayed gateway behind wip'
        # Hold the barrier until both assertions complete.
        Assert-BlockedDirect $agent 'nc -z -w 3 1.1.1.1 443' 'the internet before the gateway applied its rules'
        Assert-NonZero (Invoke-WipHere @('sandbox', 'exec', 'egress-agent', '--', 'true')) 'sandbox exec before the gateway applied its rules'
        Release-Gateway $gateway
        Wait-GatewayState $gateway
        Assert-EventuallyReachable 'egress-agent' 'nc -z -w 5 1.1.1.1 443' 'the internet once the delayed gateway applied its rules'
        Assert-Exit (Invoke-WipHere @('sandbox', 'destroy', 'egress-agent')) 0 'destroy egress-agent behind the delayed gateway'
        [void]$sandboxes.Remove('egress-agent')
        $env:WIP_EGRESS_GATEWAY_IMAGE = $gatewayImage

        # ------------------------------------------------------------ a failing discovery
        Write-Step 'a failing discovery URL blocks egress and refuses the start'
        $blockedGateway = Get-GatewayName 'egress-failing'
        $sandboxes.Add('egress-blocked')
        $creating = Start-EgressJob $script:WipPath @('sandbox', 'create', 'egress-blocked')
        try {
            # Read while wip is still waiting: the gateway is running, blocked, and holds the
            # blanket reject.
            $seen = $false
            for ($attempt = 1; $attempt -le 40 -and -not $seen; $attempt++) {
                Start-Sleep -Seconds 1
                $probe = Invoke-WslcHere @('exec', $blockedGateway, 'cat', '/run/wip-egress/state')
                if ($probe.Code -eq 0 -and $probe.Output -match '(?m)^status=blocked\s*$') { $seen = $true }
            }
            if (-not $seen) { throw 'the gateway behind a failing discovery URL never reported status=blocked' }
            Assert-Match (Invoke-WslcHere @('exec', $blockedGateway, 'iptables-save', '-t', 'filter')) `
                '(?m)^-A WIP-PUBLIC -j REJECT --reject-with icmp-admin-prohibited\s*$' 'the blocked gateway holds the blanket reject'
            if (-not (Wait-Job $creating -Timeout 240)) { throw 'sandbox create behind a failing discovery did not finish' }
            $blocked = Receive-EgressJob $creating $script:WipPath @('sandbox', 'create', 'egress-blocked')
        }
        finally {
            Remove-Job $creating -Force -ErrorAction SilentlyContinue
        }
        Assert-NonZero $blocked 'sandbox create behind a failing discovery'
        Assert-Match $blocked 'status=blocked' 'the refusal names the blocked discovery'
        Assert-Match (Invoke-WipHere @('sandbox', 'status', 'egress-blocked')) 'egress-blocked\s+not found' 'no sandbox was created'
        if ((Test-ContainerExists $blockedGateway) -or (Test-NetworkExists (Get-SandboxNetworkName 'egress-failing')) -or (Test-NetworkExists (Get-UplinkName 'egress-failing'))) {
            throw 'the refused create left its gateway or networks behind'
        }
        [void]$sandboxes.Remove('egress-blocked')

        # ------------------------------------------------------------ an overlapping subnet
        Write-Step 'an egress subnet that overlaps an existing network is refused'
        $squat = "wip-e2e-egress-squat-$($Namespace.Substring(4, 8))"
        Assert-Exit (Invoke-WslcHere @('network', 'create', '--subnet', '10.231.4.0/24', $squat)) 0 'create a network on the declared subnet'
        $overlap = Invoke-WipHere @('sandbox', 'create', 'egress-overlapping')
        Assert-NonZero $overlap 'sandbox create on an overlapping subnet'
        Assert-Match $overlap "overlaps WSLC network $([regex]::Escape($squat))" 'the refusal names the overlapping network'
        if ((Test-ContainerExists (Get-GatewayName 'egress-overlap')) -or (Test-NetworkExists (Get-SandboxNetworkName 'egress-overlap'))) {
            throw 'the refused overlap created something'
        }
    }
    finally {
        # Warnings rather than throws, as in network-isolation.ps1. A cleanup failure still
        # fails the run, through the runner's own flag.
        $env:WIP_EGRESS_GATEWAY_IMAGE = $previousOverride
        foreach ($sandbox in $sandboxes) {
            try {
                $cleanup = Invoke-WipHere @('sandbox', 'destroy', $sandbox)
                if ($cleanup.Code -ne 0) { $script:Failed = $true; Write-Warning "egress fixture cleanup failed (${sandbox}): $($cleanup.Output.Trim())" }
            }
            catch { $script:Failed = $true; Write-Warning "egress fixture cleanup failed (${sandbox}): $_" }
        }
        foreach ($resource in @(
                @{ Argv = @('remove', '-f', $peer); Name = $peer },
                @{ Argv = @('network', 'remove', $squat); Name = $squat })) {
            if (-not $resource.Name) { continue }
            try {
                $cleanup = Invoke-WslcHere $resource.Argv
                if ($cleanup.Code -ne 0) { $script:Failed = $true; Write-Warning "egress fixture was left behind ($($resource.Name)): $($cleanup.Output.Trim())" }
            }
            catch { $script:Failed = $true; Write-Warning "egress fixture was left behind ($($resource.Name)): $_" }
        }
        # Newest first, so the base tag goes only after the delayed image built FROM it.
        $builtImages.Reverse()
        foreach ($tag in $builtImages) {
            try {
                $removed = Invoke-WslcHere @('rmi', $tag)
                if ($removed.Code -ne 0 -and $removed.Output -notmatch 'WSLC_E_IMAGE_NOT_FOUND|No such image') {
                    $script:Failed = $true
                    Write-Warning "egress fixture image cleanup failed (${tag}): $($removed.Output.Trim())"
                }
            }
            catch { $script:Failed = $true; Write-Warning "egress fixture image cleanup failed (${tag}): $_" }
        }
        Remove-Item -LiteralPath $buildDirectory, $gatewayContext -Recurse -Force -ErrorAction SilentlyContinue
    }
}
