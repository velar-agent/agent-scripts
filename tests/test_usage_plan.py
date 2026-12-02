"""Tests for usage-plan.sh with stub sources; no network or real CLIs.

usage-plan.sh를 대역 조회 스크립트로 확인한다. 네트워크와 실제 CLI는 부르지 않는다.
"""

import json
import re
import subprocess
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "usage-plan.sh"
WEEKDAYS = "월화수목금토일"
SHORT_MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
LONG_MONTHS = (
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
)
# Reset offsets in days with the hour and minute; distinct days fix the expected order.
# 초기화 시각의 일수 차이와 시·분이다. 날짜가 모두 달라 기대 순서가 정해진다.
RESETS = {
    "codex": (6, 2, 6),
    "gemini": (5, 13, 55),
    "muse": (4, 9, 0),
    "grokbot": (3, 2, 49),
    "claude": (2, 19, 0),
}
EXPECTED_ORDER = ["코덱스", "제미나", "뮤으즈", "그록봇", "클로드"]


def clock_12(moment):
    # Codex and Muse print times like "2:06 AM".
    # 코덱스와 뮤즈는 "2:06 AM"처럼 시각을 찍는다.
    hour = moment.hour % 12 or 12
    return f"{hour}:{moment.minute:02d} {'AM' if moment.hour < 12 else 'PM'}"


def korean_date(moment):
    # Same text as usage-plan.sh: unpadded month, zero-padded day, weekday in parentheses.
    # usage-plan.sh와 같은 표기다. 월은 그대로, 일은 두 자리, 괄호 안에 요일을 적는다.
    return f"{moment.month}월{moment.day:02d}일({WEEKDAYS[moment.weekday()]})"


def grok_bot_style(moment):
    # Grok Bot prints reset times like "November 18, 02:49".
    # 그록봇은 "November 18, 02:49"처럼 초기화 시각을 찍는다.
    return f"{LONG_MONTHS[moment.month - 1]} {moment.day}, {moment.hour:02d}:{moment.minute:02d}"


class UsagePlanTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="usage-plan-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        # Link the real script so it runs the stub sources placed beside the link.
        # 실제 스크립트를 링크해, 링크 옆에 둔 대역 조회를 실행하게 한다.
        (self.root / "usage-plan.sh").symlink_to(SCRIPT)
        base = datetime.now().replace(second=0, microsecond=0)
        self.resets = {
            name: (base + timedelta(days=days)).replace(hour=hour, minute=minute)
            for name, (days, hour, minute) in RESETS.items()
        }
        self.write_default_sources()

    def write_source(self, name, stdout="", exit_code=0, stderr="", required_arg=None):
        lines = ["#!/bin/sh"]
        if required_arg:
            lines.append(f'[ "$1" = "{required_arg}" ] || exit 2')
        if stdout:
            lines += ["cat <<'EOF'", stdout, "EOF"]
        if stderr:
            lines += ["cat <<'EOF' >&2", stderr, "EOF"]
        lines.append(f"exit {exit_code}")
        path = self.root / name
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        path.chmod(0o755)

    def write_default_sources(self):
        r = self.resets
        self.write_source(
            "codex-account-rateLimits-read.py",
            f"Weekly limit: 48% left (resets {clock_12(r['codex'])} on {r['codex'].day} "
            f"{SHORT_MONTHS[r['codex'].month - 1]})",
        )
        self.write_source(
            "claude-usage.sh",
            "Current week (all models) :\n"
            f"  20% used, Resets {SHORT_MONTHS[r['claude'].month - 1]} {r['claude'].day} at 7pm (Asia/Seoul)",
        )
        self.gemini_weekly = {
            "id": "gemini-weekly",
            "window": "weekly",
            "remaining_fraction": 0.93841684,
            "reset_time": r["gemini"].astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
        self.write_gemini([
            {"name": "Claude and GPT models", "buckets": [
                dict(self.gemini_weekly, id="3p-weekly", remaining_fraction=0.71),
            ]},
            {"name": "Gemini Models", "buckets": [
                dict(self.gemini_weekly, id="gemini-5h", window="5h", remaining_fraction=1),
                self.gemini_weekly,
            ]},
        ])
        self.write_source(
            "muse-usage.sh",
            "Subscription · Muse Code Everyday Usage\n"
            f"  Weekly         23% used · Resets {SHORT_MONTHS[r['muse'].month - 1]} {r['muse'].day} "
            f"at {clock_12(r['muse'])}",
        )
        self.write_grok_bot(f"Weekly limit (X Premium+), 74.89%, Resets: {grok_bot_style(r['grokbot'])}")

    def write_grok_bot(self, summary):
        self.write_source("grok-bot-cursor-usage.sh", summary)

    def write_gemini(self, groups):
        self.write_source(
            "agy-print-usage.sh", json.dumps({"command": {"data": {"groups": groups}}}),
            required_arg="--output-format-json",
        )

    def run_plan(self):
        return subprocess.run(
            [str(self.root / "usage-plan.sh"), "--timeout", "5"],
            capture_output=True,
            text=True,
            timeout=60,
        )

    def entries(self, stdout):
        return [line for line in stdout.splitlines() if "(소진계획: " in line]

    def test_gemini_uses_the_weekly_quota_and_its_local_reset(self):
        result = self.run_plan()
        self.assertEqual(result.returncode, 0, result.stderr)
        reset = self.resets["gemini"].astimezone()
        self.assertIn(
            f"-   제미나 (소진계획: `________ 6%u`, `{korean_date(reset)}_오후1시`, "
            f"`resets {reset:%Y-%m-%d %H:%M %Z}`)", self.entries(result.stdout),
        )

    def test_gemini_accepts_model_specific_weekly_limits_without_a_model_list(self):
        reset = self.resets["gemini"].astimezone()
        same_minute = reset.replace(second=45).astimezone(timezone.utc).isoformat()
        self.write_gemini([
            {"name": "Gemini 4 Argon", "buckets": [
                dict(self.gemini_weekly, id="argon", remaining_fraction=0),
            ]},
            {"name": "Renamed group", "buckets": [
                dict(self.gemini_weekly, id="gemini-another-weekly", remaining_fraction=1, reset_time=same_minute),
            ]},
        ])
        result = self.run_plan()
        self.assertEqual(result.returncode, 0, result.stderr)
        row = next(line for line in self.entries(result.stdout) if line.startswith("-   제미나 "))
        self.assertIn("100%u, 0%u`", row)
        self.assertEqual(row.count(f"resets {reset:%Y-%m-%d %H:%M %Z}"), 1)

    def test_gemini_mixed_resets_stay_paired_with_usage(self):
        first = self.resets["gemini"].astimezone()
        second = (self.resets["gemini"] + timedelta(days=1)).astimezone()
        for resets in ((first, first, second), (first, second, first)):
            with self.subTest(resets=resets):
                buckets = [
                    dict(
                        self.gemini_weekly, id=f"gemini-{i}",
                        remaining_fraction=remaining, reset_time=reset.isoformat(),
                    )
                    for i, (remaining, reset) in enumerate(zip((0.9, 0.8, 0.7), resets))
                ]
                self.write_gemini([{"name": "Gemini Models", "buckets": buckets}])
                result = self.run_plan()
                self.assertEqual(result.returncode, 0, result.stderr)
                korean = ", ".join(f"{korean_date(reset)}_오후1시" for reset in resets)
                detail = ", ".join(reset.strftime("resets %Y-%m-%d %H:%M %Z") for reset in resets)
                self.assertIn(
                    f"-   제미나 (소진계획: `10%u, 20%u, 30%u`, `{korean}`, `{detail}`)",
                    self.entries(result.stdout),
                )

    def test_gemini_keeps_only_displayable_weekly_limits(self):
        other_buckets = [
            dict(self.gemini_weekly, id="gemini-inactive", disabled=True, remaining_fraction=0),
            {"id": "gemini-credits", "window": "weekly", "remaining_amount": 0},
            {"id": "gemini-no-reset", "window": "weekly", "remaining_fraction": 0.5},
            dict(self.gemini_weekly, id="gemini-empty-reset", reset_time=""),
            dict(self.gemini_weekly, id="gemini-unset-reset", reset_time="1970-01-01T00:00:00Z"),
            dict(self.gemini_weekly, id="gemini-unset-local", reset_time="1970-01-01T09:00:00+09:00"),
            dict(self.gemini_weekly, id="gemini-no-fraction", remaining_fraction=None),
        ]
        self.write_gemini([{"name": "Gemini Models", "buckets": [*other_buckets, self.gemini_weekly]}])
        result = self.run_plan()
        self.assertEqual(result.returncode, 0, result.stderr)
        row = next(line for line in self.entries(result.stdout) if line.startswith("-   제미나 "))
        self.assertIn("`________ 6%u`", row)

        self.write_gemini([{"name": "Gemini Models", "buckets": other_buckets}])
        result = self.run_plan()
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr.strip(), "Error: Antigravity did not return a Gemini weekly limit.")

    def test_missing_gemini_weekly_limit_has_a_stable_error(self):
        for reset in ("2026-12-02T21:25:09Z", "2026-12-02T21:55:09Z"):
            with self.subTest(reset=reset):
                self.write_gemini([
                    {"name": "Gemini Models", "buckets": [
                        dict(self.gemini_weekly, id="gemini-5h", window="5h", reset_time=reset),
                    ]},
                    {"name": "Claude and GPT models", "buckets": [dict(self.gemini_weekly, id="3p-weekly")]},
                ])
                result = self.run_plan()
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr.strip(), "Error: Antigravity did not return a Gemini weekly limit.")

    def test_invalid_gemini_weekly_data_fails_the_plan(self):
        for invalid in ({"remaining_fraction": "94%"}, {"remaining_fraction": 1.1}, {"reset_time": "unknown"}):
            with self.subTest(invalid=invalid):
                self.write_gemini([{"name": "Gemini Models", "buckets": [dict(self.gemini_weekly, **invalid)]}])
                result = self.run_plan()
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr.strip(), "Error: Antigravity returned invalid Gemini weekly usage data.")

    def test_grok_bot_row_drops_fraction_and_keeps_order(self):
        result = self.run_plan()
        self.assertEqual(result.returncode, 0, result.stderr)
        entries = self.entries(result.stdout)
        names = [re.match(r"^-   (\S+) ", line).group(1) for line in entries]
        self.assertEqual(names, EXPECTED_ORDER)
        reset = self.resets["grokbot"]
        self.assertIn(
            f"-   그록봇 (소진계획: `_______ 74%u`, `{korean_date(reset)}_오전2시`, "
            f"`Resets: {grok_bot_style(reset)}`)",
            entries,
        )

    def test_grok_bot_zero_percent_keeps_width(self):
        self.write_grok_bot(f"Weekly limit (X Premium+), 0%, Resets: {grok_bot_style(self.resets['grokbot'])}")
        result = self.run_plan()
        self.assertEqual(result.returncode, 0, result.stderr)
        row = next(line for line in self.entries(result.stdout) if line.startswith("-   그록봇 "))
        self.assertIn("`________ 0%u`", row)

    def test_grok_bot_trial_or_unknown_reset_fails_plan(self):
        # The note shows reset times, so a trial expiry or a missing reset is an error.
        # 노트는 초기화 시각을 보여 주므로, 체험 만료나 빠진 초기화 시각은 오류다.
        summaries = (
            f"Trial limit (X Premium+), 12.5%, Expires: {grok_bot_style(self.resets['grokbot'])}",
            "Weekly limit (X Premium+), 74.89%, Resets: unknown",
        )
        for summary in summaries:
            with self.subTest(summary=summary):
                self.write_grok_bot(summary)
                result = self.run_plan()
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertIn("Could not parse the Grok Bot summary", result.stderr)

    def test_grok_bot_failure_fails_plan_with_its_error(self):
        message = "Error: Grok Bot returned HTTP 401. Replace GROK_BOT_ACCESS_TOKEN with a fresh access token."
        self.write_source("grok-bot-cursor-usage.sh", exit_code=1, stderr=message)
        result = self.run_plan()
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn(message, result.stderr)


if __name__ == "__main__":
    unittest.main()
