"""Windows 账号绑定出口 IP 硬闸 / set-bound-ip 静态回归(不执行 PowerShell,可在任意平台 CI 运行)。

背景:出口只按国家判定会放过「同国家的另一条线」,账号风控看到的 IP 就变了。
BOUND_IP 非空时「出口IP」硬性检查退化为精确比对;绑定值用户可经 set-bound-ip
/界面维护,自升级随配置行保留。默认空 = 退回按国家判定,老安装完全不受影响。
"""
import unittest
from pathlib import Path

try:
    from test_windows_update_static import ps1_balance_error
except ImportError:
    from tests.test_windows_update_static import ps1_balance_error


ROOT = Path(__file__).resolve().parents[1]
WIN = ROOT / "windows"
CORE = WIN / "claude-switch.ps1"
UI = WIN / "SwitcherUI.ps1"
README = WIN / "README.md"
AGENTS = ROOT / "AGENTS.md"


def read(path):
    return path.read_text(encoding="utf-8-sig")


def between(text, start_marker, end_marker):
    start = text.index(start_marker)
    end = text.index(end_marker, start)
    return text[start:end]


class WindowsBoundIpStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.core = read(CORE)
        cls.ui = read(UI)

    def test_ps1_bom_and_lexical_balance(self):
        for path in (CORE, UI):
            with self.subTest(path=path.name):
                self.assertTrue(
                    path.read_bytes().startswith(b"\xef\xbb\xbf"),
                    f"{path.name} 必须保持 UTF-8 with BOM",
                )
                self.assertIsNone(ps1_balance_error(read(path)), path.name)

    def test_bound_ip_config_header_defaults_empty(self):
        # 头部必须有配置行,且默认值为空(未绑定的老安装退回按国家判定,向后兼容)。
        self.assertIn('$BOUND_IP = ""', self.core)

    def test_egress_check_hard_gate_when_pinned(self):
        # 「出口IP」是硬性检查:绑定值非空时必须同时满足目标国家且精确比对,同国家漂移与国家不符都算 fail。
        body = between(self.core, "$e = Get-Egress", "if (Test-CheckDisabled 'IP一致')")
        self.assertIn("elseif ($BOUND_IP) {", body)
        self.assertIn("if ($e.loc -ne $COUNTRY_TARGET)", body)
        self.assertIn('elseif ($e.ip -eq $BOUND_IP) { "出口IP=ok:$($e.ip)(绑定)" }', body)
        self.assertIn(
            '"出口IP=fail:$($e.ip)(账号绑定IP $BOUND_IP,出口已漂移)"', body
        )
        # 未绑定时保持原有国家判定,且出口检查不在可跳过名单里(硬性项不可关闭)。
        self.assertIn("elseif ($e.loc -eq $COUNTRY_TARGET)", body)
        self.assertNotIn("Test-CheckDisabled", body)

    def test_fix_flow_reports_bound_ip_drift(self):
        body = between(self.core, "# C. 出口IP最终验证", 'function Format-AccountSize')
        self.assertIn("elseif ($BOUND_IP) {", body)
        self.assertIn("FIX:出口IP ✓ ($($e.ip) 与账号绑定一致)", body)
        self.assertIn("FIX:出口IP ✗ ($($e.ip) ≠ 绑定 $BOUND_IP)", body)

    def test_set_bound_ip_contract(self):
        body = between(
            self.core, "function Test-BoundIpCandidate", "# TUN 在线判定"
        )
        # 用法三分支:显式 IP / auto 探测绑定 / clear 清除
        for needle in (
            "function Set-BoundIp",
            "if ($v -eq 'auto')",
            "if ($v -eq 'clear')",
            "Get-Egress",
            "FAIL:代理路径失效,已跳过探测(避免真实 IP 出网),未绑定",
            "FAIL:未取到出口 IP,未绑定",
            "拒绝自动绑定",
            "Set-ScriptConfigValue $oldText 'BOUND_IP' $v",
            "UTF8Encoding($true)",
            "OK:账号绑定出口 IP 已设为 $v",
            "OK:账号绑定出口 IP 已清除,退回按国家判定",
            "FAIL:绑定 IP 写入失败,已回滚",
        ):
            with self.subTest(needle=needle):
                self.assertIn(needle, body)
        # 自动绑定必须先验证出口国家与目标一致,防止把错误出口固化成不变量。
        self.assertIn("if ($e.loc -ne $COUNTRY_TARGET) {", body)

    def test_bound_ip_candidate_rejects_non_public_addresses(self):
        body = between(
            self.core, "function Test-BoundIpCandidate", "function Set-BoundIp"
        )
        self.assertIn("-notmatch '^(", body)
        # 回环/内网/链路本地/CGNAT/198.18 Fake-IP 段在写入前被拒绝
        for needle in ("127\\.", "10\\.", "192\\.168\\.", "169\\.254\\.", "172\\.", "100\\.", "198\\.1[89]\\."):
            with self.subTest(needle=needle):
                self.assertIn(needle, body)

    def test_get_and_set_dispatch_registered(self):
        for needle in (
            "'get-bound-ip' { Get-BoundIp }",
            "'set-bound-ip' { Set-BoundIp $args[1] }",
            "checkdetail|status|fix|switch A|B|set-region|set-bound-ip <IPv4|auto|clear>|check-update|update-now",
        ):
            with self.subTest(needle=needle):
                self.assertIn(needle, self.core)

    def test_update_now_preserves_bound_ip(self):
        body = between(self.core, "function Invoke-UpdateNow", "switch ($command)")
        self.assertIn("'BOUND_IP'", body)

    def test_ui_tools_dialog_wires_set_bound_ip(self):
        # 维护工具入口 + 对话框 + set-* 完成分支
        for needle in (
            'BtnBoundIp" Content="账号绑定出口 IP…"',
            "function Show-BoundIpDialog",
            "Show-BoundIpDialog $toolWin",
            "Invoke-Core @('get-bound-ip')",
            "@('set-bound-ip', $value)",
            "@('set-client','set-region','set-flclash-controller','set-bound-ip')",
        ):
            with self.subTest(needle=needle):
                self.assertIn(needle, self.ui)

    def test_docs_cover_bound_ip(self):
        readme = read(README)
        self.assertIn("set-bound-ip", readme)
        self.assertIn("BOUND_IP", readme)
        agents = read(AGENTS)
        self.assertIn("set-bound-ip", agents)


if __name__ == "__main__":
    unittest.main()
