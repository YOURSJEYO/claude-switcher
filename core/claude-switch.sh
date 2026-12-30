#!/bin/bash
# Claude 账号切换器 - 核心脚本 (通用版)
# 用法: claude-switch.sh check | status | switch A|B|C|D | checkdetail | fix | set-region | update [--check|--auto] | diagnose-proxy
set -u
export LC_ALL=en_US.UTF-8

if [ "${1:-}" = "_support" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_SUPPORT'
import datetime
import json
import os
from pathlib import Path
import platform
import re
import sys
import tempfile
import zipfile


OPTIONAL = ("IP一致", "DNS", "WebRTC", "客户端语言", "ASN属性", "生态可达性")
ALL_CHECKS = ("代理内核", "TUN网卡", "出口IP", "IP一致", "时区", "地区", "IPv6", "DNS",
              "WebRTC", "保镖", "规则置顶", "客户端语言", "ASN属性", "生态可达性")
DEFAULTS = {"disabled": [], "allowOptionalFailures": False, "logging": True}
LOG_LIMIT = 512 * 1024


def fail():
    print("配置或诊断参数无效", file=sys.stderr)
    raise SystemExit(2)


def paths():
    home = Path.home()
    return home / ".claude-switcher", home / "Library/Logs/claude-switcher/client.log"


def validate(value):
    if not isinstance(value, dict) or set(value) - set(DEFAULTS):
        fail()
    result = dict(DEFAULTS)
    disabled = value.get("disabled", [])
    if (not isinstance(disabled, list)
            or any(not isinstance(item, str) or item not in OPTIONAL for item in disabled)
            or len(disabled) != len(set(disabled))):
        fail()
    result["disabled"] = [name for name in OPTIONAL if name in disabled]
    for key in ("allowOptionalFailures", "logging"):
        if key in value:
            if type(value[key]) is not bool:
                fail()
            result[key] = value[key]
    return result


def load_config():
    base, _ = paths()
    path = base / "checks.json"
    if not path.exists():
        return dict(DEFAULTS)
    try:
        with path.open(encoding="utf-8") as handle:
            value = json.load(handle)
    except (OSError, ValueError):
        fail()
    return validate(value)


def app_version():
    value = os.environ.get("CLAUDE_SWITCHER_VERSION", "").strip()
    if value and re.fullmatch(r"[A-Za-z0-9._-]{1,40}", value):
        return value
    base, _ = paths()
    try:
        value = (base / "version.txt").read_text(encoding="utf-8").strip()
    except OSError:
        value = ""
    return value if re.fullmatch(r"[A-Za-z0-9._-]{1,40}", value) else "unknown"


def write_log(args):
    config = load_config()
    if not config["logging"]:
        return
    if len(args) != 4 or not re.fullmatch(r"[a-z][a-z0-9-]{0,31}", args[0]):
        fail()
    if not re.fullmatch(r"\d{1,3}", args[1]) or not 0 <= int(args[1]) <= 255:
        fail()
    if not re.fullmatch(r"\d{1,12}", args[2]):
        fail()
    tokens = args[3].split()
    checks = {}
    for token in tokens:
        match = re.fullmatch(r"([A-Za-z0-9\u4e00-\u9fff]+)=(ok|warn|fail|skip)", token)
        if not match or match.group(1) not in ALL_CHECKS or match.group(1) in checks:
            fail()
        checks[match.group(1)] = match.group(2)
    summary = " ".join(name + "=" + checks[name] for name in ALL_CHECKS if name in checks)
    line = (datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
            + " version=" + app_version() + " command=" + args[0]
            + " exit=" + str(int(args[1])) + " duration_ms=" + str(int(args[2]))
            + ((" " + summary) if summary else "") + "\n")
    _, log_path = paths()
    log_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        os.chmod(log_path.parent, 0o700)
        if log_path.exists() and log_path.stat().st_size + len(line.encode("utf-8")) > LOG_LIMIT:
            os.replace(log_path, log_path.with_name("client.log.1"))
        with log_path.open("a", encoding="utf-8") as handle:
            os.chmod(log_path, 0o600)
            handle.write(line)
    except OSError:
        fail()


def recent_status():
    base, _ = paths()
    result = {}
    try:
        lines = (base / "last-check.txt").read_text(encoding="utf-8").splitlines()
    except OSError:
        lines = []
    for line in lines:
        match = re.fullmatch(r"([^=]+)=(ok|warn|fail|skip)(?::.*)?", line)
        if match and match.group(1) in ALL_CHECKS and match.group(1) not in result:
            result[match.group(1)] = match.group(2)
    return result


def safe_log_lines():
    _, log_path = paths()
    try:
        lines = log_path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return []
    allowed = re.compile(
        r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\+00:00 version=[A-Za-z0-9._-]+ "
        r"command=[a-z][a-z0-9-]{0,31} exit=\d{1,3} duration_ms=\d{1,12}"
        r"(?: (?:[A-Za-z0-9\u4e00-\u9fff]+=(?:ok|warn|fail|skip) ?)*)?")
    return [line for line in lines[-2000:] if allowed.fullmatch(line)]


def export_diagnostics(args):
    if len(args) != 1 or not args[0] or "\x00" in args[0]:
        fail()
    destination = Path(args[0]).expanduser()
    base, _ = paths()
    environment = {"schema_version": 1, "platform": platform.system(),
                   "app_version": app_version(),
                   "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")}
    try:
        destination.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(destination, "w", zipfile.ZIP_DEFLATED) as archive:
            for name, value in (("environment.json", environment),
                                ("recent-status.json", {"checks": recent_status()}),
                                ("checks.json", load_config())):
                archive.writestr(name, json.dumps(value, ensure_ascii=False, indent=2) + "\n")
            archive.writestr("client.log", "\n".join(safe_log_lines()) + "\n")
        os.chmod(destination, 0o600)
    except OSError:
        fail()
    print("OK:诊断日志已导出（不含 IP、凭据、账号或代理配置）")


def main(args):
    if not args:
        fail()
    action = args[0]
    if action == "config" and len(args) == 1:
        config = load_config()
        print("disabled=" + ",".join(config["disabled"]))
        print("allowOptionalFailures=" + str(int(config["allowOptionalFailures"])))
        print("logging=" + str(int(config["logging"])))
    elif action == "config-get" and len(args) == 1:
        print(json.dumps(load_config(), ensure_ascii=False))
    elif action == "config-set" and len(args) == 2:
        raw = args[1].encode("utf-8")
        if len(raw) > 16384:
            fail()
        try:
            config = validate(json.loads(raw.decode("utf-8")))
        except (ValueError, UnicodeError):
            fail()
        base, _ = paths()
        try:
            base.mkdir(parents=True, exist_ok=True, mode=0o700)
            fd, temporary = tempfile.mkstemp(prefix=".checks-", dir=base)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(config, handle, ensure_ascii=False, indent=2)
                handle.write("\n")
            os.chmod(temporary, 0o600)
            os.replace(temporary, base / "checks.json")
        except OSError:
            fail()
    elif action == "log":
        write_log(args[1:])
    elif action == "export-diagnostics":
        export_diagnostics(args[1:])
    else:
        fail()


if __name__ == "__main__":
    main(sys.argv[1:])
PY_SUPPORT
fi

# 随现有单脚本更新分发;在任何账号状态读写、审计/修复/启动之前分派。
if [ "${1:-}" = "diagnose-proxy" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_PROXY_DIAGNOSE'
"""Read-only transport diagnostics for an explicitly selected HTTP/SOCKS proxy."""
import argparse
import concurrent.futures
import ipaddress
import json
import math
import os
import subprocess
from urllib.parse import urlsplit


TARGETS = (
    ("anthropic_api", "https://api.anthropic.com/v1/models"),
    ("claude_web", "https://claude.ai/"),
)


def select_proxy(args, environ):
    if args.proxy is not None:
        value, source = args.proxy, "argument"
    elif args.config is not None:
        with open(args.config, encoding="utf-8") as handle:
            config = json.load(handle)
        if not isinstance(config, dict):
            raise ValueError("invalid config")
        value, source = config.get("proxy_url"), "config"
    else:
        value, source = environ.get("CLAUDE_SWITCHER_PROXY_URL"), "environment"
    if not isinstance(value, str) or not value.strip():
        raise ValueError("proxy required")
    value = value.strip()
    if any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value):
        raise ValueError("invalid proxy")
    parsed = urlsplit(value)
    if (parsed.scheme not in ("http", "https", "socks5", "socks5h")
            or not parsed.hostname or parsed.port is None
            or not 0 < parsed.port < 65536
            or parsed.path not in ("", "/") or parsed.query or parsed.fragment):
        raise ValueError("invalid proxy")
    try:
        loopback = ipaddress.ip_address(parsed.hostname).is_loopback
    except ValueError:
        loopback = parsed.hostname.lower() == "localhost"
    # Do not include proxy addresses, credentials, or private config paths in reports.
    public = {"scheme": parsed.scheme, "port": parsed.port,
              "host_scope": "loopback" if loopback else "remote",
              "authentication_configured": parsed.username is not None,
              "source": source}
    return value, public


def probe(name, url, proxy, environ):
    # -q ignores curlrc. Pass proxy credentials over stdin, never in argv/reports.
    quoted = proxy.replace("\\", "\\\\").replace('"', '\\"')
    config = 'proxy = "' + quoted + '"\n'
    args = ["curl", "-q", "--config", "-", "-sS", "-o", os.devnull,
            "--proto", "=https", "--noproxy", "", "--connect-timeout", "6",
            "--max-time", "12", "-w",
            "%{http_code}\t%{http_connect}\t%{ssl_verify_result}\t%{time_appconnect}\t%{time_total}",
            url]
    keep = {"PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
            "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE", "SYSTEMROOT"}
    clean_env = {k: v for k, v in environ.items() if k in keep}
    result = {"name": name, "url": url, "transport_reached": False,
              "access": "unknown"}
    try:
        process = subprocess.run(args, input=config, env=clean_env, capture_output=True,
                                 text=True, timeout=15)
        fields = process.stdout.strip().split()
        status, connect, verify = map(int, fields[:3])
        tls, elapsed = map(float, fields[3:5])
        if (not 0 <= status <= 599 or not 0 <= connect <= 599 or verify < 0
                or not math.isfinite(tls) or not math.isfinite(elapsed)
                or tls < 0 or elapsed < 0):
            raise ValueError("invalid probe metrics")
        reached = process.returncode == 0 and status > 0 and verify == 0 and tls > 0
        access = ("unauthenticated" if status == 401 else
                  "access_restricted" if status in (403, 407) else
                  "server_error" if status >= 500 else "http_response")
        result.update(curl_exit=process.returncode, http_status=status,
                      proxy_connect_status=connect, tls_verified=reached,
                      elapsed_seconds=elapsed, transport_reached=reached,
                      access=access if reached else "unknown")
    except subprocess.TimeoutExpired:
        result["error"] = "probe_timeout"
    except OSError:
        result["error"] = "curl_unavailable"
    except (ValueError, IndexError):
        result["error"] = "invalid_probe_output"
    return result


class DiagnosticParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse's default error can echo private URLs or paths from argv.
        raise ValueError("invalid arguments")


def main(argv=None, environ=None):
    parser = DiagnosticParser(description=__doc__)
    choice = parser.add_mutually_exclusive_group()
    choice.add_argument("--proxy", help="explicit proxy URL including a port")
    choice.add_argument("--config", help="private JSON file containing proxy_url")
    environ = os.environ if environ is None else environ
    report = {"schema_version": 1, "mode": "proxy_diagnostics",
              "scope": "unauthenticated_transport_only",
              "account_status": "not_evaluated", "leak_protection": "not_evaluated",
              "launch_allowed": None, "application_started": False,
              "system_modified": False}
    try:
        args = parser.parse_args(argv)
        proxy, public = select_proxy(args, environ)
    except (OSError, ValueError, TypeError):
        report.update(state="configuration_error", error="invalid_or_missing_proxy",
                      hint="Use --proxy, --config, or CLAUDE_SWITCHER_PROXY_URL; an explicit port is required.")
        print(json.dumps(report, ensure_ascii=False))
        return 2
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futures = [pool.submit(probe, name, url, proxy, environ) for name, url in TARGETS]
        checks = [f.result() for f in futures]
    reached = all(check["transport_reached"] for check in checks)
    report.update(proxy=public, checks=checks,
                  state="transport_reached" if reached else "transport_failed")
    print(json.dumps(report, ensure_ascii=False))
    return 0 if reached else 1


if __name__ == "__main__":
    raise SystemExit(main())
PY_PROXY_DIAGNOSE
fi

if [ "${1:-}" = "flclash-repair" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_FLCLASH_REPAIR'
import datetime
import json
import re
import secrets
import shutil
import sqlite3
import sys
from pathlib import Path


DOMAINS = (
    "claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
    "challenges.cloudflare.com", "datadoghq.com", "segment.io", "stripe.com",
    "stripe.network", "stripecdn.com", "intercom.io", "intercomcdn.com",
    "intercomassets.com",
)
PORTS = (3478, 5349, 19302)
REQUIRED_RULE_COLUMNS = {
    "id", "profile_id", "rule_action", "content", "rule_target",
    "rule_provider", "sub_rule", "no_resolve", "src", "order",
}


def fail(message):
    print(f"FAIL:{message}", file=sys.stderr)
    raise SystemExit(1)


def clean_scalar(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ('"', "'"):
        value = value[1:-1]
    if not value or re.search(r"[,\r\n\x00-\x1f]", value):
        fail("代理组名无效")
    return value


def select_group(config, configured):
    groups = []
    in_groups = False
    current = None
    for line in config.splitlines():
        if re.match(r"^proxy-groups:\s*(?:#.*)?$", line):
            in_groups = True
            continue
        if in_groups and re.match(r"^[A-Za-z_]", line):
            break
        if not in_groups:
            continue
        name = re.match(r"^\s*-\s*name:\s*(.+?)\s*$", line)
        if name:
            current = clean_scalar(name.group(1))
            continue
        if re.match(r"^\s*type:\s*select\s*$", line) and current:
            groups.append(current)
            current = None
    if configured in groups:
        return configured
    return groups[0] if groups else "GLOBAL"


def current_profile(home):
    import subprocess

    path = home / "shared_preferences.json"
    try:
        if path.is_file():
            values = json.loads(path.read_text(encoding="utf-8"))
            profile_id = values.get("flutter.currentProfileId")
        elif home.resolve() == (Path.home() / "Library/Application Support/com.follow.clash").resolve():
            # macOS Flutter preferences use CFPreferences, not shared_preferences.json.
            result = subprocess.run(
                ["/usr/bin/defaults", "read", "com.follow.clash", "flutter.config"],
                capture_output=True, text=True, timeout=5, check=True,
            )
            profile_id = json.loads(result.stdout).get("currentProfileId")
        else:
            fail("无法读取当前 Profile，已保留原配置")
        if type(profile_id) is not int or profile_id <= 0:
            fail("无法识别当前 Profile，已保留原配置")
        return profile_id
    except (OSError, ValueError, TypeError, AttributeError, subprocess.SubprocessError):
        fail("无法读取当前 Profile，已保留原配置")


def repair(home, configured):
    if not home.is_dir():
        fail("FlClash 配置目录不存在")
    database = home / "database.sqlite"
    config_path = home / "config.yaml"
    if not database.is_file() or not config_path.is_file():
        fail("缺少 FlClash 数据库或运行配置")
    profile_id = current_profile(home)
    config = config_path.read_text(encoding="utf-8")
    if not re.search(r"enhanced-mode:\s*[\"\']?fake-ip\b|fake-ip:\s*true\b", config, re.I):
        fail("请先在 FlClash 中启用 fake-IP，再执行修复")
    target = select_group(config, configured)
    backup = None
    try:
        with sqlite3.connect(database, timeout=5) as db:
            db.execute("PRAGMA busy_timeout=5000")
            version = db.execute("PRAGMA user_version").fetchone()[0]
            if version < 17 or version > 21:
                fail("FlClash 数据库版本不受支持，已保留原配置")
            columns = {row[1] for row in db.execute("PRAGMA table_info(rules)")}
            if not REQUIRED_RULE_COLUMNS.issubset(columns):
                fail("FlClash 规则表结构不受支持，已保留原配置")
            if not db.execute("SELECT 1 FROM profiles WHERE id=?", (profile_id,)).fetchone():
                fail("当前 Profile 不在数据库中，已保留原配置")
            stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
            backup = home / f".claude-switcher-backup-{stamp}-{secrets.token_hex(4)}.sqlite"
            db.execute("VACUUM INTO ?", (str(backup),))
        with sqlite3.connect(database, timeout=5) as db:
            db.execute("PRAGMA busy_timeout=5000")
            db.execute("BEGIN IMMEDIATE")
            try:
                for action, content in [("DOMAIN_SUFFIX", value) for value in DOMAINS] + [("DST_PORT", str(value)) for value in PORTS]:
                    exists = db.execute(
                        "SELECT 1 FROM rules WHERE profile_id=? AND rule_action=? AND content=? AND rule_target=?",
                        (profile_id, action, content, target),
                    ).fetchone()
                    if exists:
                        continue
                    while True:
                        rule_id = secrets.randbits(62)
                        if not db.execute("SELECT 1 FROM rules WHERE id=?", (rule_id,)).fetchone():
                            break
                    db.execute(
                        'INSERT INTO rules (id, profile_id, rule_action, content, rule_target, rule_provider, sub_rule, no_resolve, src, "order") '
                        "VALUES (?, ?, ?, ?, ?, NULL, NULL, 0, 0, NULL)",
                        (rule_id, profile_id, action, content, target),
                    )
                db.commit()
            except Exception:
                db.rollback()
                raise
        print(f"BACKUP={backup}")
    except SystemExit:
        raise
    except Exception as error:
        if backup and backup.exists():
            shutil.copyfile(backup, database)
        fail(f"写入 FlClash 规则失败:{type(error).__name__}")


def rollback(home, backup_name):
    backup = Path(backup_name).resolve()
    if backup.parent != home.resolve() or not backup.name.startswith(".claude-switcher-backup-") or backup.suffix != ".sqlite" or not backup.is_file():
        fail("回滚备份无效")
    database = home / "database.sqlite"
    try:
        for suffix in ("-wal", "-shm"):
            (home / f"database.sqlite{suffix}").unlink(missing_ok=True)
        shutil.copyfile(backup, database)
        print("OK:已回滚 FlClash 配置")
    except OSError as error:
        fail(f"回滚失败:{type(error).__name__}")


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "repair":
        repair(Path(sys.argv[2]), sys.argv[3])
        return
    if len(sys.argv) == 4 and sys.argv[1] == "rollback":
        rollback(Path(sys.argv[2]), sys.argv[3])
        return
    fail("用法: flclash-repair repair <配置目录> <代理组> | rollback <配置目录> <备份>")


if __name__ == "__main__":
    main()
PY_FLCLASH_REPAIR
fi

if [ "${1:-}" = "clash-rules" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_CLASH_RULES'
"""Install and verify the Clash Verge global script without trusting Merge.yaml text."""
import http.client
import ipaddress
import json
import os
import re
import shutil
import socket
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import urlsplit


DOMAINS = (
    "claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
    "challenges.cloudflare.com", "datadoghq.com", "segment.io", "stripe.com",
    "stripe.network", "stripecdn.com", "intercom.io", "intercomcdn.com",
    "intercomassets.com",
)
PORTS = (3478, 5349, 19302)
SCRIPT_BEGIN = "// >>> claude-switcher managed rules >>>"
SCRIPT_END = "// <<< claude-switcher managed rules <<<"
MERGE_BEGIN = "# >>> claude-switcher pinned rules >>>"
MERGE_END = "# <<< claude-switcher pinned rules <<<"


def fail(message):
    print("FAIL:" + message, file=sys.stderr)
    raise SystemExit(1)


def read_yaml_scalar(path, key):
    if not path.exists():
        return ""
    match = re.search(r"^" + re.escape(key) + r":[ \t]*(.*)$", read_text(path), re.M)
    if not match:
        return ""
    value = match.group(1).strip()
    if value.startswith('"'):
        return json.JSONDecoder().raw_decode(value)[0]
    if value.startswith("'"):
        match = re.fullmatch(r"'((?:[^']|'')*)'\s*(?:#.*)?", value)
        if not match:
            fail("无法读取 Clash 控制接口配置")
        return match.group(1).replace("''", "'")
    value = re.split(r"\s+#", value, maxsplit=1)[0].strip()
    if value in {"", "null", "~"}:
        return ""
    if value.startswith(("|", ">", "*", "&", "[", "{")):
        fail("Clash 控制接口需要普通标量配置")
    return value


def read_text(path):
    return path.read_bytes().decode("utf-8-sig")


def controller_config(clash_dir):
    for name in ("clash-verge.yaml", "verge.yaml"):
        path = clash_dir / name
        unix_path = read_yaml_scalar(path, "external-controller-unix")
        secret = read_yaml_scalar(path, "secret")
        if "\r" in secret or "\n" in secret:
            fail("Clash 控制接口密钥格式无效")
        if unix_path and hasattr(socket, "AF_UNIX"):
            if not os.path.isabs(unix_path):
                fail("Clash Unix socket 路径必须为绝对路径")
            # 生成的配置可能记着已失效的临时 socket(Clash Verge 重启后路径会变);
            # 依次探测配置路径与服务实际使用的用户级 socket,跳过已失效的残留文件
            candidates = [unix_path]
            if hasattr(os, "getuid"):
                candidates.append(
                    "/var/run/clash-verge-service/users/%d/verge-mihomo.sock" % os.getuid())
            for candidate in candidates:
                if not os.path.isabs(candidate) or not Path(candidate).exists():
                    continue
                probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    probe.settimeout(0.2)
                    probe.connect(candidate)
                except OSError:
                    continue
                finally:
                    probe.close()
                return ("unix", candidate, None), secret
        endpoint = read_yaml_scalar(path, "external-controller")
        if endpoint:
            if not endpoint.startswith(("http://", "https://")):
                endpoint = "http://" + endpoint
            parsed = urlsplit(endpoint)
            host = parsed.hostname
            if host in {"0.0.0.0", "::"}:
                host = "127.0.0.1" if host == "0.0.0.0" else "::1"
            if host != "localhost":
                try:
                    local = ipaddress.ip_address(host).is_loopback
                except ValueError:
                    local = False
                if not local:
                    fail("只允许验证本机 Clash 控制接口")
            if (parsed.scheme not in {"http", "https"} or not parsed.port
                    or parsed.username or parsed.password or parsed.path not in {"", "/"}
                    or parsed.query or parsed.fragment):
                fail("Clash 控制接口地址格式无效")
            return (parsed.scheme, host, parsed.port), secret
    fail("未找到本机 Clash 控制接口，无法验证内核规则")


def api_get(endpoint, secret, path):
    headers = {"Accept": "application/json"}
    if secret:
        headers["Authorization"] = "Bearer " + secret
    scheme, host, port = endpoint
    connection = None
    try:
        if scheme == "unix":
            connection = http.client.HTTPConnection("localhost", timeout=2)
            connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            connection.sock.settimeout(2)
            connection.sock.connect(host)
        else:
            cls = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
            connection = cls(host, port, timeout=2)
        # http.client connects directly; inherited proxy variables are never used.
        connection.request("GET", path, headers=headers)
        response = connection.getresponse()
        if response.status != 200:
            fail("Clash 内核接口未返回成功状态")
        data = response.read(2 * 1024 * 1024 + 1)
        if len(data) > 2 * 1024 * 1024:
            fail("Clash 内核接口响应过大")
        value = json.loads(data.decode("utf-8"))
        if not isinstance(value, dict):
            fail("Clash 内核接口返回格式异常")
        return value
    except (http.client.HTTPException, OSError, ValueError) as exc:
        fail("Clash 内核接口不可用(" + exc.__class__.__name__ + ")")
    finally:
        if connection:
            connection.close()


def selected_proxy(proxies, name, seen=None):
    seen = set() if seen is None else seen
    if name in seen:
        fail("代理组存在循环引用")
    seen.add(name)
    item = proxies.get(name)
    if not isinstance(item, dict):
        fail("代理组不存在:" + name)
    if "all" in item or "now" in item:
        current = item.get("now")
        if not current or current == name:
            fail("代理组没有可用的当前节点:" + name)
        return selected_proxy(proxies, current, seen)
    return item


def validate_group(state, group, policy):
    proxies = state.get("proxies", {}).get("proxies", {})
    if not isinstance(proxies, dict) or group in {"DIRECT", "REJECT", "GLOBAL", "PASS"}:
        fail("请选择实际的代理组")
    if not isinstance(proxies.get(group), dict) or "all" not in proxies[group]:
        fail("配置的代理组不存在")
    selected = selected_proxy(proxies, group)
    selected_type = str(selected.get("type", "")).lower()
    if selected_type in {"direct", "reject", "block"}:
        fail("代理组当前节点为直连或拒绝，请选择代理节点")
    if policy == "proxy" and selected.get("udp") is not True:
        fail("当前节点未确认支持 UDP，请更换节点或选择 reject 策略")


def norm(value):
    return re.sub(r"[\s()_-]+", "", str(value).upper()).replace("&&", ",")


def expected_rules():
    rules = [("port", p) for p in PORTS]
    rules.extend(("domain", d) for d in DOMAINS)
    return rules


def verify_runtime(clash_dir, group, policy, allow_global=False):
    base, secret = controller_config(clash_dir)
    mode = str(api_get(base, secret, "/configs").get("mode", "")).lower()
    if allow_global and mode == "global":
        proxies = api_get(base, secret, "/proxies").get("proxies", {})
        selected = selected_proxy(proxies, "GLOBAL")
        if str(selected.get("type", "")).lower() in {"", "direct", "pass", "reject", "rejectdrop", "block"}:
            fail("全局模式：GLOBAL 未选择代理节点")
        return "全局模式：流量走全局代理（不使用置顶规则）"
    if mode != "rule":
        fail("直连模式：置顶规则不生效" if mode == "direct" else "Clash 当前不是 rule 模式")
    state = {"rules": api_get(base, secret, "/rules"), "proxies": api_get(base, secret, "/proxies")}
    validate_group(state, group, policy)
    rules = state["rules"].get("rules")
    if not isinstance(rules, list):
        fail("Clash /rules 返回格式异常")
    expected = expected_rules()
    if len(rules) < len(expected):
        fail("运行中的规则数量不足")
    for index, (kind, value) in enumerate(expected):
        if kind == "port":
            rule = rules[index]
            target = "REJECT" if policy == "reject" else group
            payload = norm(rule.get("payload", "")) if isinstance(rule, dict) else ""
            if (not isinstance(rule, dict) or str(rule.get("type", "")).upper() != "AND"
                    or payload != "NETWORK,UDP,DSTPORT," + str(value)
                    or rule.get("proxy") != target
                    or (rule.get("extra") or {}).get("disabled") is True):
                fail("运行规则未按策略置顶:UDP/" + str(value))
        else:
            rule = rules[index]
            if (not isinstance(rule, dict)
                    or str(rule.get("type", "")).upper().replace("_", "-") not in {"DOMAIN-SUFFIX", "DOMAINSUFFIX"}
                    or str(rule.get("payload", "")).strip().lower() != value
                    or rule.get("proxy") != group
                    or (rule.get("extra") or {}).get("disabled") is True):
                fail("运行规则未按策略置顶:" + value)
    return f"规则模式：{len(DOMAINS)} 个域名、{len(PORTS)} 条 UDP 规则已置顶"


def rule_strings(group, policy):
    target = "REJECT" if policy == "reject" else group
    return ([f"AND,((NETWORK,UDP),(DST-PORT,{port})),{target}" for port in PORTS] +
            [f"DOMAIN-SUFFIX,{domain},{group}" for domain in DOMAINS])


def managed_block(group, policy):
    encoded = json.dumps(rule_strings(group, policy), ensure_ascii=False)
    group_json = json.dumps(group, ensure_ascii=False)
    return f"""{SCRIPT_BEGIN}
;(function () {{
  const originalMain = main;
  const pinnedRules = {encoded};
  const group = {group_json};
  main = function (config, ...args) {{
    const result = originalMain(config, ...args);
    if (!result || typeof result !== \"object\" || Array.isArray(result)) throw new Error(\"claude-switcher: original main must return a config object\");
    if (!Array.isArray(result[\"proxy-groups\"]) || !result[\"proxy-groups\"].some((item) => item && item.name === group)) throw new Error(\"claude-switcher: configured proxy group missing\");
    if (result.rules !== undefined && !Array.isArray(result.rules)) throw new Error(\"claude-switcher: rules must be an array\");
    result.rules = pinnedRules.concat((result.rules || []).filter((rule) => !pinnedRules.includes(rule)));
    return result;
  }};
}})();
{SCRIPT_END}"""


def script_text(path, group, policy):
    old = read_text(path) if path.exists() else ""
    block = managed_block(group, policy)
    if SCRIPT_BEGIN in old:
        if old.count(SCRIPT_BEGIN) != 1 or old.count(SCRIPT_END) != 1:
            fail("Script.js 中存在未闭合的 claude-switcher 管理块")
        pattern = re.compile(re.escape(SCRIPT_BEGIN) + r".*?" + re.escape(SCRIPT_END), re.S)
        if old.index(SCRIPT_END) < old.index(SCRIPT_BEGIN):
            fail("Script.js 中的管理块顺序无效")
        return pattern.sub(lambda _: block, old, count=1)
    if SCRIPT_END in old:
        fail("Script.js 中存在孤立的 claude-switcher 管理块")
    if not old.strip():
        old = "function main(config) { return config; }\n"
    match = re.search(r"function\s+main\s*\(", old)
    if not match:
        fail("现有 Script.js 没有可组合的 main(config)，已停止以免覆盖用户脚本")
    return old + ("" if old.endswith("\n") else "\n") + block + "\n"


def migrate_merge(path):
    if not path.exists():
        return None
    old = read_text(path)
    if MERGE_BEGIN not in old:
        if MERGE_END in old:
            fail("Merge.yaml 中存在孤立的 claude-switcher 管理块")
        return old
    if old.count(MERGE_BEGIN) != 1 or old.count(MERGE_END) != 1 or old.index(MERGE_END) < old.index(MERGE_BEGIN):
        fail("Merge.yaml 中存在未闭合的 claude-switcher 管理块")
    pattern = re.compile(r"(?ms)^[ \t]*" + re.escape(MERGE_BEGIN) + r"[ \t]*\r?\n.*?^[ \t]*" + re.escape(MERGE_END) + r"[ \t]*\r?\n?")
    new = pattern.sub("", old, count=1)
    return new


def write_changes(changes):
    changes = {path: data.encode("utf-8") for path, data in changes.items()
               if not path.exists() or path.read_bytes() != data.encode("utf-8")}
    originals, staged, replaced = {}, {}, []
    try:
        for path, data in changes.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            originals[path] = path.read_bytes() if path.exists() else None
            if path.exists():
                shutil.copy2(path, path.with_name(path.name + ".bak." + str(time.time_ns())))
            with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".claude-switcher-", delete=False) as handle:
                staged[path] = Path(handle.name)
                handle.write(data)
            if path.exists():
                staged[path].chmod(path.stat().st_mode & 0o777)
        for path, temp in staged.items():
            os.replace(temp, path)
            replaced.append(path)
    except OSError:
        for path in reversed(replaced):
            if originals[path] is None:
                path.unlink()
            else:
                path.write_bytes(originals[path])
        raise
    finally:
        for temp in staged.values():
            if temp.exists():
                temp.unlink()


def assess_probe(policy, expected_ip, output, exit_code):
    if exit_code != "0":
        return "fail:STUN 探测执行失败，未确认 UDP 出口"
    try:
        expected = ipaddress.IPv4Address(expected_ip)
    except ValueError:
        return "fail:未获取有效的 IPv4 出口，无法比对 STUN 结果"
    if output == "RESULT:NONE":
        if policy == "reject":
            return "ok:常见 STUN UDP 拒绝规则已验证，探测无响应"
        return "fail:STUN 无响应，无法确认 UDP 是否经过代理"
    if not output.startswith("RESULT:"):
        return "fail:STUN 探测结果格式异常"
    try:
        addresses = [ipaddress.IPv4Address(value) for value in output[7:].split(",")]
    except ValueError:
        return "fail:STUN 探测结果格式异常"
    if policy == "reject":
        return "fail:拒绝策略下仍收到 STUN 响应，请检查运行规则"
    if any(address != expected for address in addresses):
        return "fail:STUN 暴露了非代理出口地址"
    return "ok:STUN 仅返回代理出口地址"


def main():
    if len(sys.argv) < 5:
        fail("内部参数不足")
    action, clash_dir, base_dir, group = sys.argv[1:5]
    clash_dir = Path(clash_dir)
    base_dir = Path(base_dir)
    policy_path = base_dir / "webrtc-policy"
    policy = sys.argv[5] if len(sys.argv) > 5 else ""
    policy = policy or (read_text(policy_path).strip() if policy_path.exists() else "proxy")
    if policy not in {"proxy", "reject"}:
        fail("WEBRTC_POLICY 只能是 proxy 或 reject")
    if action == "policy":
        print(policy)
        return 0
    if action == "assess" and len(sys.argv) == 9:
        print(assess_probe(policy, *sys.argv[6:9]))
        return 0
    if action == "mode":
        base, secret = controller_config(clash_dir)
        print(str(api_get(base, secret, "/configs").get("mode", "")).lower())
        return 0
    if action == "status":
        print(verify_runtime(clash_dir, group, policy, allow_global=True))
        return 0
    if not group or any(char in group for char in ",\r\n"):
        fail("代理组名为空或包含规则分隔符")
    if action == "verify":
        verify_runtime(clash_dir, group, policy)
        print("OK:运行时规则已验证(" + policy + ")")
        return 0
    if action != "write":
        fail("未知内部动作")

    base, secret = controller_config(clash_dir)
    state = {"configs": api_get(base, secret, "/configs"),
             "proxies": api_get(base, secret, "/proxies")}
    if str(state["configs"].get("mode", "")).lower() != "rule":
        fail("Clash 当前不是 rule 模式")
    validate_group(state, group, policy)
    profiles = clash_dir / "profiles"
    script_path = profiles / "Script.js"
    merge_path = profiles / "Merge.yaml"
    new_script = script_text(script_path, group, policy)
    new_merge = migrate_merge(merge_path)
    changes = {script_path: new_script, policy_path: policy + "\n"}
    if new_merge is not None:
        changes[merge_path] = new_merge
    write_changes(changes)
    print("OK:全局脚本已写入(" + policy + ")")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, TypeError, AttributeError):
        fail("规则配置处理失败，未确认修复；请检查配置格式与权限")
PY_CLASH_RULES
fi

if [ "${1:-}" = "clash-party-ctl" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_CLASH_PARTY'
"""Inspect Clash Party (Mihomo Party) runtime controller and manage optional controller override."""
import http.client
import ipaddress
import json
import os
import re
import socket
import stat
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit


DOMAINS = (
    "claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
    "challenges.cloudflare.com", "datadoghq.com", "segment.io", "stripe.com",
    "stripe.network", "stripecdn.com", "intercom.io", "intercomcdn.com",
    "intercomassets.com",
)


def fail(message):
    print("FAIL:" + message, file=sys.stderr)
    raise SystemExit(1)


def read_text(path):
    return path.read_bytes().decode("utf-8-sig", errors="replace")


def read_yaml_scalar(path, key):
    if not path.is_file():
        return ""
    match = re.search(r"^[ \t]*" + re.escape(key) + r":[ \t]*(.*)$", read_text(path), re.M)
    if not match:
        return ""
    value = match.group(1).strip()
    if value.startswith('"'):
        try:
            return str(json.JSONDecoder().raw_decode(value)[0])
        except ValueError:
            return ""
    if value.startswith("'"):
        m = re.fullmatch(r"'((?:[^']|'')*)'\s*(?:#.*)?", value)
        return m.group(1).replace("''", "'") if m else ""
    value = re.split(r"\s+#", value, maxsplit=1)[0].strip()
    return "" if value in {"", "null", "~"} else value


def parse_controller_spec(raw):
    text = raw.strip()
    if not text or any(ord(ch) < 32 or ord(ch) == 127 for ch in text):
        return None
    if text.startswith("unix://"):
        text = text[7:]
    if text.startswith("/"):
        if not os.path.isabs(text):
            return None
        return ("unix", text, None), text
    if re.fullmatch(r"\d{1,5}", text):
        text = "127.0.0.1:" + text
    elif text.startswith("0.0.0.0:"):
        text = "127.0.0.1:" + text[8:]
    elif text.startswith("[::]:"):
        text = "[::1]:" + text[5:]
    elif text.startswith(":"):
        text = "127.0.0.1" + text
    url = text if text.startswith(("http://", "https://")) else ("http://" + text)
    try:
        parsed = urlsplit(url)
    except ValueError:
        return None
    if (parsed.scheme not in {"http", "https"} or not parsed.hostname or not parsed.port
            or not (1 <= parsed.port <= 65535) or parsed.username or parsed.password
            or parsed.path not in {"", "/"} or parsed.query or parsed.fragment):
        return None
    host = parsed.hostname
    if host != "localhost":
        try:
            if not ipaddress.ip_address(host).is_loopback:
                return None
        except ValueError:
            return None
    host_fmt = f"[{host}]" if ":" in host else host
    stored = f"{host_fmt}:{parsed.port}" if parsed.scheme == "http" else f"{parsed.scheme}://{host_fmt}:{parsed.port}"
    return (parsed.scheme, host, parsed.port), stored


def override_file(base_dir):
    return Path(base_dir) / "clash-party-controller.txt"


def read_override(base_dir):
    path = override_file(base_dir)
    if not path.is_file():
        return ""
    try:
        return path.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def probe_unix_socket(candidate):
    if not hasattr(socket, "AF_UNIX") or not os.path.isabs(candidate):
        return False
    try:
        st = os.stat(candidate)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    if hasattr(os, "getuid") and st.st_uid not in {os.getuid(), 0}:
        return False
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        sock.settimeout(0.3)
        sock.connect(candidate)
        return True
    except OSError:
        return False
    finally:
        sock.close()


def read_party_secret(party_dir):
    for rel in ("mihomo.yaml", "work/config.yaml"):
        secret = read_yaml_scalar(party_dir / rel, "secret")
        if secret and "\r" not in secret and "\n" not in secret:
            return secret
    return ""


def resolve_controller(party_dir, base_dir):
    secret = read_party_secret(party_dir)
    override = read_override(base_dir)
    if override and override != "auto":
        parsed = parse_controller_spec(override)
        if not parsed:
            return None, secret, "指定控制接口格式无效"
        endpoint, _ = parsed
        if endpoint[0] == "unix" and not probe_unix_socket(endpoint[1]):
            return None, secret, "指定 Unix socket 不可连接"
        return endpoint, secret, "override"

    sock_dir = Path(os.environ.get("CLAUDE_SWITCHER_PARTY_SOCK_DIR", "/tmp"))
    uid = os.getuid() if hasattr(os, "getuid") else None
    patterns = ([f"mihomo-party-{uid}-*.sock"] if uid is not None else []) + ["mihomo-party-*.sock"]
    seen = set()
    candidates = []
    for pat in patterns:
        for item in sock_dir.glob(pat):
            full = str(item)
            if full in seen:
                continue
            seen.add(full)
            try:
                mtime = item.stat().st_mtime
            except OSError:
                continue
            candidates.append((mtime, full))
    for _, candidate in sorted(candidates, reverse=True):
        if probe_unix_socket(candidate):
            return ("unix", candidate, None), secret, "ipc-socket"

    for rel in ("mihomo.yaml", "work/config.yaml"):
        cfg = party_dir / rel
        unix_cfg = read_yaml_scalar(cfg, "external-controller-unix")
        if unix_cfg and probe_unix_socket(unix_cfg):
            return ("unix", unix_cfg, None), secret, rel
        tcp_cfg = read_yaml_scalar(cfg, "external-controller")
        if tcp_cfg:
            parsed = parse_controller_spec(tcp_cfg)
            if parsed:
                return parsed[0], secret, rel

    return None, secret, "未发现可用控制接口"


def api_get(endpoint, secret, path):
    headers = {"Accept": "application/json"}
    if secret:
        headers["Authorization"] = "Bearer " + secret
    scheme, host, port = endpoint
    conn = None
    try:
        if scheme == "unix":
            conn = http.client.HTTPConnection("localhost", timeout=2)
            conn.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            conn.sock.settimeout(2)
            conn.sock.connect(host)
        else:
            cls = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
            conn = cls(host, port, timeout=2)
        conn.request("GET", path, headers=headers)
        resp = conn.getresponse()
        if resp.status != 200:
            raise OSError(f"HTTP {resp.status}")
        raw = resp.read(4 * 1024 * 1024 + 1)
        if len(raw) > 4 * 1024 * 1024:
            raise ValueError("response too large")
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("invalid payload")
        return data
    finally:
        if conn:
            conn.close()


def selected_leaf(proxies, name, seen=None):
    seen = set() if seen is None else seen
    if name in seen:
        return None
    seen.add(name)
    item = proxies.get(name)
    if not isinstance(item, dict):
        return None
    if "all" in item or "now" in item:
        nxt = item.get("now")
        if not nxt or nxt == name:
            return None
        return selected_leaf(proxies, nxt, seen)
    return item


def domain_rules_pinned(rules):
    if not isinstance(rules, list):
        return False
    remaining = set(DOMAINS)
    for item in rules:
        if not isinstance(item, dict):
            continue
        if (item.get("extra") or {}).get("disabled") is True:
            continue
        rtype = str(item.get("type", "")).upper().replace("_", "-")
        payload = str(item.get("payload", "")).strip().lower()
        target = str(item.get("proxy", "")).strip()
        if rtype in {"DOMAIN-SUFFIX", "DOMAINSUFFIX"} and payload in remaining:
            if target.upper() in {"", "DIRECT", "REJECT", "REJECT-DROP", "PASS"}:
                return False
            remaining.discard(payload)
            if not remaining:
                return True
            continue
        if rtype == "MATCH" or target.upper() == "DIRECT":
            if rtype in {"MATCH", "GEOIP", "GEOSITE", "RULE-SET"}:
                break
    return not remaining


def main(args):
    if not args:
        fail("缺少参数")
    action = args[0]
    if action == "get" and len(args) == 2:
        raw = read_override(args[1])
        if raw and raw != "auto":
            parsed = parse_controller_spec(raw)
            if parsed:
                print("controller=" + parsed[1])
                return 0
        print("controller=auto")
        return 0
    if action == "set" and len(args) == 3:
        base = Path(args[1])
        raw = args[2].strip()
        path = override_file(base)
        if not raw or raw == "auto":
            try:
                path.unlink()
            except FileNotFoundError:
                pass
            print("OK:Clash Party 控制接口改为自动发现")
            return 0
        parsed = parse_controller_spec(raw)
        if not parsed:
            fail("只接受本机端口或绝对路径 Unix socket，例如 9090、127.0.0.1:9090 或 /tmp/mihomo-party-501-1234.sock")
        _, stored = parsed
        base.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd, tmp = tempfile.mkstemp(prefix=".party-ctl-", dir=base)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(stored + "\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
        print("OK:Clash Party 控制接口已设为 " + stored)
        return 0
    if action in {"mode", "rules-status"} and len(args) == 3:
        party_dir, base_dir = Path(args[1]), Path(args[2])
        endpoint, secret, source = resolve_controller(party_dir, base_dir)
        override_set = bool(read_override(base_dir) and read_override(base_dir) != "auto")
        if endpoint is None:
            if action == "mode":
                return 1
            prefix = "override-unreachable" if override_set else "unverified"
            print(f"{prefix}:{source}")
            return 0
        try:
            configs = api_get(endpoint, secret, "/configs")
            mode = str(configs.get("mode", "")).strip().lower()
            if action == "mode":
                if mode:
                    print(mode)
                    return 0
                return 1
            if mode == "global":
                proxies = api_get(endpoint, secret, "/proxies").get("proxies", {})
                leaf = selected_leaf(proxies, "GLOBAL") if isinstance(proxies, dict) else None
                ltype = str((leaf or {}).get("type", "")).lower()
                if not leaf or ltype in {"", "direct", "pass", "reject", "rejectdrop", "block"}:
                    print("fail:全局模式但 GLOBAL 未选择有效代理节点")
                else:
                    print("ok:全局模式(全部流量走代理)")
                return 0
            if mode == "direct":
                print("fail:Clash Party 当前处于直连(direct)模式")
                return 0
            if mode == "rule":
                rules = api_get(endpoint, secret, "/rules").get("rules", [])
                if domain_rules_pinned(rules):
                    print(f"ok:内核规则已验证({len(DOMAINS)} 个生态域名已置顶)")
                else:
                    print("fallback:内核未见完整置顶规则")
                return 0
            print("unverified:未知运行模式")
            return 0
        except (http.client.HTTPException, OSError, ValueError) as exc:
            if action == "mode":
                return 1
            prefix = "override-unreachable" if override_set else "unverified"
            print(f"{prefix}:控制接口不可用({exc.__class__.__name__})")
            return 0
    fail("未知的 Clash Party 控制操作")


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
PY_CLASH_PARTY
fi

# ============ 安装时可配置项(安装程序会自动改写) ============
PROXY_MODE="clash-verge"       # 代理客户端: clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto
PROXY_GROUP="IpEqual"          # Clash 代理组名(安装时自动探测)
COUNTRY_TARGET="US"            # 目标出口国家(安装时按出口自动识别)
TZ_TARGET="America/New_York"   # 锁定时区,应与出口IP所在城市一致
LOCALE_TARGET="en_US"          # 锁定地区格式
# ============================================================

DATA="$HOME/Library/Application Support/Claude"
BASE="$HOME/.claude-switcher"
LOG="$HOME/Library/Logs/claude-switch.log"
CLASH_DIR="$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
CLASH_PARTY_DIR="$HOME/Library/Application Support/mihomo-party"
ROUTE_MISSED=""
KEEP_STAGED=0
mkdir -p "$BASE/accounts"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >>"$LOG"; }

CHECKS_DISABLED=""
ALLOW_OPTIONAL_FAILURES=0
load_check_config() {
    local config key value
    config=$("$0" _support config 2>/dev/null) || return 1
    while IFS='=' read -r key value; do
        case "$key" in
            disabled) CHECKS_DISABLED="$value" ;;
            allowOptionalFailures) ALLOW_OPTIONAL_FAILURES="$value" ;;
        esac
    done <<< "$config"
}
check_disabled() { case ",$CHECKS_DISABLED," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }
optional_failure() {
    [ "$ALLOW_OPTIONAL_FAILURES" = "1" ] || fails="$fails;$1"
}
optional_result() {
    local name="$1" state="$2" detail="${3:-}"
    if check_disabled "$name"; then
        echo "$name=skip:用户已禁用"
    elif [ "$state" = "fail" ] && [ "$ALLOW_OPTIONAL_FAILURES" = "1" ]; then
        echo "$name=warn:非关键失败已忽略${detail:+($detail)}"
    else
        echo "$name=$state${detail:+:$detail}"
    fi
}
log_result() {
    local started="$1" command="$2" rc="$3" summary="${4:-}"
    "$0" _support log "$command" "$rc" "$(( ($(date +%s) - started) * 1000 ))" "$summary" >/dev/null 2>&1 || true
}

# sing-box 的 TUN 地址与 DNS Fake-IP 池相互独立。仅查询系统状态，不发探测包。
# 与另一份同名函数保持一致，root 保镖不能 source 用户可写的核心脚本。
sing_box_tun() {
    local interfaces="$1" pids sockets dev dst route_info
    [[ "$interfaces" == *utun* ]] || return 1
    pids=$(pgrep -x sing-box 2>/dev/null) || return 1
    [ -n "$pids" ] || return 1
    # Darwin 的 utunN 对应内核控制套接字 unit N+1。兼容 pid 和 process:pid 两种列名。
    sockets=$(netstat -anv -f systm 2>/dev/null) || return 1
    dev=$(awk -v pids="$pids" '
        BEGIN { n=split(pids, ids, "\n"); for (i=1; i<=n; i++) owner[ids[i]]=1 }
        $1=="Proto" {
            pid=0
            for (i=1; i<=NF; i++) if ($i=="pid" || $i=="process:pid") pid=i
        }
        $1=="kctl" && pid && $NF=="com.apple.net.utun_control" {
            id=$pid; sub(/^.*:/, "", id)
            unit=$(NF-2)
            if (id ~ /^[1-9][0-9]*$/ && (id in owner) && unit ~ /^[1-9][0-9]*$/)
                print "utun" (unit-1)
        }' <<< "$sockets")
    [[ "$dev" =~ ^utun[0-9]+$ ]] || return 1
    awk -v dev="$dev:" '
        /^[^[:space:]]/ {
            up=($1==dev && /[<,]UP[,>]/ && /[<,]POINTOPOINT[,>]/ && /[<,]RUNNING[,>]/)
        }
        up && $1=="inet" && $2!="0.0.0.0" { found=1 }
        END { exit !found }' <<< "$interfaces" || return 1
    # 两个 IPv4 半区都要走同一接口，避免把空闲的 utun 当成接管默认路由。
    for dst in 9.9.9.9 149.112.112.112; do
        route_info=$(route -n get -inet "$dst" 2>/dev/null) || return 1
        awk -v dev="$dev" '
            $1=="interface:" { iface=$2 }
            $1=="flags:" { up=($0 ~ /[<,]UP[,>]/ && $0 !~ /REJECT|BLACKHOLE/) }
            END { exit !(iface==dev && up) }' <<< "$route_info" || return 1
    done
    printf '%s\n' "$dev"
}

SING_BOX_TUN=""
tun_up() {
    local interfaces
    SING_BOX_TUN=""
    interfaces=$(ifconfig 2>/dev/null) || return 1
    if grep -q 'inet 198\.18\.' <<< "$interfaces"; then return 0; fi
    [ "$PROXY_MODE" = "sing-box" ] || return 1
    SING_BOX_TUN=$(sing_box_tun "$interfaces") || return 1
    [ -n "$SING_BOX_TUN" ]
}

# 对非 Fake-IP TUN 分别核验系统 DNS 和业务域名的实际 IPv4 路由。
# 不读取代理配置、不打印地址；规则检查独立于可选的 DNS 探测。
sing_box_path() {
    python3 - "$SING_BOX_TUN" "$1" 2>/dev/null <<'PY_SING_BOX_PATH'
import ipaddress
import re
import subprocess
import sys
import time

device, check = sys.argv[1:]
deadline = time.monotonic() + 10
domains = ("claude.ai", "api.anthropic.com", "claudeusercontent.com")
fake = ipaddress.IPv4Network("198.18.0.0/15")


def run(*args):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError
    return subprocess.run(args, check=True, capture_output=True, text=True,
                          timeout=min(4, remaining)).stdout


def service_address(address):
    ip = ipaddress.IPv4Address(address)
    return ip in fake or (ip.is_global and not ip.is_multicast and not ip.is_reserved)


def via_tun(address, resolver=False):
    ip = ipaddress.IPv4Address(address)
    if ip.is_multicast or ip.is_unspecified or ip.is_loopback or ip.is_link_local or ip.is_reserved:
        return False
    if not resolver and not service_address(ip):
        return False
    info = run("route", "-n", "get", "-inet", str(ip))
    flags = re.search(r"flags:\s*<([^>]+)>", info)
    if not flags or re.findall(r"interface:\s*(\S+)", info) != [device]:
        return False
    flags = set(flags[1].split(","))
    return "UP" in flags and not flags.intersection({"REJECT", "BLACKHOLE"})


def verify_dns():
    # 只取普通查询使用的默认解析器和匹配三个服务域名的补充解析器。
    config = run("scutil", "--dns").split("DNS configuration (", 1)[0]
    resolvers = set()
    has_default = False
    for block in re.split(r"(?m)^resolver #\d+\s*$", config)[1:]:
        domain = re.search(r"(?m)^\s*domain\s*:\s*(\S+)", block)
        suffix = domain[1].lower().rstrip(".") if domain else ""
        if not suffix:
            has_default = True
        targets = [d for d in domains if not suffix or d == suffix or d.endswith("." + suffix)]
        if not targets:
            continue
        names = re.findall(r"nameserver\[\d+\]\s*:\s*(\S+)", block)
        if not names:
            return False
        if "if_index" in block and re.findall(r"if_index\s*:\s*\d+\s+\(([^)]+)\)", block) != [device]:
            return False
        resolvers.update((ns, targets[0]) for ns in names)
    if not has_default or not resolvers or not all(via_tun(ns, resolver=True) for ns, _ in resolvers):
        return False
    # dig 在 macOS 不一定使用系统的域名专用解析器，显式指定已核验的服务器。
    for ns, target in sorted(resolvers):
        answer = run("dig", "+short", "+time=2", "+tries=1", "@" + ns, target, "A")
        addresses = [a for a in answer.splitlines() if re.fullmatch(r"[0-9.]+", a)]
        if not addresses or not all(service_address(a) for a in addresses):
            return False
    return True


def verify_routes():
    for domain in domains:
        result = run("dscacheutil", "-q", "host", "-a", "name", domain)
        addresses = set(re.findall(r"(?m)^\s*ip_address:\s*(\S+)", result))
        if not addresses or not all(via_tun(a) for a in addresses):
            return False
    return True


try:
    passed = (verify_dns if check == "dns" else verify_routes)()
except (OSError, ValueError, subprocess.SubprocessError):
    passed = False
sys.exit(0 if passed else 1)
PY_SING_BOX_PATH
}

# 代理客户端显示名(供检查细节输出)
proxy_name() {
    case "$PROXY_MODE" in
        clash-verge)  echo "Clash Verge" ;;
        clash-party)  echo "Clash Party" ;;
        flclash)      echo "FlClash" ;;
        bettbox)      echo "Bettbox" ;;
        shadowrocket) echo "Shadowrocket" ;;
        sing-box)     echo "sing-box" ;;
        clashx)       echo "ClashX" ;;
        surge)        echo "Surge" ;;
        auto)         echo "代理客户端" ;;
        *)            echo "$PROXY_MODE" ;;
    esac
}

# 可 open -a 启动的客户端 App 名(sing-box/auto 无标准 App,返回空)
proxy_app_name() {
    case "$PROXY_MODE" in
        clash-verge)  echo "Clash Verge" ;;
        clash-party)
            if [ -d "/Applications/Mihomo Party.app" ] && [ ! -d "/Applications/Clash Party.app" ]; then
                echo "Mihomo Party"
            else
                echo "Clash Party"
            fi ;;
        flclash)      echo "FlClash" ;;
        bettbox)      echo "Bettbox" ;;
        shadowrocket) echo "Shadowrocket" ;;
        clashx)       echo "ClashX" ;;
        surge)        echo "Surge" ;;
        *)            echo "" ;;
    esac
}

# Shadowrocket 在 Mac 上表现为 VPN 配置;launchd/非图形环境下 scutil 可能查不到该行,此时以 TUN 判定为准(避免误杀)
shadowrocket_up() {
    nc=$(scutil --nc list 2>/dev/null)
    if echo "$nc" | grep -q 'com.liguangming.Shadowrocket'; then
        echo "$nc" | grep 'com.liguangming.Shadowrocket' | grep -q '(Connected)'
    else
        tun_up
    fi
}

# ClashX / ClashX Pro / ClashX Meta 的主可执行文件都在 .../Contents/MacOS/ClashX。
# 只按 -x ClashX 会漏掉 Pro/Meta，按小写 "clash" 又匹配不到大写主进程。
clashx_alive() {
    pgrep -f '/Contents/MacOS/ClashX' >/dev/null 2>&1 \
        || pgrep -x ClashX >/dev/null 2>&1 \
        || pgrep -x 'ClashX Pro' >/dev/null 2>&1 \
        || pgrep -x 'ClashX Meta' >/dev/null 2>&1
}

# Clash Party(原 Mihomo Party)内核通过 sidecar/mihomo* 启动并挂载 /tmp/mihomo-party-*.sock;
# 不匹配常驻 KeepAlive 的 party.mihomo.helper,避免客户端退出后误判在线。
clash_party_alive() {
    pgrep -f '/Contents/Resources/sidecar/mihomo' >/dev/null 2>&1 \
        || pgrep -f '/tmp/mihomo-party-.*\.sock' >/dev/null 2>&1 \
        || pgrep -f '/Application Support/mihomo-party/work' >/dev/null 2>&1
}

# 代理内核在线判定:按安装时识别的客户端分派;auto 时任一命中即活
proxy_alive() {
    case "$PROXY_MODE" in
        clash-verge)  pgrep -f verge-mihomo >/dev/null 2>&1 ;;
        clash-party)  clash_party_alive ;;
        flclash)      pgrep -f FlClashCore >/dev/null 2>&1 || pgrep -x FlClash >/dev/null 2>&1 ;;
        bettbox)      pgrep -f BettboxCore >/dev/null 2>&1 || pgrep -x Bettbox >/dev/null 2>&1 ;;
        shadowrocket) shadowrocket_up ;;
        sing-box)     pgrep -f sing-box >/dev/null 2>&1 ;;
        clashx)       clashx_alive ;;
        surge)        pgrep -f Surge >/dev/null 2>&1 ;;
        auto)         pgrep -f verge-mihomo >/dev/null 2>&1 || clash_party_alive || shadowrocket_up \
                      || pgrep -f sing-box >/dev/null 2>&1 \
                      || pgrep -f FlClashCore >/dev/null 2>&1 || pgrep -x FlClash >/dev/null 2>&1 \
                      || pgrep -f BettboxCore >/dev/null 2>&1 || pgrep -x Bettbox >/dev/null 2>&1 \
                      || clashx_alive \
                      || pgrep -f Surge >/dev/null 2>&1 ;;
        *)            pgrep -f verge-mihomo >/dev/null 2>&1 ;;
    esac
}

# Clash Party 控制接口与置顶规则探测:优先 IPC socket/配置端口核验模式与规则,不可达时回退 Fake-IP 行为检测
clash_party_ctl() {
    "${BASH:-/bin/bash}" "$0" clash-party-ctl "$@"
}
clash_party_mode() {
    clash_party_ctl mode "$CLASH_PARTY_DIR" "$BASE" 2>/dev/null
}
clash_party_rules_status() {
    local status detail
    status=$(clash_party_ctl rules-status "$CLASH_PARTY_DIR" "$BASE" 2>/dev/null || true)
    case "$status" in
        ok:*|fail:*)
            echo "$status"
            return 0 ;;
        fallback:*)
            if route_ok; then
                echo "ok:行为检测通过(${status#fallback:},建议在覆写中置顶全部生态域名)"
            else
                echo "fail:未命中(${ROUTE_MISSED# }),请在 Clash Party 覆写中添加 DOMAIN-SUFFIX 置顶规则"
            fi
            return 0 ;;
        override-unreachable:*)
            detail="${status#override-unreachable:}"
            echo "fail:指定的 Clash Party 控制接口不可达(${detail})"
            return 0 ;;
        *)
            detail="${status#unverified:}"
            if route_ok; then
                echo "ok:行为检测通过(控制接口未验证${detail:+:$detail})"
            else
                echo "fail:未命中(${ROUTE_MISSED# }),请在 Clash Party 中启用 Fake-IP 并添加置顶规则"
            fi
            return 0 ;;
    esac
}

# 单文件内嵌 Python 的隔离入口;策略从 WEBRTC_POLICY 或持久化文件读取。
clash_rules() {
    local action="$1"
    shift
    "${BASH:-/bin/bash}" "$0" clash-rules "$action" "$CLASH_DIR" "$BASE" "$PROXY_GROUP" "${WEBRTC_POLICY:-}" "$@"
}

# 只接受运行中内核加载的规则，不再用配置文本或 fake-ip 代替。
merge_ok() { clash_rules verify >/dev/null 2>&1; }
stun_ok() { merge_ok; }
# 当前 Clash 模式(rule/global/direct);读取失败返回空
clash_mode() { clash_rules mode 2>/dev/null; }

# 非 Clash 客户端以行为检测为准，不推断客户端内部的规则顺序。
route_ok() {
    ROUTE_MISSED=""
    if [ -n "${SING_BOX_TUN:-}" ]; then
        sing_box_path rules && return 0
        ROUTE_MISSED=" 无法确认三个服务域名的全部 IPv4 路由均经 sing-box TUN"
        return 1
    fi
    local d a
    for d in claude.ai api.anthropic.com claudeusercontent.com; do
        a=$(dig +short +time=3 +tries=1 "$d" 2>/dev/null | head -1)
        case "$a" in
            198.18.*) ;;
            *) ROUTE_MISSED="$ROUTE_MISSED $d" ;;
        esac
    done
    [ -z "$ROUTE_MISSED" ]
}

# 国家代码 → 默认 IANA 时区(cloudflare trace 等来源不带时区时使用)
default_tz_for() {
    case "$1" in
        US) echo America/New_York ;; JP) echo Asia/Tokyo ;; TW) echo Asia/Taipei ;;
        HK) echo Asia/Hong_Kong ;; SG) echo Asia/Singapore ;; GB) echo Europe/London ;;
        DE) echo Europe/Berlin ;; FR) echo Europe/Paris ;; KR) echo Asia/Seoul ;;
        AU) echo Australia/Sydney ;; CA) echo America/Toronto ;;
        *) echo America/New_York ;;
    esac
}

# 出口探测辅助:严格校验两位大写国家码与 IANA 时区格式
_geo_valid_country() {
    case "$1" in [A-Z][A-Z]) return 0 ;; *) return 1 ;; esac
}
_geo_valid_tz() {
    [[ "$1" =~ ^[A-Za-z_]+/[A-Za-z_]+(/[A-Za-z_]+)?$ ]]
}
_geo_json_field() {
    printf '%s\n' "$1" | sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}
_geo_diag_add() {
    GEO_DIAG="${GEO_DIAG:+$GEO_DIAG; }$1"
    if [ -n "${GEO_DIAG_FILE:-}" ]; then
        printf '%s\n' "$1" >>"$GEO_DIAG_FILE"
    fi
}
# 取一个源;失败把简短原因(HTTP 码/超时)记进诊断,不打印
_geo_fetch() {
    local out rc code
    _GEO_BODY=""
    out=$(curl -s --max-time 8 -w '\n%{http_code}' "$1" 2>/dev/null); rc=$?
    if [ "$rc" -ne 0 ]; then
        _geo_diag_add "$2 超时/连接失败"
        return 1
    fi
    if [ -z "$out" ]; then
        _geo_diag_add "$2 无响应"
        return 1
    fi
    code=$(printf '%s\n' "$out" | tail -n 1)
    case "$code" in
        200)
            _GEO_BODY=$(printf '%s\n' "$out" | sed '$d')
            return 0 ;;
        [0-9][0-9][0-9])
            _geo_diag_add "$2 HTTP $code"
            return 1 ;;
        *)
            # 没有 -w 状态行时按成功处理(兼容 curl 替身/中间层)
            _GEO_BODY="$out"
            return 0 ;;
    esac
}
# 记录一个成功源;首个成功源优先,后续来源国家不一致只告警
_geo_consider() {
    [ -z "$1" ] && return 0
    if [ -z "$_GEO_CC" ]; then
        _GEO_CC="$1"; _GEO_TZ="$2"; _GEO_SRC="$3"
    elif [ "$1" != "$_GEO_CC" ]; then
        printf 'WARN:出口国家不一致(%s=%s %s=%s),采用优先级更高的 %s\n' \
            "$_GEO_SRC" "$_GEO_CC" "$3" "$1" "$_GEO_SRC" >&2
    fi
}

# 多源出口探测:ipinfo → ipapi → ifconfig → cloudflare trace,成功源按此优先级取首个;
# 全部失败输出 "||",各源失败原因写入 GEO_DIAG_FILE(命令替换会丢子 shell 变量)。
geo_lookup() {
    local cc tz loc
    local _GEO_BODY="" _GEO_CC="" _GEO_TZ="" _GEO_SRC=""
    GEO_DIAG=""

    if _geo_fetch "https://ipinfo.io/json" ipinfo; then
        cc=$(_geo_json_field "$_GEO_BODY" country)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ipinfo
        else
            _geo_diag_add "ipinfo 国家字段无效"
        fi
    fi

    if _geo_fetch "https://ipapi.co/json/" ipapi; then
        cc=$(_geo_json_field "$_GEO_BODY" country_code)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ipapi
        else
            _geo_diag_add "ipapi 国家字段无效"
        fi
    fi

    if _geo_fetch "https://ifconfig.co/json" ifconfig; then
        cc=$(_geo_json_field "$_GEO_BODY" country_iso)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ifconfig
        else
            _geo_diag_add "ifconfig 国家字段无效"
        fi
    fi

    if _geo_fetch "https://www.cloudflare.com/cdn-cgi/trace" cloudflare; then
        loc=$(printf '%s\n' "$_GEO_BODY" | tr -d '\r' | sed -n 's/^loc=\([A-Za-z][A-Za-z]\)$/\1/p' | head -n 1 | tr 'a-z' 'A-Z')
        if _geo_valid_country "$loc"; then
            _geo_consider "$loc" "$(default_tz_for "$loc")" cloudflare
        else
            _geo_diag_add "cloudflare loc 无效"
        fi
    fi

    if [ -z "$_GEO_CC" ]; then
        printf '||\n'
        return 1
    fi
    printf '%s|%s|%s\n' "$_GEO_CC" "$_GEO_TZ" "$_GEO_SRC"
    return 0
}

# 国家代码 → 地区格式映射(未收录的国家回退 en_US)
locale_for() {
    case "$1" in
        US) echo en_US ;; JP) echo ja_JP ;; TW) echo zh_TW ;; HK) echo zh_HK ;;
        SG) echo en_SG ;; GB) echo en_GB ;; DE) echo de_DE ;; FR) echo fr_FR ;;
        KR) echo ko_KR ;; AU) echo en_AU ;; CA) echo en_CA ;; *) echo en_US ;;
    esac
}

# 从单个 ASN 查询 JSON 响应中提取规范化的 "ASxxxx Org" / "Org"(不含控制字符或 IP)
_asn_extract_org() {
    local src="$1" body="$2"
    printf '%s' "$body" | "${CLAUDE_SWITCHER_PYTHON:-python3}" -c '
import json, re, sys
src = sys.argv[1]
raw = sys.stdin.read()
try:
    data = json.loads(raw)
except Exception:
    raise SystemExit(1)
if not isinstance(data, dict):
    raise SystemExit(1)
def clean(v):
    if v is None or isinstance(v, (bool, dict, list)):
        return ""
    return re.sub(r"[\r\n\x00-\x1f\x7f]+", " ", str(v)).strip()
def fmt(asn, org):
    asn = clean(asn)
    org = clean(org)
    if asn:
        m = re.fullmatch(r"(?:AS)?(\d+)", asn, re.I)
        asn = ("AS" + m.group(1)) if m else ""
    if asn and org:
        if org.upper().startswith(asn.upper()):
            return org
        return asn + " " + org
    return org or asn
res = ""
if src == "ipinfo":
    res = clean(data.get("org"))
elif src == "ipapi":
    if not data.get("error"):
        res = fmt(data.get("asn"), data.get("org"))
elif src == "ip.sb":
    res = fmt(data.get("asn"), data.get("asn_organization") or data.get("organization") or data.get("isp"))
elif src == "ipwho.is":
    if data.get("success", True) is not False:
        conn = data.get("connection")
        if isinstance(conn, dict):
            res = fmt(conn.get("asn"), conn.get("org") or conn.get("isp"))
if not res:
    raise SystemExit(1)
print(res)
' "$src" 2>/dev/null
}

# 多源 ASN 查询:ipinfo → ipapi → ip.sb → ipwho.is,首个成功即停;
# 代理路径未就绪时不发外部探测;结果写入 ASN_ORG,脱敏原因写入 ASN_REASON(不含 IP/正文)
asn_lookup() {
    local spec src url out rc code body parsed
    ASN_ORG=""
    ASN_REASON=""
    if ! proxy_alive || ! tun_up; then
        ASN_REASON="代理路径未就绪"
        return 1
    fi
    for spec in \
        "ipinfo|https://ipinfo.io/json" \
        "ipapi|https://ipapi.co/json/" \
        "ip.sb|https://api.ip.sb/geoip" \
        "ipwho.is|https://ipwho.is/"; do
        src="${spec%%|*}"
        url="${spec#*|}"
        out=$(curl -s -A 'claude-switcher/1.0' --max-time 6 -w '\n%{http_code}' "$url" 2>/dev/null); rc=$?
        if [ "$rc" -ne 0 ]; then
            ASN_REASON="${ASN_REASON:+$ASN_REASON; }${src}:超时/不可达"
            continue
        fi
        if [ -z "$out" ]; then
            ASN_REASON="${ASN_REASON:+$ASN_REASON; }${src}:空响应"
            continue
        fi
        code=$(printf '%s\n' "$out" | tail -n 1)
        case "$code" in
            200)
                body=$(printf '%s\n' "$out" | sed '$d') ;;
            000)
                ASN_REASON="${ASN_REASON:+$ASN_REASON; }${src}:超时/不可达"
                continue ;;
            [0-9][0-9][0-9])
                ASN_REASON="${ASN_REASON:+$ASN_REASON; }${src}:HTTP ${code}"
                continue ;;
            *)
                body="$out" ;;
        esac
        parsed=$(_asn_extract_org "$src" "$body")
        if [ -n "$parsed" ]; then
            ASN_ORG="$parsed"
            return 0
        fi
        ASN_REASON="${ASN_REASON:+$ASN_REASON; }${src}:无ASN字段"
    done
    return 1
}

# IP 审查:记录出口IP并统计最近48h内不同IP个数(账号画像风险指标)
iphist_count() {
    [ -z "$1" ] && { echo 0; return; }
    local HIST="$BASE/iphistory.log"
    local now=$(date +%s)
    echo "$1 $now" >>"$HIST"
    # 裁掉48小时(172800秒)以前的记录
    awk -v cutoff=$((now-172800)) '$2>=cutoff' "$HIST" > "$HIST.tmp" && mv "$HIST.tmp" "$HIST"
    # 统计48h内不同IP个数
    awk '{print $1}' "$HIST" | sort -u | wc -l | tr -d ' '
}

# 识别常见有线/无线主网络服务(排除默认启用但未插线的桥接/蓝牙/移动热点等伪服务)
_ipv6_is_lan_wlan_service() {
    case "$1" in
        *"Thunderbolt Bridge"*|*"Bluetooth"*|*"FireWire"*|*"iPhone"*|*"iPad"*) return 1 ;;
        *Wi-Fi*|*AirPort*|*Ethernet*|*LAN*|*"以太网"*|*"局域网"*|*"无线局域网"*) return 0 ;;
        *) return 1 ;;
    esac
}

# 扫描 macOS 网络服务的 IPv6 状态(检查、修复与安装器保持一致):
# 优先取当前实际活跃(已分配 IPv4/Router/非 none 的 IPv6)的服务,兼容仅以太网 Mac 与双连接场景;
# 无活跃连接时回退已启用的以太网/Wi-Fi 服务;完全查不到服务时返回非零以保持 Fail-Closed。
_ipv6_scan() {
    _IPV6_SCAN_STATE=""
    _IPV6_OPEN_SERVICES=()
    local raw_list line info v6_line ip4 router4 ip6 is_active is_off joined s
    local active_all=() active_on=() active_off=()
    local fallback_all=() fallback_on=() fallback_off=()
    local chosen_on=() chosen_off=()
    raw_list=$(networksetup -listallnetworkservices 2>/dev/null || true)
    if printf '%s\n' "$raw_list" | grep -qi '^IPv6:'; then
        if printf '%s\n' "$raw_list" | grep -qi '^IPv6:[[:space:]]*off'; then
            _IPV6_SCAN_STATE="ok:已关闭"
            return 0
        fi
        _IPV6_SCAN_STATE="fail:未关闭"
        _IPV6_OPEN_SERVICES=("Wi-Fi")
        return 0
    fi
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in
            ''|'An asterisk ('*|'*'*|'** Error:'*) continue ;;
        esac
        info=$(networksetup -getinfo "$line" 2>/dev/null || true)
        v6_line=$(printf '%s\n' "$info" | grep -i '^IPv6:' | head -n 1)
        [ -n "$v6_line" ] || continue
        ip4=$(printf '%s\n' "$info" | sed -n 's/^IP address:[[:space:]]*//p' | head -n 1)
        router4=$(printf '%s\n' "$info" | sed -n 's/^Router:[[:space:]]*//p' | head -n 1)
        ip6=$(printf '%s\n' "$info" | sed -n 's/^IPv6 IP address:[[:space:]]*//p' | head -n 1)
        is_active=0; is_off=0
        if { [ -n "$ip4" ] && [ "$ip4" != "none" ] && [ "$ip4" != "(null)" ]; } \
            || { [ -n "$router4" ] && [ "$router4" != "none" ] && [ "$router4" != "(null)" ]; } \
            || { [ -n "$ip6" ] && [ "$ip6" != "none" ] && [ "$ip6" != "(null)" ]; }; then
            is_active=1
        fi
        if printf '%s\n' "$v6_line" | grep -qi '^IPv6:[[:space:]]*off'; then
            is_off=1
        fi
        if [ "$is_active" -eq 1 ]; then
            active_all+=("$line")
            if [ "$is_off" -eq 1 ]; then active_off+=("$line"); else active_on+=("$line"); fi
        fi
        if _ipv6_is_lan_wlan_service "$line"; then
            fallback_all+=("$line")
            if [ "$is_off" -eq 1 ]; then fallback_off+=("$line"); else fallback_on+=("$line"); fi
        fi
    done <<< "$raw_list"

    if [ "${#active_all[@]}" -gt 0 ]; then
        [ "${#active_on[@]}" -gt 0 ] && chosen_on=("${active_on[@]}")
        [ "${#active_off[@]}" -gt 0 ] && chosen_off=("${active_off[@]}")
    elif [ "${#fallback_all[@]}" -gt 0 ]; then
        [ "${#fallback_on[@]}" -gt 0 ] && chosen_on=("${fallback_on[@]}")
        [ "${#fallback_off[@]}" -gt 0 ] && chosen_off=("${fallback_off[@]}")
    else
        _IPV6_SCAN_STATE="fail:无法判断(未识别到网络服务)"
        return 1
    fi

    joined=""
    if [ "${#chosen_on[@]}" -gt 0 ]; then
        _IPV6_OPEN_SERVICES=("${chosen_on[@]}")
        for s in "${chosen_on[@]}"; do joined="${joined:+$joined, }$s"; done
        _IPV6_SCAN_STATE="fail:未关闭($joined)"
        return 0
    fi
    for s in "${chosen_off[@]}"; do joined="${joined:+$joined, }$s"; done
    _IPV6_SCAN_STATE="ok:已关闭($joined)"
    return 0
}

ipv6_status() {
    _ipv6_scan >/dev/null 2>&1 || true
    echo "${_IPV6_SCAN_STATE:-fail:无法判断(未识别到网络服务)}"
}

# ---------- 安全检查 ----------
check() {
    load_check_config || { echo "FAIL:检查配置无效，请恢复默认设置"; return 1; }
    fails=""

    proxy_alive || fails="$fails;代理内核未运行"
    tun_up || fails="$fails;TUN网卡不在线"

    trace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    ip=$(echo "$trace" | grep '^ip=' | cut -d= -f2)
    loc=$(echo "$trace" | grep '^loc=' | cut -d= -f2)
    [ "$loc" = "$COUNTRY_TARGET" ] || fails="$fails;出口IP异常(${ip:-无}/${loc:-未知},期望$COUNTRY_TARGET)"
    ipwarn=""
    if ! check_disabled "IP一致"; then
        lastip=""; [ -f "$BASE/lastip" ] && lastip=$(cat "$BASE/lastip")
        if [ -n "$ip" ] && [ -n "$lastip" ] && [ "$ip" != "$lastip" ]; then
            ipwarn="注意:出口IP与上次不同($lastip -> $ip)"
        fi
        [ -n "$ip" ] && echo "$ip" > "$BASE/lastip"

        # IP 审查:48h 内出口 IP 变化 ≥3 次追加警告(只 warn 不 fail)
        ipn=$(iphist_count "$ip")
        if [ "$ipn" -ge 3 ] 2>/dev/null; then
            ipwarn="${ipwarn:+$ipwarn; }注意:48h内出口IP变化${ipn}次,账号画像有风险,建议固定节点"
        fi
    fi

    tz=$(readlink /etc/localtime 2>/dev/null)
    [ "$tz" = "/var/db/timezone/zoneinfo/$TZ_TARGET" ] || fails="$fails;时区异常($tz)"

    locale=$(defaults read -g AppleLocale 2>/dev/null)
    [ "$locale" = "$LOCALE_TARGET" ] || fails="$fails;地区异常($locale)"

    if declare -F ipv6_status >/dev/null 2>&1; then
        v6_state=$(ipv6_status)
        case "$v6_state" in
            ok:*) ;;
            fail:*) fails="$fails;IPv6:${v6_state#fail:}" ;;
            *) fails="$fails;IPv6:无法判断" ;;
        esac
    else
        v6=$(networksetup -getinfo Wi-Fi 2>/dev/null | grep -i '^IPv6:')
        echo "$v6" | grep -qi 'off' || fails="$fails;IPv6未关闭"
    fi

    if ! check_disabled "DNS"; then
        if [ -n "${SING_BOX_TUN:-}" ]; then
            sing_box_path dns || optional_failure "无法验证 sing-box TUN 的 DNS 路径"
        else
            dnsip=$(dig +short +time=3 +tries=1 claude.ai 2>/dev/null | head -1)
            case "$dnsip" in
                198.18.*) ;;
                *) optional_failure "DNS未走隧道" ;;
            esac
        fi
    fi

    if ! check_disabled "WebRTC"; then
        wr=$(webrtc_status "$ip")
        case "$wr" in fail:*) optional_failure "WebRTC:${wr#fail:}" ;; esac
    fi

    guard_state=$(bodyguard_status)
    case "$guard_state" in
        ok:*) ;;
        fail:*) fails="$fails;保镖:${guard_state#fail:}" ;;
        *) fails="$fails;保镖:状态无法验证" ;;
    esac

    # 置顶规则:Clash Verge 验证运行内核;Clash Party 优先查内核模式/规则并回退行为检测;其他客户端看行为检测
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        [ "$(clash_mode)" = "global" ] || merge_ok || fails="$fails;运行中置顶规则未验证"
    elif [ "$PROXY_MODE" = "clash-party" ]; then
        cp_rule=$(clash_party_rules_status)
        case "$cp_rule" in
            ok:*) ;;
            fail:*) fails="$fails;置顶规则:${cp_rule#fail:}" ;;
            *) fails="$fails;置顶规则:状态无法验证" ;;
        esac
    else
        route_ok || fails="$fails;置顶规则未验证(${ROUTE_MISSED# })"
    fi

    if ! check_disabled "客户端语言"; then
        defaults read com.anthropic.claudefordesktop AppleLanguages 2>/dev/null | grep -q 'en-US' || {
            syslang=$(defaults read -g AppleLanguages 2>/dev/null | sed -n '2p' | tr -d ' ,"')
            [[ "$syslang" == en* ]] || optional_failure "客户端语言为中文"
        }
    fi

    if ! check_disabled "生态可达性"; then
        r1=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' https://claude.ai/ 2>/dev/null)
        r2=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' https://api.anthropic.com/v1/models 2>/dev/null)
        { [ "$r1" = "000" ] || [ "$r2" = "000" ]; } && optional_failure "Anthropic生态不可达($r1/$r2)"
    fi

    if [ -n "$fails" ]; then
        echo "FAIL:${fails#;}"
        return 1
    fi
    echo "OK:$ip${ipwarn:+|$ipwarn}"
    return 0
}

# WebRTC/STUN 探测:返回 RESULT:ip,ip 或 RESULT:NONE 或空
webrtc_test() {
    python3 "$BASE/stun-probe.py" 2>/dev/null
}

# 日常检查与修复共用此判断。先确认规则，再允许探测，避免向已知直连路径发包。
webrtc_status() {
    local verified result probe_rc assessment mode leak wips w
    if [ "$PROXY_MODE" = "clash-verge" ] || [ "$PROXY_MODE" = "clash-party" ]; then
        if [ "$PROXY_MODE" = "clash-verge" ]; then
            mode=$(clash_mode)
        else
            mode=$(clash_party_mode || true)
        fi
        # 全局模式不经过规则匹配,直接按"STUN 结果是否等于当前出口"判断
        if [ "$mode" = "global" ]; then
            result=$(webrtc_test)
            probe_rc=$?
            [ "$probe_rc" -ne 0 ] && { echo "fail:STUN 探测执行失败，未确认 UDP 出口"; return; }
            case "$result" in
                RESULT:NONE) echo "warn:UDP 无响应,全局模式下无法验证(可能已被节点拦截)" ;;
                RESULT:*)
                    leak=""
                    wips=${result#RESULT:}
                    OLDIFS=$IFS; IFS=','
                    for w in $wips; do [ -n "$1" ] && [ "$w" != "$1" ] && leak="$leak $w"; done
                    IFS=$OLDIFS
                    if [ -n "$leak" ]; then
                        echo "fail:暴露非代理IP:${leak# }"
                    else
                        echo "ok:仅暴露代理出口IP(全局模式)"
                    fi ;;
                *) echo "fail:STUN 探测结果格式异常" ;;
            esac
            return
        fi
        if [ "$mode" = "direct" ]; then
            echo "fail:Clash Party 当前处于直连(direct)模式，未发送 STUN 探测"
            return
        fi
        if [ "$PROXY_MODE" = "clash-verge" ]; then
            if ! verified=$(clash_rules verify 2>&1); then
                echo "fail:运行规则未验证:${verified#FAIL:}"
                return
            fi
        fi
    fi
    result=$(webrtc_test)
    probe_rc=$?
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        assessment=$(clash_rules assess "$1" "$result" "$probe_rc" 2>/dev/null)
    elif [ "$PROXY_MODE" = "flclash" ]; then
        # FlClash 规则由本工具写入，因此允许用户显式选择 reject；默认仍按 proxy 评估。
        local flclash_policy="${WEBRTC_POLICY:-}"
        if [ -z "$flclash_policy" ] && [ -r "$BASE/webrtc-policy" ]; then
            flclash_policy=$(cat "$BASE/webrtc-policy" 2>/dev/null)
        fi
        case "$flclash_policy" in
            reject) assessment=$(WEBRTC_POLICY=reject clash_rules assess "$1" "$result" "$probe_rc" 2>/dev/null) ;;
            *) assessment=$(WEBRTC_POLICY=proxy clash_rules assess "$1" "$result" "$probe_rc" 2>/dev/null) ;;
        esac
    else
        # 其他客户端的规则由用户管理，不能把 reject 的无响应视为已验证。
        assessment=$(WEBRTC_POLICY=proxy clash_rules assess "$1" "$result" "$probe_rc" 2>/dev/null)
    fi
    case "$assessment" in
        ok:*|warn:*|fail:*) echo "$assessment" ;;
        *) echo 'fail:无法评估 STUN 结果' ;;
    esac
}

# 保镖脚本由 root 安装，MODE 在安装时写死。核心切客户端后必须检测模式一致性，
# 否则旧保镖可能按错误的代理进程状态关闭 Claude，单看 launchctl 在线会误报成功。
bodyguard_status() {
    if ! launchctl print system/local.claude-bodyguard >/dev/null 2>&1; then
        echo 'fail:未安装'
        return
    fi
    local guard="/Library/Application Support/claude-switcher/claude-bodyguard.sh"
    if [ ! -r "$guard" ]; then
        echo 'fail:守护脚本不可读或缺失(请重新运行安装器)'
        return
    fi
    local guard_mode
    guard_mode=$(sed -n 's/^MODE="\([^"]*\)".*/\1/p' "$guard" | head -1)
    if [ -z "$guard_mode" ]; then
        echo 'fail:守护模式无法识别(请重新运行安装器)'
        return
    fi
    if [ "$guard_mode" != "$PROXY_MODE" ]; then
        echo "fail:客户端不一致(核心=$PROXY_MODE,保镖=$guard_mode;请重新运行安装器同步)"
        return
    fi
    if [ -n "${SING_BOX_TUN:-}" ] && ! grep -q '^sing_box_tun() {' "$guard"; then
        echo 'fail:旧保镖无法识别此 sing-box TUN，请重新运行新版安装器同步'
        return
    fi
    local lastkill
    lastkill=$(tail -1 "$HOME/Library/Logs/claude-bodyguard.log" 2>/dev/null | cut -c1-40)
    echo "ok:${lastkill:-待命}"
}

# 逐项输出检查结果(供UI使用): 名称=ok|fail:细节
checkdetail() {
    load_check_config || { echo "检查配置无效，请恢复默认设置"; return 1; }
    if proxy_alive; then
        case "$PROXY_MODE" in
            shadowrocket) echo '代理内核=ok:Shadowrocket 已连接' ;;
            *) echo "代理内核=ok:$(proxy_name) 运行中" ;;
        esac
    else
        echo "代理内核=fail:$(proxy_name) 未运行"
    fi
    if tun_up; then
        if [ -n "$SING_BOX_TUN" ]; then echo 'TUN网卡=ok:已核实 sing-box 接口及 IPv4 路由'
        else echo 'TUN网卡=ok'; fi
    elif [ "$PROXY_MODE" = "sing-box" ]; then
        echo 'TUN网卡=fail:无法确认 sing-box 持有的 TUN 及其 IPv4 路由'
    else
        echo 'TUN网卡=fail:不在线'
    fi
    trace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    ip=$(echo "$trace" | grep '^ip=' | cut -d= -f2)
    loc=$(echo "$trace" | grep '^loc=' | cut -d= -f2)
    if [ "$loc" = "$COUNTRY_TARGET" ]; then echo "出口IP=ok:$ip/$loc"; else echo "出口IP=fail:${ip:-无}/${loc:-未知}(期望$COUNTRY_TARGET)"; fi
    if check_disabled "IP一致"; then
        optional_result "IP一致" ok
    else
        lastip=""; [ -f "$BASE/lastip" ] && lastip=$(cat "$BASE/lastip")
        ipst=""; ipdt=""
        if [ -z "$ip" ]; then ipst="fail"; ipdt="未获取到出口IP"
        elif [ -z "$lastip" ]; then ipst="ok"; ipdt="首次记录"
        elif [ "$ip" = "$lastip" ]; then ipst="ok"
        else ipst="warn"; ipdt="$lastip → $ip"; fi
        [ -n "$ip" ] && echo "$ip" > "$BASE/lastip"
        # IP 审查:48h 内出口 IP 变化 ≥3 次提示账号画像风险(只 warn 不 fail)
        ipn=$(iphist_count "$ip")
        if [ "$ipn" -ge 3 ] 2>/dev/null; then
            if [ "$ipst" = "ok" ]; then
                ipst="warn"; ipdt="48h内出口IP变化${ipn}次,账号画像有风险,建议固定节点"
            else
                ipdt="$ipdt;48h内出口IP变化${ipn}次,账号画像有风险,建议固定节点"
            fi
        fi
        optional_result "IP一致" "$ipst" "$ipdt"
    fi
    tz=$(readlink /etc/localtime 2>/dev/null)
    if [ "$tz" = "/var/db/timezone/zoneinfo/$TZ_TARGET" ]; then echo '时区=ok'; else echo "时区=fail:$tz"; fi
    locale=$(defaults read -g AppleLocale 2>/dev/null)
    if [ "$locale" = "$LOCALE_TARGET" ]; then echo '地区=ok'; else echo "地区=fail:$locale"; fi
    echo "IPv6=$(ipv6_status)"
    if check_disabled "DNS"; then
        optional_result "DNS" ok
    elif [ -n "$SING_BOX_TUN" ]; then
        if sing_box_path dns; then
            optional_result "DNS" ok "系统解析器经 sing-box TUN 且解析成功"
        else
            optional_result "DNS" fail "无法确认系统 DNS 经 sing-box TUN 并取得有效应答"
        fi
    else
        dnsip=$(dig +short +time=3 +tries=1 claude.ai 2>/dev/null | head -1)
        case "$dnsip" in
            198.18.*) optional_result "DNS" ok "走隧道" ;;
            *) optional_result "DNS" fail "未走隧道(${dnsip:-空})" ;;
        esac
    fi
    if check_disabled "WebRTC"; then
        optional_result "WebRTC" ok
    else
        wr=$(webrtc_status "$ip")
        wrst=${wr%%:*}; wrdt=""
        case "$wr" in *:*) wrdt=${wr#*:} ;; esac
        optional_result "WebRTC" "$wrst" "$wrdt"
    fi
    echo "保镖=$(bodyguard_status)"
    # 置顶规则:Clash Verge 验证运行内核;Clash Party 查控制接口并回退行为检测;其他客户端看行为检测
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        if [ "$(clash_mode)" = "global" ]; then
            echo '规则置顶=ok:全局模式(全部流量走代理)'
        elif merge_ok; then
            echo '规则置顶=ok'
        else
            echo '规则置顶=fail:未生效'
        fi
    elif [ "$PROXY_MODE" = "clash-party" ]; then
        echo "规则置顶=$(clash_party_rules_status)"
    elif [ -n "$SING_BOX_TUN" ]; then
        if route_ok; then
            echo '规则置顶=ok:三个服务域名的 IPv4 路由均经 sing-box TUN（行为检测）'
        else
            echo "规则置顶=fail:${ROUTE_MISSED# }"
        fi
    else
        if route_ok; then
            echo '规则置顶=ok:行为检测通过'
        else
            echo "规则置顶=fail:未命中(${ROUTE_MISSED# }),请在 $(proxy_name) 中自行加置顶规则"
        fi
    fi
    # 12. Claude 客户端语言(单独设为英文,或系统首选语言为英文均可;防止 JS 层读出中文)
    if check_disabled "客户端语言"; then
        optional_result "客户端语言" ok
    else
        clang=$(defaults read com.anthropic.claudefordesktop AppleLanguages 2>/dev/null | head -2)
        syslang=$(defaults read -g AppleLanguages 2>/dev/null | sed -n '2p' | tr -d ' ,"')
        if echo "$clang" | grep -q 'en-US'; then
            optional_result "客户端语言" ok "en-US"
        elif [[ "$syslang" == en* ]]; then
            optional_result "客户端语言" ok "跟随系统(英文)"
        else
            optional_result "客户端语言" fail "跟随系统(中文)"
        fi
    fi
    # 13. ASN 网络属性(住宅宽带 vs 机房,多源兜底并附脱敏失败原因)
    if check_disabled "ASN属性"; then
        optional_result "ASN属性" ok
    else
        asn_lookup
        org="$ASN_ORG"
        case "$org" in
            '') optional_result "ASN属性" warn "未获取${ASN_REASON:+($ASN_REASON)}" ;;
            *Comcast*|*AT\&T*|*Verizon*|*Spectrum*|*Charter*|*Cox*|*T-Mobile*|*Cable*|*esidential*|\
            *NTT*|*KDDI*|*SoftBank*|*IIJ*|*OCN*|*So-net*|\
            *HiNet*|*Chunghwa*|*CHT*|*kbro*|*Taiwan*|*FarEasTone*|*Data\ Communication*|\
            *Singtel*|*StarHub*|*M1*|\
            *HKT*|*PCCW*|*HKBN*|*HGC*|\
            *BT*|*Sky*|*Virgin*|*TalkTalk*|*Vodafone*|\
            *Deutsche\ Telekom*|*1\&1*|*O2*) optional_result "ASN属性" ok "$org" ;;
            *) optional_result "ASN属性" warn "疑似机房($org)" ;;
        esac
    fi
    # 14. Anthropic 生态可达性
    if check_disabled "生态可达性"; then
        optional_result "生态可达性" ok
    else
        r1=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' https://claude.ai/ 2>/dev/null)
        r2=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' https://api.anthropic.com/v1/models 2>/dev/null)
        if [ "$r1" != "000" ] && [ "$r2" != "000" ]; then
            optional_result "生态可达性" ok "claude.ai:$r1 api:$r2"
        else
            optional_result "生态可达性" fail "claude.ai:$r1 api:$r2"
        fi
    fi
}

# 保留隐藏入口供安装器调用;现在生成全局 Script.js 并迁移旧管理块。
write_merge_rules() { clash_rules write; }

flclash_repair() {
    "${BASH:-/bin/bash}" "$0" flclash-repair "$@"
}

fix_flclash() {
    local dir="$HOME/Library/Application Support/com.follow.clash"
    local result backup trace ip wr i
    [ -d "$dir" ] || { echo "FIX:FlClash 配置目录不存在，无法自动修复"; return 1; }
    if pgrep -f FlClashCore >/dev/null 2>&1 || pgrep -x FlClash >/dev/null 2>&1; then
        osascript -e 'tell application "FlClash" to quit' >/dev/null 2>&1
        for i in $(seq 1 15); do
            pgrep -f FlClashCore >/dev/null 2>&1 || pgrep -x FlClash >/dev/null 2>&1 || break
            sleep 1
        done
    fi
    if pgrep -f FlClashCore >/dev/null 2>&1 || pgrep -x FlClash >/dev/null 2>&1; then
        echo "FIX:FlClash 未能退出，请手动退出后重试"
        return 1
    fi
    if ! result=$(flclash_repair repair "$dir" "$PROXY_GROUP" 2>&1); then
        echo "$result"
        echo "FIX:FlClash 未修改配置"
        return 1
    fi
    backup=$(printf '%s\n' "$result" | sed -n 's/^BACKUP=//p' | head -1)
    [ -n "$backup" ] || { echo "FIX:FlClash 未生成有效备份，已中止"; return 1; }
    open -a "FlClash"
    for i in $(seq 1 30); do
        if proxy_alive && tun_up; then break; fi
        sleep 1
    done
    sleep 2
    if route_ok; then
        trace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
        ip=$(echo "$trace" | grep '^ip=' | cut -d= -f2)
        wr=$(webrtc_status "$ip")
        case "$wr" in
            ok:*) echo "FIX:FlClash 域名与 STUN 规则已生效 ✓"; return 0 ;;
            warn:*) echo "FIX:FlClash 规则已写入，但 STUN 状态未确认($wr)"; return 0 ;;
        esac
    fi
    osascript -e 'tell application "FlClash" to quit' >/dev/null 2>&1
    for i in $(seq 1 15); do
        pgrep -f FlClashCore >/dev/null 2>&1 || pgrep -x FlClash >/dev/null 2>&1 || break
        sleep 1
    done
    local rollback_result
    if ! rollback_result=$(flclash_repair rollback "$dir" "$backup" 2>&1); then
        echo "$rollback_result"
        echo "FIX:FlClash 回滚失败，请手动恢复备份 $backup"
        return 1
    fi
    open -a "FlClash"
    echo "FIX:FlClash 验证失败，已回滚；请检查 fake-IP、代理组及节点 UDP 支持"
    return 1
}

# 一键修复:按项自动修复,每步输出结果
fix() {
    if [ "$PROXY_MODE" = "flclash" ]; then
        fix_flclash || return 1
    fi
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        local policy_result
        if ! policy_result=$(clash_rules policy 2>&1); then
            echo "FIX:WebRTC 策略无效 ✗ $policy_result"
            return 1
        fi
        WEBRTC_POLICY="$policy_result"
    fi
    echo "FIX:开始一键修复"

    # A. 代理内核 + TUN
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        if ! pgrep -f verge-mihomo >/dev/null 2>&1; then
            echo "FIX:正在启动 Clash Verge..."
            open -a "Clash Verge"
        fi
        for i in $(seq 1 40); do
            pgrep -f verge-mihomo >/dev/null 2>&1 && tun_up && break
            sleep 1
        done
        if pgrep -f verge-mihomo >/dev/null 2>&1 && tun_up; then
            echo "FIX:代理内核+TUN ✓"
        else
            V="$CLASH_DIR/verge.yaml"
            if [ -f "$V" ] && grep -q '^enable_tun_mode: false' "$V"; then
                echo "FIX:检测到 TUN 开关被关闭,正在恢复..."
                osascript -e 'tell application "Clash Verge" to quit' >/dev/null 2>&1
                sleep 3
                sed -i '' 's/^enable_tun_mode: false/enable_tun_mode: true/' "$V"
                open -a "Clash Verge"
                for i in $(seq 1 40); do
                    tun_up && break
                    sleep 1
                done
            fi
            if pgrep -f verge-mihomo >/dev/null 2>&1 && tun_up; then
                echo "FIX:代理内核+TUN ✓(已恢复TUN开关)"
            else
                echo "FIX:代理内核/TUN ✗(请打开 Clash Verge 检查节点/线路)"
            fi
        fi
    else
        app=$(proxy_app_name)
        if ! proxy_alive && [ -n "$app" ]; then
            echo "FIX:正在启动 $app..."
            open -a "$app" >/dev/null 2>&1
        fi
        for i in $(seq 1 40); do
            proxy_alive && tun_up && break
            sleep 1
        done
        if proxy_alive && tun_up; then
            echo "FIX:代理内核+TUN ✓"
        else
            echo "FIX:代理内核/TUN ✗(请打开 $(proxy_name) 手动检查节点/线路及TUN模式)"
        fi
    fi

    # B. 时区/IPv6/DNS缓存/保镖(需管理员权限,会弹一次密码框)
    local fix_failed=0 v6_scan_ok=1 v6_svc v6_sq v6_as
    tz=$(readlink /etc/localtime 2>/dev/null)
    adminCmds=""
    [ "$tz" != "/var/db/timezone/zoneinfo/$TZ_TARGET" ] && adminCmds="${adminCmds}/usr/sbin/systemsetup -settimezone $TZ_TARGET; "
    if declare -F _ipv6_scan >/dev/null 2>&1; then
        _ipv6_scan || v6_scan_ok=0
        if [ "$v6_scan_ok" -eq 1 ] && [ "${#_IPV6_OPEN_SERVICES[@]}" -gt 0 ]; then
            for v6_svc in "${_IPV6_OPEN_SERVICES[@]}"; do
                case "$v6_svc" in *[$'\r\n']*) continue ;; esac
                v6_sq="'${v6_svc//\'/\'\\\'\'}'"
                v6_as="${v6_sq//\\/\\\\}"
                v6_as="${v6_as//\"/\\\"}"
                adminCmds="${adminCmds}networksetup -setv6off $v6_as; "
            done
        fi
    else
        v6=$(networksetup -getinfo Wi-Fi 2>/dev/null | grep -i '^IPv6:')
        echo "$v6" | grep -qi 'off' || adminCmds="${adminCmds}networksetup -setv6off Wi-Fi; "
    fi
    if ! launchctl print system/local.claude-bodyguard >/dev/null 2>&1; then
        adminCmds="${adminCmds}cp -X $HOME/.local/bin/local.claude-bodyguard.plist /Library/LaunchDaemons/ || exit 1; /usr/bin/xattr -d com.apple.quarantine /Library/LaunchDaemons/local.claude-bodyguard.plist 2>/dev/null || true; chown root:wheel /Library/LaunchDaemons/local.claude-bodyguard.plist || exit 1; chmod 644 /Library/LaunchDaemons/local.claude-bodyguard.plist || exit 1; launchctl bootstrap system /Library/LaunchDaemons/local.claude-bodyguard.plist || exit 1; launchctl print system/local.claude-bodyguard >/dev/null 2>&1 || exit 1; "
    fi
    if [ -n "$adminCmds" ]; then
        adminCmds="${adminCmds}dscacheutil -flushcache; killall -HUP mDNSResponder"
        echo "FIX:修复时区/IPv6/DNS/保镖(需要密码)..."
        if osascript <<ASEOF >/dev/null 2>&1
do shell script "$adminCmds" with prompt "一键修复需要管理员权限" with administrator privileges
ASEOF
        then
            echo "FIX:时区/IPv6/DNS/保镖 ✓"
        else
            echo "FIX:时区/IPv6/保镖 ✗(取消或失败)"
        fi
    else
        echo "FIX:时区/IPv6/保镖 无需修复 ✓"
    fi
    if [ "$v6_scan_ok" -eq 0 ]; then
        echo "FIX:IPv6 ✗ 未识别到以太网或 Wi-Fi 网络服务,无法自动关闭 IPv6"
        fix_failed=1
    fi

    # B3. Claude 客户端单独设英文(用户级,无需密码;系统首选语言已是英文则跳过)
    syslang=$(defaults read -g AppleLanguages 2>/dev/null | sed -n '2p' | tr -d ' ,"')
    if ! defaults read com.anthropic.claudefordesktop AppleLanguages 2>/dev/null | grep -q 'en-US' && [[ "$syslang" != en* ]]; then
        defaults write com.anthropic.claudefordesktop AppleLanguages -array en-US
        echo "FIX:Claude 客户端语言 → en-US ✓(重启 Claude 后生效)"
    fi

    # B4. 地区格式(用户级,无需密码)
    locale=$(defaults read -g AppleLocale 2>/dev/null)
    if [ "$locale" != "$LOCALE_TARGET" ]; then
        defaults write -g AppleLocale "$LOCALE_TARGET"
        echo "FIX:地区格式 → $LOCALE_TARGET ✓"
    fi

    # B2. 更新全局脚本并检查运行规则;写入失败或未加载均不能报成功。全局模式下规则不适用。
    if [ "$PROXY_MODE" = "clash-verge" ] && [ "$(clash_mode)" = "global" ]; then
        echo "FIX:全局模式,置顶规则不适用(全部流量已走代理) ✓"
    elif [ "$PROXY_MODE" = "clash-verge" ]; then
        echo "FIX:写入全局扩展脚本(保留已有 main 与无关配置)..."
        local rules_result
        if ! rules_result=$(write_merge_rules 2>&1); then
            echo "FIX:置顶规则 ✗ $rules_result"
            return 1
        fi
        osascript -e 'tell application "Clash Verge" to quit' >/dev/null 2>&1
        sleep 3
        open -a "Clash Verge"
        for i in $(seq 1 40); do tun_up && break; sleep 1; done
        local loaded=0
        for i in $(seq 1 5); do
            if rules_result=$(clash_rules verify 2>&1); then loaded=1; break; fi
            sleep 1
        done
        if [ "$loaded" -ne 1 ]; then
            echo "FIX:置顶规则 ✗ 未验证内核加载:$rules_result"
            echo "FIX:请检查全局扩展脚本是否启用、代理组是否存在，以及节点 UDP 支持"
            return 1
        fi
        echo "FIX:置顶规则 ✓ 已验证内核实际加载"
    elif [ "$PROXY_MODE" = "clash-party" ]; then
        local cp_fix_rule
        cp_fix_rule=$(clash_party_rules_status)
        case "$cp_fix_rule" in
            ok:*) echo "FIX:置顶规则 ✓ (${cp_fix_rule#ok:})" ;;
            *) echo "FIX:置顶规则 ✗ ${cp_fix_rule#fail:}" ;;
        esac
    elif [ -n "${SING_BOX_TUN:-}" ]; then
        if route_ok; then
            echo "FIX:三个服务域名的 IPv4 路由均经 sing-box TUN ✓"
        else
            echo "FIX:置顶规则 ✗ ${ROUTE_MISSED# }"
            fix_failed=1
        fi
    elif [ "$PROXY_MODE" != "flclash" ] && ! route_ok; then
        echo "FIX:置顶规则 ✗ 请在 $(proxy_name) 中自行添加 DOMAIN-SUFFIX 置顶规则"
    fi

    # C. 复测与日常审计共用判断，空结果、非零退出及无响应不会冒充代理成功。
    wrip=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep '^ip=' | cut -d= -f2)
    wr=$(webrtc_status "$wrip")
    case "$wr" in
        ok:*) echo "FIX:WebRTC ✓ ${wr#ok:}" ;;
        *) echo "FIX:WebRTC ✗ ${wr#fail:}"; fix_failed=1 ;;
    esac

    # D. 出口IP最终验证
    sleep 2
    trace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    ip=$(echo "$trace" | grep '^ip=' | cut -d= -f2)
    loc=$(echo "$trace" | grep '^loc=' | cut -d= -f2)
    if [ "$loc" = "$COUNTRY_TARGET" ]; then
        echo "FIX:出口IP ✓ ($ip/$loc)"
    else
        echo "FIX:出口IP ✗ (${ip:-无}/${loc:-未知},期望$COUNTRY_TARGET) — 可能是节点故障,请到 $(proxy_name) 里换条线路"
    fi
    echo "FIX:修复流程结束"
    return "$fix_failed"
}

# 更换代理客户端:改写已安装脚本头部的 PROXY_MODE(用于安装后换客户端/装错客户端)
set_client() {
    mode="${1:-}"
    case "$mode" in
        clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto) ;;
        *) echo "FAIL:用法: claude-switch.sh set-client <clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto>"; return 1 ;;
    esac
    target="${CLAUDE_SWITCHER_CORE:-}"
    if [ -z "$target" ]; then
        if [ -f "$HOME/.local/bin/claude-switch.sh" ] && [ -w "$HOME/.local/bin/claude-switch.sh" ]; then
            target="$HOME/.local/bin/claude-switch.sh"
        else
            target="$0"
        fi
    fi
    [ -f "$target" ] && [ -w "$target" ] || { echo "FAIL:找不到可写的核心脚本: $target"; return 1; }
    sed -i '' "s|^PROXY_MODE=\"[^\"]*\"|PROXY_MODE=\"$mode\"|" "$target" || { echo "FAIL:写入失败"; return 1; }
    grep -q "^PROXY_MODE=\"$mode\"" "$target" || { echo "FAIL:校验失败"; return 1; }
    PROXY_MODE="$mode"
    echo "OK:代理客户端已设为 $mode"
    guard_state=$(bodyguard_status)
    case "$guard_state" in
        fail:未安装) echo "INFO:保镖尚未安装,checkdetail 会提示未安装" ;;
        fail:*) echo "WARN:保镖校验未通过(${guard_state#fail:});请重新运行安装器同步 root 守护脚本(需管理员权限),完成前不要启动 Claude" ;;
    esac
    echo "INFO:重新运行 checkdetail 生效;非 Clash 客户端请在应用内自行添加 Claude 域名置顶规则"
    return 0
}

# 只读输出当前代理客户端(供 UI 下拉高亮),同时列出全部支持项
get_client() {
    echo "client=$PROXY_MODE"
    echo "clients=clash-verge,clash-party,flclash,bettbox,shadowrocket,sing-box,clashx,surge"
}

# 地区自适应:按当前出口国家一键重设 国家/时区/地区格式(换了国家节点后运行)
set_region() {
    local geo gfile ctry ntz src nlocale rc
    gfile=$(mktemp "${TMPDIR:-/tmp}/claude-geo.XXXXXX" 2>/dev/null) || gfile=""
    GEO_DIAG_FILE="$gfile"
    geo=$(geo_lookup); rc=$?
    if [ -n "$gfile" ]; then
        GEO_DIAG=$(tr '\n' ';' < "$gfile" 2>/dev/null | sed 's/;$//')
        rm -f "$gfile"
    else
        GEO_DIAG=""
    fi
    unset GEO_DIAG_FILE
    if [ "$rc" -ne 0 ] || [ -z "$geo" ] || [ "${geo%%|*}" = "" ]; then
        echo "FAIL:所有出口探测源均失败(${GEO_DIAG:-无诊断信息})"
        echo "INFO:请确认代理已开启;若代理规则把 ipinfo/ipapi 判直连,可改为手动设置或稍后重试"
        return 1
    fi
    ctry=${geo%%|*}; geo=${geo#*|}
    ntz=${geo%%|*}; src=${geo#*|}
    if [ "$ctry" = "CN" ]; then
        echo "FAIL:出口国家为 CN(来源 $src),已中止;请先切换节点再重试"
        return 1
    fi
    [ -n "$ntz" ] || ntz=$(default_tz_for "$ctry")
    [ "$src" = "cloudflare" ] && echo "INFO:时区使用国家默认(可手动改)"
    nlocale=$(locale_for "$ctry")

    # 改写脚本自身头部三个配置项
    sed -i '' \
        -e "s|^COUNTRY_TARGET=\".*\"|COUNTRY_TARGET=\"$ctry\"|" \
        -e "s|^TZ_TARGET=\".*\"|TZ_TARGET=\"$ntz\"|" \
        -e "s|^LOCALE_TARGET=\".*\"|LOCALE_TARGET=\"$nlocale\"|" \
        "$0"
    COUNTRY_TARGET="$ctry"; TZ_TARGET="$ntz"; LOCALE_TARGET="$nlocale"

    # 地区格式(用户级,无需密码)
    defaults write -g AppleLocale "$nlocale"

    # 时区(需管理员权限,会弹一次授权框);看门狗脚本在 root 目录下,顺道用同一次授权同步目标值
    WD="/Library/Application Support/claude-switcher/tz-watchdog.sh"
    adminCmds="/usr/sbin/systemsetup -settimezone $ntz"
    wdsync=0
    if [ -f "$WD" ] && [ ! -w "$WD" ]; then
        adminCmds="$adminCmds; /usr/bin/sed -i '' 's|^TARGET=.*|TARGET=$ntz|' '$WD'"
        wdsync=1
    fi
    if ! osascript <<ASEOF >/dev/null 2>&1
do shell script "$adminCmds" with prompt "set-region 需要管理员权限以锁定时区" with administrator privileges
ASEOF
    then
        echo "FAIL:时区设置被取消或失败(国家/地区格式已更新为 $ctry/$nlocale)"
        return 1
    fi
    # 看门狗目标同步兜底(可写的老版本安装直接 sed;失败则提示运行安装器刷新)
    if [ -f "$WD" ] && [ "$wdsync" -eq 0 ]; then
        sed -i '' "s|^TARGET=.*|TARGET=$ntz|" "$WD" 2>/dev/null || echo "WARN:看门狗目标未同步,请运行安装器刷新"
    fi

    echo "OK:region=$ctry tz=$ntz locale=$nlocale source=$src"
}

# 自动更新:拉取 main 分支最新代码,SHA256 校验+配置注入+自检+失败回滚
# --check 只检查不写入;--auto 供 LaunchAgent 每12小时调用(静默写 update.log)
# 原子安装脚本文件:先写同目录临时文件,再 rename 覆盖目标。
# 绝不能直接 cp 覆盖目标:更新时正在运行的 bash 持有旧脚本的 fd,并按字节偏移继续读后续语句,
# 若用 cp 原地覆盖同一 inode(截断后重写),bash 会从新内容中间开始解析,表现为"更新成功"之后
# 仍报 `syntax error near unexpected token ...` / `xxx: unbound variable`、丢失结果日志并以
# 非零码退出,极端情况下还会执行到新版脚本的半截语句。rename 后运行中的 bash 继续读旧 inode,
# 新进程则只会看到完整的新文件(也顺带消除了并发调用读到半截脚本的窗口)。
install_staged() {  # $1=源文件 $2=目标文件
    _src="$1"; _dst="$2"
    _stage="$(dirname "$_dst")/.$(basename "$_dst").new.$$"
    if ! cp "$_src" "$_stage"; then rm -f "$_stage"; return 1; fi
    chmod +x "$_stage" 2>/dev/null
    if ! mv -f "$_stage" "$_dst"; then rm -f "$_stage"; return 1; fi
    return 0
}

self_update() {
    auto=0; check=0
    case "${1:-}" in
        --auto) auto=1 ;;
        --check) check=1 ;;
    esac
    # 路径全部从脚本自身位置推导,兼容旧版 LaunchDaemon(root) 混跑时 $HOME 不可靠的场景
    BIN=$(cd "$(dirname "$0")" && pwd)
    UHOME="${BIN%/.local/bin}"
    [ "$UHOME" = "$BIN" ] && UHOME="$HOME"
    if [ "$auto" -eq 1 ]; then
        mkdir -p "$BASE"
        exec >>"$BASE/update.log" 2>&1
        echo "# $(date '+%F %T') update --auto 开始"
    fi

    tmpd=$(mktemp -d)
    if ! curl -sL --max-time 30 "https://codeload.github.com/YOURSJEYO/claude-switcher/zip/refs/heads/main" -o "$tmpd/main.zip" \
        || ! unzip -q "$tmpd/main.zip" -d "$tmpd" 2>/dev/null; then
        echo "FAIL:下载或解压失败(网络问题,稍后再试)"; rm -rf "$tmpd"; return 1
    fi
    NEW="$tmpd/claude-switcher-main"
    if [ ! -f "$NEW/core/claude-switch.sh" ]; then
        echo "FAIL:远程包结构异常,已中止"; rm -rf "$tmpd"; return 1
    fi

    # 工件完整性校验:逐项比对仓库 SHA256SUMS,任一不符即中止(防传输篡改;信任根为 GitHub 仓库本身)
    if ! curl -sL --max-time 15 "https://raw.githubusercontent.com/YOURSJEYO/claude-switcher/main/SHA256SUMS" -o "$tmpd/SHA256SUMS" \
        || [ ! -s "$tmpd/SHA256SUMS" ]; then
        echo "FAIL:无法获取校验清单(SHA256SUMS),已中止"; rm -rf "$tmpd"; return 1
    fi
    bad=0
    while read -r sum rel; do
        [ -z "$sum" ] && continue
        if [ ! -f "$NEW/$rel" ] || [ "$(shasum -a 256 "$NEW/$rel" | awk '{print $1}')" != "$sum" ]; then
            bad=1; break
        fi
    done < "$tmpd/SHA256SUMS"
    if [ "$bad" -eq 1 ]; then
        echo "FAIL:工件校验失败,已中止(不排除网络篡改,可稍后重试或手动 update)"; rm -rf "$tmpd"; return 1
    fi

    # 跳过判断:剔除头部5个配置行后与本地已安装版本比对,无差异即已是最新
    strip_cfg() { grep -vE '^(PROXY_MODE|PROXY_GROUP|COUNTRY_TARGET|TZ_TARGET|LOCALE_TARGET)="' "$1"; }
    if [ -f "$BIN/claude-switch.sh" ] && \
       diff <(strip_cfg "$BIN/claude-switch.sh") <(strip_cfg "$NEW/core/claude-switch.sh") >/dev/null 2>&1; then
        echo "OK:已是最新版本"; rm -rf "$tmpd"; return 0
    fi

    # 只读检查:不备份、不写文件、不物化守护脚本、不触发自检/回滚
    if [ "$check" -eq 1 ]; then
        stamp=$(stat -f '%Sm' -t '%Y-%m-%d' "$NEW/core/claude-switch.sh" 2>/dev/null)
        [ -z "$stamp" ] && stamp=$(date '+%F')
        echo "INFO:发现新版本 $stamp"
        rm -rf "$tmpd"; return 0
    fi

    # 备份现有核心脚本；备份失败必须中止，不能用损坏/缺失备份继续更新
    if [ -f "$BIN/claude-switch.sh" ] && ! cp "$BIN/claude-switch.sh" "$BIN/claude-switch.sh.bak"; then
        echo "FAIL:备份现有核心脚本失败,已中止"; rm -rf "$tmpd"; return 1
    fi

    # 先在临时目录注入配置，再一次性原子发布完整候选脚本。
    # 不要先发布默认脚本再 sed 正式路径：并发读取/信号中断会看到默认或半配置版本。
    candidate="$NEW/core/claude-switch.sh"
    PM=""; PG=""; CT=""; TZV=""; LCT=""
    if [ -f "$BIN/claude-switch.sh.bak" ]; then
        get_cfg() { grep "^$1=\"" "$BIN/claude-switch.sh.bak" | head -1 | cut -d'"' -f2; }
        PM=$(get_cfg PROXY_MODE); PG=$(get_cfg PROXY_GROUP); CT=$(get_cfg COUNTRY_TARGET)
        TZV=$(get_cfg TZ_TARGET); LCT=$(get_cfg LOCALE_TARGET)
        inject_cfg() {
            grep -q "^$1=\"" "$BIN/claude-switch.sh.bak" || return 0
            sed -i '' "s|^$1=\".*\"|$1=\"$2\"|" "$candidate" || return 1
            grep -q "^$1=\"$2\"" "$candidate" || return 1
        }
        inject_cfg PROXY_MODE "$PM" && inject_cfg PROXY_GROUP "$PG" \
            && inject_cfg COUNTRY_TARGET "$CT" && inject_cfg TZ_TARGET "$TZV" \
            && inject_cfg LOCALE_TARGET "$LCT" || {
                echo "FAIL:配置注入失败,已中止"; rm -rf "$tmpd"; return 1
            }
    fi
    if ! install_staged "$candidate" "$BIN/claude-switch.sh"; then
        echo "FAIL:写入核心脚本失败,已中止"; rm -rf "$tmpd"; return 1
    fi

    # 守护进程脚本(root 所有,用户态不可写):与远程模板比对,有差异只提示不自动改
    APPDIR="/Library/Application Support/claude-switcher"
    if [ -f "$APPDIR/claude-bodyguard.sh" ] || [ -f "$APPDIR/tz-watchdog.sh" ]; then
        [ -z "$PM" ] && PM="clash-verge"
        [ -z "$TZV" ] && TZV="America/New_York"
        sed -e "s|__HOME__|$UHOME|g" -e "s|__PROXY_MODE__|$PM|g" "$NEW/daemons/claude-bodyguard.sh" > "$tmpd/bg.new"
        sed -e "s|__HOME__|$UHOME|g" -e "s|__TZ_TARGET__|$TZV|g" "$NEW/daemons/tz-watchdog.sh" > "$tmpd/tz.new"
        if ! diff -q "$tmpd/bg.new" "$APPDIR/claude-bodyguard.sh" >/dev/null 2>&1 || \
           ! diff -q "$tmpd/tz.new" "$APPDIR/tz-watchdog.sh" >/dev/null 2>&1; then
            echo "INFO:守护进程脚本有更新,请运行 installer/安装.command 刷新(需要密码)"
        fi
    fi
    rm -rf "$tmpd"

    # 更新后自检:root(旧版 LaunchDaemon)下切回真实用户执行,避免 defaults 读到 root 的配置
    check_rc=0
    if [ "$(id -u)" -eq 0 ]; then
        owner=$(stat -f '%Su' "$UHOME" 2>/dev/null)
        if [ -n "$owner" ]; then out=$(sudo -H -u "$owner" "$BIN/claude-switch.sh" checkdetail 2>&1) || check_rc=$?; else out=""; check_rc=1; fi
    else
        out=$("$BIN/claude-switch.sh" checkdetail 2>&1) || check_rc=$?
    fi
    if [ "$check_rc" -ne 0 ] || [ -z "$out" ] || echo "$out" | grep -q '=fail'; then
        if [ -f "$BIN/claude-switch.sh.bak" ]; then
            if ! install_staged "$BIN/claude-switch.sh.bak" "$BIN/claude-switch.sh"; then
                echo "FAIL:新版自检未通过,回滚失败;请从 $BIN/claude-switch.sh.bak 手动恢复"
                return 1
            fi
            echo "FAIL:新版自检未通过,已自动回滚"
        else
            rm -f "$BIN/claude-switch.sh"
            echo "FAIL:新版自检未通过,已移除新版(无旧版可回滚)"
        fi
        return 1
    fi
    echo "OK:更新完成 $(date '+%Y-%m-%d')"
    return 0
}

# 设备指纹体检:字体地区特征 + GPU/虚拟机特征(Canvas/WebGL 由 Web 检测页覆盖)
fingerprint() {
    echo "# 设备指纹体检 $(date '+%F %T')"
    hits=""
    for d in /Library/Fonts "$HOME/Library/Fonts"; do
        [ -d "$d" ] || continue
        while IFS= read -r f; do
            b=$(basename "$f" | tr '[:upper:]' '[:lower:]')
            case "$b" in
                *simsun*|*simhei*|*simkai*|*simfang*|*msyh*|*msjh*|*dengxian*|*wqy*|*fzshu*|*fzkai*|*fzhei*|*fangsong*) hits="$hits $b" ;;
            esac
        done < <(find "$d" -type f \( -iname '*.ttf' -o -iname '*.ttc' -o -iname '*.otf' \) 2>/dev/null)
    done
    if [ -n "$hits" ]; then
        echo "字体=warn:检测到地区特征字体:${hits# }"
        echo "建议=上述字体通常随中文办公软件安装,美区环境很少出现;不用的可在字体册停用"
    else
        echo "字体=ok:未发现中文办公字体(仅系统自带字体)"
    fi

    gpu=$(system_profiler SPDisplaysDataType 2>/dev/null)
    chip=$(echo "$gpu" | grep -m1 'Chipset Model' | sed 's/.*: //')
    res=$(echo "$gpu" | grep -m1 'Resolution' | sed 's/.*: //')
    [ -z "$chip" ] && chip="未知"
    echo "GPU=ok:${chip}"
    echo "显示=ok:${res:-未知}"
    virt=$(sysctl -n kern.hv_vmm_present 2>/dev/null)
    case "$chip" in
        *Virtual*|*VMware*|*Parallels*|*VirtualBox*|*SwiftShader*|*llvmpipe*)
            echo "虚拟机=warn:检测到虚拟 GPU($chip),这是强指纹" ;;
        *)
            [ "$virt" = "1" ] && echo "虚拟机=warn:运行在虚拟机中" || echo "虚拟机=ok:物理机" ;;
    esac
    echo "CanvasWebGL=info:原生检查读不到 Claude Electron 的渲染特征,请打开 Web 检测页 https://yoursjeyo.github.io/claude-switcher/ 查看 Canvas/WebGL 指纹"
}

# 账号快照加密导出/导入(macOS):AES-256 加密 DMG,密码只经 stdin 传递
# 一次性隔离浏览器:独立临时 profile,禁用非代理 UDP,关闭后销毁;URL 仅允许 http/https
# Claude Code CLI 体检:只读检测安装方式/版本/多份安装冲突,不执行卸载或重装
cli_info() {
    echo "# Claude Code CLI 体检 $(date '+%F %T')"
    path=$(command -v claude 2>/dev/null)
    if [ -n "$path" ]; then
        real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$path" 2>/dev/null || echo "$path")
        ver=$(perl -e 'alarm 4; exec @ARGV' "$real" --version 2>/dev/null | head -1)
        [ -z "$ver" ] && ver=$(perl -e 'alarm 4; exec @ARGV' "$path" --version 2>/dev/null | head -1)
        echo "CLI=ok:$path"
        [ "$real" != "$path" ] && echo "CLI真实路径=info:$real"
        echo "版本=ok:${ver:-未获取}"
        case "$real" in
            *".claude/local"*|*".local/share/claude"*) method="native(官方安装脚本)" ;;
            *"/opt/homebrew/"*|*"/usr/local/Cellar/"*|*"/home/linuxbrew/"*) method="homebrew" ;;
            *"node_modules"*|*".npm-global"*|*"/.bun/"*) method="npm/bun" ;;
            *) method="未知(建议核对 PATH)" ;;
        esac
        echo "安装方式=info:$method"
    else
        echo "CLI=warn:PATH 中没有 claude 命令"
        echo "安装方式=info:未安装(桌面版可能自带内置 CLI,见下)"
    fi

    bundled=$(ls -d "$HOME/Library/Application Support/Claude/claude-code"/* 2>/dev/null | tail -1)
    if [ -n "$bundled" ]; then
        echo "桌面版内置=ok:$(basename "$bundled")"
    else
        echo "桌面版内置=info:未发现(Claude 桌面版未安装或版本较旧)"
    fi

    if command -v npm >/dev/null 2>&1 && npm ls -g --depth=0 @anthropic-ai/claude-code >/dev/null 2>&1; then
        echo "npm全局包=warn:检测到 @anthropic-ai/claude-code"
    else
        echo "npm全局包=ok:未检测到"
    fi
    if command -v brew >/dev/null 2>&1 && brew list --versions claude-code >/dev/null 2>&1; then
        echo "Homebrew包=warn:$(brew list --versions claude-code 2>/dev/null | head -1)"
    else
        echo "Homebrew包=ok:未检测到"
    fi

    cfg="$HOME/.claude"
    if [ -d "$cfg" ]; then
        echo "配置目录=ok:$cfg ($(du -sh "$cfg" 2>/dev/null | cut -f1))"
    else
        echo "配置目录=info:未创建(尚未运行过 CLI)"
    fi

    [ -n "$path" ] && echo "建议=info:升级用对应包管理器(brew upgrade claude-code / npm i -g @anthropic-ai/claude-code@latest);卸载前先确认桌面版是否依赖它"
    return 0
}

open_safe() {
    url="${1:-}"
    case "$url" in
        http://*|https://*) ;;
        '') echo "FAIL:用法: claude-switch.sh open-safe <http(s)://链接>"; return 1 ;;
        *) echo "FAIL:只允许 http/https 链接"; return 1 ;;
    esac
    if [ "${CLAUDE_SWITCHER_SKIP_NET_CHECK:-0}" != "1" ] && ! tun_up && ! proxy_alive; then
        echo "FAIL:代理未就绪(TUN 未接管且客户端未运行),拒绝打开以免直连"
        return 1
    fi
    chrome="${CLAUDE_SWITCHER_CHROME:-}"
    if [ -z "$chrome" ]; then
        for c in "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
                 "/Applications/Chromium.app/Contents/MacOS/Chromium" \
                 "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" \
                 "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"; do
            [ -x "$c" ] && chrome="$c" && break
        done
    fi
    [ -n "$chrome" ] && [ -x "$chrome" ] || { echo "FAIL:未找到 Chrome/Chromium/Edge/Brave"; return 1; }

    profile=$(mktemp -d "${TMPDIR:-/tmp}/claude-switcher-safe.XXXXXX") || { echo "FAIL:无法创建临时 profile"; return 1; }
    chmod 700 "$profile"
    lang="${LOCALE_TARGET:-en_US}"; lang="${lang/_/-}"
    nohup "$chrome" \
        --user-data-dir="$profile" \
        --no-first-run --no-default-browser-check \
        --disable-sync --disable-extensions \
        --force-webrtc-ip-handling-policy=disable_non_proxied_udp \
        --lang="$lang" \
        "$url" >/dev/null 2>&1 &
    pid=$!
    nohup bash -c 'while kill -0 "$1" 2>/dev/null; do sleep 5; done; rm -rf "$2"' _ "$pid" "$profile" >/dev/null 2>&1 &
    disown 2>/dev/null || true
    echo "OK:已在一次性隔离浏览器打开(profile 将在窗口关闭后销毁)"
    echo "INFO:该窗口不继承你日常浏览器的 cookies/插件;在其中登录产生的会话会随窗口关闭一并丢弃"
}

snapshot_export() {
    target="${1:-}"; out="${2:-}"; mode="${3:-}"
    case "$target" in A|B|C|D) ;; *) echo "FAIL:账号必须是 A、B、C 或 D"; return 1 ;; esac
    [ -d "$BASE/accounts/$target" ] || { echo "FAIL:账号$target 没有已归档快照(先切换一次让它归档)"; return 1; }
    [ -n "$out" ] || { echo "FAIL:请指定导出文件路径"; return 1; }
    case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
    [ -e "$out" ] && { echo "FAIL:目标文件已存在,请换一个路径"; return 1; }
    if [ "$(cat "$BASE/current" 2>/dev/null)" = "$target" ]; then
        echo "FAIL:账号$target 正在使用中,当前数据在运行目录;请先切换到另一账号(会自动归档)再导出"
        return 1
    fi

    if [ "$mode" = "--password-stdin" ]; then
        IFS= read -r pass || true
    else
        printf '设置导出密码(至少 8 位): '; stty -echo 2>/dev/null; IFS= read -r pass; stty echo 2>/dev/null; echo
        printf '再次输入: '; stty -echo 2>/dev/null; IFS= read -r pass2; stty echo 2>/dev/null; echo
        [ "$pass" = "$pass2" ] || { echo "FAIL:两次密码不一致"; return 1; }
    fi
    if [ ${#pass} -lt 8 ]; then
        unset pass pass2
        echo "FAIL:密码至少 8 位"; return 1
    fi

    stage=$(mktemp -d)
    if ! ditto "$BASE/accounts/$target/" "$stage/"; then
        rm -rf "$stage"; unset pass pass2
        echo "FAIL:复制快照失败"; return 1
    fi
    cat > "$stage/.claude-switcher-snapshot.json" <<EOF
{"format":"claude-switcher-snapshot","version":1,"account":"$target","created":"$(date '+%F %T')"}
EOF
    if ! printf '%s\n' "$pass" | hdiutil create -srcfolder "$stage" -volname "ClaudeSnapshot-$target" \
        -encryption AES-256 -stdinpass "$out" >/dev/null 2>&1; then
        rm -rf "$stage"; rm -f "$out"; unset pass pass2
        echo "FAIL:创建加密镜像失败"; return 1
    fi
    rm -rf "$stage"
    # 加密镜像校验必须带密码,否则 macOS 会弹出图形密码框
    if ! printf '%s\n' "$pass" | hdiutil verify -stdinpass "$out" >/dev/null 2>&1; then
        rm -f "$out"; unset pass pass2
        echo "FAIL:镜像校验失败"; return 1
    fi
    unset pass pass2
    chmod 600 "$out"
    echo "OK:账号$target 已加密导出到 $out"
}

snapshot_import() {
    file="${1:-}"; target="${2:-}"; mode="${3:-}"
    case "$target" in A|B|C|D) ;; *) echo "FAIL:账号必须是 A、B、C 或 D"; return 1 ;; esac
    [ -f "$file" ] || { echo "FAIL:找不到镜像文件: $file"; return 1; }
    [ -e "$BASE/accounts/$target" ] && { echo "FAIL:账号$target 已有快照,请先导出或删除后再导入"; return 1; }

    if [ "$mode" = "--password-stdin" ]; then
        IFS= read -r pass || true
    else
        printf '输入镜像密码: '; stty -echo 2>/dev/null; IFS= read -r pass; stty echo 2>/dev/null; echo
    fi
    [ -n "$pass" ] || { echo "FAIL:密码为空"; return 1; }

    mnt=$(mktemp -d)
    attached=0
    if ! printf '%s\n' "$pass" | hdiutil attach -stdinpass -nobrowse -readonly -mountpoint "$mnt" "$file" >/dev/null 2>&1; then
        unset pass; rm -rf "$mnt"
        echo "FAIL:密码错误或镜像损坏"; return 1
    fi
    attached=1
    unset pass

    cleanup_import() {
        [ "$attached" = "1" ] && hdiutil detach "$mnt" >/dev/null 2>&1
        rm -rf "$mnt" "$BASE/accounts/$target.new"
    }

    marker="$mnt/.claude-switcher-snapshot.json"
    if [ ! -f "$marker" ]; then
        cleanup_import
        echo "FAIL:不是本项目导出的快照镜像"; return 1
    fi
    if ! python3 - "$marker" "$target" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f: meta = json.load(f)
assert meta.get("format") == "claude-switcher-snapshot"
assert meta.get("version") == 1
assert meta.get("account") in ("A", "B", "C", "D")
sys.exit(0 if meta.get("account") == sys.argv[2] else 1)
PY
    then
        cleanup_import
        echo "FAIL:镜像元数据校验失败(账号不匹配或格式不支持)"; return 1
    fi

    rm -rf "$BASE/accounts/$target.new"
    if ! ditto "$mnt" "$BASE/accounts/$target.new"; then
        cleanup_import
        echo "FAIL:复制到账号目录失败"; return 1
    fi
    rm -f "$BASE/accounts/$target.new/.claude-switcher-snapshot.json"
    chmod 700 "$BASE/accounts/$target.new"
    if ! mv "$BASE/accounts/$target.new" "$BASE/accounts/$target"; then
        cleanup_import
        echo "FAIL:写入账号目录失败"; return 1
    fi
    cleanup_import
    echo "OK:已导入为账号$target(切换时生效)"
}

status() {
    local cur="none" hasA=0 hasB=0 hasC=0 hasD=0 a dir size stamp accounts="" extras=""
    [ -f "$BASE/current" ] && cur=$(cat "$BASE/current")
    [ -d "$BASE/accounts/A" ] && hasA=1
    [ -d "$BASE/accounts/B" ] && hasB=1
    [ -d "$BASE/accounts/C" ] && hasC=1
    [ -d "$BASE/accounts/D" ] && hasD=1
    for a in A B C D; do
        dir="$BASE/accounts/$a"
        [ -d "$dir" ] || continue
        accounts="${accounts:+$accounts,}$a"
        size=$(du -sh "$dir" 2>/dev/null | awk '{print $1}')
        stamp=$(date -r "$dir" '+%Y-%m-%d' 2>/dev/null)
        extras="$extras acc$a=${size:-?}@${stamp:-?}"
    done
    echo "current=$cur hasA=$hasA hasB=$hasB hasC=$hasC hasD=$hasD accounts=${accounts:-none}$extras"
}

quit_claude() {
    pgrep -f "/Applications/Claude.app/Contents/MacOS/Claude" >/dev/null 2>&1 || return 0
    osascript -e 'tell application "Claude" to quit' >/dev/null 2>&1
    for i in $(seq 1 15); do
        pgrep -f "/Applications/Claude.app/Contents/MacOS/Claude" >/dev/null 2>&1 || return 0
        sleep 1
    done
    return 1
}

cli_config_dir() {
    case "${1:-}" in
        A) printf '%s\n' "$HOME/.claude" ;;
        B|C|D) printf '%s\n' "$BASE/cli-accounts/$1" ;;
        *) return 1 ;;
    esac
}

cli_pids() {
    local uid="${1:-$(id -u)}"
    ps -axo pid=,uid=,comm=,args= | awk -v uid="$uid" '
        $2 == uid && ($3 ~ /(^|\/)(claude|claude\.exe)$/ ||
        ($3 ~ /(^|\/)(node|bun)$/ && $5 ~ /(^|\/)@anthropic-ai\/claude-code\/(bin\/claude(\.exe)?|cli\.js)$/)) { print $1 }'
}

quit_cli() {
    local uid="${1:-$(id -u)}" pids i
    pids=$(cli_pids "$uid")
    [ -z "$pids" ] && return 0
    kill -TERM $pids 2>/dev/null || true
    for i in $(seq 1 10); do
        pids=$(cli_pids "$uid")
        [ -z "$pids" ] && return 0
        sleep 1
    done
    return 1
}

quit_all_claude() {
    cli_lock_acquire || return 1
    quit_claude || { echo "FAIL:Claude 桌面版未能退出，请手动退出后重试"; return 1; }
    quit_cli || { echo "FAIL:Claude Code CLI 未能退出，请手动退出后重试"; return 1; }
    log "已温和退出 Claude 桌面版与 Claude Code CLI"
    echo "OK:已退出 Claude 桌面版与 Claude Code CLI"
    return 0
}

cli_lock_acquire() {
    [ "${CLI_LOCK_HELD:-0}" -eq 1 ] && return 0
    if mkdir "$BASE/cli-operation.lock" 2>/dev/null; then
        CLI_LOCK_HELD=1
        trap cli_lock_release EXIT
        return 0
    fi
    echo "FAIL:另一个 CLI 启动或账号切换正在进行，请稍后重试"
    return 1
}

cli_lock_release() {
    if [ "${CLI_LOCK_HELD:-0}" -eq 1 ]; then
        rmdir "$BASE/cli-operation.lock" 2>/dev/null || true
        CLI_LOCK_HELD=0
    fi
}

run_cli() {
    local cur dir cli_path audit var pid
    cli_lock_acquire || return 1
    [ -f "$BASE/current" ] || { echo "FAIL:请先在桌面切换器中初始化账号"; return 1; }
    cur=$(cat "$BASE/current")
    dir=$(cli_config_dir "$cur") || { echo "FAIL:当前账号无效，请先重新切换账号"; return 1; }
    for var in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN \
        CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY ANTHROPIC_PROFILE; do
        if [ -n "${!var-}" ]; then
            echo "FAIL:检测到认证环境变量 $var，无法保证账号隔离，已拒绝启动"
            return 1
        fi
    done
    if [ -n "${CLAUDE_CONFIG_DIR:-}" ] && [ "$CLAUDE_CONFIG_DIR" != "$dir" ]; then
        echo "FAIL:CLAUDE_CONFIG_DIR 与当前账号不一致，请修正后重试"
        return 1
    fi
    cli_path=$(command -v claude) || { echo "FAIL:未找到 Claude Code CLI"; return 1; }
    case "$cli_path" in
        /*) ;;
        *) echo "FAIL:无法解析 Claude Code CLI 的真实路径"; return 1 ;;
    esac
    audit=$(check) || { printf '%s\n' "$audit" >&2; echo "FAIL:环境审计未通过，已阻止启动 Claude Code"; return 1; }
    [ "$(cat "$BASE/current")" = "$cur" ] || { echo "FAIL:审计期间账号已变化，请重新启动 Claude Code"; return 1; }
    if [ "$cur" != "A" ]; then
        if [ -L "$BASE/cli-accounts" ] || [ -L "$dir" ]; then
            echo "FAIL:CLI 账号目录不能是符号链接"
            return 1
        fi
        mkdir -p "$BASE/cli-accounts" "$dir" || { echo "FAIL:无法创建 CLI 账号目录"; return 1; }
        chmod 700 "$BASE/cli-accounts" "$dir" || { echo "FAIL:无法保护 CLI 账号目录"; return 1; }
    fi
    CLAUDE_CONFIG_DIR="$dir" "$cli_path" "$@" &
    pid=$!
    cli_lock_release
    wait "$pid"
}

cli_current() {
    local cur dir
    [ -f "$BASE/current" ] || { echo "FAIL:请先在桌面切换器中初始化账号"; return 1; }
    cur=$(cat "$BASE/current")
    dir=$(cli_config_dir "$cur") || { echo "FAIL:当前账号无效"; return 1; }
    echo "current=$cur config=$dir"
}

archive_current() {
    local cur="$1"
    local t0 staged current previous moved=0 had_old=0
    t0=$(date +%s)
    staged="$BASE/accounts/$cur.new"
    current="$BASE/accounts/$cur"
    previous="$BASE/accounts/$cur.previous"

    # An interrupted archive may be the only remaining copy. Never clear it
    # automatically, or delete the previous snapshot before the new one commits.
    if [ -e "$staged" ] || [ -L "$staged" ] || [ -e "$previous" ] || [ -L "$previous" ]; then
        log "FAIL:账号$cur 存在待恢复快照，拒绝覆盖"
        return 1
    fi
    if mv "$DATA" "$staged" 2>/dev/null; then
        moved=1
    else
        # A cross-volume move may leave a partial destination on failure.
        if [ -e "$staged" ] || [ -L "$staged" ]; then
            log "FAIL:账号$cur 归档移动不完整，保留现场"
            return 1
        fi
        if ! copy_tree "$DATA" "$staged"; then
            log "FAIL:账号$cur 归档复制失败，保留现场"
            return 1
        fi
    fi

    if [ -e "$current" ] || [ -L "$current" ]; then
        if ! mv "$current" "$previous"; then
            if [ "$moved" -eq 1 ]; then
                mv "$staged" "$DATA" || log "WARN:账号$cur 数据保留在暂存位置"
            fi
            log "FAIL:账号$cur 旧快照无法安全转存"
            return 1
        fi
        had_old=1
    fi
    if ! mv "$staged" "$current"; then
        if [ "$had_old" -eq 1 ]; then
            mv "$previous" "$current" || log "WARN:账号$cur 旧快照保留在恢复位置"
        fi
        if [ "$moved" -eq 1 ]; then
            mv "$staged" "$DATA" || log "WARN:账号$cur 当前数据保留在暂存位置"
        fi
        log "FAIL:账号$cur 归档提交失败"
        return 1
    fi
    if [ "$had_old" -eq 1 ]; then
        rm -rf "$previous" || log "WARN:账号$cur 旧快照副本需手动清理"
    fi
    log "已存档账号$cur ($(( $(date +%s) - t0 ))s)"
}

# 快照复制:APFS 上用 clonefile(COW) 近乎瞬时,不改写已有快照;不支持时回退 ditto 全量复制
copy_tree() {
    src="$1"; dst="$2"
    if [ "${CLAUDE_SWITCHER_NO_CLONE:-0}" != "1" ] && cp -cRp "$src" "$dst" 2>/dev/null; then
        return 0
    fi
    rm -rf "$dst"
    ditto "$src" "$dst"
}

# 只接受 A-D 四个账号槽位
valid_account() {
    case "${1:-}" in
        A|B|C|D) return 0 ;;
        *) echo "FAIL:账号必须是 A、B、C 或 D"; return 1 ;;
    esac
}

# ---------- 跨身份保留(可选) ----------
# 校验相对路径的每个分量都不是符号链接,避免把 DATA 外的内容带进快照
keep_path_safe() {
    local rel="$1" prefix="$DATA" part
    while [ -n "$rel" ]; do
        part="${rel%%/*}"
        if [ "$part" = "$rel" ]; then rel=""; else rel="${rel#*/}"; fi
        [ -z "$part" ] && continue
        prefix="$prefix/$part"
        [ -L "$prefix" ] && return 1
    done
    return 0
}

# 归档当前账号之前,把 keep 列表里存在的路径收进暂存目录
stage_keep_paths() {
    local keepf="$BASE/keep-in-workspace.txt"
    local stage="$BASE/keep-stage"
    local rel src dst count=0
    KEEP_STAGED=0
    [ -f "$keepf" ] || return 0
    # 上次还原失败时 stage 可能是唯一完整副本,不自动覆盖
    if [ -e "$stage" ] || [ -L "$stage" ]; then
        log "FAIL:跨身份保留暂存目录已存在，请检查或重试上次切换: $stage"
        return 1
    fi
    while IFS= read -r rel || [ -n "$rel" ]; do
        rel="${rel%$'\r'}"
        case "$rel" in
            ''|'#'*|[[:space:]]*'#'*) continue ;;
            /*) log "WARN:keep 路径必须是相对路径，已跳过: $rel"; continue ;;
            *..*) log "WARN:keep 路径不能包含 ..，已跳过: $rel"; continue ;;
        esac
        while [ "${rel%/}" != "$rel" ]; do rel="${rel%/}"; done
        while [ "${rel#./}" != "$rel" ]; do rel="${rel#./}"; done
        if [ -z "$rel" ] || [ "$rel" = "." ]; then
            log "WARN:keep 路径为空或指向数据目录本身，已跳过: $rel"
            continue
        fi
        if ! keep_path_safe "$rel"; then
            log "WARN:keep 路径含符号链接，已跳过: $rel"
            continue
        fi
        src="$DATA/$rel"
        [ -e "$src" ] || continue
        dst="$stage/$rel"
        if ! mkdir -p "$(dirname "$dst")" || ! ditto "$src" "$dst"; then
            rm -rf "$stage"
            log "FAIL:跨身份保留暂存失败"
            return 1
        fi
        count=$((count + 1))
    done < "$keepf"
    if [ "$count" -eq 0 ]; then
        rm -rf "$stage"
        log "跨身份保留:没有需要保留的路径"
        return 0
    fi
    KEEP_STAGED=$count
    log "跨身份保留:已收起 $count 条路径"
    return 0
}

# 还原目标账号后,把暂存内容合并回 DATA;失败时保留 stage 供排查
restore_keep_paths() {
    local stage="$BASE/keep-stage"
    [ -d "$stage" ] || return 0
    if ! ditto "$stage/" "$DATA/"; then
        log "FAIL:跨身份保留还原失败，暂存保留在 $stage"
        return 1
    fi
    rm -rf "$stage"
    log "跨身份保留:已还原 ${KEEP_STAGED:-0} 条路径到新账号"
    return 0
}

switch_to() {
    target="${1:-}"
    valid_account "$target" || return 1
    cur="none"; [ -f "$BASE/current" ] && cur=$(cat "$BASE/current")
    just_archived=0

    # 首次运行:把当前登录中的状态收编为账号A
    if [ "$cur" = "none" ] && [ -d "$DATA" ] && [ -n "$(ls -A "$DATA" 2>/dev/null)" ]; then
        cli_lock_acquire || return 1
        quit_claude || { echo "FAIL:Claude 未能退出，请手动退出后重试"; return 1; }
        quit_cli || { echo "FAIL:Claude Code 未能退出，请手动退出后重试"; return 1; }
        if [ -s "$BASE/keep-in-workspace.txt" ]; then
            stage_keep_paths || { echo "FAIL:跨身份保留暂存失败，已停止切换"; return 1; }
        fi
        archive_current A || {
            rm -rf "$BASE/keep-stage"
            echo "FAIL:首次账号归档失败，已停止切换"; return 1
        }
        just_archived=1
        cur="A"; echo "$cur" > "$BASE/current"
        log "首次运行:当前登录状态已收编为账号A"
        echo "NOTE:已将当前登录收编为账号A"
    fi

    if [ "$cur" = "$target" ]; then
        # 归档是移动语义;首次收编或上次切换中断后,先用存档恢复 DATA
        if [ ! -d "$DATA" ]; then
            if [ ! -d "$BASE/accounts/$target" ]; then
                echo "FAIL:账号$target 数据目录缺失，已停止切换"; return 1
            fi
            if ! copy_tree "$BASE/accounts/$target" "$DATA"; then
                echo "FAIL:账号$target 还原失败，已停止切换"; return 1
            fi
        fi
        # 上次还原失败留下的 stage,在当前账号上重试合并
        if [ -d "$BASE/keep-stage" ]; then
            restore_keep_paths || { echo "FAIL:跨身份保留还原失败，暂存保留在 $BASE/keep-stage"; return 1; }
        fi
        open -a "Claude"
        echo "INFO:当前已是账号$target"
        return 0
    fi

    cli_lock_acquire || return 1
    quit_claude || { echo "FAIL:Claude 未能退出，请手动退出后重试"; return 1; }
    quit_cli || { echo "FAIL:Claude Code 未能退出，请手动退出后重试"; return 1; }

    if [ "$just_archived" = "0" ] && [ "$cur" != "none" ] && [ -d "$DATA" ]; then
        if [ -s "$BASE/keep-in-workspace.txt" ]; then
            stage_keep_paths || { echo "FAIL:跨身份保留暂存失败，已停止切换"; return 1; }
        fi
        archive_current "$cur" || {
            rm -rf "$BASE/keep-stage"
            echo "FAIL:账号$cur 归档失败，已停止切换"; return 1
        }
    fi

    rm -rf "$DATA.new"
    t0=$(date +%s)
    if [ -d "$BASE/accounts/$target" ]; then
        if ! copy_tree "$BASE/accounts/$target" "$DATA.new"; then
            log "FAIL:账号$target 存档载入失败"
            echo "FAIL:账号$target 存档载入失败，暂存保留在 $BASE/keep-stage"
            return 1
        fi
        log "已载入账号$target 存档 ($(( $(date +%s) - t0 ))s)"
    else
        if ! mkdir -p "$DATA.new"; then
            log "FAIL:无法创建账号$target 数据目录"
            echo "FAIL:无法创建账号$target 数据目录"
            return 1
        fi
        log "账号$target 无存档，将以全新状态初始化"
    fi
    if ! { rm -rf "$DATA" && mv "$DATA.new" "$DATA"; }; then
        log "FAIL:载入账号$target 失败"
        echo "FAIL:载入账号$target 失败，暂存保留在 $BASE/keep-stage"
        return 1
    fi
    echo "$target" > "$BASE/current"

    if [ -d "$BASE/keep-stage" ]; then
        if ! restore_keep_paths; then
            echo "FAIL:跨身份保留还原失败，暂存保留在 $BASE/keep-stage"
            return 1
        fi
    fi

    open -a "Claude"
    log "已切换到账号$target 并启动 ($(( $(date +%s) - t0 ))s)"
    echo "OK:已切换到账号$target ($(( $(date +%s) - t0 ))s)"
    return 0
}

operation="${1:-}"
started_at=$(date +%s)
summary=""
case "$operation" in
    check)  check ;;
    checkdetail)
        OUT_FILE="$BASE/last-check.txt"
        {
            echo "# $(date '+%F %T') pid=$$ 开始"
            checkdetail
            rc=$?
            echo "# 结束"
        } > "$OUT_FILE" 2>&1
        cat "$OUT_FILE"
        summary=$(awk -F= '{ split($2, s, ":"); if ($1 != "" && s[1] ~ /^(ok|warn|fail|skip)$/) print $1 "=" s[1] }' "$OUT_FILE" | tr '\n' ' ')
        ;;
    fix) fix ;;
    status) status ;;
    switch) switch_to "${2:-}" ;;
    set-region) set_region ;;
    set-client) set_client "${2:-}" ;;
    get-client) get_client ;;
    get-clash-party-controller) clash_party_ctl get "$BASE" ;;
    set-clash-party-controller) clash_party_ctl set "$BASE" "${2:-}" ;;
    update) self_update "${2:-}" ;;
    update-check) self_update --check ;;  # 只读检查;独立入口,避免旧版核心把 --check 当成真实更新
    open-safe) open_safe "${2:-}" ;;
    cli-info) cli_info ;;
    cli) run_cli "${@:2}" ;;
    cli-current) cli_current ;;
    quit-claude) quit_all_claude ;;
    snapshot-export) snapshot_export "${2:-}" "${3:-}" "${4:-}" ;;
    snapshot-import) snapshot_import "${2:-}" "${3:-}" "${4:-}" ;;
    export-diagnostics) "$0" _support export-diagnostics "${2:-}" ;;
    get-check-config) "$0" _support config-get ;;
    set-check-config) "$0" _support config-set "${2:-}" ;;
    write-merge-rules) write_merge_rules ;;  # 隐藏入口:供安装器调用,保证两处合并逻辑一致
    fingerprint) fingerprint ;;
    *) echo "用法: claude-switch.sh check|checkdetail|fix|status|switch A|B|C|D|set-region|set-client <mode>|get-clash-party-controller|set-clash-party-controller <port|addr|sock|auto>|update [--check|--auto]|update-check|fingerprint|snapshot-export <A|B|C|D> <file>|snapshot-import <file> <A|B|C|D>|open-safe <url>|cli-info|cli [args...]|cli-current|quit-claude|export-diagnostics <file>|get-check-config|set-check-config <json>|diagnose-proxy [--proxy URL|--config FILE]"; exit 2 ;;
esac
# checkdetail 分支内部已保存返回码;其他分支取 case 的最终状态。
# 判断本身会改变 $?，所以必须先捕获 dispatch_rc，再按操作类型落 rc。
dispatch_rc=$?
if [ "$operation" != "checkdetail" ]; then
    rc=$dispatch_rc
fi
case "$operation" in
    get-check-config|set-check-config|export-diagnostics|get-clash-party-controller|set-clash-party-controller) ;;
    *) log_result "$started_at" "$operation" "$rc" "$summary" ;;
esac
exit "$rc"
