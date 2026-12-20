# Yaoying Virtual Display Driver (`yaoying_idd`)

An open-source Windows 10/11 User-Mode Indirect Display Driver (**UMDF 2 / IddCx 1.4**) that creates dynamic software virtual monitors on demand via a minimal local IOCTL interface (`x64` and `ARM64`).

> **中文简介**：遥映 Windows 虚拟扩展屏开源驱动（基于微软 UMDF 2 + IddCx 1.4），通过本地 IOCTL 动态挂载/卸载自定义分辨率与刷新率的虚拟显示器，无网络访问、无遥测数据采集。

## Features

- **Pure User-Mode Architecture (UMDF 2 / IddCx 1.4)**: Runs inside Windows `WUDFHost.exe`; uses inbox Microsoft-signed `WUDFRd.sys` and `IndirectKmd.sys` with no custom kernel `.sys` binary.
- **Dynamic Virtual Monitors**: Dynamically attach, resize, refresh-rate switch, or detach virtual monitors (up to 4) at runtime without rebooting.
- **Dynamic VESA EDID 1.4 Generation**: Generates valid 128-byte EDID blocks matching requested `(width, height, refreshHz)` on the fly.
- **Low-Latency D3D11 SwapChain Consumer**: Dedicated swapchain acquisition thread keeps DWM compositing active for zero-copy DXGI Desktop Duplication capture.
- **Dual-Architecture Universal Driver**: Supports both `x64` and `ARM64` Windows 10 (1903+) and Windows 11 with modern `Include=WUDFRD.inf` / `Needs=WUDFRD.NT*` Universal INF compliance.

## Repository Layout

- `include/yaoying_idd_ioctl.h`: Shared device interface GUID, IOCTL control codes, and request/response structures.
- `src/driver.{h,cpp}`: UMDF 2 + IddCx 1.4 adapter initialization, dynamic monitor arrival/departure, and IOCTL handler.
- `src/edid.{h,cpp}`: VESA EDID 1.4 descriptor generator.
- `src/swapchain.{h,cpp}`: D3D11/DXGI SwapChain frame consumption loop.
- `yaoying_idd.inf` / `yaoying_idd.vcxproj`: Universal driver INF and MSBuild project (`x64` / `ARM64`).
- `packages.config` / `Directory.Build.props`: Reproducible CI build integration with official Microsoft Windows SDK & WDK NuGet packages.
- `scripts/`: Local WDK environment setup (`setup-wdk-env.ps1`), build (`build-driver.ps1`), install (`install-driver.ps1`), and uninstall (`uninstall-driver.ps1`).
- `.github/workflows/build-and-sign.yml`: Automated GitHub Actions CI build and SignPath signing pipeline.

## Local Build (Windows)

Requirements: Visual Studio 2022 (Desktop development with C++) + Windows SDK & WDK 10/11 (`IddCx 1.4`).

```powershell
# Optional: one-click WDK / MSBuild environment setup (Administrator PowerShell)
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\setup-wdk-env.ps1" -BuildNow

# Build x64 or ARM64 Release (add -TestSign for local test signing)
.\scripts\build-driver.ps1 -Platform x64 -Configuration Release -TestSign
```

## Install / Uninstall (Administrator PowerShell)

```powershell
# Install (auto-detects native x64 vs ARM64)
powershell -NoProfile -ExecutionPolicy Bypass -File ".\install-driver.ps1"

# Uninstall (add -RemoveTestCert to also clean local test certificate)
powershell -NoProfile -ExecutionPolicy Bypass -File ".\uninstall-driver.ps1"
```

> **Note on Windows Driver Signing**:
> - Local `-TestSign` builds require enabling Windows test signing (`bcdedit /set testsigning on` + reboot).
> - Release builds follow our [Code Signing Policy](CODE_SIGNING_POLICY.md) (**Free code signing provided by SignPath.io, certificate by SignPath Foundation**). Note that on Windows 11 ARM64 or systems enforcing strict Microsoft-only driver policies, Microsoft Partner Center Attestation / WHQL signing may still be required.

## IOCTL Interface

- **Device Interface GUID**: `{8D41F2A7-9B24-4D62-A4F1-6C5E22D05959}`
- `0x801` (`kIoctlYaoyingIddEnsureMonitor`): Create or update a virtual monitor `(width, height, refreshHz, scalePercent)` and return `monitorId`.
- `0x802` (`kIoctlYaoyingIddRemoveMonitor`): Detach a virtual monitor by `monitorId` (`0` detaches all).
- `0x803` (`kIoctlYaoyingIddQueryStatus`): Query driver version, active monitor count, and max supported monitors.

## Security & Code Signing Policy

- License: [MIT License](LICENSE)
- Security & Privacy: [SECURITY.md](SECURITY.md)
- Code Signing Policy: [CODE_SIGNING_POLICY.md](CODE_SIGNING_POLICY.md)
