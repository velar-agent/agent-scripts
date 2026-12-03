#!/usr/bin/env bash
# Read the selected organization's credit grants from the OpenAI Platform billing API.
# OpenAI Platform 결제 API에서 선택한 조직의 크레딧 지급 내역을 조회한다.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: openai-billing-credit-grants.sh [--json | --summary | --table]

Print the complete JSON response from the OpenAI billing API (default, --json).
Use --summary for calculated usage as JSON or --table for a tabular summary.
Both summaries show KST expiration dates and calculate usage from the unrounded
amounts for each grant. The total covers all issued grants.

OPENAI_SESSION_KEY  OpenAI Platform dashboard session key.
OPENAI_ORG_ID       Optional ID of the organization to query.

Set these in .env next to this script or export them in the environment.
Exported values take precedence. An interactive terminal prompts for a missing key.
See openai-billing-credit-grants.md for the .env setup instructions.

Open the Credit grants page in the intended organization.
https://platform.openai.com/settings/organization/billing/credit-grants
Open your browser's Network panel, reload, and select the credit_grants GET request.
Use the value after "Bearer " in its Authorization request header as the session
key. Use its OpenAI-Organization header to select the same organization here.
EOF
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

validate_credentials() {
  # Bearer tokens and organization IDs use ASCII in every locale.
  # 모든 로캘에서 Bearer 토큰과 조직 ID를 ASCII 문자로 검사한다.
  local LC_ALL=C
  [[ -n "$session_key" ]] || fail "Set OPENAI_SESSION_KEY to your dashboard session key. See --help."
  [[ "$session_key" != 'Bearer '* ]] || fail 'Remove the "Bearer " prefix from OPENAI_SESSION_KEY.'
  [[ "$session_key" =~ ^[A-Za-z0-9._~+/-]+=*$ ]] ||
    fail "Invalid OPENAI_SESSION_KEY. Check for spaces, invisible characters, or a copying error."
  [[ -z "$org_id" || "$org_id" =~ ^[A-Za-z0-9._-]+$ ]] ||
    fail "Invalid OPENAI_ORG_ID. Copy the organization ID from the request header."
}

format=json
for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; exit 0 ;;
    --json) format=json ;;
    --summary) format=summary ;;
    --table) format=table ;;
    -*)
      printf -v option '%q' "${arg%%=*}"
      fail "Unknown option $option. Run with --help for usage."
      ;;
    *) fail "Unexpected positional argument. Run with --help for usage." ;;
  esac
done

for cmd in curl python3; do
  command -v "$cmd" >/dev/null || fail "$cmd is required."
done

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
env_file="$script_dir/.env"
session_key=${OPENAI_SESSION_KEY:-}
org_id=${OPENAI_ORG_ID:-}
if [[ -f "$env_file" && ( -z "${OPENAI_SESSION_KEY+x}" || -z "${OPENAI_ORG_ID+x}" ) ]]; then
  # Parse the two recognized assignments from a single read of the shared .env.
  # 공용 .env를 한 번 열어 두 변수의 대입문만 읽는다.
  assignments=$(python3 - "$env_file" <<'PY'
import os
import re
import shlex
import sys

path = sys.argv[1]
pattern = re.compile(r"^\s*(?:export\s+)?(OPENAI_SESSION_KEY|OPENAI_ORG_ID)\s*=(.*)$")
try:
    with open(path, encoding="utf-8-sig") as stream:
        for line_number, line in enumerate(stream, 1):
            match = pattern.match(line)
            if match and match[1] not in os.environ:
                try:
                    # A comment starts between words. Keep an embedded hash for validation.
                    # 단어 사이에서 시작하는 주석만 제거하고 값 안의 #은 검증할 때까지 유지한다.
                    value = re.split(r"(?:^|\s)#", match[2], maxsplit=1)[0]
                    words = shlex.split(value)
                    if len(words) > 1:
                        raise ValueError
                except ValueError:
                    sys.exit(f"Error: Invalid {match[1]} assignment in {path} at line {line_number}.")
                print(match[1] + "=" + (words[0] if words else ""))
except (OSError, UnicodeError):
    sys.exit(f"Error: Could not read {path}.")
PY
  )
  while IFS= read -r assignment; do
    case "$assignment" in
      OPENAI_SESSION_KEY=*) session_key=${assignment#*=} ;;
      OPENAI_ORG_ID=*) org_id=${assignment#*=} ;;
    esac
  done <<< "$assignments"
fi
if [[ -z "$session_key" && -t 0 ]]; then
  IFS= read -rs -p 'OpenAI Platform session key: ' session_key || true
  printf '\n' >&2
fi
validate_credentials

body=$(mktemp)
trap 'rm -f "$body"' EXIT
# Pass credentials on stdin so they do not appear in curl's command-line arguments.
# 인증 정보가 curl의 명령줄 인자에 노출되지 않도록 표준 입력으로 전달한다.
http_status=$(
  {
    printf 'Authorization: Bearer %s\n' "$session_key"
    if [[ -n "$org_id" ]]; then
      printf 'OpenAI-Organization: %s\n' "$org_id"
    fi
  } | curl -q --silent --show-error --max-time 20 --header @- \
      --output "$body" --write-out '%{http_code}' \
      'https://api.openai.com/v1/dashboard/billing/credit_grants'
)
python3 - "$body" "$format" "$http_status" <<'PY'
import json
import re
import signal
import sys
import time
from datetime import datetime, timedelta, timezone
from decimal import Decimal

# Let consumers such as head close the output pipe normally.
# head 같은 명령이 출력 파이프를 닫으면 SIGPIPE로 종료한다.
signal.signal(signal.SIGPIPE, signal.SIG_DFL)

# Report dates and times in Korea Standard Time regardless of the system time zone. KST has no DST.
# 시스템 시간대와 관계없이 한국 표준시(KST)로 날짜와 시각을 표시한다. KST에는 일광 절약 시간이 없다.
KST = timezone(timedelta(hours=9))


def reject_nonfinite_number(value):
    raise ValueError(f"Invalid JSON number: {value}")


def parse_response(body, status, output_format):
    # Raw output only needs numeric syntax validation, even for very large numbers.
    # 원본 출력에서는 큰 숫자도 계산용 값으로 변환하지 않고 문법만 확인한다.
    raw = status == "200" and output_format == "json"
    parse_int, parse_float = (str, str) if raw else (int, Decimal)
    try:
        data = json.loads(body.decode("utf-8"), parse_int=parse_int, parse_float=parse_float,
                          parse_constant=reject_nonfinite_number)
    except ValueError:
        if status == "200":
            raise ValueError("OpenAI returned an invalid JSON response.") from None
        data = None
    if status == "200":
        return data

    # Report the API's error identifier. Free-form messages may echo a credential.
    # API 오류 식별자를 표시한다. 자유 형식 오류 메시지에는 인증 정보가 포함될 수 있다.
    error = data.get("error") if isinstance(data, dict) else None
    code = (error.get("code") or error.get("type")) if isinstance(error, dict) else None
    detail = ""
    if isinstance(code, str) and re.fullmatch(r"[a-z][a-z0-9_]{0,63}", code):
        detail = f" ({code})"
    hints = {
        "401": " Refresh the Credit grants page and use its current session key.",
        "403": " Check your billing access and OPENAI_ORG_ID.",
    }
    raise ValueError(f"OpenAI returned HTTP {status}{detail}.{hints.get(status, '')}")


def number(grant, key):
    value = grant.get(key) if isinstance(grant, dict) else None
    if type(value) not in (int, Decimal) or not Decimal(value).is_finite():
        raise ValueError(f"Expected a finite number for {key}.")
    return Decimal(value)


def kst_datetime(timestamp):
    # Drop fractional seconds so times match the second-resolution ISO-8601 used by the other services.
    # 다른 서비스의 초 단위 ISO-8601과 맞도록 소수 초는 버린다.
    return datetime.fromtimestamp(float(timestamp), KST).replace(microsecond=0)


def kst_date(timestamp):
    return kst_datetime(timestamp).date().isoformat()


def kst_time(timestamp):
    return kst_datetime(timestamp).isoformat()


def usage(used, granted):
    percent = round(100 * used / granted, 2) if granted > 0 else None
    return {"used_usd": used, "granted_usd": granted, "used_percent": percent}


def report(payload):
    container = payload.get("grants") if isinstance(payload, dict) else None
    grants = container.get("data") if isinstance(container, dict) else None
    if not isinstance(grants, list):
        raise ValueError("Expected an array in grants.data.")
    now = time.time()
    total_used = total_granted = Decimal(0)
    rows = []
    for grant in sorted(grants, key=lambda g: number(g, "effective_at"), reverse=True):
        used = number(grant, "used_amount")
        granted = number(grant, "grant_amount")
        expires = number(grant, "expires_at") if grant.get("expires_at") is not None else None
        scheduled = grant.get("is_scheduled")
        if scheduled is not None and not isinstance(scheduled, bool):
            raise ValueError("Expected a boolean for is_scheduled.")
        if scheduled:
            state = "Pending"
        else:
            # Count actual usage of issued grants, including expired ones. Unspent credit can expire.
            # 만료된 건도 지급 합계에 포함하며, 만료된 미사용 잔액은 사용액에 더하지 않는다.
            total_used += used
            total_granted += granted
            if expires is not None and expires <= now:
                state = "Expired"
            elif used >= granted:
                state = "Inactive"
            else:
                state = "Available"
        rows.append({
            "received": kst_date(grant["effective_at"]),
            "state": state,
            "expires": kst_date(expires) if expires is not None else None,
            "expires_at": kst_time(expires) if expires is not None else None,
            **usage(used, granted),
        })
    total = usage(total_used, total_granted) if total_granted > 0 else None
    return {"total": total, "grants": rows}


def percent(value):
    return "N/A" if value is None else f"{value:.2f}%"


def print_table(result):
    if not result["grants"]:
        print("No credit grants found.")
        return
    total = result["total"]
    if total is None:
        print("Total used: N/A")
    else:
        print(f"Total used: {percent(total['used_percent'])} "
              f"(${total['used_usd']:.2f} / ${total['granted_usd']:.2f})")
    row = "{:<10}  {:<9}  {:<10}  {:>7}  {:>10}  {:>10}"
    print(row.format("Received", "State", "Expires", "Usage", "Used", "Granted"))
    for grant in result["grants"]:
        print(row.format(grant["received"], grant["state"], grant["expires"] or "-",
                         percent(grant["used_percent"]),
                         f"${grant['used_usd']:.2f}", f"${grant['granted_usd']:.2f}"))


try:
    response_path, output_format, status = sys.argv[1:]
    with open(response_path, "rb") as response:
        body = response.read()
    payload = parse_response(body, status, output_format)
    if output_format == "json":
        sys.stdout.buffer.write(body)
    else:
        result = report(payload)
        if output_format == "summary":
            print(json.dumps(result, default=float, allow_nan=False, indent=2))
        else:
            print_table(result)
except (KeyError, TypeError, ValueError, ArithmeticError, OSError) as error:
    sys.exit(f"Error: Could not read OpenAI credit grants: {error}")
PY
