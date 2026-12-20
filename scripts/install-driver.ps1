#Requires -RunAsAdministrator
param(
    [string]$DriverDir = $PSScriptRoot
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$InstallLog = Join-Path $env:TEMP "yaoying_idd_install.log"
try { Start-Transcript -Path $InstallLog -Force | Out-Null } catch {}

try {
# Detect TRUE native OS architecture (x64 PowerShell running on Windows 11 ARM64 reports PROCESSOR_ARCHITECTURE=AMD64)
$NativeArch = $env:PROCESSOR_ARCHITECTURE
try {
    $regArch = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment" -Name "PROCESSOR_ARCHITECTURE" -ErrorAction Stop).PROCESSOR_ARCHITECTURE
    if (-not [string]::IsNullOrWhiteSpace($regArch)) { $NativeArch = $regArch }
} catch {}
$ArchFolder = if ($NativeArch -eq "ARM64") { "arm64" } else { "x64" }

# Support both dual-arch layout (drivers\yaoying_idd\{x64,arm64}\) and flat layout (drivers\yaoying_idd\)
$CandidateSubDir = Join-Path $DriverDir $ArchFolder
if ((Test-Path (Join-Path $CandidateSubDir "yaoying_idd.inf")) -and (Test-Path (Join-Path $CandidateSubDir "yaoying_idd.dll"))) {
    $DriverDir = $CandidateSubDir
    Write-Host "==> 检测到本机原生架构为 $NativeArch，自动选用驱动目录：$DriverDir" -ForegroundColor Cyan
}

$InfPath = Join-Path $DriverDir "yaoying_idd.inf"
$DllPath = Join-Path $DriverDir "yaoying_idd.dll"
if (-not (Test-Path $InfPath)) {
    throw "未找到驱动 INF 文件：$InfPath"
}
if (-not (Test-Path $DllPath)) {
    throw "未找到匹配本机架构（$NativeArch）的驱动二进制：$DllPath。请先使用 build-driver.ps1 -Platform $($ArchFolder.ToUpper()) 编译对应架构驱动。"
}

# 0. 检查宿主架构与驱动 DLL PE Machine 是否匹配（ARM64 Windows 必须使用 ARM64 UMDF 驱动）
function Get-PeMachine([string]$Path) {
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $br = New-Object System.IO.BinaryReader($fs)
        $fs.Seek(0x3C, [System.IO.SeekOrigin]::Begin) | Out-Null
        $peOffset = $br.ReadInt32()
        $fs.Seek($peOffset + 4, [System.IO.SeekOrigin]::Begin) | Out-Null
        return $br.ReadUInt16()
    } finally {
        $fs.Dispose()
    }
}

$PeMachine = Get-PeMachine $DllPath
if ($NativeArch -eq "ARM64" -and $PeMachine -ne 0xAA64) {
    throw ("驱动架构不匹配：当前系统为 Windows ARM64，但 yaoying_idd.dll 的 PE Machine 为 0x{0:X4}（非 ARM64 0xAA64）。请确保安装包包含 arm64 驱动。" -f $PeMachine)
}
if ($NativeArch -eq "AMD64" -and $PeMachine -ne 0x8664) {
    throw ("驱动架构不匹配：当前系统为 Windows x64，但 yaoying_idd.dll 的 PE Machine 为 0x{0:X4}（非 x64 0x8664）。请确保安装包包含 x64 驱动。" -f $PeMachine)
}

# 将驱动文件暂存至本地 NTFS 目录，避免 Parallels 共享路径（C:\Mac\Home\...）触发 CryptoAPI / pnputil 权限异常
$LocalStageDir = Join-Path $env:TEMP "yaoying_idd_install"
New-Item -ItemType Directory -Force -Path $LocalStageDir | Out-Null
foreach ($f in @("yaoying_idd.inf", "yaoying_idd.dll", "yaoying_idd.cat", "yaoying_idd_test.cer")) {
    $srcFile = Join-Path $DriverDir $f
    if (Test-Path $srcFile) {
        Copy-Item -Path $srcFile -Destination (Join-Path $LocalStageDir $f) -Force
    }
}
$InfPath = Join-Path $LocalStageDir "yaoying_idd.inf"
$DllPath = Join-Path $LocalStageDir "yaoying_idd.dll"

# 若同目录存在测试签名公钥，自动导入到本机受信任根证书与受信任发布者存储区，并校验 testsigning 状态；
# 若为公开 CA / SignPath Foundation 正式签名包（无 yaoying_idd_test.cer），则仅将 .cat 签名发布者证书加入 TrustedPublisher 以支持静默安装。
$TestCer = Join-Path $LocalStageDir "yaoying_idd_test.cer"
$CatPath = Join-Path $LocalStageDir "yaoying_idd.cat"
$IsTestSigned = Test-Path $TestCer
if ($IsTestSigned) {
    Write-Host "==> 检测到测试签名证书，导入到本机受信任存储区..." -ForegroundColor Cyan
    $certObj = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($TestCer)
    $thumb = $certObj.Thumbprint
    foreach ($storeName in @("Root", "TrustedPublisher")) {
        $already = Get-ChildItem "Cert:\LocalMachine\$storeName" -ErrorAction SilentlyContinue |
            Where-Object { $_.Thumbprint -eq $thumb } | Select-Object -First 1
        if ($already) {
            Write-Host "    证书已存在于 LocalMachine\$storeName，跳过导入。" -ForegroundColor Gray
            continue
        }
        $imported = $false
        try {
            & certutil.exe -f -addstore $storeName "$TestCer" | Out-Null
            if ($LASTEXITCODE -eq 0) { $imported = $true }
        } catch {}
        if (-not $imported) {
            try {
                Import-Certificate -FilePath $TestCer -CertStoreLocation "Cert:\LocalMachine\$storeName" | Out-Null
                $imported = $true
            } catch {
                if ($storeName -eq "TrustedPublisher") {
                    Write-Warning "写入 LocalMachine\TrustedPublisher 被系统拒绝（$($_.Exception.Message)），已写入 Root 根证书，继续尝试安装驱动。"
                } else {
                    throw
                }
            }
        }
    }
    $TestSigningOn = $false
    try {
        $startOpts = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control" -Name "SystemStartOptions" -ErrorAction Stop).SystemStartOptions
        if ($startOpts -match "(?i)TESTSIGNING") { $TestSigningOn = $true }
    } catch {}
    if (-not $TestSigningOn) {
        try {
            $BcdOut = (& bcdedit.exe /enum "{current}" 2>&1 | Out-String)
            if ($BcdOut -match "testsigning\s+(Yes|是)") { $TestSigningOn = $true }
        } catch {
            Write-Host "    [INFO] 跳过 bcdedit 检测（当前系统策略限制运行 bcdedit.exe），继续安装驱动。" -ForegroundColor Gray
        }
    }
    if (-not $TestSigningOn) {
        Write-Warning "当前系统未启用测试签名模式（testsigning）。测试签名驱动可能会被 Windows 拦截（设备管理器 Code 52）。"
        Write-Warning "如需在测试机加载测试签名驱动，请执行：bcdedit /set testsigning on 并重启 Windows。"
    }
} elseif (Test-Path $CatPath) {
    try {
        $catSig = Get-AuthenticodeSignature -FilePath $CatPath -ErrorAction Stop
        if ($catSig -and $catSig.SignerCertificate) {
            $pubThumb = $catSig.SignerCertificate.Thumbprint
            $alreadyPub = Get-ChildItem "Cert:\LocalMachine\TrustedPublisher" -ErrorAction SilentlyContinue |
                Where-Object { $_.Thumbprint -eq $pubThumb } | Select-Object -First 1
            if (-not $alreadyPub) {
                $pubCer = Join-Path $LocalStageDir "yaoying_idd_publisher.cer"
                Export-Certificate -Cert $catSig.SignerCertificate -FilePath $pubCer -Force | Out-Null
                Write-Host "==> 导入驱动发布者证书（$($catSig.SignerCertificate.Subject)）至 LocalMachine\TrustedPublisher..." -ForegroundColor Cyan
                & certutil.exe -f -addstore "TrustedPublisher" "$pubCer" | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    Import-Certificate -FilePath $pubCer -CertStoreLocation "Cert:\LocalMachine\TrustedPublisher" -ErrorAction SilentlyContinue | Out-Null
                }
            }
        }
    } catch {
        Write-Warning "检查驱动发布者证书时出现提示：$($_.Exception.Message)"
    }
}

Write-Host "==> [1/3] 通过 pnputil 注册驱动包到系统驱动存储区..." -ForegroundColor Cyan
$PnpUtilSucceeded = $false
$PnpUtilExitCode = 0
pnputil.exe /add-driver "$InfPath" /install
$PnpUtilExitCode = $LASTEXITCODE
if ($PnpUtilExitCode -eq 0 -or $PnpUtilExitCode -eq 259 -or $PnpUtilExitCode -eq 3010) {
    $PnpUtilSucceeded = $true
} elseif ($PnpUtilExitCode -eq -2146762487 -or $PnpUtilExitCode -eq 0x800B0109) {
    Write-Warning "pnputil 返回 0x800B0109（未通过 WHQL 根信任校验），将尝试通过 SetupAPI / UpdateDriverForPlugAndPlayDevices 直装 UMDF 驱动（类似 IddSampleDriver / nefconw 方式）..."
} else {
    throw ("pnputil 注册驱动失败（退出码：{0} / 0x{1:X8}）。" -f $PnpUtilExitCode, ($PnpUtilExitCode -band 0xFFFFFFFF))
}

# 通过 SetupAPI + NewDev 创建或绑定 Root\YaoyingIddCx 虚拟显示适配器节点（无需额外 devcon.exe / nefconw.exe）
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class YaoyingIddInstaller {
    private static readonly Guid GUID_DEVCLASS_DISPLAY = new Guid("4d36e968-e325-11ce-bfc1-08002be10318");
    private const uint DICD_GENERATE_ID = 0x00000001;
    private const uint SPDRP_HARDWAREID = 0x00000001;
    private const uint DIF_REGISTERDEVICE = 0x00000019;
    private const uint DIF_REMOVE = 0x00000005;
    private const uint INSTALLFLAG_FORCE = 0x00000001;

    [StructLayout(LayoutKind.Sequential)]
    private struct SP_DEVINFO_DATA {
        public uint cbSize;
        public Guid ClassGuid;
        public uint DevInst;
        public IntPtr Reserved;
    }

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid ClassGuid, IntPtr hwndParent);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool SetupDiCreateDeviceInfo(
        IntPtr DeviceInfoSet, string DeviceName, ref Guid ClassGuid, string DeviceDescription,
        IntPtr hwndParent, uint CreationFlags, ref SP_DEVINFO_DATA DeviceInfoData);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool SetupDiSetDeviceRegistryProperty(
        IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, uint Property,
        byte[] PropertyBuffer, uint PropertyBufferSize);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiCallClassInstaller(
        uint InstallFunction, IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiDestroyDeviceInfoList(IntPtr DeviceInfoSet);

    [DllImport("newdev.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool UpdateDriverForPlugAndPlayDevices(
        IntPtr hwndParent, string HardwareId, string FullInfPath, uint InstallFlags, out bool bRebootRequired);

    public static void UpdateExistingDevice(string infPath) {
        bool rebootRequired = false;
        if (!UpdateDriverForPlugAndPlayDevices(IntPtr.Zero, "Root\\YaoyingIddCx", infPath, INSTALLFLAG_FORCE, out rebootRequired)) {
            int err = Marshal.GetLastWin32Error();
            throw new Exception(string.Format("UpdateDriverForPlugAndPlayDevices 失败（错误码：0x{0:X8} / {1}）", err, new System.ComponentModel.Win32Exception(err).Message));
        }
    }

    public static void InstallRootDevice(string infPath) {
        Guid cls = GUID_DEVCLASS_DISPLAY;
        IntPtr devInfoSet = SetupDiCreateDeviceInfoList(ref cls, IntPtr.Zero);
        if (devInfoSet == new IntPtr(-1)) {
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        bool registered = false;
        SP_DEVINFO_DATA devData = new SP_DEVINFO_DATA();
        try {
            devData.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
            if (!SetupDiCreateDeviceInfo(devInfoSet, "Display", ref cls, "Yaoying Virtual Extended Display Adapter",
                                         IntPtr.Zero, DICD_GENERATE_ID, ref devData)) {
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            }

            string hwIdMultiSz = "Root\\YaoyingIddCx\0\0";
            byte[] hwBytes = System.Text.Encoding.Unicode.GetBytes(hwIdMultiSz);
            if (!SetupDiSetDeviceRegistryProperty(devInfoSet, ref devData, SPDRP_HARDWAREID, hwBytes, (uint)hwBytes.Length)) {
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            }

            if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, devInfoSet, ref devData)) {
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            }
            registered = true;

            bool rebootRequired = false;
            if (!UpdateDriverForPlugAndPlayDevices(IntPtr.Zero, "Root\\YaoyingIddCx", infPath, INSTALLFLAG_FORCE, out rebootRequired)) {
                int err = Marshal.GetLastWin32Error();
                throw new Exception(string.Format("UpdateDriverForPlugAndPlayDevices 失败（错误码：0x{0:X8} / {1}）", err, new System.ComponentModel.Win32Exception(err).Message));
            }
            registered = false;
        } catch {
            if (registered) {
                try { SetupDiCallClassInstaller(DIF_REMOVE, devInfoSet, ref devData); } catch {}
            }
            throw;
        } finally {
            SetupDiDestroyDeviceInfoList(devInfoSet);
        }
    }
}
"@

$Existing = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
    ($_.HardwareID -contains "Root\YaoyingIddCx") -or ($_.InstanceId -like "ROOT\DISPLAY\*" -and $_.FriendlyName -like "*Yaoying*")
}
if (-not $Existing) {
    Write-Host "==> [2/3] 创建 Root\YaoyingIddCx 虚拟显示适配器节点并绑定驱动..." -ForegroundColor Cyan
    [YaoyingIddInstaller]::InstallRootDevice($InfPath)
} else {
    if ($PnpUtilSucceeded) {
        Write-Host "==> [2/3] 检测到已存在 Yaoying 虚拟显示适配器，已通过 pnputil 就地更新并重启节点以生效最新权限配置..." -ForegroundColor Green
    } else {
        Write-Host "==> [2/3] 检测到已存在 Yaoying 虚拟显示适配器，尝试通过 SetupAPI 就地更新驱动..." -ForegroundColor Cyan
        [YaoyingIddInstaller]::UpdateExistingDevice($InfPath)
    }
    foreach ($dev in $Existing) {
        if (-not [string]::IsNullOrWhiteSpace($dev.InstanceId)) {
            & pnputil.exe /restart-device "$($dev.InstanceId)" | Out-Null
        }
    }
}

Write-Host "==> [3/3] 核验虚拟显示适配器运行状态..." -ForegroundColor Cyan
Start-Sleep -Milliseconds 600
$Installed = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
    ($_.HardwareID -contains "Root\YaoyingIddCx") -or ($_.FriendlyName -like "*Yaoying Virtual Extended Display*")
}
if (-not $Installed) {
    throw "安装脚本执行完毕，但未在设备管理器中检测到 Root\YaoyingIddCx 适配器节点。"
}
$Installed | Format-Table Status, Class, FriendlyName, InstanceId, Problem -AutoSize | Out-Host
$Unhealthy = $Installed | Where-Object { $_.Status -ne "OK" }
if ($Unhealthy) {
    $prob = ($Unhealthy | Select-Object -First 1).Problem
    throw "虚拟显示适配器已创建但状态异常（Status=$($Unhealthy[0].Status), Problem=$prob）。若为 Code 52（未验证数字签名），请确认已启用 testsigning 并重启，或使用微软 WHQL 正式签名驱动。"
}

Write-Host "[OK] 遥映 Windows IddCx 虚拟扩展屏驱动安装并启动成功。" -ForegroundColor Green
} catch {
    Write-Host ""
    Write-Host "[ERROR] 虚拟扩展屏驱动安装失败：$($_.Exception.Message)" -ForegroundColor Red
    Write-Host "详细日志已保存至：$InstallLog" -ForegroundColor Yellow
    try { Stop-Transcript | Out-Null } catch {}
    if ([Environment]::UserInteractive) {
        Write-Host ""
        Read-Host "按回车键关闭窗口"
    }
    exit 1
} finally {
    try { Stop-Transcript | Out-Null } catch {}
}
