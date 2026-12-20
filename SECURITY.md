# Security Policy

## Supported Versions

Only the latest tagged release of `yaoying_idd` (Windows 10 1903+ and Windows 11, `x64` and `ARM64`) receives security and driver-compatibility updates.

## Driver Architecture & Security Boundaries

- **User-Mode Execution (UMDF 2 / IddCx 1.4)**: `yaoying_idd.dll` runs strictly inside the sandboxed Windows User-Mode Driver Host (`WUDFHost.exe`), not in kernel mode. Kernel reflection (`WUDFRd.sys`) and indirect display mediation (`IndirectKmd.sys`) are inbox Microsoft-signed Windows components.
- **Local-Only IOCTL Surface**: The driver exposes only three fixed-size IOCTLs (`0x801` EnsureMonitor, `0x802` RemoveMonitor, `0x803` QueryStatus) over device interface `{8D41F2A7-9B24-4D62-A4F1-6C5E22D05959}` with explicit bounds validation on resolution, refresh rate, and monitor count (`<= 4`).
- **No Network & No Telemetry**: The driver does not open sockets, read user files, or transmit diagnostic/usage data.

## Verifying Release Signatures

Before installing a release package on Windows, you can verify the digital signature with PowerShell:

```powershell
Get-AuthenticodeSignature .\yaoying_idd.dll | Format-List Status, SignerCertificate
Get-AuthenticodeSignature .\yaoying_idd.cat | Format-List Status, SignerCertificate
```

## Reporting a Vulnerability

Please report suspected security issues via GitHub Security Advisories (private vulnerability reporting) in this repository. We aim to acknowledge reports within 72 hours and publish a fix promptly upon confirmation.
