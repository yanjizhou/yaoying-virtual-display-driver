#Requires -RunAsAdministrator
param(
    [switch]$RemoveTestCert
)

$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Write-Host "==> [1/3] 移除 Root\YaoyingIddCx 虚拟显示适配器节点..." -ForegroundColor Cyan
$Devices = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
    ($_.HardwareID -contains "Root\YaoyingIddCx") -or ($_.FriendlyName -like "*Yaoying Virtual Extended Display*")
}
foreach ($dev in $Devices) {
    Write-Host "    移除设备：$($dev.InstanceId)"
    pnputil.exe /remove-device "$($dev.InstanceId)" | Out-Host
}

Write-Host "==> [2/3] 从系统驱动存储区卸载 yaoying_idd.inf..." -ForegroundColor Cyan
$EnumOut = pnputil.exe /enum-drivers
$CurrentOem = ""
foreach ($line in $EnumOut) {
    if ($line -match "oem\d+\.inf") {
        $CurrentOem = $matches[0]
    }
    if ($line -match "yaoying_idd\.inf" -and -not [string]::IsNullOrWhiteSpace($CurrentOem)) {
        Write-Host "    卸载驱动包：$CurrentOem"
        pnputil.exe /delete-driver $CurrentOem /uninstall /force | Out-Host
        $CurrentOem = ""
    }
}

if ($RemoveTestCert.IsPresent) {
    Write-Host "==> 清理本地测试签名证书（CN=Yaoying Virtual Display Test Cert）..." -ForegroundColor Cyan
    foreach ($store in @("Cert:\LocalMachine\Root", "Cert:\LocalMachine\TrustedPublisher")) {
        Get-ChildItem -Path $store -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -eq "CN=Yaoying Virtual Display Test Cert" } |
            ForEach-Object {
                Write-Host "    移除证书：$store\$($_.Thumbprint)"
                Remove-Item -Path $_.PSPath -Force -ErrorAction SilentlyContinue
            }
    }
}

Write-Host "==> [3/3] 校验卸载残留..." -ForegroundColor Cyan
$LeftoverDevs = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
    ($_.HardwareID -contains "Root\YaoyingIddCx") -or ($_.FriendlyName -like "*Yaoying Virtual Extended Display*")
}
if ($LeftoverDevs) {
    Write-Warning "仍检测到未完全移除的适配器节点（可能需要重启后生效）："
    $LeftoverDevs | Format-Table Status, FriendlyName, InstanceId -AutoSize | Out-Host
} else {
    Write-Host "[OK] 遥映 Windows IddCx 虚拟扩展屏驱动已彻底卸载，无残留设备节点。" -ForegroundColor Green
}
