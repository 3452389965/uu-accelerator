# run_probe.ps1 — 设备回连后一键装机 + 抓取 physmap translation 符号
# 用法：powershell -ExecutionPolicy Bypass -File Kernel/tools/run_probe.ps1
# 前置：probe 包已签名（build/kxp-probe/KXP_probe_signed.ipa，Info.plist KXPRunMode=probe）

$ErrorActionPreference = 'Continue'
$py = 'C:\Users\Administrator\.workbuddy-ai\binaries\python\envs\default\Scripts\python.exe'
$ipa = 'E:\04_WorkBuddy\UU加速器\Swift\Kernel\build\kxp-probe\KXP_probe_signed.ipa'
$bundle = 'app.snowleopard6351.opal6411'
$log = 'E:\04_WorkBuddy\UU加速器\Swift\Kernel\build\kxp-probe\probe_run.log'
$repo = 'E:\04_WorkBuddy\UU加速器\Swift\Kernel'

Write-Host '=== 1. 设备在线检查 ==='
$devs = & $py -m pymobiledevice3 usbmux list 2>&1 | Out-String
Write-Host $devs
if ($devs -notmatch '00008130-0014356C228A001C') {
    Write-Host 'DEVICE_OFFLINE — 等 iPhone 回连（解锁 + 插 USB）后重跑'
    exit 2
}

Write-Host '=== 2. 清残留逃逸进程 ==='
& $py -m pymobiledevice3 developer dvt pkill kxp 2>&1 | Select-Object -Last 3

Write-Host '=== 3. 装机 ==='
& $py -m pymobiledevice3 apps install $ipa 2>&1 | Select-Object -Last 6

Write-Host '=== 4. 启动抓日志（30s 窗口） ==='
$proc = Start-Process -FilePath $py -ArgumentList @(
    '-m', 'pymobiledevice3', 'developer', 'dvt', 'launch', '--stream', $bundle
) -RedirectStandardOutput $log -RedirectStandardError "$log.err" -PassThru -NoNewWindow
Start-Sleep -Seconds 30
if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
Write-Host "log: $log ($( (Get-Item $log).Length ) bytes)"

Write-Host '=== 5. Translation 符号 ==='
$all = (Get-Content $log -Raw) + (Get-Content "$log.err" -Raw)
$keys = @('cpu_ttep', 'gVirtBase', 'gPhysBase', 'gPhysSize', 'ptov_table', 'T1SZ_BOOT', 'pointer_mask', 'ARM_TT_L1_MSK', 'translation probe', '--probe', 'SANDBOX ESCAPED')
foreach ($line in ($all -split "`n")) {
    foreach ($k in $keys) {
        if ($line -match [regex]::Escape($k)) { Write-Host $line.Trim(); break }
    }
}

Write-Host '=== 6. 断言 ==='
$required = @('cpu_ttep', 'gVirtBase', 'gPhysBase', 'gPhysSize', 'ptov_table')
$missing = @($required | Where-Object { $all -notmatch [regex]::Escape($_) })
if ($missing.Count -eq 0) {
    Write-Host 'PROBE_OK — 五个核心 translation 符号全部拿到，可回填 kphys_write64'
} else {
    Write-Host "PROBE_INCOMPLETE — 缺: $($missing -join ', ')"
    Write-Host '检查 probe_run.log.err；若仍在 proc walk 断流，确认 KXPRunMode=probe 是否生效'
}
