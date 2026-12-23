#Requires -Version 5.1
param([switch]$Cleanup, [switch]$Check)

$ErrorActionPreference = 'Stop'
$helper = Join-Path $PSScriptRoot 'Set-RelayHosts.ps1'
$relay = Join-Path $PSScriptRoot 'relay.py'
$domain = 'fcs-keys-pub-prod.cdn-apple.com'

function Invoke-HostsAction([ValidateSet('Add', 'Remove')][string]$Action) {
    $shell = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    $arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$helper`" -Action $Action"
    $process = Start-Process -FilePath $shell -ArgumentList $arguments -Verb RunAs -Wait -PassThru
    if ($process.ExitCode -ne 0) {
        throw "Hosts helper failed (exit code $($process.ExitCode)). Inspect the hosts file."
    }
}

if ($Cleanup -and $Check) { throw 'Choose either -Cleanup or -Check, not both.' }
if ($Cleanup) {
    Invoke-HostsAction 'Remove'
    Write-Host 'Managed hosts entry removed (if present).'
    return
}

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $Check -and $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this launcher in a normal, non-administrator PowerShell window.'
}

# Resolve the real interpreter rather than starting a Python launcher stub.
$python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1
if (-not $python) { throw 'Python 3.11+ was not found on PATH.' }
$interpreter = & $python.Source -I -S -c 'import sys; print(sys.executable); sys.exit(sys.version_info < (3, 11))'
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $interpreter -PathType Leaf)) {
    throw 'Python 3.11+ was not found. Install Python and add it to PATH first.'
}

Write-Host "Using Python: $interpreter"
if ($Check) {
    Write-Host 'Python check passed. No hosts or network changes made.'
    return
}

$child = $null
$added = $false
try {
    # The relay runs as the current normal user, in its own console window.
    $child = Start-Process -FilePath $interpreter -ArgumentList "-I -S -u `"$relay`"" `
        -WorkingDirectory $PSScriptRoot -PassThru

    # Do not change DNS until this exact process owns the loopback listener.
    $ready = $false
    for ($i = 0; $i -lt 40; $i++) {
        $child.Refresh()
        if ($child.HasExited) { throw 'Relay exited before becoming ready. Check port 443.' }
        $listener = Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort 443 `
            -State Listen -OwningProcess $child.Id -ErrorAction SilentlyContinue
        if ($listener) { $ready = $true; break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $ready) { throw 'Relay did not bind 127.0.0.1:443. No hosts entry added.' }

    Write-Host 'Approve the UAC prompt to add the temporary hosts entry.'
    Invoke-HostsAction 'Add'
    $added = $true

    $addresses = [Net.Dns]::GetHostAddresses($domain)
    if ($addresses.Count -ne 1 -or $addresses[0].IPAddressToString -ne '127.0.0.1') {
        throw 'DNS override verification failed. Do not start the update.'
    }

    $child.Refresh()
    if ($child.HasExited) { throw 'Relay stopped unexpectedly.' }
    Write-Host 'Ready. Open/reopen Apple Devices and select Update, not Restore, to preserve data.'
    Write-Host 'When the device has fully booted, press Ctrl+C in the relay window.'
    Write-Host 'Keep this launcher window open; approve the second UAC prompt for cleanup.'
    $child.WaitForExit()
    if ($child.ExitCode -ne 0) { Write-Warning "Relay exited with code $($child.ExitCode)." }
} finally {
    if ($added) {
        try {
            Write-Host 'Removing the temporary hosts entry...'
            Invoke-HostsAction 'Remove'
            Write-Host 'DNS override removed.'
        } catch {
            Write-Warning "Cleanup failed: $_"
            Write-Warning 'Run .\Start-Relay.ps1 -Cleanup before using Apple Devices again.'
        }
    } else {
        Write-Host 'No confirmed hosts change. If an add was interrupted, run -Cleanup to check.'
    }
    if ($null -ne $child) {
        $child.Refresh()
        if (-not $child.HasExited) { $child.Kill() }
        $child.Dispose()
    }
}
