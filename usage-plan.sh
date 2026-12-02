#!/usr/bin/env bash
# Print the weekly limits of Codex, Claude, Gemini, Muse, and Grok Bot as a burn-plan list.
# 코덱스, 클로드, 제미나, 뮤으즈, 그록봇의 주간 한도를 소진계획 한 목록으로 출력한다.
# 사용률 칸은 12칸이다. 부족한 왼쪽은 밑줄로 채우고, 본문 앞에는 공백을 둔다.
# 예: `_______ 50%u`, `_ 36%u, 59%u`
# Floor reset times to the hour; use 오전 for 0–11, 오후 for 12–18, and 저녁 for 19–23.
# 초기화 시각은 분·초를 버려 해당 정각으로 내리고, 0–11시는 오전, 12–18시는 오후, 19–23시는 저녁이다.
# Examples: 2:02 AM → 오전2시, 15:42 → 오후3시, 8:00 PM → 저녁8시.
# 예: 2:02 AM → 오전2시, 15:42 → 오후3시, 8:00 PM → 저녁8시

set -euo pipefail

print_help() {
  cat <<EOF
usage: $(basename "$0") [-h] [--timeout SECONDS]

Print today's date and the weekly burn plan for Codex, Claude, Gemini, Muse, and Grok Bot.

options:
  -h, --help         show this help message and exit
  --timeout SECONDS  Maximum time to wait for the Codex and Claude sources (default: 20).
EOF
}

fail() {
  echo "Error: $*" >&2
  exit 1
}

timeout=20

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      print_help
      exit 0
      ;;
    --timeout)
      [[ $# -ge 2 ]] || fail "--timeout requires a value"
      timeout="$2"
      shift 2
      ;;
    --timeout=*)
      timeout="${1#--timeout=}"
      shift
      ;;
    *)
      print_help >&2
      fail "unrecognized argument: $1"
      ;;
  esac
done

# Accept only positive, finite numbers in curl --max-time form and pass them to the Codex and Claude queries.
# The Gemini, Muse, and Grok Bot queries take no timeout option.
# curl --max-time 형식에 맞는 양의 유한한 수만 허용하고, 코덱스·클로드 조회에 그대로 넘긴다.
# 제미나·뮤으즈·그록봇 조회에는 시간 제한 옵션이 없다.
if ! [[ "$timeout" =~ ^[0-9]*\.?[0-9]+$ ]] || ! awk -v t="$timeout" 'BEGIN { exit !(t > 0) }'; then
  fail "--timeout must be a positive, finite number"
fi

command -v python3 >/dev/null 2>&1 || fail "python3 was not found in PATH."

script_dir=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Run the five queries concurrently. On failure, print that query's error as is and exit.
# 다섯 조회는 서로 기다리지 않는다. 실패하면 쪽의 오류를 그대로 보여 주고 끝낸다.
"$script_dir/codex-account-rateLimits-read.py" --weekly-limit --timeout "$timeout" \
  >"$work/codex" 2>"$work/codex.err" &
codex_pid=$!
"$script_dir/claude-usage.sh" --summary --timeout "$timeout" \
  >"$work/claude" 2>"$work/claude.err" &
claude_pid=$!
"$script_dir/agy-print-usage.sh" --output-format-json \
  >"$work/gemini" 2>"$work/gemini.err" &
gemini_pid=$!
"$script_dir/muse-usage.sh" \
  >"$work/muse" 2>"$work/muse.err" &
muse_pid=$!
# grok-bot-cursor-usage.sh has no --timeout option; its curl waits up to 20 seconds and the request process up to 25.
# grok-bot-cursor-usage.sh에는 --timeout 옵션이 없고, curl은 20초, 요청 프로세스는 25초까지 기다린다.
"$script_dir/grok-bot-cursor-usage.sh" --summary \
  >"$work/grokbot" 2>"$work/grokbot.err" &
grokbot_pid=$!

codex_ec=0
claude_ec=0
gemini_ec=0
muse_ec=0
grokbot_ec=0
wait "$codex_pid" || codex_ec=$?
wait "$claude_pid" || claude_ec=$?
wait "$gemini_pid" || gemini_ec=$?
wait "$muse_pid" || muse_ec=$?
wait "$grokbot_pid" || grokbot_ec=$?

if [[ "$codex_ec" -ne 0 || "$claude_ec" -ne 0 || "$gemini_ec" -ne 0 || "$muse_ec" -ne 0 || "$grokbot_ec" -ne 0 ]]; then
  cat "$work/codex.err" "$work/claude.err" "$work/gemini.err" "$work/muse.err" "$work/grokbot.err" >&2
  exit 1
fi

python3 - "$work/codex" "$work/claude" "$work/gemini" "$work/muse" "$work/grokbot" <<'PY'
import json
import math
import re
import sys
from datetime import datetime, timedelta, timezone

UNIX_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
WEEKDAYS = "월화수목금토일"
SHORT_MONTHS = {
    "Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6,
    "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12,
}
LONG_MONTHS = {
    "January": 1, "February": 2, "March": 3, "April": 4, "May": 5, "June": 6,
    "July": 7, "August": 8, "September": 9, "October": 10, "November": 11, "December": 12,
}
CODEX_RE = re.compile(
    r"^Weekly limit: (?P<left>\d+)% left"
    r"(?: \((?P<reset>resets (?P<hour>\d{1,2}):(?P<minute>\d{2}) "
    r"(?P<ampm>AM|PM) on (?P<day>\d{1,2}) (?P<month>[A-Z][a-z]{2}))\))?$"
)
GROK_BOT_RE = re.compile(
    r", (?P<pct>\d+(?:\.\d+)?)%, "
    r"(?P<reset>Resets: (?P<month>[A-Z][a-z]+) (?P<day>\d{1,2}), "
    r"(?P<hour>\d{2}):(?P<minute>\d{2}))$"
)
CLAUDE_RESET_RE = re.compile(
    r"Resets (?P<month>[A-Z][a-z]{2}) (?P<day>\d{1,2})(?:, (?P<year>\d{4}))? at "
    r"(?P<hour>\d{1,2})(?::(?P<minute>\d{2}))?(?P<ampm>am|pm) \([^)]*\)"
)
MUSE_RESET_RE = re.compile(
    r"Resets (?P<month>[A-Z][a-z]{2}) (?P<day>\d{1,2}) at "
    r"(?P<hour>\d{1,2}):(?P<minute>\d{2}) (?P<ampm>AM|PM)"
)


def read_text(path):
    with open(path) as handle:
        return handle.read().strip()


def local_now():
    # 요약 문구의 시각은 이미 이 기계의 현지 벽시각이다.
    return datetime.now().astimezone().replace(tzinfo=None)


def wall_clock(year, month, day, hour, minute, now):
    if year is None:
        candidate = datetime(now.year, month, day, hour, minute)
        # 연말이면 내년 1월처럼, 올해로 읽으면 이미 지난 날짜가 된다.
        if candidate < now - timedelta(days=2):
            candidate = datetime(now.year + 1, month, day, hour, minute)
        return candidate
    return datetime(year, month, day, hour, minute)


def clock_24(hour, minute, ampm):
    hour = int(hour)
    minute = int(minute)
    if ampm is None:
        return hour, minute
    marker = ampm.lower()
    if marker == "pm" and hour != 12:
        hour += 12
    if marker == "am" and hour == 12:
        hour = 0
    return hour, minute


def format_korean_date(moment):
    return f"{moment.month}월{moment.day:02d}일({WEEKDAYS[moment.weekday()]})"


def format_korean_reset(moment):
    # Floor to the hour so the displayed time never exceeds the reset time.
    # 표시 시각이 초기화 시각보다 늦지 않도록 정각으로 내린다.
    rounded = moment.replace(minute=0, second=0, microsecond=0)
    hour = rounded.hour
    if hour < 12:
        period = "오전"
        clock = 12 if hour == 0 else hour
    elif hour < 19:
        period = "오후"
        clock = 12 if hour == 12 else hour - 12
    else:
        period = "저녁"
        clock = hour - 12
    return f"{format_korean_date(rounded)}_{period}{clock}시"


def join_reset_labels(labels, *, keep_pairs):
    if not labels:
        raise RuntimeError("A reset time is missing.")
    unique = dict.fromkeys(labels)
    # A shared reset fits in one label. Mixed Gemini resets follow their usage values.
    # 공통 초기화 시각은 한 번 적고, 서로 다른 Gemini 시각은 사용률 순서대로 적는다.
    if keep_pairs and len(unique) > 1:
        return ", ".join(labels)
    return ", ".join(unique)


def usage_field(numbers):
    # `_______ 50%u`와 `_ 36%u, 59%u`가 모두 12칸이 되도록 왼쪽에 밑줄을 둔다.
    text = ", ".join(f"{number}%u" for number in numbers)
    if len(text) >= 12:
        return text
    return f"{'_' * (11 - len(text))} {text}"


def parse_codex(text, now):
    match = CODEX_RE.match(text)
    if match is None:
        raise RuntimeError(f"Could not parse the Codex summary: {text!r}")
    if match.group("reset") is None:
        raise RuntimeError("Codex did not return a reset time.")
    month = SHORT_MONTHS.get(match.group("month"))
    if month is None:
        raise RuntimeError(f"Could not parse the Codex summary: {text!r}")
    hour, minute = clock_24(match.group("hour"), match.group("minute"), match.group("ampm"))
    moment = wall_clock(None, month, int(match.group("day")), hour, minute, now)
    # 코덱스 요약은 남은 비율이다. 클로드와 같이 사용한 비율로 적는다.
    used = 100 - int(match.group("left"))
    return [str(used)], match.group("reset"), [moment]


def parse_grok_bot(text, now):
    # Grok Bot prints a one-line summary, e.g. "Weekly limit (X Premium+), 74.89%, Resets: November 18, 02:49".
    # 그록봇 요약은 한 줄 형식이다. 예: "Weekly limit (X Premium+), 74.89%, Resets: November 18, 02:49"
    # A trial expiry ("Expires: ...") or an unknown reset time does not match and fails.
    # 체험 만료("Expires: ...")나 알 수 없는 초기화 시각은 형식이 맞지 않아 실패한다.
    match = GROK_BOT_RE.search(text)
    if match is None:
        raise RuntimeError(f"Could not parse the Grok Bot summary: {text!r}")
    month = LONG_MONTHS.get(match.group("month"))
    if month is None:
        raise RuntimeError(f"Could not parse the Grok Bot summary: {text!r}")
    moment = wall_clock(
        None, month, int(match.group("day")), int(match.group("hour")), int(match.group("minute")), now
    )
    # Drop the fraction like the Claude and Muse rows: 74.89% → 74.
    # 클로드·뮤즈 행과 같이 소수점 이하를 버린다: 74.89% → 74
    used = math.floor(float(match.group("pct")))
    return [str(used)], match.group("reset"), [moment]


def parse_claude(text, now):
    # 세션 한도는 빠진다. 목록의 시각은 주간 초기화이고, 사용률도 그 블록의 순서대로 적는다.
    lines = text.splitlines()
    body = None
    for index, line in enumerate(lines):
        if line.startswith("Current week"):
            if index + 1 < len(lines):
                body = lines[index + 1].strip()
            break
    if not body:
        raise RuntimeError("No weekly limit was returned for the current Claude account.")
    numbers = re.findall(r"(\d+)% used", body.split("Resets ", 1)[0])
    resets = list(CLAUDE_RESET_RE.finditer(body))
    if not numbers or not resets:
        raise RuntimeError(f"Could not parse the Claude summary: {body!r}")
    moments = []
    for reset in resets:
        month = SHORT_MONTHS.get(reset.group("month"))
        if month is None:
            raise RuntimeError(f"Could not parse the Claude summary: {body!r}")
        minute = reset.group("minute") or "0"
        hour, minute = clock_24(reset.group("hour"), minute, reset.group("ampm"))
        year = int(reset.group("year")) if reset.group("year") else None
        moments.append(wall_clock(year, month, int(reset.group("day")), hour, minute, now))
    reset_text = body[body.find("Resets "):]
    return numbers, reset_text, moments


def parse_gemini(text):
    numbers = []
    resets = []
    try:
        for group in json.loads(text)["command"]["data"]["groups"]:
            gemini_group = group.get("name", "").casefold().startswith("gemini")
            for bucket in group["buckets"]:
                # Read the quota window independently of model names and display labels.
                # 모델명이나 표시 문구에 의존하지 않고 한도의 집계 기간을 읽는다.
                if not gemini_group and not bucket.get("id", "").startswith("gemini-"):
                    continue
                if bucket.get("window") != "weekly" or bucket.get("disabled"):
                    continue
                remaining = bucket.get("remaining_fraction")
                reset_time = bucket.get("reset_time")
                if remaining is None or reset_time in (None, ""):
                    continue
                reset = datetime.fromisoformat(reset_time.replace("Z", "+00:00"))
                # Antigravity also uses the Unix epoch for an unset reset time.
                # Antigravity는 초기화 일정이 비어 있을 때 유닉스 에포크를 반환하기도 한다.
                if reset == UNIX_EPOCH:
                    continue
                if type(remaining) not in (int, float) or not 0 <= remaining <= 1 or reset.tzinfo is None:
                    raise ValueError
                numbers.append(str(100 - round(remaining * 100)))
                resets.append(reset.astimezone())
    except (AttributeError, KeyError, TypeError, ValueError, OverflowError) as error:
        raise RuntimeError("Antigravity returned invalid Gemini weekly usage data.") from error
    if not numbers:
        raise RuntimeError("Antigravity did not return a Gemini weekly limit.")
    reset_labels = [reset.strftime("resets %Y-%m-%d %H:%M %Z") for reset in resets]
    moments = [reset.replace(tzinfo=None, second=0, microsecond=0) for reset in resets]
    return numbers, join_reset_labels(reset_labels, keep_pairs=True), moments


def parse_muse(text, now):
    # Skip the 5-hour window. The listed time is the weekly reset, and the usage is that row's value.
    # 5시간 창은 빠진다. 목록의 시각은 주간 초기화이고, 사용률도 그 행의 값이다.
    body = None
    for line in text.splitlines():
        if line.strip().startswith("Weekly"):
            body = line.strip()
            break
    if not body:
        raise RuntimeError("No weekly limit was returned for the current Muse account.")
    numbers = re.findall(r"(\d+)% used", body.split("Resets ", 1)[0])
    resets = list(MUSE_RESET_RE.finditer(body))
    if not numbers or not resets:
        raise RuntimeError(f"Could not parse the Muse summary: {body!r}")
    moments = []
    for reset in resets:
        month = SHORT_MONTHS.get(reset.group("month"))
        if month is None:
            raise RuntimeError(f"Could not parse the Muse summary: {body!r}")
        hour, minute = clock_24(reset.group("hour"), reset.group("minute"), reset.group("ampm"))
        moments.append(wall_clock(None, month, int(reset.group("day")), hour, minute, now))
    reset_text = body[body.find("Resets "):]
    return numbers, reset_text, moments


def render(now, entries):
    lines = [f"-   오늘 `{format_korean_date(now)}`"]
    # 초기화 시각이 여러 개면 가장 먼 시각을 기준으로 내림차순 정렬한다.
    entries = sorted(entries, key=lambda entry: max(entry[3]), reverse=True)
    for name, numbers, reset_text, moments in entries:
        lines.append("")
        korean_resets = join_reset_labels(
            [format_korean_reset(moment) for moment in moments], keep_pairs=(name == "제미나"),
        )
        lines.append(
            f"-   {name} (소진계획: `{usage_field(numbers)}`, "
            f"`{korean_resets}`, `{reset_text}`)"
        )
    return "\n".join(lines)


def main():
    now = local_now()
    codex, claude, gemini, muse, grokbot = (read_text(path) for path in sys.argv[1:])
    entries = [
        ("코덱스",) + parse_codex(codex, now),
        ("클로드",) + parse_claude(claude, now),
        ("제미나",) + parse_gemini(gemini),
        ("뮤으즈",) + parse_muse(muse, now),
        ("그록봇",) + parse_grok_bot(grokbot, now),
    ]
    print(render(now, entries))


try:
    main()
except (OSError, RuntimeError, ValueError) as error:
    print(f"Error: {error}", file=sys.stderr)
    sys.exit(1)
PY
