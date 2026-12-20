#Requires -RunAsAdministrator
<#
.SYNOPSIS
    一键配置遥映 Windows 虚拟扩展屏驱动（yaoying_idd）编译环境。
.DESCRIPTION
    自动完成以下动作：
    1. 定位 Visual Studio 2022 / Build Tools 目录（兼容 C:\MirrorBuild\VS 独立目录）；
    2. 如检测到 Visual Studio Installer，自动补装 x64/ARM64 MSVC v143 生成工具与 Spectre 缓解库；
    3. 检查 WDK 10/11（IddCx 1.4 头文件），缺失时尝试通过本地安装包或 winget 自动安装；
    4. 自动从 WDK.vsix 提取并集成 WindowsUserModeDriver10.0 平台工具集到 VS 的 MSBuild 目录（修复 MSB8020）；
    5. 输出完整环境体检报告，传入 -BuildNow 可立即编译并测试签名驱动。
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File ".\drivers\yaoying_idd\scripts\setup-wdk-env.ps1"
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File ".\drivers\yaoying_idd\scripts\setup-wdk-env.ps1" -Platform ARM64 -BuildNow
#>
param(
    [ValidateSet("Auto", "x64", "ARM64", "All")]
    [string]$Platform = "Auto",
    [string]$VsInstallDir = "",
    [switch]$SkipVsComponents,
    [switch]$BuildNow
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.IO.Compression.FileSystem

$HostArch = $env:PROCESSOR_ARCHITECTURE
if ($Platform -eq "Auto") {
    $TargetPlatforms = if ($HostArch -eq "ARM64") { @("ARM64", "x64") } else { @("x64") }
} elseif ($Platform -eq "All") {
    $TargetPlatforms = @("x64", "ARM64")
} else {
    $TargetPlatforms = @($Platform)
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " 遥映 yaoying_idd 驱动构建环境一键配置 (Host=$HostArch, Targets=$($TargetPlatforms -join ','))" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

# ------------------------------------------------------------------
# 1. 定位 Visual Studio / Build Tools 安装目录
# ------------------------------------------------------------------
function Resolve-VsInstallPath([string]$ExplicitPath) {
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath) -and (Test-Path $ExplicitPath)) {
        return (Resolve-Path $ExplicitPath).Path
    }
    $vsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vsWhere) {
        $detected = (& $vsWhere -latest -products * -requires Microsoft.Component.MSBuild -property installationPath) | Select-Object -First 1
        if (-not [string]::IsNullOrWhiteSpace($detected) -and (Test-Path $detected)) {
            return $detected.Trim()
        }
    }
    foreach ($cand in @(
        "C:\MirrorBuild\VS",
        "C:\Program Files\Microsoft Visual Studio\2022\BuildTools",
        "C:\Program Files\Microsoft Visual Studio\2022\Community",
        "C:\Program Files\Microsoft Visual Studio\2022\Professional",
        "C:\Program Files\Microsoft Visual Studio\2022\Enterprise"
    )) {
        if (Test-Path (Join-Path $cand "MSBuild\Microsoft\VC\v170\Microsoft.CppBuild.targets")) {
            return $cand
        }
    }
    return ""
}

$VsPath = Resolve-VsInstallPath $VsInstallDir
if ([string]::IsNullOrWhiteSpace($VsPath)) {
    throw "未找到 Visual Studio 2022 或 Build Tools（含 MSBuild v170）。请先安装 Visual Studio 2022 Build Tools。"
}
Write-Host "[1/4] 检测到 VS 目录: $VsPath" -ForegroundColor Green

# ------------------------------------------------------------------
# 2. 检查并按需通过 Visual Studio Installer 补装 MSVC 工具链与 Spectre 库
# ------------------------------------------------------------------
function Test-MsvcToolsetReady([string]$Root, [string]$Arch) {
    $vcToolsRoot = Join-Path $Root "VC\Tools\MSVC"
    if (-not (Test-Path $vcToolsRoot)) { return @{ Compiler = $false; Spectre = $false } }
    $latestMsvc = Get-ChildItem $vcToolsRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $latestMsvc) { return @{ Compiler = $false; Spectre = $false } }
    $archLower = $Arch.ToLower()
    $clFound = @(Get-ChildItem (Join-Path $latestMsvc.FullName "bin") -Recurse -Filter "cl.exe" -ErrorAction SilentlyContinue |
        Where-Object { $_.DirectoryName -match "\\$archLower$" }).Count -gt 0
    $spectreFound = Test-Path (Join-Path $latestMsvc.FullName "lib\spectre\$archLower")
    return @{ Compiler = $clFound; Spectre = $spectreFound }
}

$missingComponents = New-Object 'System.Collections.Generic.List[string]'
foreach ($arch in $TargetPlatforms) {
    $check = Test-MsvcToolsetReady $VsPath $arch
    if ($arch -eq "x64") {
        if (-not $check.Compiler) { $missingComponents.Add("Microsoft.VisualStudio.Component.VC.Tools.x86.x64") }
        if (-not $check.Spectre)  { $missingComponents.Add("Microsoft.VisualStudio.Component.VC.Runtimes.x86.x64.Spectre") }
    } elseif ($arch -eq "ARM64") {
        if (-not $check.Compiler) { $missingComponents.Add("Microsoft.VisualStudio.Component.VC.Tools.ARM64") }
        if (-not $check.Spectre)  { $missingComponents.Add("Microsoft.VisualStudio.Component.VC.Runtimes.ARM64.Spectre") }
    }
}

$VsInstallerSetup = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe"
if (-not $SkipVsComponents -and $missingComponents.Count -gt 0) {
    Write-Host "[2/4] 检测到缺少以下 MSVC 驱动编译组件：" -ForegroundColor Yellow
    $missingComponents | ForEach-Object { Write-Host "      - $_" -ForegroundColor Yellow }
    if (Test-Path $VsInstallerSetup) {
        Write-Host "      正在调用 Visual Studio Installer 自动补装（请等待完成）..." -ForegroundColor Cyan
        $argsList = @("modify", "--installPath", "`"$VsPath`"", "--passive", "--norestart")
        foreach ($comp in ($missingComponents | Select-Object -Unique)) {
            $argsList += @("--add", $comp)
        }
        $proc = Start-Process -FilePath $VsInstallerSetup -ArgumentList $argsList -Wait -PassThru
        if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 3010) {
            Write-Warning "Visual Studio Installer 返回退出码 $($proc.ExitCode)，若后续编译报缺编译器/Spectre 库请在 VS Installer 中手动勾选上述组件。"
        } else {
            Write-Host "      VS 组件补装完成。" -ForegroundColor Green
        }
    } else {
        Write-Warning "未找到 Visual Studio Installer ($VsInstallerSetup)，跳过自动补装；若后续编译报 MSB8040 或缺编译器，请手动安装对应组件。"
    }
} else {
    Write-Host "[2/4] MSVC 编译器与 Spectre 缓解库已就绪（或已跳过检查）。" -ForegroundColor Green
}

# ------------------------------------------------------------------
# 3. 检查 WDK（IddCx 1.4 头文件）；缺失时尝试自动安装
# ------------------------------------------------------------------
function Find-IddCxHeader {
    return Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\Include\*\um\iddcx\1.4\iddcx.h" -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
}

$IddHeader = Find-IddCxHeader
if (-not $IddHeader) {
    Write-Host "[3/4] 未检测到 WDK IddCx 1.4 头文件，尝试自动安装 WDK 10.0.26100..." -ForegroundColor Yellow
    $localWdkExe = @(
        "C:\Mac\Home\Downloads\wdksetup.exe",
        "$env:USERPROFILE\Downloads\wdksetup.exe",
        "C:\MirrorBuild\wdksetup.exe"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1

    if ($localWdkExe) {
        Write-Host "      发现本地安装包 $localWdkExe，正在静默安装 WDK..." -ForegroundColor Cyan
        $p = Start-Process -FilePath $localWdkExe -ArgumentList "/features", "+", "/quiet", "/norestart" -Wait -PassThru
        if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
            throw "wdksetup.exe 安装失败（退出码：$($p.ExitCode)），请手动双击运行 $localWdkExe。"
        }
    } else {
        $wingetCmd = Get-Command winget -ErrorAction SilentlyContinue
        if ($wingetCmd) {
            Write-Host "      尝试重置 winget 源并安装 Microsoft.WindowsWDK.10.0.26100..." -ForegroundColor Cyan
            & winget source reset --force | Out-Null
            & winget install --id Microsoft.WindowsWDK.10.0.26100 --accept-package-agreements --accept-source-agreements
        }
    }
    $IddHeader = Find-IddCxHeader
    if (-not $IddHeader) {
        throw "仍未检测到 iddcx.h。请手动从 https://learn.microsoft.com/en-us/windows-hardware/drivers/download-the-wdk 下载并安装 WDK 10.0.26100 后重新运行本脚本。"
    }
}
Write-Host "[3/4] 检测到 WDK 头文件: $($IddHeader.FullName)" -ForegroundColor Green

# ------------------------------------------------------------------
# 4. 集成 WindowsUserModeDriver10.0 平台工具集（兼容 WDK 10.0.26100+ 新版组件与旧版 WDK.vsix）
# ------------------------------------------------------------------
$v170Dir = Join-Path $VsPath "MSBuild\Microsoft\VC\v170"
$toolsetCheckPaths = $TargetPlatforms | ForEach-Object {
    Join-Path $v170Dir "Platforms\$_\PlatformToolsets\WindowsUserModeDriver10.0\Toolset.props"
}
$needIntegrateVsix = @($toolsetCheckPaths | Where-Object { -not (Test-Path $_) }).Count -gt 0

if ($needIntegrateVsix) {
    Write-Host "[4/4] 未在 $v170Dir 中找到 WindowsUserModeDriver10.0，开始自动集成 WDK 工具集..." -ForegroundColor Cyan

    # 方案 A（WDK 10.0.26100 / 24H2 官方方式）：通过 Visual Studio Installer 安装 WDK 组件
    if (Test-Path $VsInstallerSetup) {
        $isBuildTools = ($VsPath -match "BuildTools") -or (-not (Test-Path (Join-Path $VsPath "Common7\IDE\devenv.exe")))
        $wdkCompId = if ($isBuildTools) {
            "Component.Microsoft.Windows.DriverKit.BuildTools"
        } else {
            "Microsoft.Windows.DriverKit"
        }
        Write-Host "      [A] 检测到 Visual Studio Installer，尝试安装组件 $wdkCompId ..." -ForegroundColor Cyan
        $vsArgs = @("modify", "--installPath", "`"$VsPath`"", "--add", $wdkCompId, "--passive", "--norestart")
        $proc = Start-Process -FilePath $VsInstallerSetup -ArgumentList $vsArgs -Wait -PassThru
        if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 3010) {
            # 若 C:\MirrorBuild\VS 不在 VS Installer 实例列表中，尝试用 install 叠加到现有路径
            Write-Host "      modify 返回 $($proc.ExitCode)，尝试检查组件状态..." -ForegroundColor Yellow
            $altCompId = if ($isBuildTools) { "Microsoft.Windows.DriverKit" } else { "Component.Microsoft.Windows.DriverKit.BuildTools" }
            $proc2 = Start-Process -FilePath $VsInstallerSetup -ArgumentList @("modify", "--installPath", "`"$VsPath`"", "--add", $altCompId, "--passive", "--norestart") -Wait -PassThru
            if ($proc2.ExitCode -ne 0 -and $proc2.ExitCode -ne 3010) {
                Write-Warning "VS Installer 自动添加 WDK 组件未成功（退出码 $($proc.ExitCode) / $($proc2.ExitCode)），继续尝试方案 B..."
            }
        }
    }

    # 重新检测是否已就位
    $needIntegrateVsix = @($toolsetCheckPaths | Where-Object { -not (Test-Path $_) }).Count -gt 0

    # 方案 B（兼容旧版 WDK 或全盘 VSIX）：在 Windows Kits\10 全目录下搜索 WDK.vsix 并解压 MSBuild 工具集
    if ($needIntegrateVsix) {
        $vsixCandidates = @(Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10" -Recurse -Filter "WDK.vsix" -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending)
        if ($vsixCandidates.Count -gt 0) {
            Write-Host "      [B] 找到 WDK.vsix，正在提取 MSBuild 驱动工具集到 $VsPath\MSBuild ..." -ForegroundColor Cyan
            $archHint = if ($HostArch -eq "ARM64") { "arm64" } else { "amd64" }
            $orderedCandidates = @(
                $vsixCandidates | Where-Object { $_.FullName -match "\\VS2022\\" -and $_.FullName -match "\\$archHint\\" }
                $vsixCandidates | Where-Object { $_.FullName -match "\\VS2022\\" }
                $vsixCandidates
            ) | Select-Object -Unique

            $extractedCount = 0
            foreach ($cand in $orderedCandidates) {
                $zip = [System.IO.Compression.ZipFile]::OpenRead($cand.FullName)
                try {
                    $matchingEntries = @($zip.Entries | Where-Object {
                        -not [string]::IsNullOrEmpty($_.Name) -and (
                            $_.FullName -match "(?i)(^|/)(\$?MSBuild/)?(Microsoft/VC/v170/.+)$" -or
                            $_.FullName -match "(?i)(^|/)(\$?MSBuild/)?(Microsoft/VisualStudio/.+)$"
                        )
                    })
                    if ($matchingEntries.Count -eq 0) { continue }
                    Write-Host "      使用 VSIX: $($cand.FullName)（匹配 $($matchingEntries.Count) 个 MSBuild 文件）" -ForegroundColor Gray
                    foreach ($entry in $matchingEntries) {
                        $relPath = $null
                        if ($entry.FullName -match "(?i)(Microsoft/VC/v170/.+)$") {
                            $relPath = $matches[1]
                        } elseif ($entry.FullName -match "(?i)(Microsoft/VisualStudio/.+)$") {
                            $relPath = $matches[1]
                        }
                        if (-not $relPath) { continue }
                        $destPath = Join-Path (Join-Path $VsPath "MSBuild") ($relPath -replace '/', '\')
                        $destParent = Split-Path $destPath -Parent
                        if (-not (Test-Path $destParent)) {
                            New-Item -ItemType Directory -Force -Path $destParent | Out-Null
                        }
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $true)
                        $extractedCount++
                    }
                    break
                } finally {
                    $zip.Dispose()
                }
            }
            if ($extractedCount -gt 0) {
                Write-Host "      已成功从 WDK.vsix 集成 $extractedCount 个文件到 $VsPath\MSBuild" -ForegroundColor Green
            }
        }
    }

    # 方案 C：若本机另一个 VS 实例已装好 WindowsUserModeDriver10.0，将其同步复制到当前 $VsPath
    $needIntegrateVsix = @($toolsetCheckPaths | Where-Object { -not (Test-Path $_) }).Count -gt 0
    if ($needIntegrateVsix) {
        $otherRoots = @(
            "C:\Program Files\Microsoft Visual Studio\2022\BuildTools",
            "C:\Program Files\Microsoft Visual Studio\2022\Community",
            "C:\Program Files\Microsoft Visual Studio\2022\Professional",
            "C:\Program Files\Microsoft Visual Studio\2022\Enterprise"
        ) | Where-Object { $_ -ne $VsPath -and (Test-Path (Join-Path $_ "MSBuild\Microsoft\VC\v170\Platforms\x64\PlatformToolsets\WindowsUserModeDriver10.0\Toolset.props")) }
        if ($otherRoots.Count -gt 0) {
            $donor = $otherRoots[0]
            Write-Host "      [C] 从本机另一 VS 实例 ($donor) 同步 WDK 工具集到 $VsPath ..." -ForegroundColor Cyan
            foreach ($sub in @("MSBuild\Microsoft\VC\v170\Platforms", "MSBuild\Microsoft\VisualStudio")) {
                $srcSub = Join-Path $donor $sub
                if (Test-Path $srcSub) {
                    Copy-Item "$srcSub\*" (Join-Path $VsPath $sub) -Recurse -Force
                }
            }
        }
    }

    # 最终验证
    $stillMissing = @($toolsetCheckPaths | Where-Object { -not (Test-Path $_) })
    if ($stillMissing.Count -gt 0) {
        Write-Warning "仍未在 $v170Dir 下找到 WindowsUserModeDriver10.0 工具集。"
        Write-Host ""
        Write-Host "原因说明：WDK 10.0.26100 (24H2) 已取消旧版 WDK.vsix，改为在 Visual Studio Installer 中安装。" -ForegroundColor Yellow
        Write-Host "请打开 Visual Studio Installer -> 修改 ->「单个组件」-> 搜索并勾选「Windows Driver Kit」完成安装，然后重跑本脚本。" -ForegroundColor Yellow
        if (Test-Path $VsInstallerSetup) {
            Write-Host "正在为你打开 Visual Studio Installer..." -ForegroundColor Cyan
            Start-Process -FilePath $VsInstallerSetup
        }
        throw "缺少 WindowsUserModeDriver10.0 平台工具集（请在 Visual Studio Installer 勾选 Windows Driver Kit 后重试）。"
    } else {
        Write-Host "      WindowsUserModeDriver10.0 平台工具集集成成功！" -ForegroundColor Green
    }
} else {
    Write-Host "[4/4] WindowsUserModeDriver10.0 平台工具集已在 $v170Dir 就绪。" -ForegroundColor Green
}

# ------------------------------------------------------------------
# 5. 环境体检汇总
# ------------------------------------------------------------------
Write-Host ""
Write-Host "==================== 环境体检报告 ====================" -ForegroundColor Cyan
Write-Host "  VS 目录   : $VsPath"
Write-Host "  WDK 头文件: $($IddHeader.FullName)"
foreach ($arch in $TargetPlatforms) {
    $mc = Test-MsvcToolsetReady $VsPath $arch
    $tsOk = Test-Path (Join-Path $v170Dir "Platforms\$arch\PlatformToolsets\WindowsUserModeDriver10.0\Toolset.props")
    Write-Host ("  平台 {0,-5}: 编译器={1}  Spectre库={2}  UMDF工具集={3}" -f $arch, $mc.Compiler, $mc.Spectre, $tsOk) `
        -ForegroundColor $(if ($mc.Compiler -and $tsOk) { "Green" } else { "Yellow" })
}
Write-Host "======================================================" -ForegroundColor Cyan

if ($BuildNow) {
    $buildScript = Join-Path $PSScriptRoot "build-driver.ps1"
    $buildPlatform = if ($Platform -eq "Auto" -or $Platform -eq "All") {
        if ($HostArch -eq "ARM64") { "ARM64" } else { "x64" }
    } else {
        $Platform
    }
    Write-Host ""
    Write-Host "==> 立即编译 yaoying_idd ($buildPlatform / Release / TestSign)..." -ForegroundColor Cyan
    & $buildScript -Platform $buildPlatform -Configuration Release -TestSign
} else {
    $sampleArch = if ($HostArch -eq "ARM64") { "ARM64" } else { "x64" }
    Write-Host ""
    Write-Host "接下来可执行以下命令编译驱动：" -ForegroundColor Green
    Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File `".\drivers\yaoying_idd\scripts\build-driver.ps1`" -Platform $sampleArch -Configuration Release -TestSign" -ForegroundColor White
}
