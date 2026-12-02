import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "openai-billing-credit-grants.sh"
MOCK_CURL = """#!/usr/bin/env python3
import os
import sys
from pathlib import Path

Path(os.environ["HEADERS_FILE"]).write_text(sys.stdin.read())
Path(sys.argv[sys.argv.index("--output") + 1]).write_text(os.environ["RESPONSE_BODY"])
print(os.environ["HTTP_STATUS"], end="")
"""


class BillingCreditGrantsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.script = self.directory / SCRIPT.name
        shutil.copy2(SCRIPT, self.script)
        curl = self.directory / "curl"
        curl.write_text(MOCK_CURL)
        curl.chmod(0o755)
        self.headers = self.directory / "headers"
        self.dotenv = self.directory / ".env"
        self.dotenv.write_text("export OPENAI_SESSION_KEY='test-key' # test credential\n")

    def run_cli(self, body, *options, status=200, **settings):
        env = os.environ.copy()
        for key in ("OPENAI_SESSION_KEY", "OPENAI_ORG_ID"):
            env.pop(key, None)
        env.update(
            PATH=str(self.directory) + os.pathsep + env["PATH"], TZ="UTC",
            HEADERS_FILE=str(self.headers), HTTP_STATUS=str(status),
            RESPONSE_BODY=body if isinstance(body, str) else json.dumps(body), **settings,
        )
        return subprocess.run(
            [self.script, *options], env=env, stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=10,
        )

    def test_json_and_table_report_each_grant_and_only_sum_issued_credit(self):
        body = {"grants": {"data": [
            {"effective_at": 0, "expires_at": 86400, "grant_amount": 20, "used_amount": 5},
            {"effective_at": 86400, "grant_amount": 80, "used_amount": 0},
            {"effective_at": 172800, "expires_at": None, "grant_amount": 1000, "used_amount": 0,
             "is_scheduled": True},
        ]}}
        result = self.run_cli(body, OPENAI_ORG_ID="org-test")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["total"], {"granted_usd": 100, "used_usd": 5, "used_percent": 5})
        self.assertEqual([(g["state"], g["expires"], g["used_percent"]) for g in report["grants"]],
                         [("Pending", None, 0), ("Available", None, 0), ("Expired", "1970-01-02", 25)])
        self.assertEqual(self.headers.read_text().splitlines(),
                         ["Authorization: Bearer test-key", "OpenAI-Organization: org-test"])
        table = self.run_cli(body, "--table")
        self.assertEqual(table.returncode, 0, table.stderr)
        self.assertIn("25.00%", table.stdout)

    def test_invisible_characters_and_embedded_hash_fail_before_request(self):
        installed = subprocess.check_output(["locale", "-a"], text=True).splitlines()
        utf8 = next((name for name in installed if name.lower().endswith(("utf8", "utf-8"))), None)
        for locale_name in ("C", utf8):
            with self.subTest(locale=locale_name):
                if locale_name is None:
                    self.skipTest("No UTF-8 locale is installed.")
                for assignment in ("OPENAI_SESSION_KEY=test\u200bkey", "OPENAI_ORG_ID=org-test#unexpected"):
                    self.dotenv.write_text("OPENAI_SESSION_KEY=test-key\n" + assignment + "\n")
                    result = self.run_cli({}, LC_ALL=locale_name)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(assignment.split("=")[0], result.stderr)
                    self.assertFalse(self.headers.exists())

    def test_empty_export_overrides_dotenv_session_key(self):
        result = self.run_cli({}, OPENAI_SESSION_KEY="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Set OPENAI_SESSION_KEY", result.stderr)
        self.assertFalse(self.headers.exists())

    def test_invalid_dotenv_reports_line_without_printing_value(self):
        self.dotenv.write_text("\nOPENAI_SESSION_KEY='private-test-value\n")
        result = self.run_cli({})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("line 2", result.stderr)
        self.assertNotIn("private-test-value", result.stderr)
        self.assertFalse(self.headers.exists())

    def test_invalid_timestamp_identifies_the_field(self):
        grant = {"effective_at": 0, "expires_at": "tomorrow", "grant_amount": 5, "used_amount": 0}
        result = self.run_cli({"grants": {"data": [grant]}})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("Expected a finite number for expires_at", result.stderr)

    def test_http_errors_identify_cause_without_echoing_response_message(self):
        for status, body, detail in (
            (401, "<html>private request details</html>", "current session key"),
            (403, {"error": {"message": "private request details"}}, "OPENAI_ORG_ID"),
            (429, {"error": {"code": "rate_limit_exceeded", "message": "private request details"}},
             "rate_limit_exceeded"),
        ):
            with self.subTest(status=status):
                result = self.run_cli(body, status=status)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"HTTP {status}", result.stderr)
                self.assertIn(detail, result.stderr)
                self.assertNotIn("private request details", result.stderr)


if __name__ == "__main__":
    unittest.main()
