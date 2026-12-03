import json
import os
import shutil
import signal
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "openai-billing-credit-grants.sh"
MOCK_CURL = """#!/usr/bin/env python3
import os
import shutil
import sys
from pathlib import Path

Path(os.environ["HEADERS_FILE"]).write_text(sys.stdin.read())
shutil.copyfile(os.environ["RESPONSE_FILE"], sys.argv[sys.argv.index("--output") + 1])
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

    def run_cli(self, body, *options, status=200, binary=False, stdout=subprocess.PIPE, **settings):
        response_file = self.directory / "response.json"
        if not isinstance(body, (str, bytes)):
            body = json.dumps(body)
        response_file.write_bytes(body.encode("utf-8") if isinstance(body, str) else body)
        env = os.environ.copy()
        for key in ("OPENAI_SESSION_KEY", "OPENAI_ORG_ID"):
            env.pop(key, None)
        env.update(
            PATH=str(self.directory) + os.pathsep + env["PATH"], TZ="UTC",
            HEADERS_FILE=str(self.headers), HTTP_STATUS=str(status),
            RESPONSE_FILE=str(response_file),
        )
        env.update(settings)
        return subprocess.run(
            [self.script, *options], env=env, stdin=subprocess.DEVNULL,
            stdout=stdout, stderr=subprocess.PIPE, text=not binary, timeout=10,
        )

    def test_default_and_json_return_the_entire_response_verbatim(self):
        body = (
            '{\r\n  "object": "credit_summary", "total_available": 1.23000000000000000001,\r\n'
            '  "grants": {"object":"list", "data":[{"id":"g1", "expires_at":null, "extra":true}]},\r\n'
            '  "metadata": {"labels":["크레딧", null]}\r\n}'
        )
        for options in ((), ("--json",)):
            with self.subTest(options=options):
                result = self.run_cli(body, *options, binary=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, body.encode("utf-8"))

    def test_raw_preserves_numbers_beyond_python_numeric_limits(self):
        body = "[" + "7" * 5000 + ",1e9999999999999999999999999]"
        result = self.run_cli(body, "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, body)

    def test_closed_output_pipe_exits_quietly(self):
        reader, writer = os.pipe()
        os.close(reader)
        with os.fdopen(writer, "wb") as pipe:
            result = self.run_cli({"grants": {"data": []}}, stdout=pipe)
        self.assertEqual(result.returncode, 128 + signal.SIGPIPE)
        self.assertEqual(result.stderr, "")

    def test_only_summary_formats_require_grants_data(self):
        body = '{"credits":{"items":[]},"version":2}'
        raw = self.run_cli(body)
        self.assertEqual(raw.returncode, 0, raw.stderr)
        self.assertEqual(raw.stdout, body)
        for option in ("--summary", "--table"):
            with self.subTest(option=option):
                result = self.run_cli(body, option)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("grants.data", result.stderr)

    def test_summary_and_table_report_each_grant_and_only_sum_issued_credit(self):
        body = {"grants": {"data": [
            {"effective_at": 0, "expires_at": 86400, "grant_amount": 20, "used_amount": 5},
            {"effective_at": 86400, "grant_amount": 80, "used_amount": 0},
            {"effective_at": 172800, "expires_at": None, "grant_amount": 1000, "used_amount": 0,
             "is_scheduled": True},
        ]}}
        result = self.run_cli(body, "--summary", OPENAI_ORG_ID="org-test")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["total"], {"granted_usd": 100, "used_usd": 5, "used_percent": 5})
        self.assertEqual(
            [(g["state"], g["expires"], g["expires_at"], g["used_percent"]) for g in report["grants"]],
            [("Pending", None, None, 0), ("Available", None, None, 0),
             ("Expired", "1970-01-02", "1970-01-02T09:00:00+09:00", 25)])
        self.assertEqual(self.headers.read_text().splitlines(),
                         ["Authorization: Bearer test-key", "OpenAI-Organization: org-test"])
        table = self.run_cli(body, "--table")
        self.assertEqual(table.returncode, 0, table.stderr)
        self.assertIn("25.00%", table.stdout)

    def test_summary_reports_kst_expiration_time_regardless_of_system_time_zone(self):
        # 1797119087 is 2026-12-12T23:44:47Z, so a system-local date would be a day early in UTC or EST.
        # States are not asserted because these grants expire on 2026-12-13.
        body = {"grants": {"data": [
            {"effective_at": 1794527087, "expires_at": 1797119087.0, "grant_amount": 10, "used_amount": 1},
            {"effective_at": 1794527087.5, "expires_at": 1797119087.75, "grant_amount": 10,
             "used_amount": 1},
        ]}}
        for time_zone in ("UTC0", "EST5", "KST-9"):
            with self.subTest(time_zone=time_zone):
                result = self.run_cli(body, "--summary", TZ=time_zone)
                self.assertEqual(result.returncode, 0, result.stderr)
                grants = json.loads(result.stdout)["grants"]
                self.assertEqual([(g["received"], g["expires"], g["expires_at"]) for g in grants],
                                 [("2026-11-13", "2026-12-13", "2026-12-13T08:44:47+09:00")] * 2)
                # The table keeps its columns and shows only the KST date.
                table = self.run_cli(body, "--table", TZ=time_zone)
                self.assertEqual(table.returncode, 0, table.stderr)
                lines = table.stdout.splitlines()
                self.assertEqual(lines[1].split(), "Received State Expires Usage Used Granted".split())
                self.assertEqual([line.split()[2] for line in lines[2:]], ["2026-12-13"] * 2)
                self.assertNotIn("08:44:47", table.stdout)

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
        result = self.run_cli({"grants": {"data": [grant]}}, "--summary")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("Expected a finite number for expires_at", result.stderr)

    def test_malformed_json_success_has_empty_stdout(self):
        for body in (
            "<html>unexpected response</html>", '{"total_used": NaN}',
            "{}".encode("utf-8-sig"), '{"a":1}'.encode("utf-16-le"), b'{"a":"\xff"}',
        ):
            with self.subTest(body=body):
                result = self.run_cli(body)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("invalid JSON response", result.stderr)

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
                self.assertEqual(result.stdout, "")
                self.assertIn(f"HTTP {status}", result.stderr)
                self.assertIn(detail, result.stderr)
                self.assertNotIn("private request details", result.stderr)


if __name__ == "__main__":
    unittest.main()
