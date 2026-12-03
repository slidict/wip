# Dot-source from run-e2e.ps1; Invoke-Wip/Invoke-Wslc and the assertion helpers belong to the
# caller. Every sandbox here is a dedicated temporary fixture of this run.
#
# The unit suite proves wip passes the declared limits, refuses a container whose inspect does
# not show them, and starts nothing before it has looked. It cannot prove WSLC enforces them,
# because a fake backend has no cgroups and no capabilities. That is what this file is for:
# the values inspect records, the same values read from inside the container, and one
# operation a dropped capability blocks -- shown possible first on a control sandbox, so the
# failure means the capability and not the image.
function Invoke-SandboxSecurityE2E([string] $Namespace) {
    $sandboxes = New-Object 'Collections.Generic.List[string]'
    $handmade = $null

    # The same deadline network-isolation.ps1 puts on every call, for the same measured
    # reason: a container-side process holding the output handle otherwise hangs the job
    # until its timeout, and a killed job keeps no log. See that file for the full account.
    function Invoke-Bounded([string] $Exe, [string[]] $Arguments, [int] $TimeoutSeconds = 180) {
        $job = Start-Job -ScriptBlock {
            param($exe, $argv, $cwd)
            Set-Location $cwd
            $text = & $exe @argv 2>&1 | Out-String
            [pscustomobject]@{ Code = $LASTEXITCODE; Output = $text }
        } -ArgumentList $Exe, $Arguments, $script:Workspace

        try {
            if (-not (Wait-Job $job -Timeout $TimeoutSeconds)) {
                throw "timed out after ${TimeoutSeconds}s: $Exe $($Arguments -join ' ')"
            }
            $result = Receive-Job $job -ErrorAction SilentlyContinue
            if ($null -eq $result) { throw "no result from: $Exe $($Arguments -join ' ')" }
            if ($null -eq $result.Code) { throw "no exit status from: $Exe $($Arguments -join ' ')" }
            $output = [string]$result.Output
            $code = $result.Code
        }
        finally {
            Remove-Job $job -Force -ErrorAction SilentlyContinue
        }

        Write-Host "`$ $Exe $($Arguments -join ' ')  -> exit $code"
        if ($output.Trim()) { Write-Host $output.TrimEnd() }
        return [pscustomobject]@{ Code = $code; Output = $output }
    }

    function Invoke-WipHere([string[]] $Arguments) { return Invoke-Bounded -Exe $script:WipPath -Arguments $Arguments }
    function Invoke-WslcHere([string[]] $Arguments) { return Invoke-Bounded -Exe $script:WslcPath -Arguments $Arguments -TimeoutSeconds 120 }

    # One line of output from a command run inside the sandbox, asserted to have run.
    function Read-Inside([string] $Sandbox, [string] $Script, [string] $What) {
        $result = Invoke-WipHere @('sandbox', 'exec', $Sandbox, '--', 'sh', '-c', $Script)
        Assert-Exit $result 0 "read $What in $Sandbox"
        return $result.Output.Trim()
    }

    # The container record WSLC holds, by the ID wip reports -- wip's own view is not evidence.
    function Get-Inspected([string] $Sandbox) {
        $status = Invoke-WipHere @('sandbox', 'status', $Sandbox)
        Assert-Exit $status 0 "status of $Sandbox"
        $identity = [regex]::Match($status.Output, "(?m)^$([regex]::Escape($Sandbox))\s+running\s+wip-s-[a-f0-9]+\s+(\S+)\s*$")
        if (-not $identity.Success) { throw "cannot read $Sandbox's container ID from: $($status.Output.Trim())" }
        $inspected = Invoke-WslcHere @('inspect', '--type', 'container', '--format', 'json', $identity.Groups[1].Value)
        Assert-Exit $inspected 0 "inspect $Sandbox's container"
        return @(Read-WslcRecords $inspected.Output)[0]
    }

    # CapBnd/CapEff are hex masks; bit 0 is CAP_CHOWN and bit 13 CAP_NET_RAW.
    function Test-CapabilityBit([string] $Mask, [int] $Bit) {
        return (([Convert]::ToUInt64($Mask, 16) -shr $Bit) -band 1) -eq 1
    }

    function Read-CapabilityMask([string] $Sandbox, [string] $Field) {
        $line = Read-Inside $Sandbox "grep '^${Field}:' /proc/self/status" $Field
        $match = [regex]::Match($line, "^${Field}:\s+([0-9a-f]{16})$")
        if (-not $match.Success) { throw "cannot read $Field in ${Sandbox}: $line" }
        return $match.Groups[1].Value
    }

    # What sec-limited declares in wip.yml, asserted from both sides of the container.
    function Assert-Limited([string] $When) {
        $record = Get-Inspected 'sec-limited'
        if ($record.HostConfig.NanoCpus -ne 500000000) { throw "sec-limited NanoCpus is $($record.HostConfig.NanoCpus) $When, expected 500000000" }
        if ($record.HostConfig.Memory -ne 67108864) { throw "sec-limited Memory is $($record.HostConfig.Memory) $When, expected 67108864" }
        if ((@($record.HostConfig.CapDrop) -join ',') -ne 'ALL') { throw "sec-limited CapDrop is [$(@($record.HostConfig.CapDrop) -join ', ')] $When, expected [ALL]" }

        # cpu.max is "<quota> <period>"; 0.5 CPU is any quota that is half its period.
        $cpu = Read-Inside 'sec-limited' 'cat /sys/fs/cgroup/cpu.max' 'cpu.max'
        $parts = $cpu -split '\s+'
        if ($parts.Count -ne 2 -or $parts[0] -eq 'max' -or ([long]$parts[0] * 2) -ne [long]$parts[1]) {
            throw "sec-limited cpu.max is '$cpu' $When, expected half its period"
        }
        $memory = Read-Inside 'sec-limited' 'cat /sys/fs/cgroup/memory.max' 'memory.max'
        if ($memory -ne '67108864') { throw "sec-limited memory.max is '$memory' $When, expected 67108864" }
        # A warning, not a failure: WSLC does not limit swap, which docs/sandbox-security.md
        # states as "RAM only". If a later WSLC starts limiting it, CI stays green and the
        # warning says the document has to be revisited.
        $swap = Read-Inside 'sec-limited' 'cat /sys/fs/cgroup/memory.swap.max 2>/dev/null || echo absent' 'memory.swap.max'
        if ($swap -notin @('max', 'absent')) { Write-Warning "memory.swap.max is '$swap'; WSLC may now limit swap -- update docs/sandbox-security.md" }
        $effective = Read-CapabilityMask 'sec-limited' 'CapEff'
        if ($effective -ne '0000000000000000') { throw "sec-limited CapEff is $effective $When, expected none" }

        # The operation, which the control proved possible. The file is created and checked
        # first, so a failed touch cannot pass as a blocked chown.
        Assert-Exit (Invoke-WipHere @('sandbox', 'exec', 'sec-limited', '--', 'sh', '-c', 'touch /tmp/owned && test -f /tmp/owned')) 0 `
            "create the file to chown $When"
        $chown = Invoke-WipHere @('sandbox', 'exec', 'sec-limited', '--', 'chown', '1:1', '/tmp/owned')
        Assert-NonZero $chown "chown without CAP_CHOWN $When"
    }

    try {
        Write-Step 'declared resource and privilege limits are recorded and enforced'

        foreach ($sandbox in 'sec-control', 'sec-limited', 'sec-user') {
            $sandboxes.Add($sandbox)
            Assert-Exit (Invoke-WipHere @('sandbox', 'create', $sandbox)) 0 "create $sandbox"
        }

        # ------------------------------------------------------------ the control
        #
        # The control declares nothing, runs as the image's root, and keeps the default
        # capabilities. Each probe below is shown to work here first; a probe that fails on
        # the control would prove nothing about a dropped capability.
        $control = Get-Inspected 'sec-control'
        if ($control.HostConfig.NanoCpus -ne 0 -or $control.HostConfig.Memory -ne 0) {
            throw "sec-control carries limits it never declared: NanoCpus $($control.HostConfig.NanoCpus), Memory $($control.HostConfig.Memory)"
        }
        Assert-Exit (Invoke-WipHere @('sandbox', 'exec', 'sec-control', '--', 'sh', '-c', 'touch /tmp/owned && chown 1:1 /tmp/owned')) 0 `
            'chown with the default capabilities'
        $controlBounding = Read-CapabilityMask 'sec-control' 'CapBnd'
        if (-not (Test-CapabilityBit $controlBounding 13)) {
            throw "sec-control has no CAP_NET_RAW in CapBnd ($controlBounding), so dropping it in sec-user would prove nothing"
        }
        if ((Read-Inside 'sec-control' 'id -u' 'id -u') -ne '0') { throw 'sec-control does not run as root, so sec-user proves nothing' }

        # ------------------------------------------------------------ CPU, memory, cap_drop: ALL
        Assert-Limited 'after create'

        # ------------------------------------------------------------ user and one dropped capability
        $record = Get-Inspected 'sec-user'
        if ($record.Config.User -ne '1000:1000') { throw "sec-user Config.User is '$($record.Config.User)', expected 1000:1000" }
        if ((@($record.HostConfig.CapDrop) -join ',') -ne 'NET_RAW') { throw "sec-user CapDrop is [$(@($record.HostConfig.CapDrop) -join ', ')], expected [NET_RAW]" }
        $uid = Read-Inside 'sec-user' 'id -u' 'id -u'
        if ($uid -ne '1000') { throw "sec-user runs as uid $uid, expected 1000" }
        $bounding = Read-CapabilityMask 'sec-user' 'CapBnd'
        if (Test-CapabilityBit $bounding 13) { throw "sec-user still holds CAP_NET_RAW in CapBnd ($bounding)" }

        # ------------------------------------------------------------ limits survive a resume
        Assert-Exit (Invoke-WipHere @('sandbox', 'stop', 'sec-limited')) 0 'stop sec-limited'
        Assert-Exit (Invoke-WipHere @('sandbox', 'create', 'sec-limited')) 0 'resume sec-limited'
        Assert-Match (Invoke-WipHere @('sandbox', 'status', 'sec-limited')) 'sec-limited\s+running' 'sec-limited resumed'
        Assert-Limited 'after a resume'

        # ------------------------------------------------------------ drift is refused
        #
        # A container wip owns but that carries none of the declared limits -- what a sandbox
        # created before the blocks were added looks like. Made by hand under the exact name
        # and owner label wip derives, so only the limits differ.
        Write-Step 'an owned container without the declared limits is refused'
        $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("${Namespace}:sandbox:sec-drift"))
        $handmade = 'wip-s-' + ([Convert]::ToHexString($hash).Substring(0, 40).ToLowerInvariant())
        Assert-Exit (Invoke-WslcHere @('run', '-d', '--name', $handmade, '--label', "io.slidict.wip.owner=v1:${Namespace}:sandbox:sec-drift", 'wip-e2e:latest')) 0 `
            'hand-create an owned container without limits'
        $refused = Invoke-WipHere @('sandbox', 'create', 'sec-drift')
        Assert-NonZero $refused 'sandbox create on a container without the declared limits'
        Assert-Match $refused 'does not carry the declared' 'the refusal names the missing limit'
        Assert-NonZero (Invoke-WipHere @('sandbox', 'exec', 'sec-drift', '--', 'true')) 'exec into a container without the declared limits'

        # destroy-then-create is the advertised way through, and must produce the limits.
        Assert-Exit (Invoke-WipHere @('sandbox', 'destroy', 'sec-drift')) 0 'destroy the drifted container'
        $handmade = $null
        $sandboxes.Add('sec-drift')
        Assert-Exit (Invoke-WipHere @('sandbox', 'create', 'sec-drift')) 0 'recreate sec-drift'
        $recreated = Get-Inspected 'sec-drift'
        if ($recreated.HostConfig.NanoCpus -ne 250000000) { throw "recreated sec-drift NanoCpus is $($recreated.HostConfig.NanoCpus), expected 250000000" }
    }
    finally {
        # Warnings rather than throws, as in network-isolation.ps1: this also runs on the way
        # out of a failure and must not replace it.
        foreach ($sandbox in $sandboxes) {
            try {
                $cleanup = Invoke-WipHere @('sandbox', 'destroy', $sandbox)
                if ($cleanup.Code -ne 0) { Write-Warning "security fixture cleanup failed (${sandbox}): $($cleanup.Output.Trim())" }
            }
            catch { Write-Warning "security fixture cleanup failed (${sandbox}): $_" }
        }
        if ($handmade) {
            try {
                $cleanup = Invoke-WslcHere @('remove', '-f', $handmade)
                if ($cleanup.Code -ne 0) { Write-Warning "hand-made container was left behind (${handmade}): $($cleanup.Output.Trim())" }
            }
            catch { Write-Warning "hand-made container was left behind (${handmade}): $_" }
        }
    }
}
