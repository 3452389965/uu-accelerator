# run26 底座验收脚本：设备回连 + CI 产出 KXP_signed_26.ipa 后执行
# 工作目录：本脚本需在仓库根目录 _re/github_repo 运行

$ErrorActionPreference = 'Stop'
$py = 'C:\Users\Administrator\.workbuddy\binaries\python\envs\default\Scripts\python.exe'
$bundleId = 'app.snowleopard6351.opal6411'
$ipa = 'build\kxp\KXP_signed_26.ipa'
$log = 'build\kxp\run26_full.log'

Write-Host '[1/5] 设备在线检查（预期含 00008130-0014356C228A001C）'
& $py -m pymobiledevice3 usbmux list
if ($LASTEXITCODE -ne 0) { throw 'usbmux list 失败，设备离线' }

Write-Host '[2/5] 清残留逃逸进程（否则 installation_proxy 卡在 Upload complete）'
& $py -m pymobiledevice3 developer dvt pkill kxp

Write-Host '[3/5] 装机'
if (-not (Test-Path -LiteralPath $ipa)) { throw "缺少 $ipa，先完成 CI 构建与签名" }
& $py -m pymobiledevice3 apps install $ipa
if ($LASTEXITCODE -ne 0) { throw '装机失败' }

Write-Host '[4/5] 启动并抓 full log'
& $py -m pymobiledevice3 developer dvt launch --stream $bundleId *> $log

Write-Host '[5/5] 判据校验'
$text = Get-Content -LiteralPath $log -Raw
$must = @(
    'stage done: bootstrap (DarkSword) (rc=0)',
    'stage done: proc_self (rc=0)',
    'SANDBOX ESCAPED (R+W)',
    'stage done: sandbox escape (rc=0)',
    'kread64(kbase)=0x100000cfeedfacf',
    'stage done: kwrite32 roundtrip (rc=0)',
    'stage done: elevate to uid 0 (rc=0)',
    'posix cred uid 501 -> 0',
    'stage done: AMFI label drop (rc=0)',
    'stage done: proc walk (SpringBoard) (rc=0)'
)
$bad = @(
    'setsockopt failed!!! where=0xffffffdd',
    'soft write rejected where=0xffffffdd',
    'PAC failure from kernel with DA key'
)
$missing = @($must | Where-Object { $text -notmatch [regex]::Escape($_) })
$hit = @($bad | Where-Object { $text -match [regex]::Escape($_) })
if ($missing.Count -gt 0) {
    Write-Host '缺失判据:'
    $missing | ForEach-Object { Write-Host "  - $_" }
}
if ($hit.Count -gt 0) {
    Write-Host '命中失败标记:'
    $hit | ForEach-Object { Write-Host "  - $_" }
}
if ($missing.Count -eq 0 -and $hit.Count -eq 0) {
    Write-Host 'RUN26 PASS: 底座 RO-zone 写缺口已贯通'
} else {
    Write-Host 'RUN26 FAIL: 按缺失判据继续单变量定位'
}
Write-Host "日志: $log"
