#!/usr/bin/env bash
# Query Claude Platform promotional credits with a session key from .env or the environment.
# .env 또는 환경변수의 세션 키로 Claude Platform 프로모션 크레딧을 조회한다.
# Environment values take precedence over the env file and make .env optional.
# 환경변수의 값을 env 파일보다 우선하며, 환경변수만 설정하면 .env는 없어도 된다.
# Call the billing page's private endpoint directly; claude-organizations-prepaid-credits.md explains how to extract the values.
# 청구 페이지의 비공개 엔드포인트를 직접 호출하며, 값을 추출하는 방법은 claude-organizations-prepaid-credits.md에 있다.
# Print the API's JSON response unchanged by default; --summary prints each credit's usage rate, balance, and expiry.
# 기본 출력은 API의 JSON 응답 그대로이며, --summary는 크레딧별 사용률·잔액·만료 시각을 출력한다.

set -euo pipefail

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 was not found in PATH." >&2
  exit 1
fi

# Clear CDPATH so cd prints nothing and the directory of this script is found.
# cd가 경로를 출력하지 않도록 CDPATH를 비워 스크립트가 있는 디렉터리를 정확히 찾는다.
script_dir="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec python3 - "$script_dir" "$@" <<'PY'
import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from decimal import Decimal
from fractions import Fraction
from pathlib import Path

# Use the endpoint behind the "Promotional credits" table on /settings/billing.
# /settings/billing의 "Promotional credits" 표가 쓰는 엔드포인트를 사용한다.
CREDITS_URL = "https://platform.claude.com/api/organizations/{org}/prepaid/credits"
SESSION_ENV = "CLAUDE_PLATFORM_SESSION_KEY"
ORG_ENV = "CLAUDE_PLATFORM_ORG_ID"
SESSION_COOKIE = "sessionKey"
EXTRACTION_DOC = "claude-organizations-prepaid-credits.md"
REQUEST_TIMEOUT = 20
UUID_RE = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
MONTHS = (
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
)


def read_env_file(env_file, names):
    # Parse only the needed assignments; never execute or expand .env contents.
    # 필요한 대입문만 파싱하며 .env 내용을 실행하거나 변수 확장하지 않는다.
    try:
        lines = env_file.read_text(encoding="utf-8-sig").splitlines()
    except FileNotFoundError:
        lines = []
    except (OSError, UnicodeError):
        raise RuntimeError(f"Could not read env file: {env_file}") from None
    pattern = re.compile(r"^\s*(?:export\s+)?(" + "|".join(names) + r")\s*=(.*)$")
    values = {}
    for line_number, line in enumerate(lines, start=1):
        match = pattern.match(line)
        if match is None:
            continue
        name = match.group(1)
        try:
            parts = shlex.split(match.group(2), comments=True, posix=True)
        except ValueError:
            parts = None
        if parts is None or len(parts) > 1:
            raise RuntimeError(f"Invalid {name} assignment in {env_file} at line {line_number}.")
        values[name] = parts[0] if parts else ""
    return values


def read_settings(env_file):
    # An environment value takes precedence over the env file, variable by variable.
    # 변수마다 환경변수의 값을 env 파일보다 우선한다.
    values = {name: os.environ.get(name) for name in (SESSION_ENV, ORG_ENV)}
    missing = [name for name, value in values.items() if value is None]
    if missing:
        values.update(read_env_file(env_file, missing))
    for name, value in values.items():
        if value is None or not value.strip():
            raise RuntimeError(f"Set {name} in the environment or in {env_file}.")
    session = values[SESSION_ENV].strip()
    organization = values[ORG_ENV].strip()
    # Accept only token characters so the value cannot break out of the request header.
    # 값이 요청 헤더를 벗어나지 못하도록 토큰에 쓰이는 문자만 받는다.
    if re.fullmatch(r"[A-Za-z0-9._~+/-]+=*", session) is None:
        raise RuntimeError(f"{SESSION_ENV} must contain only the cookie value, without '{SESSION_COOKIE}='.")
    if UUID_RE.fullmatch(organization) is None:
        raise RuntimeError(f"{ORG_ENV} must be an organization ID in UUID form.")
    return session, organization.lower()


def error_type(body):
    # Return the API's error type, and whether the body is JSON at all.
    # API 오류 유형과, 본문이 JSON인지를 함께 돌려준다.
    try:
        data = json.loads(body.decode("utf-8", errors="replace"))
    except ValueError:
        return "", False
    error = data.get("error") if isinstance(data, dict) else None
    kind = error.get("type") if isinstance(error, dict) else None
    # Show only an identifier; a free-form error message may echo the session key.
    # 식별자만 표시한다. 자유 형식 오류 메시지에는 세션 키가 포함될 수 있다.
    if not isinstance(kind, str) or re.fullmatch(r"[a-z][a-z0-9_]{0,63}", kind) is None:
        kind = ""
    return kind, True


def fetch_credits(session, organization):
    curl = shutil.which("curl")
    if curl is None:
        raise RuntimeError("curl was not found in PATH.")
    # Pass the session key through stdin, avoiding command arguments and temporary files.
    # 세션 키를 표준 입력으로 전달해 명령 인자와 임시 파일에 남기지 않는다.
    environment = os.environ.copy()
    environment.pop(SESSION_ENV, None)
    try:
        result = subprocess.run(
            [
                curl, "--disable", "--silent", "--max-time", str(REQUEST_TIMEOUT),
                "--header", "@-", "--write-out", "\n%{http_code}", CREDITS_URL.format(org=organization),
            ],
            input=f"Cookie: {SESSION_COOKIE}={session}\n".encode("ascii"),
            capture_output=True,
            env=environment,
            timeout=REQUEST_TIMEOUT + 5,
        )
    except subprocess.TimeoutExpired:
        raise RuntimeError("Timed out waiting for Claude Platform.") from None
    if result.returncode == 28:
        raise RuntimeError("Timed out waiting for Claude Platform.")
    if result.returncode != 0:
        raise RuntimeError(f"Could not reach Claude Platform (curl exit code {result.returncode}).")
    body, separator, status = result.stdout.rpartition(b"\n")
    status = status.decode("ascii", errors="replace")
    if not separator or not re.fullmatch(r"[0-9]{3}", status):
        raise RuntimeError("curl did not return a valid HTTP status.")
    if status != "200":
        kind, is_json = error_type(body)
        detail = f"Claude Platform returned HTTP {status}" + (f" ({kind})." if kind else ".")
        if status == "403" and not is_json:
            # A non-JSON 403 comes from the edge in front of the API, not from the session check.
            # JSON이 아닌 403은 세션 검사가 아니라 API 앞단에서 온 응답이다.
            detail += " The request was blocked before reaching the API."
        elif status in ("401", "403"):
            # An invalid session key gets 403 with the permission_error type.
            # 잘못된 세션 키에는 permission_error 유형의 403이 온다.
            detail += (
                f" Replace {SESSION_ENV} with a fresh session key from an account that can view billing"
                f" (see {EXTRACTION_DOC})."
            )
        elif status == "404":
            detail += f" Check {ORG_ENV}."
        elif status == "429":
            detail += " Wait before retrying."
        raise RuntimeError(detail)
    return body


def reject_constant(name):
    raise ValueError(f"invalid JSON number: {name}")


def parse_credits(body, exact):
    # Decode strictly so a corrupted body is reported, not printed with replacement characters.
    # 손상된 본문을 대체 문자로 바꿔 출력하지 않고 오류로 알리도록 엄격하게 디코딩한다.
    # Read numbers exactly for calculations, or keep them as text when the body is only validated.
    # 계산할 때는 숫자를 정확한 값으로 읽고, 본문을 검증만 할 때는 문자열로 둔다.
    try:
        data = json.loads(
            body.decode("utf-8"),
            parse_int=int if exact else str,
            parse_float=Decimal if exact else str,
            parse_constant=reject_constant,
        )
    except ValueError:
        raise RuntimeError("Claude Platform returned invalid JSON.") from None
    if not isinstance(data, dict):
        raise RuntimeError("Claude Platform returned an invalid credit response.")
    return data


def parse_timestamp(value):
    try:
        text = value.replace("Z", "+00:00")
        # Older Pythons read only three or six fractional digits, so normalize to six.
        # 이전 버전의 Python은 소수 초를 세 자리나 여섯 자리로만 읽으므로 여섯 자리로 맞춘다.
        text = re.sub(r"\.([0-9]+)", lambda match: "." + match.group(1)[:6].ljust(6, "0"), text, count=1)
        moment = datetime.fromisoformat(text)
    except (AttributeError, TypeError, ValueError):
        raise RuntimeError("Claude Platform returned an invalid credit timestamp.") from None
    # Read a value without an offset, such as a bare date, as UTC, following the web app's convention.
    # 날짜만 있는 값처럼 오프셋이 없는 값은 웹 앱의 관례에 따라 UTC로 읽는다.
    return moment if moment.tzinfo is not None else moment.replace(tzinfo=timezone.utc)


def format_expiry(value):
    # The billing page shows a dash for a missing or empty expiry.
    # 청구 페이지는 만료 시각이 없거나 비어 있으면 줄표를 표시한다.
    if value is None or value == "":
        return "none"
    # Show local time with the year; monthly credits can expire in the next year.
    # 현지 시각으로 연도까지 적는다. 월간 크레딧은 다음 해에 만료될 수 있다.
    moment = parse_timestamp(value).astimezone()
    return f"{MONTHS[moment.month - 1]} {moment.day}, {moment.year}, {moment.hour:02d}:{moment.minute:02d}"


def is_amount(value):
    # The exact type check also excludes bool, which is a subclass of int.
    # 정확한 자료형 검사로 int의 하위 자료형인 bool도 제외한다.
    if type(value) not in (int, Decimal):
        return False
    # Reject magnitudes no balance can have, such as 1e9999999, before doing arithmetic on them.
    # 1e9999999처럼 잔액일 수 없는 크기의 값은 연산하기 전에 거른다.
    number = Decimal(value)
    return number.is_finite() and (number == 0 or -30 <= number.adjusted() <= 30)


def format_money(minor_units, currency):
    # The billing page shows minor units as hundredths for every currency.
    # 청구 페이지는 통화와 관계없이 최소 단위를 1/100로 표시한다.
    text = f"{Decimal(minor_units) / 100:,.2f}"
    if not isinstance(currency, str) or not currency.strip():
        return text
    return f"${text}" if currency.strip().upper() == "USD" else f"{text} {currency.strip().upper()}"


def format_used(granted, remaining):
    # Use exact fractions so fractional or very large amounts are not shifted by rounding.
    # 소수 금액이나 매우 큰 금액이 반올림으로 어긋나지 않도록 정확한 분수 연산을 쓴다.
    granted, remaining = Fraction(granted), Fraction(remaining)
    # Floor to two decimals so a credit with balance left never shows 100%.
    # 잔액이 남은 크레딧이 100%로 표시되지 않도록 소수 둘째 자리 아래를 버린다.
    hundredths = (granted - remaining) * 10000 // granted
    return f"{hundredths // 100}.{hundredths % 100:02d}".rstrip("0").rstrip(".")


def print_summary(data):
    # A response without the credit list is not a credit balance; never report it as "no credits".
    # 크레딧 목록이 없는 응답은 잔액 응답이 아니므로 "크레딧 없음"으로 보고하지 않는다.
    if "promo_tranches" not in data:
        raise RuntimeError("Claude Platform returned an invalid credit response.")
    tranches = data["promo_tranches"]
    if tranches is None:
        tranches = []
    if not isinstance(tranches, list):
        raise RuntimeError("Claude Platform returned an invalid credit response.")
    now = datetime.now(timezone.utc)
    lines = []
    for tranche in tranches:
        if not isinstance(tranche, dict):
            raise RuntimeError("Claude Platform returned an invalid credit response.")
        expires = tranche.get("expires_at")
        # Skip expired credits, as the billing page does.
        # 청구 페이지처럼 만료된 크레딧은 표시하지 않는다.
        if expires and parse_timestamp(expires) <= now:
            continue
        granted = tranche.get("granted_amount_minor_units")
        remaining = tranche.get("remaining_amount_minor_units")
        if not is_amount(remaining):
            raise RuntimeError("Claude Platform returned an invalid credit amount.")
        name = tranche.get("name")
        parts = [" ".join(name.split()) if isinstance(name, str) and name.strip() else "Promotional credit"]
        currency = tranche.get("currency")
        # The page shows the remaining share; print the used share with the same two amounts.
        # 페이지는 남은 비율을 보여 준다. 같은 두 금액과 함께 사용한 비율을 적는다.
        if is_amount(granted) and granted > 0 and 0 <= remaining <= granted:
            parts.append(f"{format_used(granted, remaining)}% used")
            parts.append(f"{format_money(remaining, currency)} of {format_money(granted, currency)} remaining")
        else:
            # Without a valid granted amount there is no ratio, as on the page.
            # 유효한 지급액이 없으면 페이지처럼 비율 없이 잔액만 적는다.
            parts.append(f"{format_money(remaining, currency)} remaining")
        # Fall back to the real expiry when the display value is missing or empty.
        # 표시용 값이 없거나 비어 있으면 실제 만료 시각을 쓴다.
        parts.append(f"Expires: {format_expiry(tranche.get('shown_expires_at') or expires)}")
        lines.append(", ".join(parts))
    if not lines:
        # A successful lookup with nothing to show is not a failure; credits expire regularly.
        # 표시할 크레딧이 없는 정상 조회는 실패가 아니다. 크레딧은 주기적으로 만료된다.
        print("No active promotional credits.")
        return
    print("\n".join(lines))


def main():
    default_env_file = Path(sys.argv[1]) / ".env"
    parser = argparse.ArgumentParser(
        prog="claude-organizations-prepaid-credits.sh",
        description="Print the Claude Platform credit balance JSON response exactly as the API returned it.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Authentication:\n"
            f"  Set {SESSION_ENV} and {ORG_ENV}\n"
            "  in the environment or in the env file.\n"
            "  With both in the environment, .env is optional.\n"
            "  The environment takes precedence over .env and --env-file.\n"
            "  The session key is not refreshed automatically; replace it when it expires.\n"
            f"  {EXTRACTION_DOC} explains how to extract both values.\n\n"
            "--summary prints one line per promotional credit, with the expiry in local time:\n"
            "  API credit (Max), 25% used, $75.00 of $100.00 remaining, Expires: January 9, 2027, 09:00\n\n"
            "Requires python3 and curl."
        ),
    )
    parser.add_argument("--summary", action="store_true", help="print each promotional credit's usage rate, balance, and expiry")
    parser.add_argument("--env-file", type=Path, default=default_env_file, metavar="PATH", help="env file (default: .env next to this script)")
    args = parser.parse_args(sys.argv[2:])
    session, organization = read_settings(args.env_file)
    body = fetch_credits(session, organization)
    if args.summary:
        print_summary(parse_credits(body, exact=True))
    else:
        # Validate the body, then write it unchanged so the output is the API's actual response.
        # 본문을 검증한 뒤 그대로 써서, 출력이 API의 실제 응답 그대로가 되게 한다.
        parse_credits(body, exact=False)
        sys.stdout.buffer.write(body)
        sys.stdout.buffer.flush()


try:
    main()
except (OSError, RuntimeError, ValueError, ArithmeticError) as error:
    print(f"Error: {error}", file=sys.stderr)
    sys.exit(1)
PY
