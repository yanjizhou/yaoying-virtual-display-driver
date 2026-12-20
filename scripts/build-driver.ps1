param(
    [ValidateSet("x64", "ARM64")]
    [string]$Platform = "x64",
    [ValidateSet("Release", "Debug")]
    [string]$Configuration = "Release",
    [switch]$TestSign,
    [switch]$PackageCab,
    [string]$CertPfx = "",
    [string]$CertPassword = "",
    [string]$TimestampUrl = "http://timestamp.digicert.com"
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$DriverRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$ProjPath = Join-Path $DriverRoot "yaoying_idd.vcxproj"
$StageDir = Join-Path $DriverRoot "out\$($Platform.ToLower())"

# 1. 查找 64 位 MSBuild（避免 32 位 x86 MSBuild 在 ARM64/x64 宿主机触发 x86\InfVerif.dll 缺失）
$MsBuild = ""
$HostArch = $env:PROCESSOR_ARCHITECTURE
$VsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$VsRoots = New-Object 'System.Collections.Generic.List[string]'
if (Test-Path $VsWhere) {
    $detected = (& $VsWhere -latest -products * -requires Microsoft.Component.MSBuild -property installationPath) | Select-Object -First 1
    if (-not [string]::IsNullOrWhiteSpace($detected)) { $VsRoots.Add($detected.Trim()) }
}
foreach ($fallbackRoot in @(
    "C:\MirrorBuild\VS",
    "C:\Program Files\Microsoft Visual Studio\2022\BuildTools",
    "C:\Program Files\Microsoft Visual Studio\2022\Community",
    "C:\Program Files\Microsoft Visual Studio\2022\Professional",
    "C:\Program Files\Microsoft Visual Studio\2022\Enterprise"
)) {
    if ((Test-Path $fallbackRoot) -and -not $VsRoots.Contains($fallbackRoot)) {
        $VsRoots.Add($fallbackRoot)
    }
}
$MsBuildRelOrder = if ($HostArch -eq "ARM64") {
    @("MSBuild\Current\Bin\arm64\MSBuild.exe", "MSBuild\Current\Bin\amd64\MSBuild.exe", "MSBuild\Current\Bin\MSBuild.exe")
} else {
    @("MSBuild\Current\Bin\amd64\MSBuild.exe", "MSBuild\Current\Bin\MSBuild.exe")
}
foreach ($root in $VsRoots) {
    foreach ($rel in $MsBuildRelOrder) {
        $cand = Join-Path $root $rel
        if (Test-Path $cand) {
            $MsBuild = $cand
            break
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($MsBuild)) { break }
}
if ([string]::IsNullOrWhiteSpace($MsBuild) -or -not (Test-Path $MsBuild)) {
    throw "未找到 MSBuild.exe，请先安装 Visual Studio 2022（含 C++ 桌面开发组件与 Windows Driver Kit 10/11）。"
}

# 检查 WDK IddCx 1.4 头文件是否已就绪
$IddHeader = Get-ChildItem -Path "${env:ProgramFiles(x86)}\Windows Kits\10\Include\*\um\iddcx\1.4\iddcx.h" -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $IddHeader) {
    throw "未检测到 Windows Driver Kit (WDK) IddCx 1.4 头文件（um\iddcx\1.4\iddcx.h）。请先安装与当前 Windows SDK 匹配的 WDK 10/11。"
}

Write-Host "==> [1/4] 使用 MSBuild 编译 yaoying_idd ($Platform / $Configuration)..." -ForegroundColor Cyan
Write-Host "    MSBuild: $MsBuild"
$MsBuildArgs = @(
    $ProjPath,
    "/p:Configuration=$Configuration",
    "/p:Platform=$Platform",
    "/m",
    "/v:minimal"
)
# 若当前 WDK 缺少与 MSBuild 位数匹配的 InfVerif.dll，则跳过内联 InfVerif 任务以免阻断本地驱动构建
$msBuildArchDir = if ($MsBuild -match "\\arm64\\MSBuild\.exe$") { "arm64" } elseif ($MsBuild -match "\\amd64\\MSBuild\.exe$") { "x64" } else { "x86" }
$infVerifDll = Get-ChildItem -Path "${env:ProgramFiles(x86)}\Windows Kits\10\Tools" -Recurse -Filter "InfVerif.dll" -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match "\\$msBuildArchDir\\InfVerif\.dll$" } | Select-Object -First 1
if (-not $infVerifDll) {
    Write-Host "    [INFO] 未找到 $msBuildArchDir\InfVerif.dll，本次构建跳过内联 InfVerif 检查。" -ForegroundColor Yellow
    $MsBuildArgs += "/p:RunInfVerif=false"
}
& $MsBuild @MsBuildArgs
if ($LASTEXITCODE -ne 0) {
    throw "MSBuild 编译失败（退出码：$LASTEXITCODE）。请确认已安装与当前 Windows SDK 版本匹配的 WDK。"
}

# 2. 归集驱动产物（yaoying_idd.dll + yaoying_idd.inf + yaoying_idd.cat）
$BuildOutDir = Join-Path $DriverRoot "out\$Platform\$Configuration"
$PkgDir = Join-Path $BuildOutDir "yaoying_idd"
$SearchDirs = @($PkgDir, $BuildOutDir)

New-Item -ItemType Directory -Force -Path $StageDir | Out-Null
foreach ($fileName in @("yaoying_idd.dll", "yaoying_idd.inf", "yaoying_idd.cat")) {
    $found = $null
    foreach ($dir in $SearchDirs) {
        $cand = Join-Path $dir $fileName
        if (Test-Path $cand) {
            $found = $cand
            break
        }
    }
    if (-not $found) {
        if ($fileName -eq "yaoying_idd.inf") {
            $found = Join-Path $DriverRoot "yaoying_idd.inf"
        } else {
            throw "未在构建输出中找到必需驱动文件：$fileName（检查目录：$BuildOutDir）"
        }
    }
    Copy-Item -Path $found -Destination (Join-Path $StageDir $fileName) -Force
}

# 同步安装/卸载脚本到打包目录，供桌面端安装包直接附带
Copy-Item -Path (Join-Path $PSScriptRoot "install-driver.ps1") -Destination $StageDir -Force
Copy-Item -Path (Join-Path $PSScriptRoot "uninstall-driver.ps1") -Destination $StageDir -Force

# 3. 查找与宿主架构匹配的 signtool.exe
$HostArchPattern = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "\\(arm64|x64)\\signtool\.exe$" } else { "\\x64\\signtool\.exe$" }
$SignTool = Get-ChildItem -Path "${env:ProgramFiles(x86)}\Windows Kits\10\bin" -Filter "signtool.exe" -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match $HostArchPattern } |
    Sort-Object FullName -Descending |
    Select-Object -First 1

if ($TestSign.IsPresent) {
    if (-not $SignTool) { throw "未找到 signtool.exe，无法执行测试签名。" }
    Write-Host "==> [2/4] 生成/复用本地测试证书并签名驱动..." -ForegroundColor Cyan
    $Subject = "CN=Yaoying Virtual Display Test Cert"
    $Cert = Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -eq $Subject } | Select-Object -First 1
    if (-not $Cert) {
        $Cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject $Subject -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddYears(5)
    }
    $CerOut = Join-Path $StageDir "yaoying_idd_test.cer"
    Export-Certificate -Cert $Cert -FilePath $CerOut -Force | Out-Null

    foreach ($target in @("yaoying_idd.dll", "yaoying_idd.cat")) {
        $targetPath = Join-Path $StageDir $target
        & $SignTool.FullName sign /v /fd SHA256 /s My /sha1 $Cert.Thumbprint $targetPath
        if ($LASTEXITCODE -ne 0) { throw "测试签名失败：$target" }
    }
} elseif (-not [string]::IsNullOrWhiteSpace($CertPfx)) {
    if (-not $SignTool) { throw "未找到 signtool.exe，无法执行证书签名。" }
    Write-Host "==> [2/4] 使用指定 PFX 证书签名驱动..." -ForegroundColor Cyan
    foreach ($target in @("yaoying_idd.dll", "yaoying_idd.cat")) {
        $targetPath = Join-Path $StageDir $target
        $argsList = @("sign", "/v", "/fd", "SHA256", "/f", $CertPfx, "/tr", $TimestampUrl, "/td", "SHA256")
        if (-not [string]::IsNullOrWhiteSpace($CertPassword)) {
            $argsList += @("/p", $CertPassword)
        }
        $argsList += $targetPath
        & $SignTool.FullName @argsList
        if ($LASTEXITCODE -ne 0) { throw "证书签名失败：$target" }
        & $SignTool.FullName verify /pa /v $targetPath
        if ($LASTEXITCODE -ne 0) { throw "签名校验失败：$target" }
    }
} else {
    Write-Host "==> [2/4] 跳过签名（本机测试请传 -TestSign，正式分发请传 -PackageCab 提交 Microsoft Partner Center 完成 WHQL/认证签名）。" -ForegroundColor Yellow
}

# 4. 可选生成提交 Microsoft Partner Center（Hardware Dashboard）所需的 CAB 包
if ($PackageCab.IsPresent) {
    Write-Host "==> [3/4] 生成 Partner Center 提交用 CAB 包..." -ForegroundColor Cyan
    $CabName = "yaoying_idd-$($Platform.ToLower()).cab"
    $DdfPath = Join-Path $StageDir "yaoying_idd.ddf"
    $CabOutDir = Join-Path $StageDir "whql"
    New-Item -ItemType Directory -Force -Path $CabOutDir | Out-Null
    $DdfContent = @"
.OPTION EXPLICIT
.Set CabinetFileCountThreshold=0
.Set FolderFileCountThreshold=0
.Set FolderSizeThreshold=0
.Set MaxCabinetSize=0
.Set MaxDiskFileCount=0
.Set MaxDiskSize=0
.Set CompressionType=MSZIP
.Set Cabinet=on
.Set Compress=on
.Set CabinetNameTemplate=$CabName
.Set DiskDirectoryTemplate=$CabOutDir
.Set DestinationDir=yaoying_idd
"$(Join-Path $StageDir 'yaoying_idd.inf')"
"$(Join-Path $StageDir 'yaoying_idd.dll')"
"$(Join-Path $StageDir 'yaoying_idd.cat')"
"@
    [System.IO.File]::WriteAllText($DdfPath, $DdfContent, (New-Object System.Text.ASCIIEncoding))
    makecab.exe /F $DdfPath | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "makecab 打包失败（退出码：$LASTEXITCODE）" }
    $CabPath = Join-Path $CabOutDir $CabName
    if (-not [string]::IsNullOrWhiteSpace($CertPfx) -and $SignTool) {
        $cabArgs = @("sign", "/v", "/fd", "SHA256", "/f", $CertPfx, "/tr", $TimestampUrl, "/td", "SHA256")
        if (-not [string]::IsNullOrWhiteSpace($CertPassword)) {
            $cabArgs += @("/p", $CertPassword)
        }
        $cabArgs += $CabPath
        & $SignTool.FullName @cabArgs
        if ($LASTEXITCODE -ne 0) { throw "CAB 签名失败：$CabPath" }
    }
    Write-Host "    Partner Center CAB 已生成：$CabPath" -ForegroundColor Green
} else {
    Write-Host "==> [3/4] 跳过 Partner Center CAB 打包（如需 WHQL/Attestation 提交请传 -PackageCab）。" -ForegroundColor DarkGray
}

Write-Host "==> [4/4] 驱动构建完成：$StageDir" -ForegroundColor Green
Get-ChildItem -Path $StageDir | Format-Table Name, Length, LastWriteTime -AutoSize
