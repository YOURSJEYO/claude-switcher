# Claude 账号切换器 - Windows 核心脚本
# 用法: powershell -NoProfile -File claude-switch.ps1 check|checkdetail|status|switch A|B|C|D|fix|set-region|set-client|get-bound-ip|set-bound-ip|get-flclash-controller|set-flclash-controller|check-update|update-now
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

# ============ 安装时可配置项(安装器自动改写) ============
$PROXY_MODE = "clash-verge"            # 代理客户端: clash-verge|flclash|sing-box|clashx|surge|wireguard|other|auto
$COUNTRY_TARGET = "US"                 # 目标出口国家(安装时按出口自动识别)
$TZ_TARGET = "Eastern Standard Time"   # Windows 时区ID
$LOCALE_TARGET = "en-US"               # 地区格式目标(安装/set-region 自动写入)
$PROXY_GROUP = "GLOBAL"                # Clash 代理组名
$BOUND_IP = ""                         # 账号绑定的出口 IP(空=只按国家判定;非空=出口必须恒等于此 IP)
# =======================================================

$BASE = Join-Path $env:USERPROFILE ".claude-switcher"
function Find-ClaudeMsixDataPath {
    $msixRoot = Join-Path $env:LOCALAPPDATA "Claude-Data"
    try {
        $pkg = Get-AppxPackage -Name 'Claude' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($pkg -and $pkg.PackageFamilyName) {
            return (Join-Path $msixRoot ([string]$pkg.PackageFamilyName))
        }
    } catch {}
    $candidates = @(Get-ChildItem -LiteralPath $msixRoot -Directory -Filter 'claude_*' -ErrorAction SilentlyContinue)
    if ($candidates.Count -eq 1) { return $candidates[0].FullName }
    return $null
}
function Find-ClaudeDataPath {
    $legacy = Join-Path $env:APPDATA "Claude"
    if (Test-Path -LiteralPath $legacy) { return $legacy }
    $msix = Find-ClaudeMsixDataPath
    if ($msix) { return $msix }
    return $legacy
}
$DATA = Find-ClaudeDataPath
$LOG  = Join-Path $BASE "claude-switch.log"
$CLIENT_LOG = Join-Path $BASE "logs\client.log"
$CHECK_CONFIG = Join-Path $BASE "checks.json"
$script:CheckConfig = $null
$CLASH_DIR = @(
    (Join-Path $env:APPDATA "io.github.clash-verge-rev.clash-verge-rev"),
    (Join-Path $env:LOCALAPPDATA "io.github.clash-verge-rev.clash-verge-rev")
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $CLASH_DIR) { $CLASH_DIR = Join-Path $env:APPDATA "io.github.clash-verge-rev.clash-verge-rev" }
# check-update / rules-status / diagnose-proxy 必须只读:不在检查路径上创建任何目录
if ($args.Count -eq 0 -or ($args[0] -ne 'check-update' -and $args[0] -ne 'rules-status' -and $args[0] -ne 'diagnose-proxy')) {
    New-Item -ItemType Directory -Force -Path "$BASE\accounts" | Out-Null
}

function Log($m) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" | Out-File -Append -Encoding utf8 $LOG }

# 当前安装版本(安装器/更新器写入 version.txt,缺失视为 unknown)
function Get-AppVersion {
    $vf = Join-Path $BASE "version.txt"
    if (Test-Path -LiteralPath $vf) {
        try {
            $raw = Get-Content -LiteralPath $vf -Raw -Encoding UTF8 -ErrorAction Stop
            if ($null -ne $raw) {
                $v = ([string]$raw).Trim()
                if ($v) { return $v }
            }
        } catch {}
    }
    return 'unknown'
}

# 数字判定。不能只认 [int]/[double]:
#   PowerShell 5.1 的 ConvertFrom-Json 把整数解成 Int32,
#   PowerShell 7 解成 Int64 —— 只认一种类型,就会在另一个 shell 上
#   把完全合法的配置判成「不是数字」,连 checks.json 都读不出来。
# 布尔与字符串不算数字:JSON 里写 true/"25" 应当被拒绝,而不是被悄悄转换。
function Test-IpReputationNumber($Value) {
    if ($null -eq $Value) { return $false }
    return (@([byte],[int16],[uint16],[int],[uint32],[long],[uint64],[single],[double],[decimal]) -contains $Value.GetType())
}

function ConvertTo-CheckConfig($Value) {
    $optional = @('IP一致','DNS','WebRTC','客户端语言','ASN属性','生态可达性','IP纯净度','IP代理标记','IP机房属性','IP黑名单')
    $keys = @('disabled','allowOptionalFailures','logging','ipReputation')
    if ($null -eq $Value -or $Value -isnot [pscustomobject]) { throw '检查配置必须是 JSON 对象' }
    foreach ($key in @($Value.PSObject.Properties.Name)) {
        if ($keys -notcontains $key) { throw '检查配置包含未知字段' }
    }
    $disabled = @()
    if ($Value.PSObject.Properties.Name -contains 'disabled') {
        $raw = $Value.disabled
        if ($null -eq $raw -or $raw -is [string] -or $raw -isnot [System.Collections.IEnumerable]) { throw 'disabled 必须是数组' }
        $seen = @{}
        foreach ($name in $raw) {
            if ($name -isnot [string] -or $optional -notcontains $name -or $seen.ContainsKey($name)) { throw '只能关闭允许的非关键检查，且不能重复' }
            $seen[$name] = $true
            $disabled += $name
        }
    }
    $allow = $false
    $logging = $true
    foreach ($key in @('allowOptionalFailures','logging')) {
        if ($Value.PSObject.Properties.Name -contains $key) {
            if ($Value.$key -isnot [bool]) { throw "$key 必须是布尔值" }
        }
    }
    if ($Value.PSObject.Properties.Name -contains 'allowOptionalFailures') { $allow = [bool]$Value.allowOptionalFailures }
    if ($Value.PSObject.Properties.Name -contains 'logging') { $logging = [bool]$Value.logging }
    # 信誉接口配置。字段全部可选:没配就是没配,检查项会显示「未配置」,
    # 不会替用户猜一个默认数据源。各家的分数口径不一样,阈值留给用户按自己的
    # 数据源文档定,所以这里只做类型与范围的校验。
    $ipReputation = $null
    if ($Value.PSObject.Properties.Name -contains 'ipReputation') {
        $raw = $Value.ipReputation
        if ($null -eq $raw -or $raw -isnot [pscustomobject]) { throw 'ipReputation 必须是 JSON 对象' }
        $ipKeys = @('url','key','threshold','cacheDays')
        foreach ($k in @($raw.PSObject.Properties.Name)) {
            if ($ipKeys -notcontains $k) { throw 'ipReputation 包含未知字段' }
        }
        $ipUrl = ''
        if ($raw.PSObject.Properties.Name -contains 'url') {
            if ($raw.url -isnot [string]) { throw 'ipReputation.url 必须是字符串' }
            $ipUrl = $raw.url.Trim()
        }
        # 信誉接口必须是 HTTPS:明文响应可以被中间人改写 ——
        # 把「分数改成 0、代理标记改成 false」是完全可行的,
        # 那样的返回值会把一个脏出口显示成干净。配置时就拒绝,不要等到运行时静默忽略。
        if ($ipUrl -and ($ipUrl -notmatch '^https://' -or $ipUrl -match '[\s\x00-\x1f\x7f]')) { throw 'ipReputation.url 必须是 https 地址' }
        $ipKey = ''
        $hasKey = $false
        if ($raw.PSObject.Properties.Name -contains 'key') {
            if ($raw.key -isnot [string]) { throw 'ipReputation.key 必须是字符串' }
            if ($raw.key -match '[\r\n\x00-\x1f\x7f]') { throw 'ipReputation.key 包含非法控制字符' }
            $ipKey = $raw.key
            $hasKey = $true
        }
        $ipThreshold = 0
        if ($raw.PSObject.Properties.Name -contains 'threshold') {
            $t = $raw.threshold
            if (-not (Test-IpReputationNumber $t)) { throw 'ipReputation.threshold 必须是数字' }
            $ipThreshold = [double]$t
            if ($ipThreshold -lt 0 -or $ipThreshold -gt 100) { throw 'ipReputation.threshold 必须在 0-100 之间' }
        }
        $ipCacheDays = 7
        if ($raw.PSObject.Properties.Name -contains 'cacheDays') {
            $d = $raw.cacheDays
            if (-not (Test-IpReputationNumber $d)) { throw 'ipReputation.cacheDays 必须是数字' }
            $ipCacheDays = [int]$d
            if ($ipCacheDays -lt 1 -or $ipCacheDays -gt 90) { throw 'ipReputation.cacheDays 必须在 1-90 之间' }
        }
        $ipReputation = @{ url = $ipUrl; key = $ipKey; hasKey = $hasKey; threshold = $ipThreshold; cacheDays = $ipCacheDays }
    }
    return @{ disabled = @($optional | Where-Object { $disabled -contains $_ }); allowOptionalFailures = $allow; logging = $logging; ipReputation = $ipReputation }
}

function Get-CheckConfig {
    if (-not (Test-Path -LiteralPath $CHECK_CONFIG)) {
        return @{ disabled = @(); allowOptionalFailures = $false; logging = $true; ipReputation = $null }
    }
    $raw = [System.IO.File]::ReadAllText($CHECK_CONFIG, [System.Text.Encoding]::UTF8)
    if ($raw.Length -gt 16384) { throw '检查配置过大' }
    return ConvertTo-CheckConfig ($raw | ConvertFrom-Json -ErrorAction Stop)
}

function Set-CheckConfigFromJson([string]$Json) {
    if ([string]::IsNullOrWhiteSpace($Json) -or $Json.Length -gt 16384) { throw '检查配置为空或过大' }
    $config = ConvertTo-CheckConfig ($Json | ConvertFrom-Json -ErrorAction Stop)
    # ipReputation 为 null 时不写这个键 —— 保持配置文件的形状稳定,
    # 也避免把「没配」写成空对象再被下一轮读成「配了但没填」。
    $payload = [ordered]@{ disabled = @($config.disabled); allowOptionalFailures = [bool]$config.allowOptionalFailures; logging = [bool]$config.logging }
    if ($null -ne $config.ipReputation) {
        $effectiveKey = [string]$config.ipReputation.key
        # 界面通过 get-check-config 读取时不会拿到 key，保存时省略 key 字段。
        # URL 未变且未显式传入 key 时保留既有密钥；显式传 "" 才清空，换 URL 不带走旧密钥。
        if (-not $config.ipReputation.hasKey) {
            try {
                $existing = Get-CheckConfig
                if ($existing -and $null -ne $existing.ipReputation -and ([string]$existing.ipReputation.url -eq [string]$config.ipReputation.url)) {
                    $effectiveKey = [string]$existing.ipReputation.key
                }
            } catch {}
        }
        $payload['ipReputation'] = [ordered]@{
            url = [string]$config.ipReputation.url
            key = $effectiveKey
            threshold = [double]$config.ipReputation.threshold
            cacheDays = [int]$config.ipReputation.cacheDays
        }
    }
    $jsonOut = [pscustomobject]$payload | ConvertTo-Json -Depth 4
    $tmp = Join-Path $BASE ('.checks-' + [guid]::NewGuid().Guid + '.tmp')
    try {
        [System.IO.File]::WriteAllText($tmp, $jsonOut, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $CHECK_CONFIG -Force -ErrorAction Stop
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Test-CheckDisabled([string]$Name) {
    return ($null -ne $script:CheckConfig -and @($script:CheckConfig.disabled) -contains $Name)
}

function Format-OptionalResult([string]$Name, [string]$State, [string]$Detail = '') {
    if (Test-CheckDisabled $Name) { return "$Name=skip:用户已禁用" }
    if ($State -eq 'fail' -and $script:CheckConfig.allowOptionalFailures) {
        return "$Name=warn:非关键失败已忽略$(if ($Detail) { "($Detail)" })"
    }
    return "$Name=$State$(if ($Detail) { ":$Detail" })"
}

function Get-CheckItemNames {
    # 全部检查项的名字,顺序与界面一致。新增检查项只改这一处,
    # 日志与诊断包不再各抄一份 —— 抄两份的下场就是加项时漏改一处,
    # 于是日志里少了那一项、诊断包里也少了那一项,却没人发现。
    return @('代理内核','TUN网卡','出口IP','IP一致','时区','地区','IPv6','DNS','WebRTC','保镖','规则置顶','客户端语言','ASN属性','生态可达性','IP纯净度','IP代理标记','IP机房属性','IP黑名单')
}

function Write-ClientLog([string]$Command, [int]$ExitCode, [long]$DurationMs, [string]$Summary = '') {
    try {
        $config = Get-CheckConfig
        if (-not $config.logging) { return }
        if ($Command -notmatch '^[a-z][a-z0-9-]{0,31}$' -or $ExitCode -lt 0 -or $ExitCode -gt 255 -or $DurationMs -lt 0) { return }
        $all = Get-CheckItemNames
        $states = @{}
        foreach ($token in ($Summary -split '\s+')) {
            if (-not $token) { continue }
            $kv = $token -split '=', 2
            if ($kv.Count -ne 2 -or $all -notcontains $kv[0] -or @('ok','warn','fail','skip') -notcontains $kv[1] -or $states.ContainsKey($kv[0])) { return }
            $states[$kv[0]] = $kv[1]
        }
        $parts = @()
        foreach ($name in $all) { if ($states.ContainsKey($name)) { $parts += "$name=$($states[$name])" } }
        $version = Get-AppVersion
        if ($version -notmatch '^[A-Za-z0-9._-]{1,40}$') { $version = 'unknown' }
        $line = ([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')) + " version=$version command=$Command exit=$ExitCode duration_ms=$DurationMs"
        if ($parts.Count) { $line += ' ' + ($parts -join ' ') }
        $line += "`n"
        $dir = Split-Path -Parent $CLIENT_LOG
        New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
        if ((Test-Path -LiteralPath $CLIENT_LOG) -and ((Get-Item -LiteralPath $CLIENT_LOG).Length + [Text.Encoding]::UTF8.GetByteCount($line) -gt 524288)) {
            Move-Item -LiteralPath $CLIENT_LOG -Destination "$CLIENT_LOG.1" -Force -ErrorAction Stop
        }
        [System.IO.File]::AppendAllText($CLIENT_LOG, $line, (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

function Export-Diagnostics([string]$Destination) {
    if ([string]::IsNullOrWhiteSpace($Destination)) { throw '请选择诊断包保存位置' }
    $stage = Join-Path $env:TEMP ('claude-diagnostics-' + [guid]::NewGuid().Guid)
    New-Item -ItemType Directory -Force -Path $stage -ErrorAction Stop | Out-Null
    try {
        $version = Get-AppVersion
        if ($version -notmatch '^[A-Za-z0-9._-]{1,40}$') { $version = 'unknown' }
        $envInfo = [ordered]@{ schema_version = 1; platform = 'Windows'; app_version = $version; generated_at = ([DateTime]::UtcNow.ToString('o')) }
        [System.IO.File]::WriteAllText((Join-Path $stage 'environment.json'), ($envInfo | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        $status = @{}
        if (Test-Path -LiteralPath "$BASE\last-check.txt") {
            $all = Get-CheckItemNames
            foreach ($line in [System.IO.File]::ReadAllLines("$BASE\last-check.txt")) {
                if ($line -match '^([^=]+)=(ok|warn|fail|skip)(?::.*)?$' -and $all -contains $Matches[1] -and -not $status.ContainsKey($Matches[1])) {
                    $status[$Matches[1]] = $Matches[2]
                }
            }
        }
        [System.IO.File]::WriteAllText((Join-Path $stage 'recent-status.json'), (@{ checks = $status } | ConvertTo-Json -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
        $config = Get-CheckConfig
        $configJson = [pscustomobject]@{ disabled = @($config.disabled); allowOptionalFailures = [bool]$config.allowOptionalFailures; logging = [bool]$config.logging } | ConvertTo-Json -Depth 3
        [System.IO.File]::WriteAllText((Join-Path $stage 'checks.json'), $configJson, (New-Object System.Text.UTF8Encoding($false)))
        $safe = @()
        if (Test-Path -LiteralPath $CLIENT_LOG) {
            $pattern = '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z version=[A-Za-z0-9._-]+ command=[a-z][a-z0-9-]{0,31} exit=\d{1,3} duration_ms=\d+(?: (?:[^=\s]+=(?:ok|warn|fail|skip) ?)*)?$'
            $safe = @([System.IO.File]::ReadAllLines($CLIENT_LOG) | Where-Object { $_ -match $pattern } | Select-Object -Last 2000)
        }
        [System.IO.File]::WriteAllText((Join-Path $stage 'client.log'), (($safe -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
        Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $Destination -Force -ErrorAction Stop
        'OK:诊断日志已导出（不含 IP、凭据、账号或代理配置）'
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 版本号按 . 分段比较,每段只取前导数字(忽略 -beta 等后缀);unknown 视为最旧
function ConvertTo-VersionParts([string]$v) {
    if ([string]::IsNullOrWhiteSpace($v)) { return @() }
    $clean = $v.Trim().TrimStart('v', 'V')
    if ($clean -eq 'unknown') { return @() }
    return @($clean.Split('.'))
}

function Compare-Version([string]$a, [string]$b) {
    $pa = @(ConvertTo-VersionParts $a)
    $pb = @(ConvertTo-VersionParts $b)
    $ua = ($pa.Count -eq 0)
    $ub = ($pb.Count -eq 0)
    if ($ua -and $ub) { return 0 }
    if ($ua) { return -1 }
    if ($ub) { return 1 }
    $n = [Math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $na = 0; $nb = 0
        if ($i -lt $pa.Count) {
            $m = [regex]::Match([string]$pa[$i], '^\d+')
            if ($m.Success) { $na = [int64]$m.Value }
        }
        if ($i -lt $pb.Count) {
            $m = [regex]::Match([string]$pb[$i], '^\d+')
            if ($m.Success) { $nb = [int64]$m.Value }
        }
        if ($na -lt $nb) { return -1 }
        if ($na -gt $nb) { return 1 }
    }
    return 0
}

# 只允许从 GitHub 官方域名下载更新资产
function Test-GitHubDownloadUrl([string]$url) {
    if ([string]::IsNullOrWhiteSpace($url)) { return $false }
    try { $u = [Uri]$url } catch { return $false }
    if ($u.Scheme -ne 'https') { return $false }
    $allowed = @('github.com', 'api.github.com', 'objects.githubusercontent.com',
                 'github-releases.githubusercontent.com', 'codeload.github.com')
    return ($allowed -contains $u.Host.ToLowerInvariant())
}

function Get-ScriptConfigValue([string]$text, [string]$name) {
    $m = [regex]::Match($text, '(?m)^[ \t]*\$' + [regex]::Escape($name) + '[ \t]*=[ \t]*"([^"]*)"')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

function Set-ScriptConfigValue([string]$text, [string]$name, [string]$value) {
    $pattern = '(?m)^([ \t]*\$' + [regex]::Escape($name) + '[ \t]*=[ \t]*")[^"]*(")'
    $replacement = '${1}' + $value.Replace('$', '$$') + '${2}'
    return [regex]::Replace($text, $pattern, $replacement)
}

# 代理客户端显示名(供检查细节输出)
function Get-ProxyName {
    switch ($PROXY_MODE) {
        'clash-verge' { return 'Clash Verge' }
        'flclash'     { return 'FlClash' }
        'sing-box'    { return 'sing-box' }
        'clashx'      { return 'ClashX' }
        'surge'       { return 'Surge' }
        'wireguard'   { return 'WireGuard' }
        'other'       { return '其他代理客户端' }
        'auto'        { return '代理客户端(auto)' }
        default       { return $PROXY_MODE }
    }
}

# 代理客户端在线判定:按安装时识别的客户端分派;auto 任一命中即活,other 只依赖 TUN
function Test-ProxyAlive {
    switch ($PROXY_MODE) {
        'clash-verge' { return [bool](Get-Process -Name 'verge-mihomo*' -ErrorAction SilentlyContinue) }
        'flclash'     { return [bool](Get-Process -Name 'FlClashCore','FlClash' -ErrorAction SilentlyContinue) }
        'sing-box'    { return [bool](Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue) }
        'clashx'      { return [bool](Get-Process -Name 'ClashX' -ErrorAction SilentlyContinue) }
        'surge'       { return [bool](Get-Process -Name 'Surge' -ErrorAction SilentlyContinue) }
        'wireguard'   { return [bool](Get-Service -Name 'WireGuardTunnel*' -ErrorAction SilentlyContinue | Where-Object Status -eq 'Running') }
        'other'       { return $true }
        'auto' {
            if (Get-Process -Name 'verge-mihomo*','FlClashCore','FlClash','sing-box','ClashX','Surge' -ErrorAction SilentlyContinue) { return $true }
            return [bool](Get-Service -Name 'WireGuardTunnel*' -ErrorAction SilentlyContinue | Where-Object Status -eq 'Running')
        }
        default { return [bool](Get-Process -Name 'verge-mihomo*' -ErrorAction SilentlyContinue) }
    }
}

# 保镖计划任务设置审计:检查是否已解除默认 72 小时超时与电池停机限制
function Test-BodyguardTaskHardened($Task) {
    if ($null -eq $Task -or $null -eq $Task.Settings) { return $false }
    $s = $Task.Settings
    if ([bool]$s.DisallowStartIfOnBatteries -or [bool]$s.StopIfGoingOnBatteries) { return $false }
    $limit = if ($null -ne $s.ExecutionTimeLimit) { ([string]$s.ExecutionTimeLimit).Trim() } else { '' }
    if ($limit -notin @('', 'PT0S', 'P0D', '00:00:00')) { return $false }
    return $true
}

function Test-BodyguardProcessAlive {
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe'" -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            if ($p.ProcessId -eq $PID) { continue }
            if ([string]$p.CommandLine -match 'claude-bodyguard\.ps1') { return $true }
        }
    } catch {}
    return $false
}

# 保镖存活判定:管理员注册的计划任务在普通权限下可能无法读取进程命令行,
# 因此计划任务处于 Running 或进程命令行命中任一成立即视为在跑;被 72h/电池终止后 State 会落回 Ready。
function Test-BodyguardAlive($Task = $null) {
    if ($null -eq $Task) {
        $Task = Get-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction SilentlyContinue
    }
    if ($null -ne $Task -and ([string]$Task.State -eq 'Running')) { return $true }
    return (Test-BodyguardProcessAlive)
}

function Get-BodyguardStatus {
    $bg = Get-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction SilentlyContinue
    if ($null -eq $bg) { return '保镖=fail:未安装' }
    $alive = Test-BodyguardAlive $bg
    $hardened = Test-BodyguardTaskHardened $bg
    if (-not $alive) {
        if ([string]$bg.State -eq 'Disabled') {
            return '保镖=fail:计划任务已禁用(请点一键修复)'
        }
        if (-not $hardened) {
            return '保镖=fail:未运行(计划任务含72h/电池限制,请点一键修复)'
        }
        return '保镖=fail:未运行(请点一键修复重新启动)'
    }
    if (-not $hardened) {
        return '保镖=warn:运行中,但计划任务含72h或电池限制(建议点一键修复加固)'
    }
    return '保镖=ok:运行中'
}

function Get-Client {
    "client=$PROXY_MODE"
    'clients=clash-verge,flclash,sing-box,clashx,surge,wireguard,other,auto'
}

function Set-ClientMode([string]$Mode) {
    $allowed = @('clash-verge','flclash','sing-box','clashx','surge','wireguard','other','auto')
    if ($allowed -notcontains $Mode) {
        $script:exitCode = 1
        "FAIL:用法: claude-switch.ps1 set-client <clash-verge|flclash|sing-box|clashx|surge|wireguard|other|auto>"
        return
    }
    $selfPath = $PSCommandPath
    if (-not $selfPath) { $selfPath = $MyInvocation.MyCommand.Path }
    if (-not $selfPath -or -not (Test-Path -LiteralPath $selfPath)) {
        $script:exitCode = 1
        'FAIL:无法定位当前核心脚本'
        return
    }
    $modePath = Join-Path $BASE 'proxy-mode.txt'
    $oldText = [System.IO.File]::ReadAllText($selfPath)
    $oldModeExists = Test-Path -LiteralPath $modePath
    $oldMode = if ($oldModeExists) { [System.IO.File]::ReadAllText($modePath) } else { '' }
    try {
        $newText = Set-ScriptConfigValue $oldText 'PROXY_MODE' $Mode
        if ($newText -eq $oldText -and $PROXY_MODE -ne $Mode) { throw '核心配置行未更新' }
        [System.IO.File]::WriteAllText($selfPath, $newText, (New-Object System.Text.UTF8Encoding($true)))
        [System.IO.File]::WriteAllText($modePath, $Mode, [System.Text.Encoding]::ASCII)
        $script:PROXY_MODE = $Mode
        "OK:代理客户端已设为 $Mode"
        'INFO:保镖会在下一轮巡检读取新模式；非 Clash Verge 客户端请自行配置 Claude 域名规则'
    } catch {
        try {
            [System.IO.File]::WriteAllText($selfPath, $oldText, (New-Object System.Text.UTF8Encoding($true)))
            if ($oldModeExists) { [System.IO.File]::WriteAllText($modePath, $oldMode, [System.Text.Encoding]::ASCII) }
            else { Remove-Item -LiteralPath $modePath -Force -ErrorAction SilentlyContinue }
        } catch {}
        $script:exitCode = 1
        "FAIL:代理客户端写入失败，已回滚:$($_.Exception.Message)"
    }
}

# 账号绑定出口 IP:空=只按国家判定(默认,向后兼容);非空=「出口IP」检查退化为
# 精确比对,出口漂到同国家的另一条线也算 fail(账号风控看到的 IP 变了)。
# 绑定值是用户显式维护的安全不变量,设置/清除都要写回脚本头部,自升级时随
# 配置行保留,不会因更新丢失。
function Get-BoundIp {
    "bound=$(if ($BOUND_IP) { $BOUND_IP } else { '' })"
    "mode=$(if ($BOUND_IP) { 'pinned' } else { 'country' })"
}

function Test-BoundIpCandidate([string]$v) {
    if ($v -notmatch '^(\d{1,3}\.){3}\d{1,3}$') { return $false }
    $parts = @($v -split '\.')
    foreach ($part in $parts) {
        if ($part.Length -gt 1 -and $part.StartsWith('0')) { return $false }
        if ([int]$part -gt 255) { return $false }
    }
    if ([int]$parts[0] -eq 0 -or [int]$parts[0] -ge 224) { return $false }
    # 出口 IP 只可能是公网单播地址;回环/内网/链路本地/CGNAT/198.18 Fake-IP 段一律当场拒绝。
    if ($v -match '^(127\.|10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2\d|3[01])\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.|198\.1[89]\.)') { return $false }
    return $true
}

function Set-BoundIp([string]$Value) {
    # 用法: set-bound-ip <IPv4|auto|clear>
    #   IPv4   显式绑定(必须是公网单播地址,且检查时仍须同时满足 COUNTRY_TARGET)
    #   auto   探测当前出口并绑定(出口国家与目标不符时拒绝,避免把错误出口固化)
    #   clear  清除绑定,退回按国家判定
    $v = ([string]$Value).Trim()
    if (-not $v) {
        $script:exitCode = 1
        'FAIL:用法: claude-switch.ps1 set-bound-ip <公网IPv4|auto|clear>'
        return
    }
    if ($v -eq 'auto') {
        $e = Get-Egress
        if ($e.skipped) {
            $script:exitCode = 1
            'FAIL:代理路径失效,已跳过探测(避免真实 IP 出网),未绑定'
            return
        }
        if (-not $e.ip) {
            $script:exitCode = 1
            'FAIL:未取到出口 IP,未绑定'
            return
        }
        if ($e.loc -ne $COUNTRY_TARGET) {
            $script:exitCode = 1
            "FAIL:当前出口国家 $($e.loc) 与目标 $COUNTRY_TARGET 不符,拒绝自动绑定;请先切换到目标国家的线路"
            return
        }
        if (-not (Test-BoundIpCandidate $e.ip)) {
            $script:exitCode = 1
            "FAIL:探测到的出口地址 $($e.ip) 不是有效公网单播 IPv4,未绑定"
            return
        }
        $v = $e.ip
    } elseif ($v -eq 'clear') {
        $v = ''
    } elseif (-not (Test-BoundIpCandidate $v)) {
        $script:exitCode = 1
        'FAIL:用法: claude-switch.ps1 set-bound-ip <公网IPv4|auto|clear>'
        return
    }
    $selfPath = $PSCommandPath
    if (-not $selfPath) { $selfPath = $MyInvocation.MyCommand.Path }
    if (-not $selfPath -or -not (Test-Path -LiteralPath $selfPath)) {
        $script:exitCode = 1
        'FAIL:无法定位当前核心脚本'
        return
    }
    $oldText = [System.IO.File]::ReadAllText($selfPath)
    try {
        $newText = Set-ScriptConfigValue $oldText 'BOUND_IP' $v
        if ($newText -eq $oldText -and $BOUND_IP -ne $v) { throw '核心配置行未更新' }
        [System.IO.File]::WriteAllText($selfPath, $newText, (New-Object System.Text.UTF8Encoding($true)))
        $script:BOUND_IP = $v
        if ($v) {
            'INFO:出口 IP 检查将同时校验目标国家并按绑定值精确比对;出口漂移会被硬性拦截'
            "OK:账号绑定出口 IP 已设为 $v"
        } else {
            'OK:账号绑定出口 IP 已清除,退回按国家判定'
        }
    } catch {
        try { [System.IO.File]::WriteAllText($selfPath, $oldText, (New-Object System.Text.UTF8Encoding($true))) } catch {}
        $script:exitCode = 1
        "FAIL:绑定 IP 写入失败,已回滚:$($_.Exception.Message)"
    }
}

# TUN 在线判定:198.18 假IP段优先,否则回退到任意 Up 状态的虚拟网卡(兼容 Astrill/WireGuard/OpenVPN 等)
function Get-TunStatus {
    if (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -like '198.18.*' }) {
        return @{ up = $true; detail = '198.18 假IP段' }
    }
    $nic = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and ($_.InterfaceDescription -match 'TAP|TUN|WireGuard|Wintun|VPN|Tailscale') }
    if ($nic) { return @{ up = $true; detail = '通用虚拟网卡' } }
    return @{ up = $false; detail = '不在线' }
}
function Test-TunUp {
    $t = Get-TunStatus
    return [bool]$t.up
}

# 代理路径是否可用 —— 与保镖判定「代理离线就立刻杀 Claude」用的是同一组信号。
# 路径失效时任何出站探测都会脱离隧道、用真实 IP 敲门,所以探测必须被闸在路径存活之后:
# 路径可能失效 → 立刻失败、零请求;路径在线 → 隧道内失败「只断不绕」,不是泄漏,可重试。
function Test-ProxyPathAlive {
    return ((Test-ProxyAlive) -and (Test-TunUp))
}

# 网络探测重试。
#
# 只在代理路径存活时才会走到这里(见 Test-ProxyPathAlive):路径在线时请求必然进隧道,
# 隧道内请求失败是「只断不绕」而不是泄漏 —— 这正是上游排障表的结论
# 「节点被重置时隧道内请求失败≠泄漏」。这种情况下重试是安全的:
# 只是把同一个问题多问几次,判定标准与 Fail-Closed 语义完全不变,
# 拿到有效答案立刻返回,不会为「答案不对」而重试。
#
# 路径可能失效时(见 Get-Egress)一个探测包都不发,直接失败 ——
# 那正是保镖会立刻杀 Claude 的条件,不能在可能泄漏的路径上继续敲门。
#
# 重试轮数按实测的链路中断时长定,不是拍脑袋:失败请求每次约 5.7 秒
# (连上之后被掐断,不是快速拒绝)。最初实测一次中断约 34 秒后恢复,
# 3 轮(约 18 秒)整段落在中断窗口内,必然误报,因此提到 6 轮(约 40 秒)。
# 之后又观测到一次 >=46.4 秒的中断 —— 6 轮仍可能耗尽,这是更宽的兜底,
# 不是绝对保证;出口探测另有 Get-Egress 的多端点冗余。
# 代价只在失败路径上:健康时第一轮就返回,耗时不变。
function Invoke-ProbeText {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [int]$Attempts = 6,
        [int]$TimeoutSec = 8,
        [scriptblock]$Valid = { param($body) return [bool]$body },
        # 可选的额外请求头,形如 @('X-API-Key: abc')。
        # 带密钥的请求走这里,而不是把密钥拼进 URL —— URL 会进日志与进程命令行。
        [string[]]$Headers = @()
    )
    $body = ''
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        # 固定 UA:部分出口查询服务(如 api.ip.sb)会拒绝 curl 的默认 UA。
        # 敏感请求头(如 X-API-Key)经 curl -K - 从 stdin 传递,不进命令行参数与进程列表。
        $curlArgs = @('-s', '-A', 'claude-switcher/1.0', '--max-time', [string]$TimeoutSec)
        $curlCfg = @()
        if ($Headers.Count -gt 0) {
            $curlArgs += @('-K', '-')
            foreach ($h in $Headers) {
                $escaped = ([string]$h).Replace('\', '\\').Replace('"', '\"')
                $curlCfg += ('header = "' + $escaped + '"')
            }
        }
        $curlArgs += $Url
        $body = ($curlCfg | & curl.exe @curlArgs 2>$null) -join "`n"
        if ((& $Valid $body)) { return $body }
        if ($attempt -lt $Attempts) { Start-Sleep -Milliseconds (400 * $attempt) }
    }
    return $body
}

# 取 HTTP 状态码。curl 连不上时 '-w %{http_code}' 输出 000,视为传输失败并重试。
function Invoke-ProbeCode {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [int]$Attempts = 6,
        [int]$TimeoutSec = 8
    )
    $code = '000'
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $code = ((& curl.exe -s --max-time $TimeoutSec -o NUL -w '%{http_code}' $Url 2>$null) -join '').Trim()
        if ($code -and $code -ne '000') { return $code }
        if ($attempt -lt $Attempts) { Start-Sleep -Milliseconds (400 * $attempt) }
    }
    return $code
}

function Get-Egress {
    # 代理路径失效时立刻放弃,一个探测包都不发:
    # 这正是保镖会立刻杀 Claude 的条件,此时再发请求等于用真实 IP 再敲一次门。
    if (-not (Test-ProxyPathAlive)) {
        return @{ ip = ''; loc = ''; skipped = $true }
    }
    # 响应为空时不能对空数组调用 Trim —— 链路失败必须降级成"未取到",
    # 而不是抛异常中断整轮检查(ip/loc 都取到才算有效答案)。
    # 多个出口查询服务互为备份:链路中断常常只掐特定目标而不是全面断网,
    # 把探测摊到几个服务商上,任一拿到答案即可。它们查的都是同一个出口,IP 不变。
    # 每个端点试两次:一是容忍单个端点的瞬时抖动,二是把整体存活时间拉回
    # 约 45 秒 —— 实测中断是周期性脉冲(单次约 12~20 秒,整个周期约 40~60 秒),
    # 每个端点只试一次的话 4 次连续请求只够 22 秒,跨不完一个脉冲就会误报。
    foreach ($probe in @(
            @{ Url = 'https://www.cloudflare.com/cdn-cgi/trace'; Kind = 'trace' },
            @{ Url = 'https://ipinfo.io/json'; Kind = 'json' },
            @{ Url = 'https://ipwho.is/'; Kind = 'json' },
            @{ Url = 'https://api.ip.sb/geoip'; Kind = 'json' }
        )) {
        if ($probe.Kind -eq 'trace') {
            $body = Invoke-ProbeText -Url $probe.Url -Attempts 2 -Valid {
                    param($b)
                    return ($b -match '(?m)^ip=') -and ($b -match '(?m)^loc=')
                }
            $ip  = (((($body -split "`n") | Where-Object { $_ -like 'ip=*' })  -replace 'ip=','') -join '')
            $loc = (((($body -split "`n") | Where-Object { $_ -like 'loc=*' }) -replace 'loc=','') -join '')
        } else {
            $body = Invoke-ProbeText -Url $probe.Url -Attempts 2 -Valid {
                    param($b)
                    return ($b -match '"ip"\s*:')
                }
            $ip = ''; $loc = ''
            try {
                $j = $body | ConvertFrom-Json -ErrorAction Stop
                $ip = [string]$j.ip
                if ($j.PSObject.Properties.Name -contains 'country_code') { $loc = [string]$j.country_code }
                elseif ($j.PSObject.Properties.Name -contains 'country') { $loc = [string]$j.country }
            } catch { $ip = ''; $loc = '' }
        }
        # 空值一律不调用 Trim:空数组上调方法会抛异常。
        if ($ip)  { $ip  = $ip.Trim() }
        if ($loc) { $loc = $loc.Trim() }
        if ($ip -and $loc) { return @{ ip = $ip; loc = $loc; skipped = $false } }
    }
    return @{ ip = ''; loc = ''; skipped = $false }
}

# ============ 地区映射(安装器与 set-region 共用同一套目标) ============
$COUNTRY_TZ = @{
    'US' = 'America/New_York'; 'JP' = 'Asia/Tokyo'; 'TW' = 'Asia/Taipei'
    'HK' = 'Asia/Hong_Kong'; 'SG' = 'Asia/Singapore'; 'GB' = 'Europe/London'
    'DE' = 'Europe/Berlin'; 'FR' = 'Europe/Paris'; 'KR' = 'Asia/Seoul'
    'AU' = 'Australia/Sydney'; 'CA' = 'America/Toronto'; 'MY' = 'Asia/Kuala_Lumpur'
}
$COUNTRY_LOCALE = @{
    'US' = 'en-US'; 'JP' = 'ja-JP'; 'TW' = 'zh-TW'
    'HK' = 'zh-HK'; 'SG' = 'en-SG'; 'GB' = 'en-GB'
    'DE' = 'de-DE'; 'FR' = 'fr-FR'; 'KR' = 'ko-KR'
    'AU' = 'en-AU'; 'CA' = 'en-CA'; 'MY' = 'ms-MY'
}

function Get-CountryDefaultTimeZone([string]$country) {
    $c = ([string]$country).Trim().ToUpperInvariant()
    if ($COUNTRY_TZ.ContainsKey($c)) { return $COUNTRY_TZ[$c] }
    return 'America/New_York'
}

function Get-CountryLocale([string]$country) {
    $c = ([string]$country).Trim().ToUpperInvariant()
    if ($COUNTRY_LOCALE.ContainsKey($c)) { return $COUNTRY_LOCALE[$c] }
    return 'en-US'
}

# IANA -> Windows 时区 ID;未知返回 $null,由调用方决定回退
function ConvertTo-WindowsTimeZone([string]$iana) {
    $map = @{
        'America/New_York'    = 'Eastern Standard Time'
        'America/Chicago'     = 'Central Standard Time'
        'America/Denver'      = 'Mountain Standard Time'
        'America/Los_Angeles' = 'Pacific Standard Time'
        'America/Toronto'     = 'Eastern Standard Time'
        'America/Vancouver'   = 'Pacific Standard Time'
        'Asia/Singapore'      = 'Singapore Standard Time'
        'Asia/Tokyo'          = 'Tokyo Standard Time'
        'Asia/Seoul'          = 'Korea Standard Time'
        'Asia/Taipei'         = 'Taipei Standard Time'
        'Asia/Hong_Kong'      = 'China Standard Time'
        'Europe/London'       = 'GMT Standard Time'
        'Europe/Berlin'       = 'W. Europe Standard Time'
        'Europe/Paris'        = 'Romance Standard Time'
        'Australia/Sydney'    = 'AUS Eastern Standard Time'
        'Australia/Melbourne' = 'AUS Eastern Standard Time'
        'Asia/Kuala_Lumpur'   = 'Singapore Standard Time'
    }
    if ($map.ContainsKey($iana)) { return $map[$iana] }
    return $null
}

# 多源出口探测(与安装器同源):ipinfo -> ipapi -> ifconfig -> Cloudflare trace
function Get-GeoInfo {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ua = 'claude-switcher/1.0'
    $diag = New-Object System.Collections.Generic.List[string]
    $first = $null
    $firstTzDefault = $false
    $sources = @(
        @{ Name = 'ipinfo'; Url = 'https://ipinfo.io/json'; Country = 'country'; Timezone = 'timezone' },
        @{ Name = 'ipapi'; Url = 'https://ipapi.co/json/'; Country = 'country_code'; Timezone = 'timezone' },
        @{ Name = 'ifconfig'; Url = 'https://ifconfig.co/json'; Country = 'country_iso'; Timezone = 'timezone' }
    )
    foreach ($src in $sources) {
        try {
            $data = Invoke-RestMethod -Uri $src.Url -UserAgent $ua -TimeoutSec 8 -ErrorAction Stop
        } catch {
            $reason = '超时/连接失败'
            try {
                if ($_.Exception.Response) { $reason = 'HTTP ' + [int]$_.Exception.Response.StatusCode }
            } catch {}
            $diag.Add("$($src.Name) $reason")
            continue
        }
        $ccField = $src.Country
        $tzField = $src.Timezone
        $cc = ([string]$data.$ccField).Trim().ToUpperInvariant()
        $tz = [string]$data.$tzField
        if ($cc -notmatch '^[A-Z]{2}$') { $diag.Add("$($src.Name) 国家字段无效"); continue }
        $usedDefault = $false
        if ($tz -notmatch '^[A-Za-z_]+/[A-Za-z_]+(/[A-Za-z_]+)?$') {
            $tz = Get-CountryDefaultTimeZone $cc
            $usedDefault = $true
        }
        if (-not $first) {
            $first = [pscustomobject]@{ Country = $cc; Timezone = $tz; Source = $src.Name; Ip = [string]$data.ip }
            $firstTzDefault = $usedDefault
        } elseif ($cc -ne $first.Country) {
            $diag.Add("出口国家不一致($($first.Source)=$($first.Country) $($src.Name)=$cc),采用优先级更高的 $($first.Source)")
        }
    }
    try {
        $trace = Invoke-WebRequest -Uri 'https://www.cloudflare.com/cdn-cgi/trace' -UserAgent $ua -TimeoutSec 8 -UseBasicParsing -ErrorAction Stop
        $loc = $null; $tip = ''
        foreach ($line in ($trace.Content -split "`r?`n")) {
            if ($line -match '^loc=([A-Za-z]{2})$') { $loc = $Matches[1].ToUpperInvariant() }
            if ($line -match '^ip=(\S+)$') { $tip = $Matches[1] }
        }
        if ($loc -and $loc -match '^[A-Z]{2}$') {
            $tz = Get-CountryDefaultTimeZone $loc
            if (-not $first) {
                $first = [pscustomobject]@{ Country = $loc; Timezone = $tz; Source = 'cloudflare'; Ip = $tip }
                $firstTzDefault = $true
            } elseif ($loc -ne $first.Country) {
                $diag.Add("出口国家不一致($($first.Source)=$($first.Country) cloudflare=$loc),采用优先级更高的 $($first.Source)")
            }
        } else {
            $diag.Add('cloudflare loc 无效')
        }
    } catch {
        $reason = '超时/连接失败'
        try {
            if ($_.Exception.Response) { $reason = 'HTTP ' + [int]$_.Exception.Response.StatusCode }
        } catch {}
        $diag.Add("cloudflare $reason")
    }
    $outCountry = ''; $outTz = ''; $outSource = ''; $outIp = '未知'
    if ($first) {
        $outCountry = $first.Country
        $outTz = $first.Timezone
        $outSource = $first.Source
        if ($first.Ip) { $outIp = $first.Ip }
    }
    return [pscustomobject]@{
        Country = $outCountry
        Timezone = $outTz
        Source = $outSource
        Ip = $outIp
        TimezoneDefault = $firstTzDefault
        Diagnostics = ($diag -join '; ')
    }
}

function Invoke-SetRegion {
    $geo = Get-GeoInfo
    if (-not $geo.Country) {
        "FAIL:所有出口探测源均失败($($geo.Diagnostics))"
        "HINT:请检查代理规则/稍后重试"
        return
    }
    $country = ([string]$geo.Country).Trim().ToUpperInvariant()
    if ($country -eq 'CN') {
        "FAIL:出口国家为 CN,已中止"
        return
    }

    $ianaTz = [string]$geo.Timezone
    $tzFromDefault = [bool]$geo.TimezoneDefault
    if ([string]::IsNullOrWhiteSpace($ianaTz) -or $ianaTz -notmatch '^[A-Za-z_]+/[A-Za-z_]+(/[A-Za-z_]+)?$') {
        $ianaTz = Get-CountryDefaultTimeZone $country
        $tzFromDefault = $true
    }
    $tzId = ConvertTo-WindowsTimeZone $ianaTz
    if ([string]::IsNullOrWhiteSpace($tzId)) {
        $tzId = 'Eastern Standard Time'
        "WARN:时区 $ianaTz 无 Windows 映射,回退 Eastern Standard Time"
    }
    $locale = Get-CountryLocale $country

    $selfPath = $PSCommandPath
    if (-not $selfPath) { $selfPath = $MyInvocation.MyCommand.Path }
    if (-not $selfPath -or -not (Test-Path -LiteralPath $selfPath)) {
        "FAIL:无法定位当前脚本,配置未写入"
        return
    }
    try {
        $text = [System.IO.File]::ReadAllText($selfPath)
        $text = Set-ScriptConfigValue $text 'COUNTRY_TARGET' $country
        $text = Set-ScriptConfigValue $text 'TZ_TARGET' $tzId
        $text = Set-ScriptConfigValue $text 'LOCALE_TARGET' $locale
        [System.IO.File]::WriteAllText($selfPath, $text, (New-Object System.Text.UTF8Encoding($true)))
    } catch {
        "FAIL:写入配置失败:$($_.Exception.Message)"
        return
    }
    $script:COUNTRY_TARGET = $country
    $script:TZ_TARGET = $tzId
    $script:LOCALE_TARGET = $locale

    $tmp = "$env:TEMP\claude-set-region-$([guid]::NewGuid().Guid).ps1"
    try {
        $tzEsc = $tzId.Replace("'", "''")
        $tmpScript = "`$ErrorActionPreference = 'Stop'`r`nSet-TimeZone -Id '$tzEsc'`r`nif ((Get-TimeZone).Id -ne '$tzEsc') { exit 1 }`r`n"
        $tmpScript | Out-File -Encoding utf8 $tmp
        $proc = Start-Process powershell -Verb RunAs -Wait -PassThru -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$tmp`""
        if ($proc -and $proc.ExitCode -eq 0) {
            "OK:时区已设置为 $tzId"
        } else {
            "WARN:时区未修改,请手动设置"
        }
    } catch {
        "WARN:时区未修改,请手动设置"
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }

    try {
        Set-Culture -CultureInfo $locale -ErrorAction Stop
        "OK:地区格式已设置为 $locale"
    } catch {
        "WARN:地区格式未修改,请手动在「区域格式」中修改"
    }

    if ($BOUND_IP -and $geo.Ip -and $geo.Ip -ne $BOUND_IP) {
        "WARN:当前已设置绑定出口 IP($BOUND_IP),换区或换节点后请运行 set-bound-ip auto 或 clear 同步更新"
    }
    "OK:region=$country tz=$ianaTz locale=$locale source=$($geo.Source)"
    if ($tzFromDefault) { "INFO:时区使用国家默认(可手动改)" }
}

# STUN 探针(纯 .NET UDP,手工构造 RFC5389 报文)
function Get-StunPublicIP([string]$server, [int]$port, [int]$timeoutMs = 2000) {
    try { $addr = ([System.Net.Dns]::GetHostAddresses($server) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1) } catch { return $null }
    if (-not $addr) { return $null }
    $udp = New-Object System.Net.Sockets.UdpClient
    $udp.Client.ReceiveTimeout = $timeoutMs
    try {
        $txn = New-Object byte[] 12; (New-Object Random).NextBytes($txn)
        $req = [byte[]](0x00, 0x01, 0x00, 0x00) + [byte[]](0x21, 0x12, 0xA4, 0x42) + $txn
        $udp.Connect($addr, $port)
        [void]$udp.Send($req, $req.Length)
        $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $resp = $udp.Receive([ref]$remote)
        $pos = 20
        while ($pos + 4 -le $resp.Length) {
            $atype = ([int]$resp[$pos] -shl 8) -bor $resp[$pos + 1]
            $alen  = ([int]$resp[$pos + 2] -shl 8) -bor $resp[$pos + 3]
            if (($atype -eq 0x20 -or $atype -eq 0x01) -and $alen -ge 8 -and $resp[$pos + 5] -eq 0x01) {
                $ipBytes = @($resp[$pos + 8], $resp[$pos + 9], $resp[$pos + 10], $resp[$pos + 11])
                if ($atype -eq 0x20) {
                    $cookie = [byte[]](0x21, 0x12, 0xA4, 0x42)
                    for ($i = 0; $i -lt 4; $i++) { $ipBytes[$i] = $ipBytes[$i] -bxor $cookie[$i] }
                }
                return ($ipBytes -join '.')
            }
            $pos += 4 + $alen + ((4 - ($alen % 4)) % 4)
        }
    } catch { return $null } finally { $udp.Close() }
    return $null
}

function Test-WebRTC($exitIp) {
    $servers = @(@("stun.miwifi.com", 3478), @("stun.chat.bilibili.com", 3478), @("stun.l.google.com", 19302), @("stun.cloudflare.com", 3478))
    $found = @()
    foreach ($s in $servers) {
        $r = Get-StunPublicIP $s[0] $s[1]
        if ($r -and ($found -notcontains $r)) { $found += $r }
    }
    # STUN 无响应不等于没有泄漏:可能只是节点不支持 UDP,或规则拦了探测目标却漏了别的 UDP 出口
    if ($found.Count -eq 0) { return @{ code = 'warn'; detail = 'STUN 无响应,未确认 UDP 出口(不等于零暴露)' } }
    $leak = $found | Where-Object { $_ -ne $exitIp }
    if ($leak) { return @{ code = 'fail'; detail = "暴露非代理IP: $($leak -join ',')" } }
    return @{ code = 'ok'; detail = '仅暴露代理IP' }
}

function Find-ClashVerge {
    # 优先取正在运行进程的真实路径(最可靠),再回退到常见安装目录
    $running = Get-Process -Name 'clash-verge','Clash Verge' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path } | Select-Object -First 1
    if ($running) { return $running.Path }
    $roots = @("$env:LOCALAPPDATA\Programs", $env:ProgramFiles,
               [Environment]::GetEnvironmentVariable('ProgramFiles(x86)'))
    foreach ($root in $roots) {
        if (-not $root) { continue }
        $hit = Get-ChildItem $root -Recurse -Filter "Clash Verge*.exe" -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

# 切换器管理的 13 个 Claude 域名 + 3 个 STUN 端口
$CLAUDE_DOMAINS = @(
    'claude.ai', 'claude.com', 'anthropic.com', 'claudeusercontent.com',
    'challenges.cloudflare.com', 'datadoghq.com', 'segment.io', 'stripe.com',
    'stripe.network', 'stripecdn.com', 'intercom.io', 'intercomcdn.com', 'intercomassets.com'
)
$CLAUDE_PORTS = @('3478', '5349', '19302')

# 读取 YAML 中第一个 key: value 标量(用于 clash-verge.yaml / config.yaml / verge.yaml 的顶层字段)
function Get-YamlScalar([string]$path, [string]$key) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        foreach ($line in Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction Stop) {
            if ($line -match ('^\s*' + [regex]::Escape($key) + '\s*:\s*(.*?)\s*$')) {
                $v = $Matches[1].Trim()
                $v = $v -replace '\s+#.*$', ''
                $v = $v.Trim('"').Trim("'")
                return $v
            }
        }
    } catch {}
    return $null
}

function Get-FlClashControllerFile {
    return (Join-Path $BASE 'flclash-controller.txt')
}

function Get-FlClashControllerOverride {
    $path = Get-FlClashControllerFile
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try { return ([System.IO.File]::ReadAllText($path)).Trim() } catch { return '' }
}

function Get-FlClashConfigPath {
    foreach ($yaml in @(
        (Join-Path $env:APPDATA 'com.follow\clash\config.yaml'),
        (Join-Path $env:LOCALAPPDATA 'com.follow\clash\config.yaml')
    )) {
        if (Test-Path -LiteralPath $yaml) { return $yaml }
    }
    return $null
}

# 只接受回环地址。裸端口视为 127.0.0.1，0.0.0.0 改写到本机，其它主机拒绝。
function ConvertTo-LoopbackClashEndpoint([string]$addr, [string]$secret, [string]$source) {
    if ([string]::IsNullOrWhiteSpace($addr)) { return $null }
    $addr = $addr.Trim()
    if ($addr -match '^unix://' -or $addr -match '^/' -or $addr -match '^\\') { return $null }
    if ($addr -match '^(?i)https://') { return $null }
    if ($addr -match '^[0-9]{1,5}$') { $addr = '127.0.0.1:' + $addr }
    $addr = $addr -replace '^0\.0\.0\.0:', '127.0.0.1:'
    $addr = $addr -replace '^\[::\]:', '127.0.0.1:'
    $addr = $addr -replace '^:', '127.0.0.1:'
    if ($addr -notmatch '^https?://') { $addr = 'http://' + $addr }
    $uri = $null
    try { $uri = [Uri]$addr } catch { return $null }
    if ($uri.Scheme -ne 'http') { return $null }
    $hostName = $uri.Host.Trim('[]').ToLowerInvariant()
    if ($hostName -ne '127.0.0.1' -and $hostName -ne 'localhost' -and $hostName -ne '::1') { return $null }
    $port = [int]$uri.Port
    if ($port -lt 1 -or $port -gt 65535) { return $null }
    $headers = @{}
    if (-not [string]::IsNullOrWhiteSpace($secret)) { $headers['Authorization'] = 'Bearer ' + $secret }
    return @{ base = ('http://127.0.0.1:' + $port); headers = $headers; source = $source }
}

function Test-ClashVersionEndpoint($api) {
    if (-not $api) { return $false }
    try {
        $params = @{ Uri = ($api.base + '/version'); TimeoutSec = 2; ErrorAction = 'Stop' }
        if ($api.headers.Count -gt 0) { $params['Headers'] = $api.headers }
        $version = Invoke-RestMethod @params
        return [bool]($version -and $version.version)
    } catch { return $false }
}

function Get-FlClashListenCandidates {
    $candidates = @('127.0.0.1:9090')
    try {
        $procs = @(Get-Process -Name 'FlClash','FlClashCore' -ErrorAction SilentlyContinue)
        if ($procs) {
            $ids = @($procs | ForEach-Object { $_.Id })
            $listen = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object {
                ($ids -contains $_.OwningProcess) -and (@('127.0.0.1','::1','0.0.0.0','::') -contains $_.LocalAddress)
            })
            foreach ($port in @($listen | ForEach-Object { $_.LocalPort } | Sort-Object -Unique)) {
                if ($port -and [int]$port -ne 9090) { $candidates += ('127.0.0.1:' + $port) }
            }
        }
    } catch {}
    return $candidates
}

function Test-FlClashClientSelected {
    if ($PROXY_MODE -eq 'flclash') { return $true }
    if ($PROXY_MODE -ne 'auto') { return $false }
    return [bool](Get-Process -Name 'FlClashCore','FlClash' -ErrorAction SilentlyContinue)
}

# FlClash 默认外部控制器是 127.0.0.1:9090。优先用户填写，其次它自己的 config.yaml，最后才探测默认端口和该进程的本机监听口。
function Get-FlClashApi {
    $yaml = Get-FlClashConfigPath
    $secret = ''
    if ($yaml) { $secret = Get-YamlScalar $yaml 'secret' }
    $override = Get-FlClashControllerOverride
    if ($override) {
        $chosen = ConvertTo-LoopbackClashEndpoint $override $secret 'flclash-override'
        if ($chosen) { return $chosen }
    }
    if ($yaml) {
        $addr = Get-YamlScalar $yaml 'external-controller'
        $secret = Get-YamlScalar $yaml 'secret'
        if (-not [string]::IsNullOrWhiteSpace($addr)) {
            $chosen = ConvertTo-LoopbackClashEndpoint $addr $secret 'flclash-config'
            if ($chosen) { return $chosen }
            return $null
        }
    }
    foreach ($candidate in @(Get-FlClashListenCandidates)) {
        $source = 'flclash-listen'
        if ($candidate -eq '127.0.0.1:9090') { $source = 'flclash-9090' }
        $chosen = ConvertTo-LoopbackClashEndpoint $candidate $secret $source
        if ($chosen -and (Test-ClashVersionEndpoint $chosen)) { return $chosen }
    }
    return $null
}

function Get-FlClashControllerSetting {
    $override = Get-FlClashControllerOverride
    if ([string]::IsNullOrWhiteSpace($override)) { 'port=auto'; return }
    $chosen = ConvertTo-LoopbackClashEndpoint $override '' 'flclash-override'
    if ($chosen) { 'port=' + ($chosen.base -replace '^http://', ''); return }
    'port=auto'
}

function Set-FlClashControllerSetting([string]$Value) {
    $raw = ''
    if ($null -ne $Value) { $raw = $Value.Trim() }
    $path = Get-FlClashControllerFile
    if ([string]::IsNullOrWhiteSpace($raw) -or $raw -eq 'auto') {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        'OK:FlClash 控制端口改为自动发现'
        return
    }
    $chosen = ConvertTo-LoopbackClashEndpoint $raw '' 'flclash-override'
    if (-not $chosen) {
        $script:exitCode = 1
        'FAIL:只接受本机端口，例如 9090 或 127.0.0.1:9090'
        return
    }
    $stored = $chosen.base -replace '^http://', ''
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($path, $stored, (New-Object System.Text.UTF8Encoding($false)))
    "OK:FlClash 控制端口已设为 $stored"
}

# 解析 Clash 控制接口;Windows 版不使用 unix socket
function Get-ClashApi {
    if (Test-FlClashClientSelected) { return Get-FlClashApi }
    foreach ($name in @('clash-verge.yaml', 'config.yaml', 'verge.yaml')) {
        $yaml = Join-Path $CLASH_DIR $name
        if (-not (Test-Path -LiteralPath $yaml)) { continue }
        $addr = Get-YamlScalar $yaml 'external-controller'
        if ([string]::IsNullOrWhiteSpace($addr)) { continue }
        if ($addr -match '^unix://' -or $addr -match '^/') { continue }
        $addr = $addr -replace '^0\.0\.0\.0:', '127.0.0.1:'
        $addr = $addr -replace '^:', '127.0.0.1:'
        if ($addr -notmatch '^https?://') { $addr = 'http://' + $addr }
        $base = $addr.TrimEnd('/')
        $secret = Get-YamlScalar $yaml 'secret'
        $headers = @{}
        if (-not [string]::IsNullOrWhiteSpace($secret)) { $headers['Authorization'] = 'Bearer ' + $secret }
        return @{ base = $base; headers = $headers; source = $name }
    }
    if ($PROXY_MODE -eq 'auto') { return Get-FlClashApi }
    return $null
}

# 把控制接口异常归类成可执行的原因,供规则检查与 rules-status 复用
function Get-ClashApiError($err) {
    $status = $null
    try { if ($err.Response) { $status = [int]$err.Response.StatusCode } } catch {}
    if (-not $status) {
        $m = [regex]::Match([string]$err.Message, '\b(401|403|404|429|500|502|503|504)\b')
        if ($m.Success) { $status = [int]$m.Value }
    }
    if ($status -eq 401 -or $status -eq 403) { return 'auth-failed' }
    if ($status) { return "http-$status" }

    $text = [string]$err.Message
    try { if ($err.InnerException) { $text = $text + ' ' + [string]$err.InnerException.Message } } catch {}
    if ($text -match 'timed out|timeout|超时') { return 'timeout' }
    if ($text -match 'refused|拒绝|Unable to connect|No connection could be made|无法连接') { return 'connect-failed' }
    return 'error'
}

# 统一的控制接口调用:返回 ok/reason/data,调用方不必各自 try/catch
function Invoke-ClashApi([string]$Path, [int]$TimeoutSec = 8) {
    $api = Get-ClashApi
    if (-not $api) { return @{ ok = $false; reason = 'no-endpoint'; data = $null; endpoint = ''; source = '' } }
    try {
        $params = @{ Uri = ($api.base + $Path); TimeoutSec = $TimeoutSec; ErrorAction = 'Stop' }
        if ($api.headers.Count -gt 0) { $params['Headers'] = $api.headers }
        $data = Invoke-RestMethod @params
        return @{ ok = $true; reason = ''; data = $data; endpoint = $api.base; source = $api.source }
    } catch {
        return @{ ok = $false; reason = (Get-ClashApiError $_.Exception); data = $null; endpoint = $api.base; source = $api.source }
    }
}

function Get-ClashApiHint([string]$reason) {
    $noEndpoint = '控制接口未配置:检查 Clash Verge 的 external-controller'
    $connectFailed = '控制接口拒绝连接:Verge 未开外部控制或端口不对'
    if ($PROXY_MODE -eq 'flclash') {
        $noEndpoint = '控制接口未配置:检查 FlClash 的 external-controller，或填写本机端口'
        $connectFailed = '控制接口拒绝连接:FlClash 未开外部控制或端口不对'
    }
    switch ($reason) {
        'no-endpoint'    { return $noEndpoint }
        'connect-failed' { return $connectFailed }
        'auth-failed'    { return '控制接口鉴权失败:secret 不匹配' }
        'timeout'        { return '控制接口超时:内核无响应或 /rules 过大' }
        ''               { return '控制接口不可用' }
        default         { return "控制接口异常($reason)" }
    }
}

# 返回 global|rule|direct|unknown;API 优先,失败再读 YAML
function Get-ClashMode {
    try {
        $probe = Invoke-ClashApi '/configs' 3
        if ($probe.ok) {
            $m = ([string]$probe.data.mode).Trim().ToLowerInvariant()
            if ($m -eq 'global' -or $m -eq 'rule' -or $m -eq 'direct') { return $m }
        }
        if (-not (Test-FlClashClientSelected)) {
            foreach ($name in @('clash-verge.yaml', 'config.yaml', 'verge.yaml')) {
                $p = Join-Path $CLASH_DIR $name
                if (-not (Test-Path -LiteralPath $p)) { continue }
                foreach ($line in Get-Content -LiteralPath $p -Encoding UTF8 -ErrorAction SilentlyContinue) {
                    if ($line -match '(?m)^mode:\s*[''"]?(\w+)') {
                        $m = $Matches[1].ToLowerInvariant()
                        if ($m -eq 'global' -or $m -eq 'rule' -or $m -eq 'direct') { return $m }
                    }
                }
            }
        }
        if ($PROXY_MODE -eq 'flclash' -or $PROXY_MODE -eq 'auto') {
            $flclashYaml = Get-FlClashConfigPath
            if ($flclashYaml) {
                foreach ($line in Get-Content -LiteralPath $flclashYaml -Encoding UTF8 -ErrorAction SilentlyContinue) {
                    if ($line -match '(?m)^mode:\s*[''"]?(\w+)') {
                        $m = $Matches[1].ToLowerInvariant()
                        if ($m -eq 'global' -or $m -eq 'rule' -or $m -eq 'direct') { return $m }
                    }
                }
            }
        }
    } catch {}
    return 'unknown'
}

function Get-ClashRules {
    $probe = Invoke-ClashApi '/rules' 8
    if (-not $probe.ok) { return @{ available = $false; rules = @(); reason = $probe.reason } }
    return @{ available = $true; rules = @($probe.data.rules); reason = '' }
}

# 内核前 16 条必须包含 13 个域名 + 3 个端口;兼容 DOMAIN-SUFFIX/DomainSuffix 与 AND(...DST-PORT...) 形式
function Test-PinnedRules($rules) {
    $head = @($rules | Select-Object -First 16)
    if ($head.Count -lt 16) { return $false }
    $domainHits = @($head | Where-Object {
        (([string]$_.type).ToLowerInvariant() -replace '[-_]', '') -eq 'domainsuffix' -and
        ($CLAUDE_DOMAINS -contains [string]$_.payload)
    } | ForEach-Object { ([string]$_.payload).ToLowerInvariant() } | Sort-Object -Unique).Count
    $portHits = @($head | ForEach-Object {
        $type = ([string]$_.type).ToLowerInvariant() -replace '[-_]', ''
        $payload = [string]$_.payload
        if ($type -eq 'dstport' -and ($CLAUDE_PORTS -contains $payload)) { $payload }
        elseif ($payload -match ('DST-PORT,(' + ($CLAUDE_PORTS -join '|') + ')(?:[,)]|$)')) {
            foreach ($p in $CLAUDE_PORTS) {
                if ($payload -match ('DST-PORT,' + [regex]::Escape($p) + '(?:[,)]|$)')) { $p }
            }
        }
    } | Sort-Object -Unique).Count
    return ($domainHits -eq $CLAUDE_DOMAINS.Count -and $portHits -eq $CLAUDE_PORTS.Count)
}

# 规则模式只写 profiles\Script.js 托管块,不再碰 Merge.yaml
function Write-ClashScriptRules {
    $result = @{ ok = $false; changed = $false; existed = $false; backup = ''; message = '' }
    $scriptPath = Join-Path $CLASH_DIR 'profiles\Script.js'
    $backup = ''
    $existed = Test-Path -LiteralPath $scriptPath
    $result.existed = $existed
    try {
        if ([string]::IsNullOrWhiteSpace($PROXY_GROUP) -or $PROXY_GROUP -match '[,\r\n]') {
            $result.message = '代理组名为空或包含逗号/换行'
            return $result
        }
        $rules = @()
        foreach ($d in $CLAUDE_DOMAINS) { $rules += "DOMAIN-SUFFIX,$d,$PROXY_GROUP" }
        foreach ($p in $CLAUDE_PORTS) { $rules += "DST-PORT,$p,$PROXY_GROUP" }
        $json = ConvertTo-Json -InputObject @($rules) -Compress
        $managed = "// >>> claude-switcher managed rules >>>`r`n" +
            "  const pinnedRules = $json;`r`n" +
            "  config.rules = pinnedRules.concat((config.rules||[]).filter(r=>!pinnedRules.includes(r)));`r`n" +
            "// <<< claude-switcher managed rules <<<"

        if (-not $existed) {
            $dir = Split-Path -Parent $scriptPath
            New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
            $content = "function main(config) {`r`n" + $managed + "`r`n  return config;`r`n}`r`n"
            [System.IO.File]::WriteAllText($scriptPath, $content, (New-Object System.Text.UTF8Encoding($false)))
            $result.ok = $true
            $result.changed = $true
            $result.message = '已创建 Script.js'
            return $result
        }

        $existing = [System.IO.File]::ReadAllText($scriptPath)
        if ($existing -notmatch 'function\s+main\s*\(') {
            $result.message = 'Script.js 已存在但没有 function main(...),未改写,请手动合并'
            return $result
        }
        if ($existing -match '// >>> claude-switcher managed rules >>>') {
            $pattern = '(?s)// >>> claude-switcher managed rules >>>.*?// <<< claude-switcher managed rules <<<'
            $replacement = $managed.Replace('$', '$$')
            $updated = [regex]::Replace($existing, $pattern, $replacement)
        } else {
            $fn = [regex]::Match($existing, 'function\s+main\s*\(')
            $braceMatch = [regex]::Match($existing, 'function\s+main\s*\([^)]*\)\s*\{')
            if ($braceMatch.Success) {
                $brace = $braceMatch.Index + $braceMatch.Length - 1
            } else {
                $brace = $existing.IndexOf('{', $fn.Index + $fn.Length)
            }
            if ($brace -lt 0) {
                $result.message = 'Script.js 的 function main 缺少函数体,未改写'
                return $result
            }
            $updated = $existing.Substring(0, $brace + 1) + "`r`n" + $managed + "`r`n" + $existing.Substring($brace + 1)
        }
        if ($updated -ceq $existing) {
            $result.ok = $true
            $result.changed = $false
            $result.message = '规则已是当前版本'
            return $result
        }
        $backup = "$scriptPath.bak.$((Get-Date).ToString('yyyyMMddHHmmss'))"
        Copy-Item -LiteralPath $scriptPath -Destination $backup -Force -ErrorAction Stop
        [System.IO.File]::WriteAllText($scriptPath, $updated, (New-Object System.Text.UTF8Encoding($false)))
        $result.ok = $true
        $result.changed = $true
        $result.backup = $backup
        $result.message = '规则已写入 Script.js'
        return $result
    } catch {
        $result.ok = $false
        $result.message = $_.Exception.Message
        if ($backup -and (Test-Path -LiteralPath $backup)) {
            Copy-Item -LiteralPath $backup -Destination $scriptPath -Force -ErrorAction SilentlyContinue
        } elseif (-not $existed) {
            Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
        }
        return $result
    }
}

# 清理旧版写进 Merge.yaml 的规则、多文档分隔符和重复顶层键
function Remove-LegacyMergeRules {
    $result = @{ changed = $false; backup = ''; removedRules = 0; removedDocs = 0; removedDupes = 0; message = '' }
    $mergePath = Join-Path $CLASH_DIR 'profiles\Merge.yaml'
    if (-not (Test-Path -LiteralPath $mergePath)) { return $result }
    $backup = ''
    try {
        $lines = @(Get-Content -LiteralPath $mergePath -Encoding UTF8 -ErrorAction Stop)
        $text = $lines -join "`n"
        $domainAlt = ($CLAUDE_DOMAINS | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $portAlt = ($CLAUDE_PORTS | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $ruleRe = '(?m)^\s*-\s*((DOMAIN-SUFFIX,(' + $domainAlt + '),)|(DST-PORT,(' + $portAlt + '),))'
        $hasRules = $text -match $ruleRe
        $hasDocs = [bool](@($lines | Where-Object { $_ -match '^\s*---\s*(#.*)?$' }).Count)
        $topKeys = @($lines | Where-Object { $_ -match '^[A-Za-z0-9_.-]+:' } | ForEach-Object { ($_ -split ':', 2)[0] })
        $hasDupes = [bool](@($topKeys | Group-Object | Where-Object { $_.Count -gt 1 }).Count)
        # 用户可能已经手动删了规则行但留下空的 prepend-rules:,同样需要清理
        $hasEmptyPrepend = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*prepend-rules:\s*(#.*)?$') {
                $hasItem = $false
                for ($j = $i + 1; $j -lt $lines.Count; $j++) {
                    $next = [string]$lines[$j]
                    if ($next -match '^\s*$') { continue }
                    if ($next -match '^\s*#') { continue }
                    if ($next -match '^\s*-\s+') { $hasItem = $true }
                    break
                }
                if (-not $hasItem) { $hasEmptyPrepend = $true; break }
            }
        }
        if (-not $hasRules -and -not $hasDocs -and -not $hasDupes -and -not $hasEmptyPrepend) { return $result }

        $backup = "$mergePath.bak.$((Get-Date).ToString('yyyyMMddHHmmss'))"
        Copy-Item -LiteralPath $mergePath -Destination $backup -Force -ErrorAction Stop

        $out = @()
        $removedRules = 0
        $removedDocs = 0
        foreach ($line in $lines) {
            if ($line -match '^\s*---\s*(#.*)?$') { $removedDocs++; continue }
            if ($line -match $ruleRe) { $removedRules++; continue }
            $out += $line
        }

        $cleaned = @()
        for ($i = 0; $i -lt $out.Count; $i++) {
            $line = $out[$i]
            if ($line -match '^\s*prepend-rules:\s*(#.*)?$') {
                $hasItem = $false
                for ($j = $i + 1; $j -lt $out.Count; $j++) {
                    $next = [string]$out[$j]
                    if ($next -match '^\s*$') { continue }
                    if ($next -match '^\s*#') { continue }
                    if ($next -match '^\s*-\s+') { $hasItem = $true }
                    break
                }
                if (-not $hasItem) { continue }
            }
            $cleaned += $line
        }

        $final = @()
        $seen = @{}
        $skip = $false
        $removedDupes = 0
        foreach ($line in $cleaned) {
            if ($line -match '^([A-Za-z0-9_.-]+):') {
                $key = $Matches[1]
                if ($seen.ContainsKey($key)) {
                    $skip = $true
                    $removedDupes++
                    continue
                }
                $seen[$key] = $true
                $skip = $false
                $final += $line
                continue
            }
            if ($skip) { continue }
            $final += $line
        }

        $before = ($lines -join "`n")
        $after = ($final -join "`n")
        if ($after -ceq $before) {
            Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
            return $result
        }

        if ([string]::IsNullOrWhiteSpace($after)) {
            Remove-Item -LiteralPath $mergePath -Force -ErrorAction Stop
        } else {
            [System.IO.File]::WriteAllText($mergePath, ($final -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        }
        $result.changed = $true
        $result.backup = $backup
        $result.removedRules = $removedRules
        $result.removedDocs = $removedDocs
        $result.removedDupes = $removedDupes
        $result.message = '已清理历史遗留 Merge 规则'
        return $result
    } catch {
        $result.message = $_.Exception.Message
        if ($backup -and (Test-Path -LiteralPath $backup)) {
            Copy-Item -LiteralPath $backup -Destination $mergePath -Force -ErrorAction SilentlyContinue
        }
        return $result
    }
}

function Restart-ClashVerge {
    $cv = Find-ClashVerge
    if (-not $cv) { return $false }
    Get-Process -Name 'clash-verge','Clash Verge' -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep 2
    try { Start-Process $cv } catch { return $false }
    return $true
}

function Wait-Tun([int]$seconds) {
    for ($i = 0; $i -lt $seconds; $i++) {
        if (Test-TunUp) { return $true }
        Start-Sleep 1
    }
    return [bool](Test-TunUp)
}

function Wait-ClashRules([int]$seconds) {
    $last = @{ available = $false; rules = @() }
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        $last = Get-ClashRules
        if ($last.available -and (Test-PinnedRules $last.rules)) { return $last }
        Start-Sleep 1
    }
    return $last
}

function Restore-ClashScriptChange($write) {
    if (-not $write.changed) { return }
    $scriptPath = Join-Path $CLASH_DIR 'profiles\Script.js'
    if ($write.backup -and (Test-Path -LiteralPath $write.backup)) {
        Copy-Item -LiteralPath $write.backup -Destination $scriptPath -Force -ErrorAction SilentlyContinue
    } elseif (-not $write.existed) {
        Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
    }
}

function Test-ClashScriptManaged {
    $p = Join-Path $CLASH_DIR 'profiles\Script.js'
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    try { return ([System.IO.File]::ReadAllText($p)) -match '// >>> claude-switcher managed rules >>>' } catch { return $false }
}

function Get-RulesStatus {
    $mode = Get-ClashMode
    if ($mode -eq 'global') { return '规则置顶=ok:全局模式(规则不适用)' }
    if ($mode -eq 'direct') { return '规则置顶=ok:直连模式(规则不适用)' }
    if ($mode -eq 'unknown') { return '规则置顶=warn:无法确认 Clash 模式,未检查规则' }
    $rulesInfo = Get-ClashRules
    if ($rulesInfo.available) {
        if (Test-PinnedRules $rulesInfo.rules) { return '规则置顶=ok' }
        return '规则置顶=fail:内核未加载置顶规则'
    }
    if (Test-ClashScriptManaged) { return "规则置顶=warn:规则已写入但无法验证内核加载($(Get-ClashApiHint $rulesInfo.reason))" }
    return '规则置顶=fail:未配置'
}

function Add-IpHistory([string]$Ip) {
    if ([string]::IsNullOrWhiteSpace($Ip) -or $Ip -notmatch '^\S+$') { return 0 }
    $history = Join-Path $BASE 'iphistory.log'
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    [System.IO.File]::AppendAllText($history, "$Ip $now`n", [System.Text.Encoding]::ASCII)
    $cutoff = $now - 172800
    $recent = @()
    $unique = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($line in @([System.IO.File]::ReadAllLines($history))) {
        if ($line -notmatch '^(\S+) (\d+)$') { continue }
        $stamp = [long]$Matches[2]
        if ($stamp -lt $cutoff) { continue }
        $recent += $line
        [void]$unique.Add($Matches[1])
    }
    $tmp = "$history.tmp"
    [System.IO.File]::WriteAllLines($tmp, $recent, [System.Text.Encoding]::ASCII)
    Move-Item -LiteralPath $tmp -Destination $history -Force
    return $unique.Count
}

# ============ IP 信誉(可选检查项) ============
#
# 为什么需要这一项:出口 IP 对了不等于 IP 信誉好。「出口IP」只比对这个 IP 与目标国家
#   是否一致;同一个国家里的地址,风险天差地别 —— 住宅家宽、机房地址、VPN 出口、
#   住宅代理池在风控眼里是四种东西。只要把脏地址设成期望值,现有检查照样全绿。
#   真实事故:出口在某些代理池地址上,账号在几天内被烧,而当时体检表一片绿。
#
# 为什么做成「可插拔 + 可关闭」:
#   信誉数据只有第三方有,没有哪个免费、免密钥、HTTPS、又能稳定分辨「住宅代理池」
#   的接口是可靠的。实测四个免密接口:有的只返回地理信息不返回风险标记
#   (缺字段 ≠ 「没有风险」,不能当干净用),有的对同一地址给出不同结论。
#   所以这里不内置任何一家的判定,而是:
#     · 用户在 checks.json 里配一个信誉接口(URL + 可选密钥),用谁由用户决定;
#     · 没配 -> 这四项显示「未配置」,不猜、不假装通过;
#     · 探测失败 -> 提示失败,不判脏 —— 探测端点改版不该把所有人的检查判红。
#   阈值由用户给,不在代码里写死任何一家的分数口径。
#
# 缓存:按出口 IP 记账,默认 7 天。体检与启动闸共用同一份缓存,
#   不会把同一个地址反复问出去;判定永远用缓存里的字段现算,
#   所以调阈值立即生效,不必清缓存。

function Get-IpReputationConfig {
    # 信誉接口的配置来自 checks.json。未配置就是没配置 —— 返回空串而不是默认值,
    # 让「未配置」和「配置了但不可用」在界面上是两件事。
    if ($null -eq $script:CheckConfig) { return $null }
    $cfg = $script:CheckConfig.ipReputation
    if ($null -eq $cfg) { return $null }
    $url = [string]$cfg.url
    if ([string]::IsNullOrWhiteSpace($url)) { return $null }
    if ($url -notmatch '^https://') { return $null }
    return $cfg
}

function Get-IpReputationCache {
    return (Join-Path $BASE 'ip-reputation.json')
}

function Read-IpReputationCache {
    $path = Get-IpReputationCache
    if (-not (Test-Path -LiteralPath $path)) { return @{} }
    try {
        $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        if ($raw.Length -gt 262144) { return @{} }
        # ConvertFrom-Json 的产物是 PSCustomObject,没有 ContainsKey ——
        # 统一转成 hashtable 再用,否则后面按字段取值会静默拿到空。
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        $h = @{}
        foreach ($p in $obj.PSObject.Properties) {
            # 记录本身也要归一。缓存里存的是「键 -> 记录对象」,
            # 记录从 JSON 读回来是 PSCustomObject,而判定代码按 hashtable 的
            # ContainsKey 取字段 —— 不归一的话,第二次检查(命中缓存、没发新请求)
            # 会在 ContainsKey 上直接炸掉。只归一外层不够。
            $rec = $p.Value
            if ($null -eq $rec) { $h[$p.Name] = $null; continue }
            $r = @{}
            foreach ($rp in $rec.PSObject.Properties) { $r[$rp.Name] = $rp.Value }
            $h[$p.Name] = $r
        }
        return $h
    } catch { return @{} }
}

function Write-IpReputationCache($Cache) {
    $path = Get-IpReputationCache
    try {
        $json = $Cache | ConvertTo-Json -Depth 4 -Compress
        if ($json.Length -gt 262144) { return }
        $tmp = "$path.tmp"
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $path -Force -ErrorAction Stop
    } catch {}
}

# 把各家接口的返回归一成同一组语义:
#   score      0-100 的风险分(各家口径不同,阈值由用户给)
#   level      风险等级原文
#   proxy      公开代理/住宅代理池
#   vpn        VPN / 匿名出口
#   tor        Tor 出口节点
#   hosting    机房/数据中心地址
#   blacklist  DNSBL 命中数
# 归一化只取「明确为真」的标记:字段缺失一律当「未知」而不是「无风险」。
function ConvertFrom-IpReputationPayload($Payload) {
    $out = @{}
    if ($null -eq $Payload) { return $out }
    $props = $Payload.PSObject.Properties
    function Field([string[]]$Names, [string]$Kind = 'bool') {
        # 两轮取名:先精确同名,再通配。顺序不能反 ——
        # 'proxy' 也会匹配到 'residential_proxy'、'is_proxy',
        # 先做通配会把「只有住宅代理标记」的返回误读成普通代理命中。
        foreach ($exact in @($true, $false)) {
            foreach ($n in $Names) {
                foreach ($p in $props) {
                    $hit = if ($exact) { $p.Name -eq $n } else { $p.Name -like "*$n" }
                    if (-not $hit) { continue }
                    $v = $p.Value
                    if ($null -eq $v) { continue }
                    if ($Kind -eq 'text') {
                        if ($v -is [string]) {
                            $t = ($v -replace '[\r\n\x00-\x1f\x7f]', ' ').Trim()
                            if ($t.Length -gt 40) { $t = $t.Substring(0, 40) }
                            if ($t) { return $t }
                        }
                        continue
                    }
                    if ($Kind -eq 'number') {
                        if (Test-IpReputationNumber $v) { return [double]$v }
                        if ($v -is [string]) {
                            $parsed = 0.0
                            if ([double]::TryParse($v.Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
                                return $parsed
                            }
                        }
                        continue
                    }
                    if ($v -is [bool]) { return [bool]$v }
                    if ($v -is [string]) {
                        $s = $v.Trim().ToLowerInvariant()
                        if ($s -eq 'true' -or $s -eq 'yes' -or $s -eq '1') { return $true }
                        if ($s -eq 'false' -or $s -eq 'no' -or $s -eq '0') { return $false }
                        continue
                    }
                }
            }
        }
        return $null
    }
    $score = Field @('fraud_score','fraudscore','risk_score','riskscore','score','threat_score','threatscore') 'number'
    if ($null -ne $score) { $out['score'] = [double]$score }
    $level = Field @('risk_level','risklevel','level','verdict','ai_verdict') 'text'
    if ($null -ne $level) { $out['level'] = [string]$level }
    $proxy = Field @('is_proxy','proxy','is_residential_proxy','residential_proxy','residential_proxy_access') 'bool'
    if ($null -ne $proxy) { $out['proxy'] = [bool]$proxy }
    $vpn = Field @('is_vpn','vpn','is_anonymous_vpn','anonymous_vpn','privacy') 'bool'
    if ($null -ne $vpn) { $out['vpn'] = [bool]$vpn }
    $tor = Field @('is_tor','tor','is_tor_exit','tor_exit') 'bool'
    if ($null -ne $tor) { $out['tor'] = [bool]$tor }
    $hosting = Field @('is_datacenter','datacenter','is_hosting','hosting','is_cloud','cloud','is_server','server') 'bool'
    if ($null -ne $hosting) { $out['hosting'] = [bool]$hosting }
    $bl = Field @('blacklist','blacklists','blacklist_count','dnsbl','abuse_score','abuse_confidence_score') 'number'
    if ($null -ne $bl) { $out['blacklist'] = [double]$bl }
    return $out
}

function Invoke-IpReputationLookup([string]$Ip, $Cfg) {
    # 用统一的探测助手(和上游其它探测同一个执行器):固定 UA、固定超时、重试语义一致。
    # 地址作为查询参数传给用户自己配的接口。密钥只出现在请求头里,不进 URL,
    # 也不写进日志与缓存 —— URL 会进日志与进程命令行。
    $url = [string]$Cfg.url
    $sep = if ($url.Contains('?')) { '&' } else { '?' }
    $full = $url + $sep + 'ip=' + [Uri]::EscapeDataString($Ip)
    $headers = @()
    if (-not [string]::IsNullOrWhiteSpace([string]$Cfg.key)) {
        $headers = @('X-API-Key: ' + [string]$Cfg.key)
    }
    # 一次就够:信誉数据不随秒级抖动变化,重试只会把限流打得更狠。
    $body = Invoke-ProbeText -Url $full -Attempts 1 -TimeoutSec 12 -Headers $headers -Valid {
            param($b)
            return ($b -match '"')
        }
    if ([string]::IsNullOrWhiteSpace($body)) { return $null }
    try { return ($body | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }
}

# 取出口 IP 的信誉情报。返回 $null 表示「拿不到」——调用方据此提示失败,
# 而不是把它当成干净。缓存按 IP 记账,TTL 默认 7 天。
function Get-IpReputation([string]$Ip, $Cfg) {
    if (-not $Ip) { return $null }
    # 缓存键带上接口地址:同一个 IP 在不同数据源下结论可以完全不同
    # (有的源只认机房,有的源能认出住宅代理池)。只按 IP 记账的话,
    # 用户换了接口就会读到上一个接口留下的旧记录,看起来像"新接口也这么判"。
    $key = ([string]$Cfg.url) + '|' + $Ip
    $cache = Read-IpReputationCache
    $entry = $null
    if ($cache.ContainsKey($key)) { $entry = $cache[$key] }
    if ($entry -and $entry.at) {
        try {
            $age = ([DateTime]::Now - [DateTime]$entry.at).TotalDays
            $ttl = 7
            if ($Cfg -and $Cfg.cacheDays) { $ttl = [int]$Cfg.cacheDays }
            if ($age -lt $ttl) { return $entry }
        } catch {}
    }
    $payload = Invoke-IpReputationLookup $Ip $Cfg
    if ($null -eq $payload) {
        # 拿不到就退回缓存里的旧值(有就还能用),没有就明确返回「拿不到」。
        if ($entry) { return $entry }
        return $null
    }
    $fields = ConvertFrom-IpReputationPayload $payload
    $record = @{ at = ([DateTime]::Now).ToString('o') }
    foreach ($k in $fields.Keys) { $record[$k] = $fields[$k] }
    $cache[$key] = $record
    Write-IpReputationCache $cache
    return $record
}

function Invoke-CheckDetail {
    try { $script:CheckConfig = Get-CheckConfig } catch { '检查配置无效，请恢复默认设置'; return }
    $pname = Get-ProxyName
    if (Test-ProxyAlive) {
        if ($PROXY_MODE -eq 'other') { "代理内核=ok:$pname(仅校验TUN)" }
        else { "代理内核=ok:$pname 运行中" }
    } else { "代理内核=fail:$pname 未运行" }

    $tun = Get-TunStatus
    if ($tun.up) {
        if ($tun.detail -eq '198.18 假IP段') { "TUN网卡=ok" }
        else { "TUN网卡=ok:$($tun.detail)" }
    } else { "TUN网卡=fail:不在线" }

    $e = Get-Egress
    if ($e.skipped) { "出口IP=fail:代理路径失效,已跳过探测(避免真实 IP 出网)" }
    elseif ($BOUND_IP) {
        # 账号绑定 IP 硬闸:必须同时满足目标国家一致性与绑定 IP 精确相等,
        # 防止手动绑定错误地区 IP 或换区未更新绑定时绕过国家红线,也拦截同国家换线漂移。
        if ($e.loc -ne $COUNTRY_TARGET) { "出口IP=fail:$($e.ip)/$($e.loc)(期望$COUNTRY_TARGET;账号绑定IP $BOUND_IP)" }
        elseif ($e.ip -eq $BOUND_IP) { "出口IP=ok:$($e.ip)(绑定)" }
        else { "出口IP=fail:$($e.ip)(账号绑定IP $BOUND_IP,出口已漂移)" }
    }
    elseif ($e.loc -eq $COUNTRY_TARGET) { "出口IP=ok:$($e.ip)" }
    else { "出口IP=fail:$($e.ip)/$($e.loc)(期望$COUNTRY_TARGET)" }

    if (Test-CheckDisabled 'IP一致') {
        Format-OptionalResult 'IP一致' 'ok'
    } else {
        $lastipFile = "$BASE\lastip.txt"
        $lastip = if (Test-Path $lastipFile) { (Get-Content $lastipFile -Raw).Trim() } else { '' }
        $ipCount = Add-IpHistory $e.ip
        $historyWarn = if ($ipCount -ge 3) { "；48h内出口IP变化$ipCount 次，建议固定节点" } else { '' }
        $ipState = if ($ipCount -ge 3) { 'warn' } else { 'ok' }
        if (-not $e.ip) { Format-OptionalResult 'IP一致' 'fail' '未获取到出口IP' }
        elseif (-not $lastip) { Format-OptionalResult 'IP一致' $ipState "首次记录$historyWarn" }
        elseif ($e.ip -eq $lastip) { Format-OptionalResult 'IP一致' $ipState $historyWarn.TrimStart('；') }
        else { Format-OptionalResult 'IP一致' 'warn' "$lastip → $($e.ip)$historyWarn" }
        if ($e.ip) { $e.ip | Out-File -Encoding ascii -NoNewline $lastipFile }
    }

    $tz = (Get-TimeZone).Id
    if ($tz -eq $TZ_TARGET) { "时区=ok" } else { "时区=fail:$tz" }

    $cult = [System.Globalization.CultureInfo]::CurrentCulture.Name
    if ($cult -eq $LOCALE_TARGET) { "地区=ok:$cult" } else { "地区=fail:$cult(期望$LOCALE_TARGET)" }

    $v6off = [bool](Get-NetAdapterBinding -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq $true })
    if (-not $v6off) { "IPv6=ok:已关闭" } else { "IPv6=fail:未关闭" }

    if (Test-CheckDisabled 'DNS') {
        Format-OptionalResult 'DNS' 'ok'
    } else {
        $dns = (Resolve-DnsName claude.ai -Type A -ErrorAction SilentlyContinue | Select-Object -First 1).IPAddress
        if ($dns -like '198.18.*') { Format-OptionalResult 'DNS' 'ok' '走隧道' } else { Format-OptionalResult 'DNS' 'fail' "未走隧道($dns)" }
    }

    if (Test-CheckDisabled 'WebRTC') {
        Format-OptionalResult 'WebRTC' 'ok'
    } else {
        $w = Test-WebRTC $e.ip
        Format-OptionalResult 'WebRTC' ([string]$w.code) ([string]$w.detail)
    }

    Get-BodyguardStatus

    Get-RulesStatus

    # Claude 的语言设置独立于 Windows 显示语言，使用当前数据目录中的配置。
    if (Test-CheckDisabled '客户端语言') {
        Format-OptionalResult '客户端语言' 'ok'
    } else {
        $clientLang = ''
        $clientConfig = Join-Path $DATA 'config.json'
        # MSIX 版可能在旧目录仅保留 MCP 配置，而实际设置已迁移到 Claude-Data。
        if (-not (Test-Path -LiteralPath $clientConfig)) {
            $msix = Find-ClaudeMsixDataPath
            if ($msix) { $clientConfig = Join-Path $msix 'config.json' }
        }
        try {
            $locale = (Get-Content -LiteralPath $clientConfig -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop).locale
            if ($locale -is [string] -and $locale -match '^[a-z]{2,3}(?:-[a-z0-9]{2,8})*\z') { $clientLang = $locale }
        } catch {}
        $wantLang = ([string]$LOCALE_TARGET -split '-')[0].ToLowerInvariant()
        if (-not $clientLang) {
            Format-OptionalResult '客户端语言' 'warn' '未能读取 Claude 的语言设置'
        } elseif ((($clientLang -split '-')[0].ToLowerInvariant()) -eq $wantLang) {
            Format-OptionalResult '客户端语言' 'ok' "Claude=$clientLang"
        } else {
            Format-OptionalResult '客户端语言' 'warn' "Claude=$clientLang,期望 $wantLang 前缀"
        }
    }

    if (Test-CheckDisabled 'ASN属性') {
        Format-OptionalResult 'ASN属性' 'ok'
    } else {
        $org = ''
        $asnType = ''
        if ($e.ip -and (Test-ProxyPathAlive)) {
            # ASN 查询要把出口 IP 交给第三方,路径一旦失效就会用真实 IP 的源地址发出去,
            # 所以这里要再确认一次路径存活,而不是只看上一轮的 $e.ip。
            try {
                $ipInfoResponse = Invoke-ProbeText -Url "https://ipinfo.io/$([Uri]::EscapeDataString([string]$e.ip))/json" -TimeoutSec 6
                $ipInfo = $ipInfoResponse | ConvertFrom-Json -ErrorAction Stop
                if ([string]$ipInfo.ip -eq [string]$e.ip) { $org = [string]$ipInfo.org }
            } catch {}
        }
        if ($org -match '^AS(\d+)\s') {
            $asn = $Matches[1]
            try {
                $networkResponse = Invoke-ProbeText -Url "https://www.peeringdb.com/api/net?asn=$asn&fields=asn,info_type" -TimeoutSec 6
                $network = ($networkResponse | ConvertFrom-Json -ErrorAction Stop).data |
                    Where-Object { [string]$_.asn -eq $asn } | Select-Object -First 1
                $asnType = [string]$network.info_type
            } catch {}
        }
        if (-not $org) { Format-OptionalResult 'ASN属性' 'warn' '未获取' }
        elseif ($asnType -eq 'Cable/DSL/ISP') { Format-OptionalResult 'ASN属性' 'ok' "ISP($org);具体 IP 的住宅属性未验证" }
        elseif ($asnType) { Format-OptionalResult 'ASN属性' 'warn' "$asnType($org);不代表具体 IP 用途" }
        else { Format-OptionalResult 'ASN属性' 'warn' "网络类型未确认($org)" }
    }

    if (Test-CheckDisabled '生态可达性') {
        Format-OptionalResult '生态可达性' 'ok'
    } elseif (-not (Test-ProxyPathAlive)) {
        # 路径可能已失效时不再发探测请求:探测会脱离隧道、用真实 IP 敲门。
        Format-OptionalResult '生态可达性' 'fail' '代理路径失效,已跳过探测(避免真实 IP 出网)'
    } else {
        $r1 = Invoke-ProbeCode -Url 'https://claude.ai/'
        $r2 = Invoke-ProbeCode -Url 'https://api.anthropic.com/v1/models'
        if ($r1 -ne '000' -and $r2 -ne '000') { Format-OptionalResult '生态可达性' 'ok' "claude.ai:$r1 api:$r2" } else { Format-OptionalResult '生态可达性' 'fail' "claude.ai:$r1 api:$r2" }
    }
    # IP 信誉四联检:出口 IP 的公开信誉情报,按公开信誉页面的常用维度拆开显示 ——
    # 风险分 / 代理标记 / 机房属性 / 黑名单。各家维度口径不同,这里按语义归一。
    #   出口 IP 对了不等于 IP 信誉好 —— 「出口IP」只比对这个 IP 与目标国家是否一致,
    #   同一个国家里住宅家宽、机房地址、VPN 出口、住宅代理池在风控眼里是四种东西。
    #   真实事故:账号在代理池地址上被烧,而当时体检表一片绿。
    #
    # 数据源由用户在 checks.json 的 ipReputation 里指定(URL + 可选密钥):
    #   没配 -> 显示「未配置」,不猜、不假装通过;
    #   探测失败 -> 显示失败原因,不判脏 —— 探测端点改版不该把所有人的检查判红;
    #   数据源没提供某一项 -> 该项显示「数据源未提供」,不当成「没有风险」。
    #   缺字段 ≠ 「否」,这是这类接口最容易骗人的地方。
    $ipRepCfg = Get-IpReputationConfig
    if ((Test-CheckDisabled 'IP纯净度') -and (Test-CheckDisabled 'IP代理标记') -and (Test-CheckDisabled 'IP机房属性') -and (Test-CheckDisabled 'IP黑名单')) {
        # 四项全部禁用时绝不向第三方发送出口 IP，也不写缓存。
        Format-OptionalResult 'IP纯净度' 'ok'
        Format-OptionalResult 'IP代理标记' 'ok'
        Format-OptionalResult 'IP机房属性' 'ok'
        Format-OptionalResult 'IP黑名单' 'ok'
    } elseif ($null -eq $ipRepCfg) {
        Format-OptionalResult 'IP纯净度' 'warn' '未配置信誉数据源'
        Format-OptionalResult 'IP代理标记' 'warn' '未配置信誉数据源'
        Format-OptionalResult 'IP机房属性' 'warn' '未配置信誉数据源'
        Format-OptionalResult 'IP黑名单' 'warn' '未配置信誉数据源'
    } elseif (-not (Test-ProxyPathAlive)) {
        # 路径可能失效时不发探测:这个请求会把出口 IP 交给第三方,
        # 在可能泄漏的路径上敲门等于再暴露一次真实 IP。
        Format-OptionalResult 'IP纯净度' 'warn' '代理路径失效,已跳过信誉探测'
        Format-OptionalResult 'IP代理标记' 'warn' '代理路径失效,已跳过信誉探测'
        Format-OptionalResult 'IP机房属性' 'warn' '代理路径失效,已跳过信誉探测'
        Format-OptionalResult 'IP黑名单' 'warn' '代理路径失效,已跳过信誉探测'
    } else {
        $rep = Get-IpReputation ([string]$e.ip) $ipRepCfg
        if ($null -eq $rep) {
            Format-OptionalResult 'IP纯净度' 'warn' '信誉数据源探测失败或未返回可用数据'
            Format-OptionalResult 'IP代理标记' 'warn' '信誉数据源探测失败或未返回可用数据'
            Format-OptionalResult 'IP机房属性' 'warn' '信誉数据源探测失败或未返回可用数据'
            Format-OptionalResult 'IP黑名单' 'warn' '信誉数据源探测失败或未返回可用数据'
        } else {
            $threshold = [double]$ipRepCfg.threshold
            # 纯净度:分数口径由用户的阈值定义。阈值没配(0)时只报分数不判风险。
            if ($rep.ContainsKey('score')) {
                $score = [double]$rep['score']
                $level = if ($rep.ContainsKey('level')) { [string]$rep['level'] } else { '' }
                if ($threshold -gt 0 -and $score -ge $threshold) {
                    Format-OptionalResult 'IP纯净度' 'fail' "风险分 $score$(if ($level) { " · $level" })"
                } else {
                    Format-OptionalResult 'IP纯净度' 'ok' "风险分 $score$(if ($level) { " · $level" })"
                }
            } else {
                Format-OptionalResult 'IP纯净度' 'warn' '数据源未提供风险分'
            }
            # 代理标记:公开代理 / 住宅代理池 / VPN / Tor,任一为真即判失败。
            $flags = @()
            $proxyHit = $false
            foreach ($pair in @(@('proxy','公开代理'), @('vpn','VPN'), @('tor','Tor'))) {
                if ($rep.ContainsKey($pair[0])) {
                    if ([bool]$rep[$pair[0]]) { $flags += $pair[1]; $proxyHit = $true }
                    else { $flags += ("$($pair[1]) 否") }
                } else {
                    $flags += ("$($pair[1]) 未知")
                }
            }
            if ($proxyHit) { Format-OptionalResult 'IP代理标记' 'fail' ($flags -join ' · ') }
            elseif ($flags -match '未知') { Format-OptionalResult 'IP代理标记' 'warn' ($flags -join ' · ') }
            else { Format-OptionalResult 'IP代理标记' 'ok' ($flags -join ' · ') }
            # 机房属性:机房地址不等于脏 —— 机房 IP 该提示,但不该按脏处理。
            if ($rep.ContainsKey('hosting')) {
                if ([bool]$rep['hosting']) { Format-OptionalResult 'IP机房属性' 'warn' '机房/数据中心地址' }
                else { Format-OptionalResult 'IP机房属性' 'ok' '非机房地址' }
            } else {
                Format-OptionalResult 'IP机房属性' 'warn' '数据源未提供机房属性'
            }
            # 黑名单:命中即失败。
            if ($rep.ContainsKey('blacklist')) {
                $bl = [double]$rep['blacklist']
                if ($bl -ge 1) { Format-OptionalResult 'IP黑名单' 'fail' "命中 $bl 项" }
                else { Format-OptionalResult 'IP黑名单' 'ok' "未命中($bl)" }
            } else {
                Format-OptionalResult 'IP黑名单' 'warn' '数据源未提供黑名单信息'
            }
        }
    }
}

function Invoke-Check {
    $results = @(Invoke-CheckDetail)
    $states = @{}
    $invalid = $false
    foreach ($line in $results) {
        if ($line -notmatch '^([^=]+)=(ok|warn|fail|skip)(?::.*)?$') { continue }
        $name = $Matches[1]; $state = $Matches[2]
        if ($states.ContainsKey($name)) { $invalid = $true; continue }
        $states[$name] = $state
    }
    $failed = @($states.Keys | Where-Object { $states[$_] -eq 'fail' })
    # 期望的检查项数量。项数变了这里必须跟着改 —— 少一项说明检查没跑完,
    # 多一项说明有重复输出,两种都不该判通过。界面上的项数文案要同步。
    $expected = (Get-CheckItemNames).Count
    if ($invalid -or $states.Count -ne $expected -or $failed.Count -gt 0) {
        $script:exitCode = 1
        $detail = if ($failed.Count) { $failed -join '、' } else { '检查输出不完整或重复' }
        "FAIL:$detail"
        return
    }
    'OK:环境检查通过'
}

function Invoke-Fix {
    "FIX:开始一键修复"

    # A. 拉起代理客户端并等待内核+TUN(仅 Clash Verge 可自动拉起)
    if ($PROXY_MODE -eq 'clash-verge') {
        if (-not (Test-ProxyAlive)) {
            "FIX:正在启动 Clash Verge..."
            $cv = Find-ClashVerge
            if ($cv) { Start-Process $cv } else { "FIX:未找到 Clash Verge 可执行文件,请手动启动" }
        }
        $ok = $false
        for ($i = 0; $i -lt 40; $i++) { if ((Test-ProxyAlive) -and (Test-TunUp)) { $ok = $true; break }; Start-Sleep 1 }
        if ($ok) { "FIX:代理内核+TUN ✓" } else { "FIX:代理内核/TUN ✗(请打开 Clash Verge 检查节点/线路及 TUN 开关)" }
    } else {
        $pname = Get-ProxyName
        if ((Test-ProxyAlive) -and (Test-TunUp)) { "FIX:代理客户端($pname)+TUN ✓" }
        elseif (-not (Test-ProxyAlive)) { "FIX:代理客户端($pname)未运行,请手动启动并开启 TUN 模式" }
        else { "FIX:TUN 未在线($pname),请检查客户端 TUN 开关" }
    }

    # B. 时区/IPv6/DNS/保镖(需管理员:通过 UAC 弹一次)
    $adminScript = @()
    if ((Get-TimeZone).Id -ne $TZ_TARGET) { $adminScript += "Set-TimeZone -Id '$TZ_TARGET'" }
    if (Get-NetAdapterBinding -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue | Where-Object { $_.Enabled }) { $adminScript += "Get-NetAdapterBinding -ComponentID ms_tcpip6 | Disable-NetAdapterBinding -Confirm:`$false" }
    $adminScript += "Clear-DnsClientCache"
    $bgTask = Get-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction SilentlyContinue
    $bgNeedRegister = ($null -eq $bgTask) -or ([string]$bgTask.State -eq 'Disabled') -or (-not (Test-BodyguardTaskHardened $bgTask))
    $bgAlive = Test-BodyguardAlive $bgTask
    if (-not $bgNeedRegister -and -not $bgAlive) {
        try {
            Start-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction Stop
            Start-Sleep -Milliseconds 300
            $bgTask = Get-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction SilentlyContinue
            $bgAlive = Test-BodyguardAlive $bgTask
        } catch {}
    }
    if ($bgNeedRegister) {
        $bgEsc = $BASE.Replace("'", "''")
        $adminScript += "`$bgPath = '$bgEsc\claude-bodyguard.ps1'; `$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"' + `$bgPath + '`"'); `$t = New-ScheduledTaskTrigger -AtLogOn; `$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew; Register-ScheduledTask -TaskName 'ClaudeBodyguard' -Action `$a -Trigger `$t -Settings `$s -Force | Out-Null; Stop-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction SilentlyContinue; Start-ScheduledTask -TaskName 'ClaudeBodyguard'"
    } elseif (-not $bgAlive) {
        $adminScript += "Start-ScheduledTask -TaskName 'ClaudeBodyguard'"
    }
    if ($adminScript.Count -gt 0) {
        "FIX:修复时区/IPv6/DNS/保镖(需要管理员授权)..."
        $tmp = "$env:TEMP\claude-fix-$([guid]::NewGuid().Guid).ps1"
        ($adminScript -join "`n") | Out-File -Encoding utf8 $tmp
        try { Start-Process powershell -Verb RunAs -Wait -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$tmp`"" } catch { "FIX:管理员授权被取消" }
        Remove-Item $tmp -ErrorAction SilentlyContinue
        "FIX:时区/IPv6/DNS/保镖 ✓"
    } else {
        "FIX:时区/IPv6/保镖 无需修复 ✓"
    }

    # B2. 置顶规则:先识别 Clash 模式,绝不盲目写 Merge.yaml
    if ($PROXY_MODE -ne 'clash-verge') {
        "FIX:请在 $(Get-ProxyName) 中自行添加 Claude 域名置顶/直连规则"
    } else {
        $clashMode = Get-ClashMode
        if ($clashMode -eq 'unknown') {
            "FIX:无法确认 Clash 模式，已跳过规则修改"
        } elseif ($clashMode -eq 'global' -or $clashMode -eq 'direct') {
            $modeLabel = if ($clashMode -eq 'global') { '全局模式' } else { '直连模式' }
            "FIX:Clash 模式=$clashMode"
            $legacy = Remove-LegacyMergeRules
            if ($legacy.message -and -not $legacy.changed) {
                "FIX:Merge.yaml 清理提示: $($legacy.message)"
            }
            if ($legacy.changed) {
                "FIX:发现历史遗留 Merge 规则,已清理并备份: $($legacy.backup)"
                if (Restart-ClashVerge) {
                    "FIX:已重启 Clash Verge 以重新加载配置"
                    if ($clashMode -eq 'global') {
                        $tunOk = Wait-Tun 40
                        if ((Test-ProxyAlive) -and $tunOk) { "FIX:代理/TUN 已恢复 ✓" } else { "FIX:代理/TUN 未完全恢复,请手动检查 Clash 和 TUN 开关" }
                    }
                } else {
                    "FIX:未找到 Clash Verge 可执行文件,请手动重启以完成清理"
                }
                "FIX:$modeLabel,规则不适用,未写入任何规则,已清理历史遗留配置 ✓"
            } else {
                "FIX:$modeLabel,规则不适用,未改动任何配置 ✓"
            }
        } else {
            "FIX:Clash 模式=rule"
            $legacy = Remove-LegacyMergeRules
            if ($legacy.message -and -not $legacy.changed) {
                "FIX:Merge.yaml 清理提示: $($legacy.message)"
            }
            if ($legacy.changed) {
                "FIX:已清理历史遗留 Merge 规则并备份: $($legacy.backup)"
            }

            $write = Write-ClashScriptRules
            if (-not $write.ok) {
                "FIX:置顶规则 FAIL: $($write.message)"
                if ($legacy.changed) {
                    if (Restart-ClashVerge) {
                        Wait-Tun 20 | Out-Null
                        "FIX:已重启 Clash Verge 应用 Merge 清理"
                    } else {
                        "FIX:请手动重启 Clash Verge 应用 Merge 清理"
                    }
                }
            } else {
                $current = Get-ClashRules
                $alreadyOk = $current.available -and (Test-PinnedRules $current.rules)
                if (-not $write.changed -and -not $legacy.changed -and $alreadyOk) {
                    "FIX:置顶规则已是当前版本,内核已加载 ✓"
                } else {
                    if ($write.changed) {
                        "FIX:已写入 Script.js 规则并备份: $($write.backup)"
                    }
                    if (Restart-ClashVerge) {
                        $rulesInfo = Wait-ClashRules 40
                        if (-not $rulesInfo.available) {
                            "FIX:规则已写入但无法验证内核加载($(Get-ClashApiHint $rulesInfo.reason))"
                        } elseif (Test-PinnedRules $rulesInfo.rules) {
                            "FIX:置顶规则 ✓"
                            Wait-Tun 20 | Out-Null
                        } else {
                            "FIX:置顶规则验证失败,正在回滚 Script.js..."
                            Restore-ClashScriptChange $write
                            Restart-ClashVerge | Out-Null
                            Wait-Tun 20 | Out-Null
                            "FIX:置顶规则 FAIL: 验证失败,已回滚 Script.js,请确认 Clash Verge 已启用全局扩展脚本"
                        }
                    } else {
                        "FIX:规则已写入但未找到 Clash Verge 可执行文件,请手动重启后验证"
                    }
                }
            }
        }
    }

    # C. 出口IP最终验证
    Start-Sleep 2
    $e = Get-Egress
    if ($e.skipped) { "FIX:出口IP ✗ 代理路径失效,已跳过探测 — 请先恢复代理/TUN 再复验" }
    elseif ($BOUND_IP) {
        if ($e.loc -ne $COUNTRY_TARGET) { "FIX:出口IP ✗ ($($e.ip)/$($e.loc),期望$COUNTRY_TARGET;绑定 $BOUND_IP) — 出口国家与目标不符" }
        elseif ($e.ip -eq $BOUND_IP) { "FIX:出口IP ✓ ($($e.ip) 与账号绑定一致)" }
        else { "FIX:出口IP ✗ ($($e.ip) ≠ 绑定 $BOUND_IP) — 请切回账号绑定的出口线路,或运行 set-bound-ip 重新绑定" }
    }
    elseif ($e.loc -eq $COUNTRY_TARGET) { "FIX:出口IP ✓ ($($e.ip))" }
    else { "FIX:出口IP ✗ ($($e.ip)/$($e.loc),期望$COUNTRY_TARGET) — 请换节点/线路" }
    "FIX:修复流程结束"
}

function Format-AccountSize([double]$Bytes) {
    if ($Bytes -ge 1TB) { return '{0:0.#}T' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:0.#}G' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:0.#}M' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:0.#}K' -f ($Bytes / 1KB) }
    return '{0}B' -f [int]$Bytes
}

function Invoke-Status {
    $cur = if (Test-Path "$BASE\current.txt") { (Get-Content "$BASE\current.txt" -Raw).Trim() } else { 'none' }
    if ($cur -notmatch '^[A-D]$') { $cur = 'none' }
    $flags = @(); $archived = @(); $extras = @()
    foreach ($slot in @('A','B','C','D')) {
        $dir = Join-Path $BASE "accounts\$slot"
        $exists = Test-Path -LiteralPath $dir -PathType Container
        $flags += "has$slot=$(if ($exists) { 1 } else { 0 })"
        if (-not $exists) { continue }
        $archived += $slot
        $measure = Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum
        $size = Format-AccountSize ([double]($measure.Sum))
        $stamp = (Get-Item -LiteralPath $dir).LastWriteTime.ToString('yyyy-MM-dd')
        $extras += "acc$slot=$size@$stamp"
    }
    $accountList = if ($archived.Count) { $archived -join ',' } else { 'none' }
    $suffix = if ($extras.Count) { ' ' + ($extras -join ' ') } else { '' }
    "current=$cur $($flags -join ' ') accounts=$accountList$suffix"
}

$script:SwitchError = ''

function Set-SwitchError([string]$message) {
    $script:SwitchError = $message
    return $false
}

# robocopy 退出码 0-7 都算成功(1=有文件复制,2=有额外文件,3=两者兼有,4-7 为可恢复异常),8 及以上才是失败
function Invoke-Robocopy([string]$Source, [string]$Dest, [string]$Mode, [switch]$ExcludeJunctions) {
    if (-not (Get-Command robocopy -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ ok = $false; code = -1 }
    }
    if (-not (Test-Path -LiteralPath $Source)) {
        return [pscustomobject]@{ ok = $false; code = 16 }
    }
    $rcArgs = @($Source, $Dest, $Mode, '/NFL', '/NDL', '/NJH', '/NJS', '/R:2', '/W:2')
    if ($ExcludeJunctions) { $rcArgs += '/XJ' }
    $null = & robocopy @rcArgs 2>&1
    return [pscustomobject]@{ ok = ($LASTEXITCODE -lt 8); code = $LASTEXITCODE }
}

# 正常关闭优先:先请求主窗口关闭让 Electron 落盘,10 秒不退再强制结束;强杀期间立刻拷贝数据目录会产生半写文件
function Stop-ClaudeApp {
    $p = Get-Process -Name 'Claude' -ErrorAction SilentlyContinue
    if (-not $p) { return $true }
    foreach ($proc in $p) {
        try { $null = $proc.CloseMainWindow() } catch {}
    }
    for ($i = 0; $i -lt 10; $i++) {
        if (-not (Get-Process -Name 'Claude' -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep 1
    }
    Get-Process -Name 'Claude' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 15; $i++) {
        if (-not (Get-Process -Name 'Claude' -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep 1
    }
    return $false
}

function Get-SwitchStagePath {
    $baseRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($BASE)).TrimEnd('\')
    $dataRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($DATA)).TrimEnd('\')
    if ($baseRoot -ieq $dataRoot) { return "$BASE\staging\Claude.new" }
    return "$DATA.new"
}

function Get-SwitchPreviousPath {
    $baseRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($BASE)).TrimEnd('\')
    $dataRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($DATA)).TrimEnd('\')
    if ($baseRoot -ieq $dataRoot) { return "$BASE\staging\Claude.old" }
    return "$DATA.old"
}

function Write-AtomicCurrent([string]$Target) {
    $tmp = Join-Path $BASE ('.current-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($tmp, $Target, [Text.Encoding]::ASCII)
        Move-Item -LiteralPath $tmp -Destination "$BASE\current.txt" -Force -ErrorAction Stop
        return $true
    } catch {
        return (Set-SwitchError "账号指针写入失败:$($_.Exception.Message)")
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Register-OwnedSwitchCleanup([string]$Path, [string]$Target) {
    $marker = "$BASE\staging\cleanup.json"
    try {
        $value = [ordered]@{ version = 1; path = $Path; target = $Target }
        [IO.File]::WriteAllText($marker, ($value | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
    } catch {
        Log "WARN:旧目录清理归属标记写入失败:$($_.Exception.Message)"
    }
}

function Resolve-OwnedSwitchCleanup([string]$Path) {
    $marker = "$BASE\staging\cleanup.json"
    if (-not (Test-Path -LiteralPath $Path) -and -not (Test-Path -LiteralPath $marker)) { return $true }
    $current = if (Test-Path "$BASE\current.txt") { (Get-Content "$BASE\current.txt" -Raw).Trim() } else { '' }
    $valid = $false
    if (Test-Path -LiteralPath $marker -PathType Leaf) {
        try {
            $record = (Get-Content -LiteralPath $marker -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
            $valid = [int]$record.version -eq 1 -and [string]$record.path -eq $Path -and [string]$record.target -eq $current
        } catch { $valid = $false }
    }
    if ($valid) {
        if (-not (Test-Path -LiteralPath $Path)) {
            Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
            return $true
        }
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            Remove-Item -LiteralPath $marker -Force -ErrorAction Stop
            return $true
        } catch {
            return (Set-SwitchError "已确认归属的旧目录仍无法清理:$Path；请关闭占用程序后重试")
        }
    }
    if (Test-Path -LiteralPath $Path) {
        return (Set-SwitchError "存在待恢复数据，拒绝覆盖:$Path(确认数据归属后手动恢复或清理)")
    }
    return $true
}

# 数据目录换位:新目录先备好,再提交数据和账号指针;失败回滚，任何时候都不先删当前数据
function Switch-DataDir([string]$Stage, [string]$Target) {
    $old = Get-SwitchPreviousPath
    if (-not (Resolve-OwnedSwitchCleanup $old)) { return $false }
    if (Test-Path -LiteralPath $old) {
        return (Set-SwitchError "存在待恢复数据，拒绝覆盖:$old(确认数据归属后手动恢复或清理)")
    }
    if (Test-Path -LiteralPath $DATA) {
        try { Move-Item -LiteralPath $DATA -Destination $old -ErrorAction Stop }
        catch { return (Set-SwitchError "当前数据目录无法移开:$($_.Exception.Message)") }
    }
    try { Move-Item -LiteralPath $Stage -Destination $DATA -ErrorAction Stop }
    catch {
        $commitError = $_.Exception.Message
        if (Test-Path -LiteralPath $old) {
            try { Move-Item -LiteralPath $old -Destination $DATA -ErrorAction Stop }
            catch { return (Set-SwitchError "新数据目录提交失败，当前数据保留在:$old；自动回滚失败:$($_.Exception.Message)") }
        }
        return (Set-SwitchError "新数据目录提交失败，已回滚:$commitError")
    }
    if (-not (Write-AtomicCurrent $Target)) {
        $pointerError = $script:SwitchError
        try {
            if (Test-Path -LiteralPath $DATA) { Move-Item -LiteralPath $DATA -Destination $Stage -ErrorAction Stop }
            if (Test-Path -LiteralPath $old) { Move-Item -LiteralPath $old -Destination $DATA -ErrorAction Stop }
        } catch {
            return (Set-SwitchError "$pointerError；回滚未完成，恢复材料保留在:$Stage 和 $old")
        }
        return (Set-SwitchError "$pointerError；已回滚")
    }
    if (Test-Path -LiteralPath $old) {
        try { Remove-Item -LiteralPath $old -Recurse -Force -ErrorAction Stop }
        catch {
            Register-OwnedSwitchCleanup $old $Target
            "WARN:目标账号已切换，旧目录暂未清理；已记录归属，下次切换会先重试清理"
        }
    }
    return $true
}

# 归档当前数据:复制到 <槽位>.new，复制成功后才改名为正式快照;旧快照暂存 .previous，提交后删除
function Save-Account([string]$name) {
    $stage = "$BASE\accounts\$name.new"
    $currentDir = "$BASE\accounts\$name"
    $previous = "$BASE\accounts\$name.previous"
    foreach ($p in @($stage, $previous)) {
        if (Test-Path -LiteralPath $p) {
            Log "FAIL:账号$name 存在待恢复快照，拒绝覆盖($p)"
            return (Set-SwitchError "账号$name 存在待恢复快照，拒绝覆盖:$p(确认无价值后手动删除再试)")
        }
    }
    $rc = Invoke-Robocopy $DATA $stage '/MIR'
    if (-not $rc.ok) {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        Log "FAIL:账号$name 归档复制失败(robocopy $($rc.code))，当前数据未改动"
        return (Set-SwitchError "账号$name 归档复制失败(robocopy $($rc.code))，当前数据未改动")
    }
    if (Test-Path -LiteralPath $currentDir) {
        try { Move-Item -LiteralPath $currentDir -Destination $previous -ErrorAction Stop }
        catch {
            Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
            Log "FAIL:账号$name 旧快照无法安全转存"
            return (Set-SwitchError "账号$name 旧快照无法安全转存，已停止切换")
        }
    }
    try { Move-Item -LiteralPath $stage -Destination $currentDir -ErrorAction Stop }
    catch {
        if (Test-Path -LiteralPath $previous) { Move-Item -LiteralPath $previous -Destination $currentDir -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        Log "FAIL:账号$name 归档提交失败，已回滚旧快照"
        return (Set-SwitchError "账号$name 归档提交失败，已回滚旧快照")
    }
    if (Test-Path -LiteralPath $previous) { Remove-Item -LiteralPath $previous -Recurse -Force -ErrorAction SilentlyContinue }
    Log "已存档账号$name"
    return $true
}

# 载入快照:先复制到事务暂存区，再整体换位;提交前当前数据始终保留
function Load-Account([string]$name) {
    $source = "$BASE\accounts\$name"
    $stage = Get-SwitchStagePath
    if (-not (Test-Path -LiteralPath $source)) { return (Set-SwitchError "账号$name 没有可用快照") }
    if (Test-Path -LiteralPath $stage) {
        return (Set-SwitchError "存在待恢复数据，拒绝覆盖:$stage(确认数据归属后手动恢复或清理)")
    }
    $rc = Invoke-Robocopy $source $stage '/E'
    if (-not $rc.ok) {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        Log "FAIL:账号$name 存档载入失败(robocopy $($rc.code))"
        return (Set-SwitchError "账号$name 存档载入失败(robocopy $($rc.code))，当前数据未改动")
    }
    if (-not (Switch-DataDir $stage $name)) { return $false }
    Log "已载入账号$name 存档"
    return $true
}

# 空槽位:用空目录换位，不先删当前数据
function New-AccountData([string]$name) {
    $stage = Get-SwitchStagePath
    if (Test-Path -LiteralPath $stage) {
        return (Set-SwitchError "存在待恢复数据，拒绝覆盖:$stage(确认数据归属后手动恢复或清理)")
    }
    if (-not (New-Item -ItemType Directory -Force -Path $stage -ErrorAction SilentlyContinue)) {
        return (Set-SwitchError "无法创建账号$name 数据目录")
    }
    if (-not (Switch-DataDir $stage $name)) { return $false }
    Log "账号$name 无存档，已初始化为全新状态"
    return $true
}

function Test-AccountSlot([string]$slot) { return ([string]$slot -match '^[A-D]$') }

# Store 安装的 Claude 没有常见 exe 路径，按 Appx 包清单拼 AUMID 启动
function Find-ClaudeAumid {
    # Get-AppxPackage 在受限账户/策略禁用环境下会直接终止脚本，这里整体兜住
    try {
        $pkg = Get-AppxPackage -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like '*Claude*' -or $_.PackageFamilyName -like '*Claude*' } |
            Select-Object -First 1
        if (-not $pkg) { return '' }
        $manifest = Get-AppxPackageManifest -Package $pkg.PackageFullName -ErrorAction Stop
        $appId = [string](@($manifest.Package.Applications.Application)[0].Id)
        if (-not $appId) { return '' }
        return "shell:AppsFolder\$($pkg.PackageFamilyName)!$appId"
    } catch {
        return ''
    }
}

function Start-ClaudeApp {
    $exe = @("$env:LOCALAPPDATA\AnthropicClaude\Claude.exe", "$env:LOCALAPPDATA\Programs\Claude\Claude.exe") |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($exe) {
        try { Start-Process $exe -ErrorAction Stop; return $true } catch {}
    }
    $aumid = Find-ClaudeAumid
    if ($aumid) {
        try { Start-Process $aumid -ErrorAction Stop; return $true } catch {}
    }
    return $false
}

function Test-KeepPathSafe([string]$RelativePath) {
    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $false }
    $rel = $RelativePath.Trim().Replace('/', '\')
    while ($rel.EndsWith('\')) { $rel = $rel.Substring(0, $rel.Length - 1) }
    while ($rel.StartsWith('.\')) { $rel = $rel.Substring(2) }
    if (-not $rel -or $rel -eq '.' -or [System.IO.Path]::IsPathRooted($rel) -or $rel -match '^[A-Za-z]:') { return $false }
    $parts = $rel.Split([char]92)
    if ($parts -contains '..' -or $parts -contains '') { return $false }
    $prefix = $DATA
    foreach ($part in $parts) {
        $prefix = Join-Path $prefix $part
        if (Test-Path -LiteralPath $prefix) {
            $item = Get-Item -LiteralPath $prefix -Force -ErrorAction SilentlyContinue
            if ($item -and ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $false }
        }
    }
    return $true
}

function Stage-KeepPaths {
    $script:KeepStaged = 0
    $keepFile = Join-Path $BASE 'keep-in-workspace.txt'
    if (-not (Test-Path -LiteralPath $keepFile -PathType Leaf)) { return $true }
    $stage = Join-Path $BASE 'keep-stage'
    if (Test-Path -LiteralPath $stage) {
        return (Set-SwitchError "跨身份保留暂存目录已存在，请检查或重试上次切换:$stage")
    }
    $created = $false
    $count = 0
    try {
        foreach ($raw in @([System.IO.File]::ReadAllLines($keepFile))) {
            $rel = $raw.Trim()
            if (-not $rel -or $rel.StartsWith('#')) { continue }
            if (-not (Test-KeepPathSafe $rel)) {
                Log "WARN:keep 路径必须是相对、无越界且不含重解析点的路径，已跳过:$rel"
                continue
            }
            $normalized = $rel.Trim().Replace('/', '\').TrimEnd('\')
            while ($normalized.StartsWith('.\')) { $normalized = $normalized.Substring(2) }
            $source = Join-Path $DATA $normalized
            if (-not (Test-Path -LiteralPath $source)) { continue }
            $dest = Join-Path $stage $normalized
            $parent = Split-Path -Parent $dest
            New-Item -ItemType Directory -Force -Path $parent -ErrorAction Stop | Out-Null
            $created = $true
            $item = Get-Item -LiteralPath $source -Force -ErrorAction Stop
            if ($item.PSIsContainer) {
                $rc = Invoke-Robocopy $source $dest '/E' -ExcludeJunctions
                if (-not $rc.ok) { throw "robocopy $($rc.code)" }
            } else {
                Copy-Item -LiteralPath $source -Destination $dest -Force -ErrorAction Stop
            }
            $count++
        }
    } catch {
        if ($created) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
        return (Set-SwitchError "跨身份保留暂存失败:$($_.Exception.Message)")
    }
    if ($count -eq 0) {
        if ($created) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
        return $true
    }
    $script:KeepStaged = $count
    Log "跨身份保留:已收起 $count 条路径"
    return $true
}

function Restore-KeepPaths {
    $stage = Join-Path $BASE 'keep-stage'
    if (-not (Test-Path -LiteralPath $stage -PathType Container)) { return $true }
    $rc = Invoke-Robocopy $stage $DATA '/E' -ExcludeJunctions
    if (-not $rc.ok) {
        return (Set-SwitchError "跨身份保留还原失败，暂存保留在 $stage(robocopy $($rc.code))")
    }
    try {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction Stop
    } catch {
        return (Set-SwitchError "跨身份保留已合并，但暂存目录清理失败:$($_.Exception.Message)")
    }
    Log "跨身份保留:已还原 $($script:KeepStaged) 条路径到新账号"
    return $true
}

function Write-SwitchFailure([string]$Message) {
    $script:exitCode = 1
    "FAIL:$Message"
}

function Invoke-Switch($target) {
    $script:SwitchError = ''
    $script:exitCode = 0
    if (-not (Test-AccountSlot $target)) { $script:exitCode = 1; "FAIL:账号必须是 A、B、C 或 D"; return }
    $cur = if (Test-Path "$BASE\current.txt") { (Get-Content "$BASE\current.txt" -Raw).Trim() } else { 'none' }
    $justArchived = $false

    # 首次运行:收编当前登录为账号A
    if ($cur -eq 'none' -and (Test-Path $DATA) -and (Get-ChildItem $DATA -ErrorAction SilentlyContinue)) {
        if (-not (Stop-ClaudeApp)) { Write-SwitchFailure 'Claude 未能退出，请手动退出后重试'; return }
        if ((Test-Path "$BASE\keep-in-workspace.txt") -and -not (Stage-KeepPaths)) {
            Write-SwitchFailure $script:SwitchError; return
        }
        if (-not (Save-Account 'A')) {
            Remove-Item -LiteralPath "$BASE\keep-stage" -Recurse -Force -ErrorAction SilentlyContinue
            Write-SwitchFailure $script:SwitchError; return
        }
        $cur = 'A'; 'A' | Out-File -Encoding ascii -NoNewline "$BASE\current.txt"
        Log "首次运行:当前登录状态已收编为账号A"
        $justArchived = $true
        "NOTE:已将当前登录收编为账号A"
    }

    if ($cur -eq $target) {
        if (-not (Test-Path $DATA)) {
            if (-not (Test-Path "$BASE\accounts\$target")) { Write-SwitchFailure "账号$target 数据目录缺失，已停止切换"; return }
            if (-not (Load-Account $target)) { Write-SwitchFailure $script:SwitchError; return }
        }
        if ((Test-Path "$BASE\keep-stage") -and -not (Restore-KeepPaths)) {
            Write-SwitchFailure $script:SwitchError; return
        }
        if (-not (Start-ClaudeApp)) { "WARN:未找到 Claude 可执行文件，请手动启动" }
        "INFO:当前已是账号$target"
        return
    }

    if (-not (Stop-ClaudeApp)) { Write-SwitchFailure 'Claude 未能退出，请手动退出后重试'; return }

    if (-not $justArchived -and $cur -ne 'none' -and (Test-Path $DATA)) {
        if ((Test-Path "$BASE\keep-in-workspace.txt") -and -not (Stage-KeepPaths)) {
            Write-SwitchFailure $script:SwitchError; return
        }
        if (-not (Save-Account $cur)) {
            Remove-Item -LiteralPath "$BASE\keep-stage" -Recurse -Force -ErrorAction SilentlyContinue
            Write-SwitchFailure $script:SwitchError; return
        }
    }

    if (Test-Path "$BASE\accounts\$target") {
        if (-not (Load-Account $target)) { Write-SwitchFailure $script:SwitchError; return }
    } else {
        if (-not (New-AccountData $target)) { Write-SwitchFailure $script:SwitchError; return }
    }
    if ((Test-Path "$BASE\keep-stage") -and -not (Restore-KeepPaths)) {
        Write-SwitchFailure $script:SwitchError; return
    }
    if (-not (Start-ClaudeApp)) { "WARN:已切换但未找到 Claude 可执行文件，请手动启动" }
    Log "已切换到账号$target 并启动"
    "OK:已切换到账号$target"
}

function Get-Fingerprint {
    "# 设备指纹体检 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    $hits = New-Object 'System.Collections.Generic.HashSet[string]'
    $fontDirs = @("$env:WINDIR\Fonts", "$env:LOCALAPPDATA\Microsoft\Windows\Fonts")
    foreach ($dir in $fontDirs) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue)) {
            if ($file.Extension -notin @('.ttf','.ttc','.otf')) { continue }
            $name = $file.Name.ToLowerInvariant()
            if ($name -match 'simsun|simhei|simkai|simfang|msyh|msjh|dengxian|wqy|fzshu|fzkai|fzhei|fangsong') { [void]$hits.Add($name) }
        }
    }
    if ($hits.Count) {
        "字体=warn:检测到地区特征字体:$($hits -join ',')"
        '建议=不需要的字体可在 Windows 字体设置中停用；系统自带字体不等于异常'
    } else {
        '字体=ok:未发现中文办公字体'
    }
    $gpu = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Select-Object -First 1
    $gpuName = if ($gpu -and $gpu.Name) { [string]$gpu.Name } else { '未知' }
    "GPU=ok:$gpuName"
    $resolution = if ($gpu -and $gpu.CurrentHorizontalResolution -and $gpu.CurrentVerticalResolution) { "$($gpu.CurrentHorizontalResolution)x$($gpu.CurrentVerticalResolution)" } else { '未知' }
    "显示=ok:$resolution"
    $computer = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $machine = if ($computer) { "$($computer.Manufacturer) $($computer.Model)" } else { '' }
    if ($gpuName -match 'Virtual|VMware|VirtualBox|SwiftShader|llvmpipe|Microsoft Basic' -or $machine -match 'VMware|VirtualBox|QEMU|KVM|Parallels|HVM|Hyper-V') {
        "虚拟机=warn:检测到虚拟化特征($gpuName)"
    } else {
        '虚拟机=ok:未发现常见虚拟化特征'
    }
    'CanvasWebGL=info:请打开 Web 检测页 https://yoursjeyo.github.io/claude-switcher/ 查看 Canvas/WebGL 指纹'
}

function Invoke-ExternalCapture([string]$FilePath, [string[]]$Arguments, [int]$TimeoutMs = 5000) {
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $FilePath
        $psi.Arguments = ConvertTo-WindowsCommandLine $Arguments
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($psi)
        if (-not $process.WaitForExit($TimeoutMs)) {
            try { $process.Kill() } catch {}
            return ''
        }
        return ($process.StandardOutput.ReadToEnd().Trim() -split "`r?`n")[0]
    } catch { return '' }
}

function Get-CliInfo {
    "# Claude Code CLI 体检 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    $command = Get-Command claude -ErrorAction SilentlyContinue | Select-Object -First 1
    $path = if ($command) { [string]$command.Source } else { '' }
    if ($path) {
        "CLI=ok:$path"
        $version = Invoke-ExternalCapture $path @('--version') 4000
        "版本=ok:$(if ($version) { $version } else { '未获取' })"
        $method = if ($path -match '\\.claude\\local|\\.local\\share\\claude') { 'native(官方安装脚本)' }
            elseif ($path -match 'node_modules|\\.npm|\\.bun') { 'npm/bun' }
            else { '未知(建议核对 PATH)' }
        "安装方式=info:$method"
    } else {
        'CLI=warn:PATH 中没有 claude 命令'
        '安装方式=info:未安装(桌面版可能自带内置 CLI,见下)'
    }
    $bundledRoot = Join-Path $DATA 'claude-code'
    $bundled = if (Test-Path -LiteralPath $bundledRoot) { Get-ChildItem -LiteralPath $bundledRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1 } else { $null }
    if ($bundled) { "桌面版内置=ok:$($bundled.Name)" } else { '桌面版内置=info:未发现' }
    $npm = Get-Command npm.cmd,npm -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($npm) {
        $npmList = Invoke-ExternalCapture $npm.Source @('ls','-g','--depth=0','@anthropic-ai/claude-code') 6000
        if ($npmList -match '@anthropic-ai/claude-code') { "npm全局包=warn:$npmList" } else { 'npm全局包=ok:未检测到' }
    } else { 'npm全局包=ok:未检测到 npm' }
    $config = Join-Path $env:USERPROFILE '.claude'
    if (Test-Path -LiteralPath $config -PathType Container) {
        $measure = Get-ChildItem -LiteralPath $config -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum
        "配置目录=ok:$config ($(Format-AccountSize ([double]$measure.Sum)))"
    } else { '配置目录=info:未创建(尚未运行过 CLI)' }
    if ($path) { '建议=info:升级请使用原安装方式；卸载前先确认桌面版是否依赖它' }
}

function Quote-WindowsArgument([string]$Argument) {
    if ($Argument.Length -eq 0) { return '""' }
    if ($Argument -notmatch '[\s"]') { return $Argument }
    $result = New-Object System.Text.StringBuilder
    [void]$result.Append('"')
    $slashes = 0
    foreach ($char in $Argument.ToCharArray()) {
        if ($char -eq [char]92) { $slashes++; continue }
        if ($char -eq '"') {
            [void]$result.Append(('\' * ($slashes * 2 + 1)))
            [void]$result.Append('"')
            $slashes = 0
            continue
        }
        if ($slashes) { [void]$result.Append(('\' * $slashes)); $slashes = 0 }
        [void]$result.Append($char)
    }
    [void]$result.Append(('\' * ($slashes * 2)))
    [void]$result.Append('"')
    return $result.ToString()
}

function ConvertTo-WindowsCommandLine([string[]]$Arguments) {
    return (@($Arguments | ForEach-Object { Quote-WindowsArgument ([string]$_) }) -join ' ')
}

function Open-SafeUrl([string]$Url) {
    $parsed = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$parsed) -or $parsed.Scheme -notin @('http','https') -or $Url -match '[\x00-\x20"]') {
        $script:exitCode = 1
        'FAIL:只允许有效的 http/https 链接'
        return
    }
    if ($env:CLAUDE_SWITCHER_SKIP_NET_CHECK -ne '1' -and -not (Test-TunUp) -and -not (Test-ProxyAlive)) {
        $script:exitCode = 1
        'FAIL:代理未就绪(TUN 未接管且客户端未运行),拒绝打开以免直连'
        return
    }
    $browser = [string]$env:CLAUDE_SWITCHER_CHROME
    $candidates = @(
        "$env:PROGRAMFILES\Google\Chrome\Application\chrome.exe",
        "${env:PROGRAMFILES(X86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe",
        "$env:PROGRAMFILES\Microsoft\Edge\Application\msedge.exe",
        "${env:PROGRAMFILES(X86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:LOCALAPPDATA\Microsoft\Edge\Application\msedge.exe",
        "$env:PROGRAMFILES\BraveSoftware\Brave-Browser\Application\brave.exe",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\Application\brave.exe",
        "$env:LOCALAPPDATA\Chromium\Application\chrome.exe"
    )
    if (-not $browser) { $browser = $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1 }
    if (-not $browser -or -not (Test-Path -LiteralPath $browser -PathType Leaf)) {
        $script:exitCode = 1
        'FAIL:未找到 Chrome/Chromium/Edge/Brave'
        return
    }
    $profile = Join-Path $env:TEMP ('claude-switcher-safe-' + [guid]::NewGuid().ToString('N'))
    $watcher = Join-Path $env:TEMP ('claude-switcher-watch-' + [guid]::NewGuid().ToString('N') + '.ps1')
    try {
        New-Item -ItemType Directory -Path $profile -ErrorAction Stop | Out-Null
        $browserArgs = @(
            "--user-data-dir=$profile", '--no-first-run', '--no-default-browser-check',
            '--disable-sync', '--disable-extensions',
            '--force-webrtc-ip-handling-policy=disable_non_proxied_udp',
            "--lang=$($LOCALE_TARGET.Replace('_','-'))", $Url
        )
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $browser
        $psi.Arguments = ConvertTo-WindowsCommandLine $browserArgs
        $psi.UseShellExecute = $false
        $browserProcess = [System.Diagnostics.Process]::Start($psi)
        $profileEsc = $profile.Replace("'", "''")
        $watcherEsc = $watcher.Replace("'", "''")
        $watchScript = "`$ErrorActionPreference = 'SilentlyContinue'`nWait-Process -Id $($browserProcess.Id)`nRemove-Item -LiteralPath '$profileEsc' -Recurse -Force`nRemove-Item -LiteralPath '$watcherEsc' -Force`n"
        [System.IO.File]::WriteAllText($watcher, $watchScript, (New-Object System.Text.UTF8Encoding($true)))
        Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $watcher + '"') -ErrorAction Stop
        'OK:已在一次性隔离浏览器打开(profile 将在窗口关闭后销毁)'
        'INFO:该窗口不继承日常浏览器的 cookies/插件；其中产生的会话会随窗口关闭丢弃'
    } catch {
        Remove-Item -LiteralPath $profile -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $watcher -Force -ErrorAction SilentlyContinue
        $script:exitCode = 1
        "FAIL:无法启动隔离浏览器:$($_.Exception.Message)"
    }
}

function Invoke-ProxyDiagnostics([string[]]$DiagnosticArgs) {
    $report = [ordered]@{
        schema_version = 1; mode = 'proxy_diagnostics'; scope = 'unauthenticated_transport_only'
        account_status = 'not_evaluated'; leak_protection = 'not_evaluated'; launch_allowed = $null
        application_started = $false; system_modified = $false
    }
    $proxy = ''; $public = $null
    try {
        if ($DiagnosticArgs.Count -eq 2 -and $DiagnosticArgs[0] -eq '--proxy') {
            $proxy = [string]$DiagnosticArgs[1]; $source = 'argument'
        } elseif ($DiagnosticArgs.Count -eq 2 -and $DiagnosticArgs[0] -eq '--config') {
            $raw = [System.IO.File]::ReadAllText([string]$DiagnosticArgs[1], [System.Text.Encoding]::UTF8)
            if ($raw.Length -gt 16384) { throw 'invalid config' }
            $config = $raw | ConvertFrom-Json -ErrorAction Stop
            $proxy = [string]$config.proxy_url; $source = 'config'
        } elseif ($DiagnosticArgs.Count -eq 0 -and $env:CLAUDE_SWITCHER_PROXY_URL) {
            $proxy = [string]$env:CLAUDE_SWITCHER_PROXY_URL; $source = 'environment'
        } else { throw 'invalid arguments' }
        if (-not $proxy -or $proxy -match '[\s\x00-\x1f\x7f]') { throw 'invalid proxy' }
        $uri = [Uri]$proxy
        if ($uri.Scheme -notin @('http','https','socks5','socks5h') -or -not $uri.Host -or
            $uri.Port -lt 1 -or $uri.Port -gt 65535 -or $proxy -notmatch ':\d+/?$' -or
            $uri.AbsolutePath -notin @('','/') -or $uri.Query -or $uri.Fragment) { throw 'invalid proxy' }
        $address = $null
        $loopback = ([System.Net.IPAddress]::TryParse($uri.Host.Trim('[',']'), [ref]$address) -and [System.Net.IPAddress]::IsLoopback($address)) -or $uri.Host -eq 'localhost'
        $public = [ordered]@{
            scheme = $uri.Scheme; port = $uri.Port; host_scope = $(if ($loopback) { 'loopback' } else { 'remote' })
            authentication_configured = [bool]$uri.UserInfo; source = $source
        }
    } catch {
        $report.state = 'configuration_error'; $report.error = 'invalid_or_missing_proxy'
        $report.hint = 'Use --proxy, --config, or CLAUDE_SWITCHER_PROXY_URL; an explicit port is required.'
        [pscustomobject]$report | ConvertTo-Json -Depth 8 -Compress
        $script:exitCode = 2
        return
    }

    $targets = @(
        [pscustomobject]@{ name = 'anthropic_api'; url = 'https://api.anthropic.com/v1/models' },
        [pscustomobject]@{ name = 'claude_web'; url = 'https://claude.ai/' }
    )
    $checks = @()
    foreach ($target in $targets) {
        $check = [ordered]@{ name = $target.name; url = $target.url; transport_reached = $false; access = 'unknown' }
        try {
            $curl = Get-Command curl.exe -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $curl) { $check.error = 'curl_unavailable'; $checks += [pscustomobject]$check; continue }
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $curl.Source
            $curlArgs = @(
                '-q', '--config', '-', '-sS', '-o', 'NUL', '--proto', '=https', '--noproxy', '',
                '--connect-timeout', '6', '--max-time', '12', '-w',
                '%{http_code}\t%{http_connect}\t%{ssl_verify_result}\t%{time_appconnect}\t%{time_total}', $target.url
            )
            $psi.Arguments = ConvertTo-WindowsCommandLine $curlArgs
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $psi.EnvironmentVariables.Clear()
            foreach ($name in @('PATH','SYSTEMROOT','WINDIR','TEMP','TMP','USERPROFILE','LANG','LC_ALL','SSL_CERT_FILE','SSL_CERT_DIR','CURL_CA_BUNDLE')) {
                $value = [Environment]::GetEnvironmentVariable($name)
                if ($null -ne $value) { $psi.EnvironmentVariables[$name] = $value }
            }
            $process = [System.Diagnostics.Process]::Start($psi)
            $escapedProxy = $proxy.Replace('\', '\\').Replace('"', '\"')
            $process.StandardInput.WriteLine('proxy = "' + $escapedProxy + '"')
            $process.StandardInput.Close()
            $timedOut = -not $process.WaitForExit(15000)
            if ($timedOut) {
                try { $process.Kill() } catch {}
                $check.error = 'probe_timeout'
                $checks += [pscustomobject]$check
                continue
            }
            $stdout = $process.StandardOutput.ReadToEnd().Trim()
            $null = $process.StandardError.ReadToEnd()
            $fields = $stdout -split '\s+'
            if ($fields.Count -lt 5) { throw 'invalid probe output' }
            $status = [int]$fields[0]; $connect = [int]$fields[1]; $verify = [int]$fields[2]
            $tls = [double]::Parse($fields[3], [Globalization.CultureInfo]::InvariantCulture)
            $elapsed = [double]::Parse($fields[4], [Globalization.CultureInfo]::InvariantCulture)
            if ($status -lt 0 -or $status -gt 599 -or $connect -lt 0 -or $connect -gt 599 -or $verify -lt 0 -or
                [double]::IsNaN($tls) -or [double]::IsInfinity($tls) -or $tls -lt 0 -or
                [double]::IsNaN($elapsed) -or [double]::IsInfinity($elapsed) -or $elapsed -lt 0) { throw 'invalid probe metrics' }
            $reached = $process.ExitCode -eq 0 -and $status -gt 0 -and $verify -eq 0 -and $tls -gt 0
            $check.curl_exit = $process.ExitCode; $check.http_status = $status; $check.proxy_connect_status = $connect
            $check.tls_verified = $reached; $check.elapsed_seconds = $elapsed; $check.transport_reached = $reached
            if ($reached) {
                $check.access = if ($status -eq 401) { 'unauthenticated' } elseif ($status -in @(403,407)) { 'access_restricted' } elseif ($status -ge 500) { 'server_error' } else { 'http_response' }
            }
        } catch {
            if (-not $check.Contains('error')) { $check.error = 'invalid_probe_output' }
        }
        $checks += [pscustomobject]$check
    }
    $reachedAll = @($checks | Where-Object { -not $_.transport_reached }).Count -eq 0
    $report.proxy = $public; $report.checks = $checks
    $report.state = if ($reachedAll) { 'transport_reached' } else { 'transport_failed' }
    [pscustomobject]$report | ConvertTo-Json -Depth 8 -Compress
    $script:exitCode = if ($reachedAll) { 0 } else { 1 }
}

function Read-SnapshotPassword([string]$Mode, [string]$Prompt = '输入快照密码') {
    if ($Mode -eq '--password-stdin') { return [Console]::In.ReadLine() }
    $secure = Read-Host $Prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Get-SnapshotKeys([string]$Password, [byte[]]$Salt) {
    $passwordBytes = [System.Text.Encoding]::UTF8.GetBytes($Password)
    try {
        # 必须用 ::new()：New-Object -ArgumentList 会把 HashAlgorithmName 结构体转成字符串，
        # Rfc2898DeriveBytes 随即抛 "is not a known hash algorithm"（Windows PowerShell 5.1 实测）
        $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new($passwordBytes, $Salt, 200000, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        try { $material = $kdf.GetBytes(64) } finally { $kdf.Dispose() }
        $encryptionKey = New-Object byte[] 32
        $macKey = New-Object byte[] 32
        [Array]::Copy($material, 0, $encryptionKey, 0, 32)
        [Array]::Copy($material, 32, $macKey, 0, 32)
        [Array]::Clear($material, 0, $material.Length)
        return [pscustomobject]@{ encryption = $encryptionKey; mac = $macKey }
    } finally {
        [Array]::Clear($passwordBytes, 0, $passwordBytes.Length)
    }
}

function Get-SnapshotMac([string]$Path, [byte[]]$Key) {
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList (,$Key)
    try {
        $header = New-Object byte[] 40
        $offset = 0
        while ($offset -lt 40) {
            $read = $stream.Read($header, $offset, 40 - $offset)
            if ($read -le 0) { throw '快照头不完整' }
            $offset += $read
        }
        [void]$hmac.TransformBlock($header, 0, $header.Length, $header, 0)
        $stream.Position = 72
        $buffer = New-Object byte[] 1048576
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void]$hmac.TransformBlock($buffer, 0, $read, $buffer, 0)
        }
        [void]$hmac.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        return ,$hmac.Hash
    } finally {
        $hmac.Dispose(); $stream.Dispose()
    }
}

function Protect-SnapshotFile([string]$PlainPath, [string]$Destination, [string]$Password) {
    $salt = New-Object byte[] 16; $iv = New-Object byte[] 16
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($salt); $random.GetBytes($iv) } finally { $random.Dispose() }
    $keys = Get-SnapshotKeys $Password $salt
    $input = [System.IO.File]::OpenRead($PlainPath)
    $output = [System.IO.File]::Open($Destination, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $magic = [System.Text.Encoding]::ASCII.GetBytes('CSNAP001')
        $output.Write($magic, 0, $magic.Length); $output.Write($salt, 0, $salt.Length); $output.Write($iv, 0, $iv.Length)
        $placeholder = New-Object byte[] 32
        $output.Write($placeholder, 0, $placeholder.Length)
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.KeySize = 256; $aes.Key = $keys.encryption; $aes.IV = $iv
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $crypto = New-Object System.Security.Cryptography.CryptoStream($output, $aes.CreateEncryptor(), [System.Security.Cryptography.CryptoStreamMode]::Write)
        try { $input.CopyTo($crypto) } finally { $crypto.Dispose(); $aes.Dispose() }
    } finally {
        $input.Dispose(); $output.Dispose()
    }
    $hash = Get-SnapshotMac $Destination $keys.mac
    $output = [System.IO.File]::Open($Destination, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $output.Position = 40; $output.Write($hash, 0, $hash.Length); $output.Flush() } finally { $output.Dispose() }
}

function Test-SnapshotAuthentication([string]$Path, [string]$Password) {
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        try {
            if ($stream.Length -lt 73) { return @{ ok = $false } }
            $header = New-Object byte[] 72
            $offset = 0
            while ($offset -lt 72) {
                $read = $stream.Read($header, $offset, 72 - $offset)
                if ($read -le 0) { return @{ ok = $false } }
                $offset += $read
            }
            $magic = [System.Text.Encoding]::ASCII.GetString($header, 0, 8)
            if ($magic -ne 'CSNAP001') { return @{ ok = $false } }
            $salt = New-Object byte[] 16; $iv = New-Object byte[] 16; $expected = New-Object byte[] 32
            [Array]::Copy($header, 8, $salt, 0, 16); [Array]::Copy($header, 24, $iv, 0, 16); [Array]::Copy($header, 40, $expected, 0, 32)
        } finally { $stream.Dispose() }
        $keys = Get-SnapshotKeys $Password $salt
        $actual = Get-SnapshotMac $Path $keys.mac
        $difference = 0
        for ($i = 0; $i -lt 32; $i++) { $difference = $difference -bor ($actual[$i] -bxor $expected[$i]) }
        if ($difference -ne 0) { return @{ ok = $false } }
        return @{ ok = $true; keys = $keys; iv = $iv }
    } catch { return @{ ok = $false } }
}

function Unprotect-SnapshotFile([string]$Path, [string]$PlainPath, [string]$Password) {
    $auth = Test-SnapshotAuthentication $Path $Password
    if (-not $auth.ok) { return $false }
    try {
        $input = [System.IO.File]::OpenRead($Path)
        $output = [System.IO.File]::Open($PlainPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $input.Position = 72
            $aes = [System.Security.Cryptography.Aes]::Create()
            $aes.KeySize = 256; $aes.Key = $auth.keys.encryption; $aes.IV = $auth.iv
            $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC; $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
            $crypto = New-Object System.Security.Cryptography.CryptoStream($input, $aes.CreateDecryptor(), [System.Security.Cryptography.CryptoStreamMode]::Read)
            try { $crypto.CopyTo($output) } finally { $crypto.Dispose(); $aes.Dispose() }
        } finally { $input.Dispose(); $output.Dispose() }
        return $true
    } catch {
        Remove-Item -LiteralPath $PlainPath -Force -ErrorAction SilentlyContinue
        return $false
    }
}

function Test-SnapshotArchive([string]$ZipPath, [string]$Target) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stream = [System.IO.File]::OpenRead($ZipPath)
    $zip = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Read)
    try {
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $marker = $null
        foreach ($entry in $zip.Entries) {
            $name = [string]$entry.FullName
            if (-not $name -or $name.Contains('\') -or $name.Contains(':') -or [System.IO.Path]::IsPathRooted($name) -or $name.StartsWith('/') -or $name -match '^[A-Za-z]:') { throw '快照包含非法路径' }
            $parts = $name.Split('/')
            if ($parts -contains '..') { throw '快照包含越界路径' }
            $fileType = ([uint32]$entry.ExternalAttributes -shr 16) -band 0xF000
            if ($fileType -eq 0xA000) { throw '快照包含符号链接' }
            if (-not $seen.Add($name)) { throw '快照包含重复路径' }
            if ($name -eq '.claude-switcher-snapshot.json') { $marker = $entry }
        }
        if (-not $marker -or $marker.Length -gt 16384) { throw '缺少快照元数据' }
        $reader = New-Object System.IO.StreamReader($marker.Open(), [System.Text.Encoding]::UTF8)
        try { $meta = ($reader.ReadToEnd() | ConvertFrom-Json -ErrorAction Stop) } finally { $reader.Dispose() }
        if ($meta.format -ne 'claude-switcher-snapshot' -or [int]$meta.version -ne 1) { throw '快照格式不支持' }
        if ([string]$meta.account -notmatch '^[A-D]$' -or [string]$meta.account -ne $Target) { throw '账号不匹配或元数据无效' }
        return $true
    } finally { $zip.Dispose(); $stream.Dispose() }
}

function Expand-SnapshotArchive([string]$ZipPath, [string]$Destination) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $Destination)
}

# .NET Framework 的 ZipFile::CreateFromDirectory 用 '\' 写条目名，会被 Test-SnapshotArchive
# 的路径校验判为「非法路径」；这里手工写条目，统一成 '/'（.NET Core 才默认 '/')
function New-SnapshotArchive([string]$SourceDir, [string]$ZipPath) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $root = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\', '/')
    $stream = [System.IO.File]::Open($ZipPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($dir in @(Get-ChildItem -LiteralPath $root -Recurse -Directory -Force -ErrorAction SilentlyContinue)) {
                [void]$zip.CreateEntry($dir.FullName.Substring($root.Length + 1).Replace('\', '/') + '/')
            }
            foreach ($file in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                $entry = $zip.CreateEntry($file.FullName.Substring($root.Length + 1).Replace('\', '/'), [System.IO.Compression.CompressionLevel]::Optimal)
                $entry.ExternalAttributes = [int]$file.Attributes
                $entryStream = $entry.Open()
                try {
                    $fileStream = [System.IO.File]::OpenRead($file.FullName)
                    try { $fileStream.CopyTo($entryStream) } finally { $fileStream.Dispose() }
                } finally { $entryStream.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $stream.Dispose() }
}

function Export-EncryptedSnapshot([string]$Target, [string]$Out, [string]$Mode) {
    if (-not (Test-AccountSlot $Target)) { $script:exitCode = 1; 'FAIL:账号必须是 A、B、C 或 D'; return }
    $source = Join-Path $BASE "accounts\$Target"
    if (-not (Test-Path -LiteralPath $source -PathType Container)) { $script:exitCode = 1; "FAIL:账号$Target 没有已归档快照"; return }
    if ([string]::IsNullOrWhiteSpace($Out)) { $script:exitCode = 1; 'FAIL:请指定导出文件路径'; return }
    $Out = [System.IO.Path]::GetFullPath($Out)
    if (Test-Path -LiteralPath $Out) { $script:exitCode = 1; 'FAIL:目标文件已存在，请换一个路径'; return }
    $current = if (Test-Path "$BASE\current.txt") { (Get-Content "$BASE\current.txt" -Raw).Trim() } else { '' }
    if ($current -eq $Target) { $script:exitCode = 1; "FAIL:账号$Target 正在使用中，请先切换到另一账号再导出"; return }
    $password = Read-SnapshotPassword $Mode '设置导出密码(至少 8 位)'
    if ($Mode -ne '--password-stdin') {
        $confirm = Read-SnapshotPassword $Mode '再次输入'
        if ($password -cne $confirm) { $script:exitCode = 1; 'FAIL:两次密码不一致'; return }
    }
    if ([string]::IsNullOrEmpty($password) -or $password.Length -lt 8) { $script:exitCode = 1; 'FAIL:密码至少 8 位'; return }
    $stage = Join-Path $env:TEMP ('claude-snapshot-' + [guid]::NewGuid().ToString('N'))
    $plain = Join-Path $env:TEMP ('claude-snapshot-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        $rc = Invoke-Robocopy $source $stage '/E' -ExcludeJunctions
        if (-not $rc.ok) { throw "复制快照失败(robocopy $($rc.code))" }
        $meta = [ordered]@{ format = 'claude-switcher-snapshot'; version = 1; account = $Target; created = ([DateTime]::UtcNow.ToString('o')); platform = 'Windows' }
        [System.IO.File]::WriteAllText((Join-Path $stage '.claude-switcher-snapshot.json'), ($meta | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        New-SnapshotArchive $stage $plain
        Protect-SnapshotFile $plain $Out $password
        "OK:账号$Target 已加密导出到 $Out"
    } catch {
        Remove-Item -LiteralPath $Out -Force -ErrorAction SilentlyContinue
        $script:exitCode = 1
        "FAIL:$($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $plain -Force -ErrorAction SilentlyContinue
        $password = $null; $confirm = $null
    }
}

function Import-EncryptedSnapshot([string]$File, [string]$Target, [string]$Mode) {
    if (-not (Test-AccountSlot $Target)) { $script:exitCode = 1; 'FAIL:账号必须是 A、B、C 或 D'; return }
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { $script:exitCode = 1; 'FAIL:找不到快照文件'; return }
    $destination = Join-Path $BASE "accounts\$Target"
    $stage = "$BASE\accounts\$target.new"
    $previous = "$BASE\accounts\$target.previous"
    foreach ($path in @($destination, $stage, $previous)) {
        if (Test-Path -LiteralPath $path) { $script:exitCode = 1; "FAIL:账号$Target 已有快照或待恢复数据，拒绝覆盖"; return }
    }
    $password = Read-SnapshotPassword $Mode '输入快照密码'
    if ([string]::IsNullOrEmpty($password)) { $script:exitCode = 1; 'FAIL:密码为空'; return }
    $plain = Join-Path $env:TEMP ('claude-import-' + [guid]::NewGuid().ToString('N') + '.zip')
    $extract = Join-Path $env:TEMP ('claude-import-' + [guid]::NewGuid().ToString('N'))
    $ownsStage = $false
    try {
        if (-not (Unprotect-SnapshotFile $File $plain $password)) { throw '密码错误或快照损坏' }
        if (-not (Test-SnapshotArchive $plain $Target)) { throw '快照元数据校验失败' }
        Expand-SnapshotArchive $plain $extract
        Remove-Item -LiteralPath (Join-Path $extract '.claude-switcher-snapshot.json') -Force -ErrorAction Stop
        $ownsStage = $true
        $rc = Invoke-Robocopy $extract $stage '/E' -ExcludeJunctions
        if (-not $rc.ok) { throw "写入账号目录失败(robocopy $($rc.code))" }
        Move-Item -LiteralPath $stage -Destination $destination -ErrorAction Stop
        $ownsStage = $false
        "OK:已导入为账号$Target(切换时生效)"
    } catch {
        if ($ownsStage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
        $script:exitCode = 1
        "FAIL:$($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $plain -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $extract -Recurse -Force -ErrorAction SilentlyContinue
        $password = $null
    }
}

function Get-ReleaseInfo {
    $current = Get-AppVersion
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        # GitHub 要求 User-Agent;PowerShell 5.1 的 -Headers 不允许改它,-UserAgent 等价写入请求头
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/YOURSJEYO/claude-switcher/releases/latest' -UserAgent 'ClaudeSwitcher' -TimeoutSec 8
        $latest = ([string]$rel.tag_name).Trim() -replace '^[vV]', ''
        if (-not $latest) { throw '无法解析最新版本号' }

        $zip = @($rel.assets) | Where-Object { $_ -and $_.name -like '*-windows.zip' } | Select-Object -First 1
        $sums = @($rel.assets) | Where-Object { $_ -and $_.name -eq 'SHA256SUMS-release.txt' } | Select-Object -First 1
        $zipUrl = if ($zip) { [string]$zip.browser_download_url } else { '' }
        $sumsUrl = if ($sums) { [string]$sums.browser_download_url } else { '' }
        $pageUrl = [string]$rel.html_url
        $status = if ((Compare-Version $latest $current) -gt 0) { 'update_available' } else { 'latest' }

        if ($status -eq 'update_available' -and (-not (Test-GitHubDownloadUrl $zipUrl) -or -not (Test-GitHubDownloadUrl $sumsUrl))) {
            return @{ status = 'error'; current = $current; latest = $latest; zip = ''; sums = ''; page = ''; message = '更新资产缺失或下载地址不是 GitHub 官方域名' }
        }
        return @{ status = $status; current = $current; latest = $latest; zip = $zipUrl; sums = $sumsUrl; page = $pageUrl; message = '' }
    } catch {
        $msg = ([string]$_.Exception.Message) -replace '\r?\n', ' '
        if ($msg -match 'rate limit|API rate|403') { $msg = 'GitHub 接口限流，请稍后再试' }
        return @{ status = 'error'; current = $current; latest = ''; zip = ''; sums = ''; page = ''; message = $msg }
    }
}

function Write-ReleaseInfo($info) {
    switch ($info.status) {
        'update_available' {
            "STATUS=update_available"
            "CURRENT=$($info.current)"
            "LATEST=$($info.latest)"
            "ZIP_URL=$($info.zip)"
            "SUMS_URL=$($info.sums)"
            "PAGE_URL=$($info.page)"
        }
        'latest' {
            "STATUS=latest"
            "CURRENT=$($info.current)"
            "LATEST=$($info.latest)"
        }
        default {
            "STATUS=error"
            "MESSAGE=$(([string]$info.message) -replace '\r?\n', ' ')"
        }
    }
}

function Invoke-CheckUpdate {
    Write-ReleaseInfo (Get-ReleaseInfo)
}

function Invoke-UpdateNow {
    $info = Get-ReleaseInfo
    if ($info.status -ne 'update_available') { Write-ReleaseInfo $info; return }

    $previous = $info.current
    $tmp = Join-Path $env:TEMP ("claude-switcher-update-" + [guid]::NewGuid().ToString('N'))
    $files = @('claude-switch.ps1', 'claude-bodyguard.ps1', 'SwitcherUI.ps1')
    $backupDir = $null
    $backedUp = @{}
    $task = Get-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction SilentlyContinue
    $versionPath = Join-Path $BASE 'version.txt'
    $versionExisted = Test-Path -LiteralPath $versionPath
    $versionRaw = $null
    if ($versionExisted) {
        try { $versionRaw = [System.IO.File]::ReadAllText($versionPath) } catch { $versionExisted = $false }
    }

    try {
        New-Item -ItemType Directory -Force -Path $tmp -ErrorAction Stop | Out-Null

        $zipUrl = [string]$info.zip
        $sumsUrl = [string]$info.sums
        if (-not (Test-GitHubDownloadUrl $zipUrl)) { throw '更新包下载地址不是 GitHub 官方域名' }
        if (-not (Test-GitHubDownloadUrl $sumsUrl)) { throw '校验文件下载地址不是 GitHub 官方域名' }

        $zipName = [System.IO.Path]::GetFileName(([Uri]$zipUrl).AbsolutePath)
        if ([string]::IsNullOrWhiteSpace($zipName)) { $zipName = 'windows-update.zip' }
        $zipPath = Join-Path $tmp $zipName
        $sumsPath = Join-Path $tmp 'SHA256SUMS-release.txt'
        Invoke-WebRequest -Uri $zipUrl -OutFile $zipPath -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
        Invoke-WebRequest -Uri $sumsUrl -OutFile $sumsPath -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop

        $expected = $null
        foreach ($line in Get-Content -LiteralPath $sumsPath -ErrorAction Stop) {
            if ($line -match '^([0-9A-Fa-f]{64})\s+\*?(.+?)\s*$') {
                $name = [System.IO.Path]::GetFileName($Matches[2].Trim())
                if ($name -eq $zipName) { $expected = $Matches[1].ToUpperInvariant(); break }
            }
        }
        if (-not $expected) { throw 'SHA256SUMS 中未找到更新包哈希' }
        $actual = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
        if ($actual -ne $expected) { throw '校验失败' }

        $extract = Join-Path $tmp 'extract'
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extract -Force -ErrorAction Stop
        $newCore = Get-ChildItem -LiteralPath $extract -Recurse -Filter 'claude-switch.ps1' -File -ErrorAction Stop | Select-Object -First 1
        if (-not $newCore) { throw '更新包中未找到 claude-switch.ps1' }
        $pkgDir = $newCore.Directory.FullName
        foreach ($fn in $files) {
            if (-not (Test-Path -LiteralPath (Join-Path $pkgDir $fn))) { throw "更新包缺少 $fn" }
        }

        # 保留当前安装的 6 项用户配置
        $currentText = [System.IO.File]::ReadAllText((Join-Path $BASE 'claude-switch.ps1'))
        $newText = [System.IO.File]::ReadAllText($newCore.FullName)
        foreach ($name in @('PROXY_MODE', 'COUNTRY_TARGET', 'TZ_TARGET', 'LOCALE_TARGET', 'PROXY_GROUP', 'BOUND_IP')) {
            $value = Get-ScriptConfigValue $currentText $name
            if ($null -ne $value) { $newText = Set-ScriptConfigValue $newText $name ([string]$value) }
        }

        $safeVersion = if ($previous) { $previous -replace '[^0-9A-Za-z._-]', '_' } else { 'unknown' }
        $backupDir = Join-Path $BASE ("backup-" + $safeVersion + "-" + (Get-Date -Format 'yyyyMMddHHmmss'))
        New-Item -ItemType Directory -Force -Path $backupDir -ErrorAction Stop | Out-Null
        foreach ($fn in $files) {
            $src = Join-Path $BASE $fn
            if (Test-Path -LiteralPath $src) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $backupDir $fn) -Force -ErrorAction Stop
                $backedUp[$fn] = $true
            } else {
                $backedUp[$fn] = $false
            }
        }

        if ($task) { Stop-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction SilentlyContinue }

        $stagedCore = Join-Path $tmp 'claude-switch.new.ps1'
        [System.IO.File]::WriteAllText($stagedCore, $newText, (New-Object System.Text.UTF8Encoding($true)))
        Copy-Item -LiteralPath $stagedCore -Destination (Join-Path $BASE 'claude-switch.ps1') -Force -ErrorAction Stop
        foreach ($fn in @('claude-bodyguard.ps1', 'SwitcherUI.ps1')) {
            Copy-Item -LiteralPath (Join-Path $pkgDir $fn) -Destination (Join-Path $BASE $fn) -Force -ErrorAction Stop
        }
        [System.IO.File]::WriteAllText($versionPath, [string]$info.latest, (New-Object System.Text.UTF8Encoding($false)))
        if ($task) { Start-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction Stop }

        "STATUS=updated"
        "LATEST=$($info.latest)"
        "PREVIOUS=$previous"
        "MESSAGE=更新完成"
    } catch {
        $reason = ([string]$_.Exception.Message) -replace '\r?\n', ' '
        if ($backupDir -and (Test-Path -LiteralPath $backupDir)) {
            foreach ($fn in $files) {
                $dst = Join-Path $BASE $fn
                $bak = Join-Path $backupDir $fn
                if ($backedUp[$fn] -and (Test-Path -LiteralPath $bak)) {
                    Copy-Item -LiteralPath $bak -Destination $dst -Force -ErrorAction SilentlyContinue
                } elseif ($backedUp.ContainsKey($fn) -and -not $backedUp[$fn]) {
                    Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
                }
            }
            try {
                if ($versionExisted -and $null -ne $versionRaw) {
                    [System.IO.File]::WriteAllText($versionPath, $versionRaw, (New-Object System.Text.UTF8Encoding($false)))
                } else {
                    Remove-Item -LiteralPath $versionPath -Force -ErrorAction SilentlyContinue
                }
            } catch {}
        }
        if ($task) {
            try { Start-ScheduledTask -TaskName 'ClaudeBodyguard' -ErrorAction SilentlyContinue } catch {}
        }
        "STATUS=error"
        "MESSAGE=$reason"
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 只读诊断:控制接口是否可达、Script.js 是否写入、内核前 18 条规则是什么
function Invoke-RulesStatus {
    $api = Get-ClashApi
    "mode=$(Get-ClashMode)"
    if ($api) {
        $auth = if ($api.headers.Count -gt 0) { 'configured' } else { 'none' }
        "api=source=$($api.source) endpoint=$($api.base) auth=$auth"
    } else {
        if ($PROXY_MODE -eq 'flclash') { 'api=未配置(填写 FlClash 本机端口，或确认 external-controller)' }
        else { 'api=未配置(检查 Clash Verge 的 external-controller)' }
    }
    $cfg = Invoke-ClashApi '/configs' 5
    if ($cfg.ok) { "configs=ok mode=$(([string]$cfg.data.mode).ToLowerInvariant())" } else { "configs=fail:$($cfg.reason)" }
    $info = Get-ClashRules
    if ($info.available) {
        $pinned = if (Test-PinnedRules $info.rules) { 'yes' } else { 'no' }
        "rules=ok count=$(@($info.rules).Count) pinned=$pinned"
        $i = 0
        foreach ($r in @($info.rules | Select-Object -First 18)) {
            $i++
            "rule{0:d2}={1} {2} -> {3}" -f $i, $r.type, $r.payload, $r.proxy
        }
    } else {
        "rules=fail:$($info.reason)"
        "hint=$(Get-ClashApiHint $info.reason)"
    }
    $scriptPath = Join-Path $CLASH_DIR 'profiles\Script.js'
    if (Test-Path -LiteralPath $scriptPath) {
        $managed = if (Test-ClashScriptManaged) { 'yes' } else { 'no' }
        $stamp = (Get-Item -LiteralPath $scriptPath).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
        "script=exists managed=$managed modified=$stamp"
    } else {
        'script=missing'
    }
    Get-RulesStatus
}

if ($MyInvocation.InvocationName -eq '.') { return }

$command = if ($args.Count -gt 0) { [string]$args[0] } else { '' }
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$exitCode = 0
$summary = ''
try {
    switch ($command) {
        'checkdetail' {
            # 先清空:检查过程异常中断时,不能把上一次的结果留在文件里。
            # UI 用 last-check.txt 渲染逐项颜色、用退出码决定整体结论,
            # 两者一旦来自不同轮次,就会出现「逐项全绿、整体红」的误导画面。
            '' | Out-File -Encoding utf8 "$BASE\last-check.txt"
            $r = @(Invoke-CheckDetail)
            $r | Out-File -Encoding utf8 "$BASE\last-check.txt"
            $summary = (($r | ForEach-Object {
                if ($_ -match '^([^=]+)=(ok|warn|fail|skip)(?::.*)?$') { "$($Matches[1])=$($Matches[2])" }
            }) -join ' ')
            $r
        }
        'check'        { Invoke-Check }
        'status'       { Invoke-Status }
        'fix' {
            $r = @(Invoke-Fix)
            $r | Out-File -Encoding utf8 "$BASE\last-fix.txt"
            $r
        }
        'switch'       { Invoke-Switch $args[1] }
        'set-region'   { Invoke-SetRegion }
        'set-client'   { Set-ClientMode $args[1] }
        'get-client'   { Get-Client }
        'get-bound-ip' { Get-BoundIp }
        'set-bound-ip' { Set-BoundIp $args[1] }
        'get-flclash-controller' { Get-FlClashControllerSetting }
        'set-flclash-controller' { Set-FlClashControllerSetting $args[1] }
        'fingerprint'  { Get-Fingerprint }
        'cli-info'     { Get-CliInfo }
        'open-safe'    { Open-SafeUrl $args[1] }
        'snapshot-export' { Export-EncryptedSnapshot $args[1] $args[2] $args[3] }
        'snapshot-import' { Import-EncryptedSnapshot $args[1] $args[2] $args[3] }
        'diagnose-proxy' {
            $diagnosticArgs = if ($args.Count -gt 1) { @($args[1..($args.Count - 1)]) } else { @() }
            Invoke-ProxyDiagnostics $diagnosticArgs
        }
        'check-update' { Invoke-CheckUpdate }
        'update-now'   { Invoke-UpdateNow }
        'rules-status' { Invoke-RulesStatus }
        'get-check-config' {
            $config = Get-CheckConfig
            $payload = [ordered]@{ disabled = @($config.disabled); allowOptionalFailures = [bool]$config.allowOptionalFailures; logging = [bool]$config.logging }
            # 密钥不回显:这里只告诉设置界面「配没配」和阈值,
            # 让界面知道要显示哪一项,不去把用户的密钥读回屏幕。
            if ($null -ne $config.ipReputation) {
                $payload['ipReputation'] = [ordered]@{
                    url = [string]$config.ipReputation.url
                    configured = [bool](-not [string]::IsNullOrWhiteSpace([string]$config.ipReputation.url))
                    threshold = [double]$config.ipReputation.threshold
                    cacheDays = [int]$config.ipReputation.cacheDays
                }
            }
            [pscustomobject]$payload | ConvertTo-Json -Depth 4 -Compress
        }
        'set-check-config' {
            Set-CheckConfigFromJson $args[1]
            'OK:检查设置已保存'
        }
        'export-diagnostics' { Export-Diagnostics $args[1] }
        default        {
            $exitCode = 1
            "用法: claude-switch.ps1 checkdetail|status|fix|switch A|B|set-region|set-bound-ip <IPv4|auto|clear>|check-update|update-now|rules-status|get-check-config|set-check-config|export-diagnostics|fingerprint|cli-info|open-safe|diagnose-proxy|get-flclash-controller|set-flclash-controller"
        }
    }
} catch {
    $exitCode = 1
    Write-Error $_
} finally {
    $stopwatch.Stop()
    if ($command -ne 'diagnose-proxy') {
        Write-ClientLog $command $exitCode $stopwatch.ElapsedMilliseconds $summary
    }
}
exit $exitCode
