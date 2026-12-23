#Requires -Version 5.1
# Only this script needs administrator rights, and only for Add/Remove.
param(
    [Parameter(Mandatory)]
    [ValidateSet('Add', 'Remove', 'Test')]
    [string]$Action
)

$ErrorActionPreference = 'Stop'
$domain = 'fcs-keys-pub-prod.cdn-apple.com'
$tag = 'apple-devices-1109-relay'
$marker = "127.0.0.1 $domain # $tag"
$suffix = "`r`n$marker`r`n"

function Update-HostsText([string]$Text, [string]$Operation) {
    if ($Text.IndexOf([char]0) -ge 0) {
        throw 'Unsupported hosts-file encoding (contains NUL bytes).'
    }

    if ($Operation -eq 'Add') {
        if ($Text.Contains($tag)) {
            throw 'A managed entry already exists. Run Start-Relay.ps1 -Cleanup first.'
        }
        foreach ($line in ($Text -split "`r?`n")) {
            $active = ($line -split '#', 2)[0]
            foreach ($token in ($active -split '\s+')) {
                if ($token.TrimEnd('.') -ieq $domain) {
                    throw "An existing entry for $domain was found. Inspect it manually."
                }
            }
        }
        return $Text + $suffix
    }

    $pattern = [regex]::new('(?m)^' + [regex]::Escape($marker) + '(?:\r?\n|\z)')
    $count = $pattern.Matches($Text).Count
    if ($count -eq 0 -and -not $Text.Contains($tag)) {
        return $Text
    }
    if ($count -ne 1) {
        throw 'The managed line was edited or duplicated. Inspect the hosts file manually.'
    }
    # Undo the exact append; if the file changed meanwhile, remove only our line.
    if ($Text.EndsWith($suffix, [StringComparison]::Ordinal)) {
        return $Text.Substring(0, $Text.Length - $suffix.Length)
    }
    return $pattern.Replace($Text, '', 1)
}

if ($Action -eq 'Test') {
    # Pure string tests: no administrator check, DNS flush or file access.
    $original = "# original`r`n127.0.0.1 localhost"
    $added = Update-HostsText $original 'Add'
    if ((Update-HostsText $added 'Remove') -cne $original) {
        throw 'Add/remove round trip failed.'
    }
    $extra = "192.0.2.1 example.test`n"
    if ((Update-HostsText ($added + $extra) 'Remove') -cne ($original + "`r`n" + $extra)) {
        throw 'Unrelated edits were lost.'
    }
    if ((Update-HostsText $original 'Remove') -cne $original) {
        throw 'Repeated cleanup was not idempotent.'
    }
    $rejected = $false
    try { $null = Update-HostsText "192.0.2.1 $domain" 'Add' }
    catch { $rejected = $true }
    if (-not $rejected) { throw 'Existing mapping was not rejected.' }
    $rejected = $false
    try { $null = Update-HostsText $added 'Add' }
    catch { $rejected = $true }
    if (-not $rejected) { throw 'Duplicate managed mapping was not rejected.' }
    $comment = "# 192.0.2.1 $domain"
    if ((Update-HostsText (Update-HostsText $comment 'Add') 'Remove') -cne $comment) {
        throw 'Comment round trip failed.'
    }
    foreach ($fixture in @('', "# LF`n", "# CRLF`r`n", ([string][char]0xE9 + ' comment'))) {
        if ((Update-HostsText (Update-HostsText $fixture 'Add') 'Remove') -cne $fixture) {
            throw 'Byte-preserving text round trip failed.'
        }
    }
    $rejected = $false
    try { $null = Update-HostsText "::1 $($domain.ToUpperInvariant())." 'Add' }
    catch { $rejected = $true }
    if (-not $rejected) { throw 'Existing IPv6 mapping was not rejected.' }
    $rejected = $false
    try { $null = Update-HostsText ($added.Replace('127.0.0.1', '127.0.0.2')) 'Remove' }
    catch { $rejected = $true }
    if (-not $rejected) { throw 'Edited managed mapping was not rejected.' }
    Write-Host 'Hosts text tests passed.'
    return
}

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Administrator rights are required for Add/Remove.'
}

# Fixed system file. No caller-supplied path, commands or network operations.
$file = Join-Path ([Environment]::GetFolderPath('System')) 'drivers\etc\hosts'
$encoding = [Text.Encoding]::GetEncoding(28591) # Reversible mapping of bytes, preserves UTF-8/ASCII.
$stream = [IO.File]::Open($file, 'Open', 'ReadWrite', 'Read')
try {
    $buffer = [IO.MemoryStream]::new()
    try {
        $stream.CopyTo($buffer)
        $before = $buffer.ToArray()
    } finally {
        $buffer.Dispose()
    }

    $original = $encoding.GetString($before)
    $updated = Update-HostsText $original $Action
    if ($updated -cne $original) {
        $backup = "$file.$tag.$([Guid]::NewGuid().ToString('N')).bak"
        $backupStream = [IO.File]::Open($backup, 'CreateNew', 'Write', 'None')
        try {
            $backupStream.Write($before, 0, $before.Length)
            $backupStream.Flush($true)
        } finally {
            $backupStream.Dispose()
        }
        Write-Host "Hosts backup: $backup"
        $after = $encoding.GetBytes($updated)

        try {
            $stream.Position = 0
            $stream.Write($after, 0, $after.Length)
            $stream.SetLength($after.Length)
            $stream.Flush($true)
            Clear-DnsClientCache
        } catch {
            # Best-effort rollback if writing or the DNS cache flush fails.
            $stream.Position = 0
            $stream.Write($before, 0, $before.Length)
            $stream.SetLength($before.Length)
            $stream.Flush($true)
            throw
        }
    } else {
        Clear-DnsClientCache
    }
} finally {
    $stream.Dispose()
}
Write-Host "Hosts action completed: $Action"
