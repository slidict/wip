# Tells llm-take.sh cleanup whether a backend container or network wip created is still there.
# It reads wslc's JSON the way wip does (CliContext.ParseRecords, EgressGateway.Names and
# State, NetworkLifecycle.Exists), since the table output can cut long names short.
#   powershell -File docs/tapes/wslc-present.ps1 -Kind container -Name wip-g-...
#   powershell -File docs/tapes/wslc-present.ps1 -Kind network -Name wip-n-...
# Exit 0: present. 1: absent (a container kept only as a deleted tombstone counts as absent).
# 2: wslc failed or printed something that is not JSON records.
param(
    [Parameter(Mandatory = $true)][ValidateSet('container', 'network')][string]$Kind,
    [Parameter(Mandatory = $true)][string]$Name
)
$ErrorActionPreference = 'Stop'

function Read-Records([string]$Text) {
    # A JSON array, a single object, or one object per line, as wslc has printed each.
    # Windows PowerShell passes a parsed array on as one object; ForEach-Object unrolls it.
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    try { $Text | ConvertFrom-Json | ForEach-Object { $_ }; return } catch { }
    foreach ($line in $Text -split "`n") {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $line | ConvertFrom-Json | ForEach-Object { $_ }
    }
}

function Get-Property($Record, [string]$Property) {
    $found = $Record.PSObject.Properties | Where-Object { $_.Name -ceq $Property } | Select-Object -First 1
    if ($found) { return , $found.Value }
    return $null
}

# The names a container record carries: Name (wslc 2.9.9) wins, else Names as a comma list or
# an array, each without a leading slash.
function Get-Names($Record) {
    $single = Get-Property $Record 'Name'
    if ($single -is [string]) { return @($single.TrimStart('/')) }
    $names = Get-Property $Record 'Names'
    if ($names -is [string]) { return @($names -split ',' | ForEach-Object { $_.Trim().TrimStart('/') }) }
    if ($names -is [array] -and @($names | Where-Object { $_ -isnot [string] }).Count -eq 0) {
        return @($names | ForEach-Object { $_.TrimStart('/') })
    }
    return @()
}

# State as a word or a number (4: deleted), or an object with Status.
function Get-State($Record) {
    $state = Get-Property $Record 'State'
    if ($null -eq $state) { return 'unknown' }
    if ($state -is [System.Management.Automation.PSCustomObject]) { $state = Get-Property $state 'Status' }
    if ($state -is [string]) { return $state.ToLowerInvariant() }
    if ($state -is [int] -or $state -is [long]) {
        switch ([long]$state) { 1 { return 'created' } 2 { return 'running' } 3 { return 'exited' } 4 { return 'deleted' } }
    }
    return 'unknown'
}

try {
    if ($Kind -eq 'container') {
        $output = & wslc list --all --filter "name=$Name" --format json
    } else {
        $output = & wslc network list --format json
    }
    if ($LASTEXITCODE -ne 0) { throw "wslc exited $LASTEXITCODE" }
    $records = @(Read-Records (($output | ForEach-Object { "$_" }) -join "`n"))
    if ($Kind -eq 'container') {
        $live = @($records | Where-Object { (Get-Names $_) -ccontains $Name -and (Get-State $_) -ne 'deleted' })
    } else {
        $live = @($records | Where-Object { (Get-Property $_ 'Name') -ceq $Name })
    }
} catch {
    [Console]::Error.WriteLine("wslc-present: $($_.Exception.Message)")
    exit 2
}
if ($live.Count -gt 0) { exit 0 }
exit 1
