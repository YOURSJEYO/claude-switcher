$ErrorActionPreference = 'Stop'
# 隔离验证 Windows 绑定出口 IP 硬闸:公网单播校验、空参防误清、auto 国家门禁与国家+IP双重检查。
$core = Join-Path (Split-Path -Parent $PSScriptRoot) 'windows\claude-switch.ps1'
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($core, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0].Message }

foreach ($name in @('Get-ScriptConfigValue', 'Set-ScriptConfigValue', 'Get-BoundIp', 'Test-BoundIpCandidate', 'Set-BoundIp')) {
    $fn = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    if (-not $fn) { throw "缺少函数: $name" }
    . ([scriptblock]::Create($fn.Extent.Text))
}

$detail = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-CheckDetail' }, $true)
$egressIf = $detail.Body.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$e.skipped'
}
if (-not $egressIf) { throw '找不到 Invoke-CheckDetail 的出口 IP 判定分支' }
$evalEgress = [scriptblock]::Create($egressIf.Extent.Text)

# 1. Test-BoundIpCandidate 地址分类校验
foreach ($validIp in @('203.0.113.10', '198.51.100.8', '8.8.8.8', '1.1.1.1')) {
    if (-not (Test-BoundIpCandidate $validIp)) { throw "有效公网地址被误拒: $validIp" }
}
foreach ($invalidIp in @(
    '', 'auto', '256.1.1.1', '203.0.113.010', '010.0.0.1', '0.1.2.3',
    '127.0.0.1', '10.0.0.1', '172.16.0.1', '172.31.255.255', '192.168.1.1',
    '169.254.1.1', '100.64.0.1', '100.127.255.1', '198.18.0.1', '198.19.255.254',
    '224.0.0.1', '255.255.255.255'
)) {
    if (Test-BoundIpCandidate $invalidIp) { throw "非公网或非规范地址未被拒绝: '$invalidIp'" }
}
'PASS  公网单播 IPv4 校验(拒绝前导零/内网/CGNAT/198.18 Fake-IP/组播)'

# 2. 隔离副本测试 Set-BoundIp 写入、空参防误清、auto 与 clear
$tmpDir = Join-Path ([IO.Path]::GetTempPath()) ("csw-bound-ip-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
try {
    $copy = Join-Path $tmpDir 'claude-switch.ps1'
    Copy-Item -LiteralPath $core -Destination $copy -Force

    $resSet = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $copy set-bound-ip 203.0.113.10
    if ($LASTEXITCODE -ne 0 -or ($resSet -join "`n") -notmatch 'OK:账号绑定出口 IP 已设为 203\.0\.113\.10') {
        throw "显式绑定失败: $resSet"
    }
    $bytesAfter = [IO.File]::ReadAllBytes($copy)
    if ($bytesAfter.Length -lt 3 -or $bytesAfter[0] -ne 0xEF -or $bytesAfter[1] -ne 0xBB -or $bytesAfter[2] -ne 0xBF) {
        throw '写入后丢失 UTF-8 BOM'
    }

    # 空参数调用必须报错且保留已有绑定值(绝不能静默清空)
    $resEmpty = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $copy set-bound-ip
    if ($LASTEXITCODE -eq 0) { throw '无参调用 set-bound-ip 不应返回成功' }
    $resGet = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $copy get-bound-ip
    if (($resGet -join "`n") -notmatch '(?m)^bound=203\.0\.113\.10$' -or ($resGet -join "`n") -notmatch '(?m)^mode=pinned$') {
        throw "无参调用误破坏已有绑定: $resGet"
    }
    'PASS  set-bound-ip 写入保留 BOM 且空参调用不误清空绑定'

    # clear 显式清除
    $resClear = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $copy set-bound-ip clear
    if ($LASTEXITCODE -ne 0) { throw "clear 失败: $resClear" }
    $resGet2 = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $copy get-bound-ip
    if (($resGet2 -join "`n") -notmatch '(?m)^bound=$' -or ($resGet2 -join "`n") -notmatch '(?m)^mode=country$') {
        throw "clear 后状态不对: $resGet2"
    }
    'PASS  set-bound-ip clear 恢复按国家判定'
} finally {
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 3. Invoke-CheckDetail 出口判定:绑定后必须同时满足国家一致与 IP 一致
$COUNTRY_TARGET = 'US'
$BOUND_IP = '203.0.113.10'

$e = @{ skipped = $false; ip = '203.0.113.10'; loc = 'US' }
if ((& $evalEgress) -ne '出口IP=ok:203.0.113.10(绑定)') { throw '国家与绑定 IP 均匹配时应判 ok' }

$e = @{ skipped = $false; ip = '203.0.113.99'; loc = 'US' }
if ((& $evalEgress) -ne '出口IP=fail:203.0.113.99(账号绑定IP 203.0.113.10,出口已漂移)') { throw '同国家不同 IP 应判漂移 fail' }

$e = @{ skipped = $false; ip = '203.0.113.10'; loc = 'CN' }
if ((& $evalEgress) -notmatch '^出口IP=fail:203\.0\.113\.10/CN\(期望US;') {
    throw '即使 IP 与手动绑定相等,出口国家不符时也必须判 fail(守住国家红线)'
}
'PASS  绑定模式下国家与 IP 双重硬闸生效'
