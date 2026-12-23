# Apple Devices 1109 Relay

A small, dependency-free Windows workaround for **Apple Devices error 1109** when
updating or restoring an iPhone or iPad.

This is an unofficial tool, not an Apple product. It is an independent
implementation of the record-pacing workaround documented by
[protomi](https://github.com/protomi/apple-devices-windows-ipad-update-tmp-fix).
Credit to protomi for documenting the underlying workaround.

## Is this the right error?

In the Apple Devices updater log, look for a pattern like:

```text
Started checkpoint id: 0x6B4 (await_system_image_invert_retry)
CFURLConnectionSendSynchronousRequest() error: The request timed out.
CFError domain:AMRestoreErrorDomain code:1109 description:Error retrieving WKMS decryption key
Restore Checkpoint Fingerprint: 06B4.0000
```

Apple describes error 1109 as a [software update server communication error](https://support.apple.com/en-us/108396).
This tool addresses a narrower suspected failure: the Windows Apple Devices
network stack stalls while fetching an AEA system-image decryption key after a
redirect from Apple's WKMS endpoint to its CDN. Pacing the incoming TLS records
has worked in repeated recovery updates, but this diagnosis is not an official
Apple finding and the tool does not fix every possible cause of 1109.

## Requirements

- Windows 10/11, Windows PowerShell 5.1 and Python 3.11 or newer on PATH.
- Apple Devices installed, with the iPhone/iPad connected by USB.
- A recent backup if possible. Do not interrupt an active update.
- Port 443 available on loopback. No existing hosts override for the key CDN.

## Run

Clone or download this repository, inspect the scripts, and open **normal
(non-administrator)** PowerShell in its directory:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Start-Relay.ps1
```

The execution-policy option applies to this PowerShell process only; it does not
change your permanent Windows policy. Do not run scripts you have not reviewed.

1. Approve the UAC prompt that adds the temporary hosts entry.
2. Wait for the launcher to report **Ready**. Open or restart Apple Devices.
3. Put the device into recovery mode if needed and select **Update** to reinstall
   iOS/iPadOS while attempting to preserve your data. Restore erases the device.
4. Keep both windows open until the update and any on-device data recovery have
   finished and the phone/tablet has booted.
5. Press **Ctrl+C in the relay window**. Approve the second UAC prompt to remove
   the hosts entry and flush DNS.

If a previous manual workaround left an **unmarked** entry for
`fcs-keys-pub-prod.cdn-apple.com`, the launcher deliberately refuses to overwrite
it. Inspect your hosts file and remove only that previous temporary entry before
retrying.

### After an interruption or failed cleanup

If Windows restarts, the launcher is killed, or the second UAC prompt is declined,
the hosts entry may remain. After stopping the relay, run:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Start-Relay.ps1 -Cleanup
```

This removes only the exact line managed by this project and flushes DNS. If the
managed line was edited, inspect the file manually. Backups of the original
bytes before each actual hosts-file modification remain in
`%SystemRoot%\System32\drivers\etc\hosts.apple-devices-1109-relay.*.bak`.
Only restore a backup manually if you are sure it will not overwrite unrelated
changes.

Check that the override is gone:

```powershell
[Net.Dns]::GetHostAddresses('fcs-keys-pub-prod.cdn-apple.com') |
    Select-Object -ExpandProperty IPAddressToString
```

The result should no longer contain `127.0.0.1`.

## How it works

```text
Apple Devices
    |
    | TLS connection to fcs-keys-pub-prod.cdn-apple.com
    v
127.0.0.1:443 (temporary hosts entry)
    |
    | TCP forwarding, 50 ms pause between incoming TLS records
    v
fcs-keys.g.aaplimg.com:443 (Apple CDN)
```

TLS is not terminated or decrypted by the relay. The original handshake,
certificate verification, encrypted data and application-level messages remain
between Apple Devices and the CDN. Only the server-to-client **timing** is
changed; TCP is a byte stream, so the script cannot guarantee individual network
packets.

## Audit and security

- [relay.py](relay.py): standard-library Python only, fixed loopback listener,
  fixed upstream destination, complete-record parsing and bounded record sizes.
  No HTTP proxy, certificate manipulation, credentials or payload logging.
- [Start-Relay.ps1](Start-Relay.ps1): non-elevated launcher; checks that its Python
  process owns the listener before changing DNS and verifies the override.
- [Set-RelayHosts.ps1](Set-RelayHosts.ps1): the only elevated component. Edits the
  fixed Windows hosts file, creates backups, and removes its own marked entry
  instead of overwriting unrelated hosts entries. No downloads or installation.

The tool does not bypass signing, activation, passcodes or Apple's security
checks. It is not a general-purpose proxy or a replacement for a backup.
No external Python packages, services, scheduled tasks or permanent execution
policy changes are required.

## Tests

```powershell
python -m unittest discover -s tests -v
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Set-RelayHosts.ps1 -Action Test
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Start-Relay.ps1 -Check
```

Python tests cover byte fidelity, record pacing, incomplete input, oversized
records, EOF and bidirectional forwarding using local test data. The PowerShell
test action checks hosts-text changes without editing the actual hosts file or
requiring elevation. The launcher check exercises Python discovery and version checking without starting the relay or modifying hosts. None of these tests sends traffic to Apple.

### Validation status

- Automated Python relay tests: Windows and Linux.
- Windows PowerShell hosts-text tests and Python interpreter detection.
- Live Windows 11 dry run: launcher started the relay without elevation, added
  the temporary mapping via UAC, forwarded TLS records to the Apple CDN, and
  received an HTTP 403 response from the CDN root with normal TLS verification.
- Cleanup dry run: second UAC prompt removed the temporary mapping, restored the
  original hosts file byte-for-byte (matching SHA-256), restored public DNS
  resolution, and released the loopback listener.

**Pending:** an actual iPhone/iPad update using this independent implementation.
The dry run verifies real connectivity and the launcher/cleanup workflow, not
that this workaround resolves error 1109 inside Apple Devices.

## License

[MIT](LICENSE). Use at your own risk; make a backup before updating your device.
