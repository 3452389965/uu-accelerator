# regression_uu.ps1 — 设备回连后一键回归：装新 IPA → 抓 oslog → 查崩溃 → 验日志正文
# 用法：powershell -ExecutionPolicy Bypass -File Kernel/tools/regression_uu.ps1
# 前置：iPhone 解锁 + 插 USB；本机 Anaconda Python 已装 pymobiledevice3。
# 判据：
#   1) 装机后启动不闪退（崩溃列表不新增 UU加速器-*.ips）
#   2) oslog 正文不再 <private>，能看到完整阶段链（校验 arm64 dylib 修复 + privacy 修复）

$ErrorActionPreference = 'Continue'
$py     = 'F:\05_Tools\Anaconda3\python.exe'
$ipa    = 'E:\04_WorkBuddy\UU加速器\Swift\build\UU加速器.ipa'
$bundle = 'com.netease.cnuu'
$build  = 'E:\04_WorkBuddy\UU加速器\Swift\build'
$oslog  = Join-Path $build 'uu_regression_oslog.log'
$crashDir = "$env:APPDATA\..\Local\Temp\iagnosticLogs"

Write-Host '=== 1. 设备在线检查 ==='
$devs = & $py -m pymobiledevice3 usbmux list 2>&1 | Out-String
Write-Host $devs
if ($devs -notmatch '00008130-0014356C228A001C') {
    Write-Host 'DEVICE_OFFLINE — 等 iPhone 回连（解锁 + 插 USB）后重跑'
    exit 2
}

Write-Host '=== 2. 崩溃基线（装机前） ==='
& $py -m pymobiledevice3 crash ls 2>&1 | Select-String 'UU加速器' | Select-Object -Last 5

Write-Host '=== 3. 卸旧装新 ==='
& $py -m pymobiledevice3 apps uninstall $bundle 2>&1 | Select-Object -Last 3
& $py -m pymobiledevice3 apps install $ipa 2>&1 | Select-Object -Last 6
Write-Host "装机 bundle=$bundle"

# 装机/卸载常触发设备重启断流（本项目反复出现）。等 USB 回连再继续。
Write-Host '=== 3b. 等装机后设备回连 ==='
$online = $false
for ($i = 0; $i -lt 12; $i++) {
    Start-Sleep -Seconds 5
    $chk = & $py -m pymobiledevice3 usbmux list 2>&1 | Out-String
    if ($chk -match '00008130-0014356C228A001C') { $online = $true; break }
    Write-Host "  等待回连 $($i+1)/12 ..."
}
if (-not $online) { Write-Host 'DEVICE_OFFLINE_AFTER_INSTALL — 设备装机后断连，请解锁并重插 USB 后重跑'; exit 2 }
Write-Host '设备已回连'

Write-Host '=== 4. 启动抓 oslog（45s 窗口，含点加速操作） ==='
Write-Host '>>> 请在抓日志窗口内手动点「加速」触发执行链 <<<'
$proc = Start-Process -FilePath $py -ArgumentList @(
    '-m', 'pymobiledevice3', 'developer', 'dvt', 'oslog'
) -RedirectStandardOutput $oslog -RedirectStandardError "$oslog.err" -PassThru -NoNewWindow
Start-Sleep -Seconds 3
$launchLog = Join-Path $build 'uu_regression_launch.log'
$proc2 = Start-Process -FilePath $py -ArgumentList @(
    '-m', 'pymobiledevice3', 'developer', 'dvt', 'launch', '--kill-existing', '--stream', $bundle
) -RedirectStandardOutput $launchLog -RedirectStandardError "$launchLog.err" -PassThru -NoNewWindow
Write-Host '>>> 现在手动点「加速」，等待 42s 抓取窗口 <<<'
Start-Sleep -Seconds 42
if (-not $proc.HasExited)  { Stop-Process -Id $proc.Id -Force }
if (-not $proc2.HasExited) { Stop-Process -Id $proc2.Id -Force }
Write-Host "oslog: $oslog ($( (Get-Item $oslog).Length ) bytes)"
Write-Host "launch: $launchLog ($( (Get-Item $launchLog).Length ) bytes)"

Write-Host '=== 5. 崩溃报告检查（装机后） ==='
& $py -m pymobiledevice3 crash ls 2>&1 | Select-String 'UU加速器' | Select-Object -Last 8

Write-Host '=== 6. oslog 正文验证 ==='
$all = (Get-Content $oslog -Raw) + (Get-Content "$oslog.err" -Raw) +
       (Get-Content $launchLog -Raw) + (Get-Content "$launchLog.err" -Raw)
$uuLines = @($all -split "`n" | Where-Object { $_ -match 'cnuu' -and $_ -match 'UU' })
$privateCount = @($uuLines | Where-Object { $_ -match '<private>' }).Count
Write-Host "UU 日志行数=$($uuLines.Count)  含<private>行数=$privateCount"
$uuLines | Select-Object -Last 20 | ForEach-Object { Write-Host $_.Trim() }
if ($privateCount -eq 0 -and $uuLines.Count -gt 0) {
    Write-Host 'LOG_PUBLIC_OK — os.log 正文已可读（privacy 修复生效）'
} else {
    Write-Host 'LOG_STILL_PRIVATE — 检查 UULog.swift publicLine 是否随构建进入 IPA'
}

Write-Host '=== 7. 结论 ==='
Write-Host '回归通过判据：第5步无新增 UU加速器-*.ips + 第6步 LOG_PUBLIC_OK + 点加速不闪退。'
Write-Host '若点加速后仍闪退，抓最新 .ips 的 Exception Type / faulting thread 栈顶判断下一层。'
