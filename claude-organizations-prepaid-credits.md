# claude-organizations-prepaid-credits.sh 로그인 값 추출 방법

확인일: 2026-12-03

[claude-organizations-prepaid-credits.sh](claude-organizations-prepaid-credits.sh)는 로그인 값 두 개를 환경변수 또는 `.env`에서 읽습니다. 이 문서는 그 두 값을 Safari에서 추출해 `.env`에 넣는 방법을 기록합니다. Safari 쿠키 저장소를 읽어 `.env`에 바로 저장하는 방법 1은 이 기계에서 실제로 확인했고, 화면에서 복사하는 방법 2는 화면으로 확인하지 않았습니다.

## 필요한 값

| `.env` 변수 | 넣을 값 | Safari에서의 출처 |
| --- | --- | --- |
| `CLAUDE_PLATFORM_SESSION_KEY` | 세션 키 | 이름 `sessionKey`, 도메인 `.platform.claude.com`인 쿠키의 값 |
| `CLAUDE_PLATFORM_ORG_ID` | 조직 ID(UUID) | 이름 `lastActiveOrg`, 도메인 `.claude.com`인 쿠키의 값 |

- 스크립트는 `GET https://platform.claude.com/api/organizations/<조직 ID>/prepaid/credits`를 `Cookie: sessionKey=<세션 키>` 헤더 하나만 붙여 호출합니다. 다른 쿠키나 헤더 없이 HTTP 200을 받았습니다.
- 세션 키는 `sk-ant-sid`와 숫자 두 자리, `-`로 시작하고 영문·숫자·`-`로만 이루어져 있었습니다. 확인 당시 길이는 131자였습니다.
- `lastActiveOrg`는 Safari로 Claude Platform에서 마지막으로 연 조직의 ID입니다. 조직이 여러 개면 조회하려는 조직의 ID인지 확인합니다.
- **같은 이름의 `claude.ai` 쿠키와 혼동하지 않습니다.** 확인 당시 Safari에는 도메인이 `.claude.ai`인 `sessionKey`와 `lastActiveOrg`도 저장되어 있었습니다. 이 값들은 claude.ai의 로그인이므로 쓰지 않습니다.

## 방법 1: Safari 쿠키 저장소에서 읽어 `.env`에 저장하기

Safari를 실행하거나 조작하지 않고, Safari가 쿠키를 저장한 파일에서 두 값을 읽어 현재 폴더의 `.env`에 바로 저장합니다. 값은 화면에 출력하지 않습니다. 쿠키 파일은 읽기만 하며 수정하지 않습니다.

전제는 다음과 같습니다.

- macOS의 Safari에서 <https://platform.claude.com>에 로그인되어 있어야 합니다.
- 쿠키 저장소는 `~/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies`입니다. macOS가 보호하는 경로이므로 터미널 앱에 전체 디스크 접근 권한(System Settings > Privacy & Security > Full Disk Access)이 필요합니다.
- `python3`가 필요합니다.
- 스크립트가 있는 폴더에서 실행합니다. 그 폴더의 `.env`를 만들거나 갱신합니다.

터미널에서 아래 명령을 실행합니다.

```bash
python3 - <<'PY'
import os
import re
import struct
import tempfile
import time
from pathlib import Path

HOST = "platform.claude.com"
STORE = Path.home() / "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"
ENV_FILE = Path(".env")
WANTED = {"sessionKey": "CLAUDE_PLATFORM_SESSION_KEY", "lastActiveOrg": "CLAUDE_PLATFORM_ORG_ID"}


def text_at(record, start):
    return record[start:record.index(b"\x00", start)].decode("utf-8", errors="replace")


data = STORE.read_bytes()
if data[:4] != b"cook":
    raise SystemExit("Error: not a Safari cookie store.")
(page_count,) = struct.unpack_from(">I", data, 4)
position = 8 + 4 * page_count
found = {}
for size in struct.unpack_from(f">{page_count}I", data, 8):
    page = data[position:position + size]
    position += size
    (count,) = struct.unpack_from("<I", page, 4)
    for offset in struct.unpack_from(f"<{count}I", page, 8):
        (length,) = struct.unpack_from("<I", page, offset)
        record = page[offset:offset + length]
        domain, name, _, value = (text_at(record, start) for start in struct.unpack_from("<4I", record, 16))
        expires, created = struct.unpack_from("<2d", record, 40)
        # Keep live cookies that Safari sends to platform.claude.com; this skips the claude.ai cookies of the same names.
        # Safari가 platform.claude.com에 보내는 유효한 쿠키만 남긴다. 이름이 같은 claude.ai 쿠키는 여기서 걸러진다.
        applies = HOST == domain.lstrip(".") or (domain.startswith(".") and HOST.endswith(domain))
        if name in WANTED and applies and expires + 978307200 > time.time():
            # Prefer the most specific domain, then the newest cookie.
            # 가장 구체적인 도메인을, 그다음 가장 최근 쿠키를 우선한다.
            rank = (len(domain.lstrip(".")), created)
            if name not in found or rank > found[name][0]:
                found[name] = (rank, value)
# Save nothing unless both values were found and look like plain tokens.
# 두 값을 모두 찾았고 값이 단순한 토큰 형태일 때만 저장한다.
missing = [name for name in WANTED if name not in found]
if missing:
    raise SystemExit(f"Error: no live {', '.join(missing)} cookie for {HOST}. Log in with Safari first.")
values = {variable: found[name][1] for name, variable in WANTED.items()}
if not all(re.fullmatch(r"[A-Za-z0-9._~+/=-]+", value) for value in values.values()):
    raise SystemExit("Error: a cookie value has unexpected characters. Nothing was saved.")

# Replace the two assignments, keep every other line, and append the ones that are missing.
# 두 대입문만 교체하고 나머지 줄은 그대로 두며, 없는 대입문은 끝에 추가한다.
target = ENV_FILE.resolve()
lines = target.read_text(encoding="utf-8-sig").splitlines() if target.exists() else []
assignment = re.compile(r"^(\s*(?:export\s+)?)(" + "|".join(values) + r")\s*=")
saved = set()
for index, line in enumerate(lines):
    match = assignment.match(line)
    if match:
        lines[index] = f"{match.group(1)}{match.group(2)}={values[match.group(2)]}"
        saved.add(match.group(2))
lines += [f"{variable}={value}" for variable, value in values.items() if variable not in saved]

# Write an owner-only temporary file and swap it in, so other users can never read the key.
# 소유자만 읽는 임시 파일에 쓴 뒤 바꿔 넣어, 다른 사용자가 키를 읽을 수 없게 한다.
descriptor, temporary = tempfile.mkstemp(dir=target.parent, prefix=".env.")
try:
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        stream.write("\n".join(lines) + "\n")
    os.replace(temporary, target)
except BaseException:
    os.unlink(temporary)
    raise
print(f"Updated {ENV_FILE}: " + ", ".join(values))
PY
```

성공하면 저장한 변수 이름만 출력됩니다.

```
Updated .env: CLAUDE_PLATFORM_SESSION_KEY, CLAUDE_PLATFORM_ORG_ID
```

- `.env`가 없으면 새로 만들고, 있으면 두 변수의 줄만 교체합니다. 다른 줄은 그대로 두며, 두 변수의 줄이 없으면 끝에 추가합니다.
- 저장한 뒤 `.env`는 본인만 읽고 쓸 수 있는 권한(600)이 됩니다.
- `Error: no live sessionKey cookie ...`처럼 쿠키 이름이 나오면 Safari에서 로그인한 뒤 다시 실행합니다. 그 쿠키가 없거나 만료된 경우이며, 이때 `.env`는 바뀌지 않습니다.
- `PermissionError`가 나오면 터미널 앱에 전체 디스크 접근 권한을 줍니다.

명령이 읽는 저장소 구조는 다음과 같습니다. 이 기계의 파일을 이 구조로 읽어 값을 얻었습니다.

- 파일은 `cook`으로 시작하고, 빅엔디언 32비트로 페이지 수와 각 페이지의 크기가 이어집니다.
- 각 페이지는 리틀엔디언 32비트로 쿠키 수(오프셋 4)와 쿠키 레코드의 오프셋 목록(오프셋 8부터)을 담습니다.
- 각 레코드는 오프셋 16부터 도메인·이름·경로·값 문자열의 위치를, 오프셋 40부터 만료 시각과 생성 시각을 담습니다. 문자열은 널 문자로 끝나고, 시각은 2001-01-01 UTC 기준 초(64비트 실수)입니다.
- 도메인이 `.`으로 시작하면 하위 도메인에도 보내는 쿠키입니다. `.`이 없으면 그 호스트에만 보냅니다.

## 방법 2: Safari 화면에서 복사해 직접 넣기

전체 디스크 접근 권한을 줄 수 없을 때 쓸 수 있는 방법입니다. 이 절차는 화면으로 확인하지 않았으므로 메뉴 이름과 위치가 다를 수 있습니다.

1. Safari의 Settings > Advanced에서 "Show features for web developers"를 켭니다.
2. 로그인한 상태로 <https://platform.claude.com/settings/billing>을 엽니다.
3. Develop > Show Web Inspector를 열고 Storage 탭의 Cookies를 봅니다.
4. 이름이 `sessionKey`이고 도메인이 `.platform.claude.com`인 행의 값을 복사합니다.
5. 이름이 `lastActiveOrg`이고 도메인이 `.claude.com`인 행의 값을 복사합니다.

조직 ID는 <https://platform.claude.com/settings/organization>의 "Organization ID" 항목에서도 볼 수 있습니다. 이 항목은 페이지 스크립트에서 확인했고 화면으로는 확인하지 않았습니다.

복사한 값은 스크립트가 있는 폴더의 `.env`에 직접 넣습니다.

1. 세션 키를 넣기 전에 `.env`를 본인만 읽고 쓸 수 있게 합니다. 아래 명령은 파일이 없으면 만들고, 이미 있으면 내용은 그대로 두고 권한만 바꿉니다.

   ```bash
   (
     umask 077
     touch .env && chmod 600 .env
   )
   ```

2. `.env`에 아래 두 줄을 넣습니다. 이미 있는 줄은 교체하고, 다른 스크립트의 값이 든 줄은 그대로 둡니다. 세션 키에는 `sessionKey=`를 붙이지 않고 값만 넣습니다.

   ```
   CLAUDE_PLATFORM_SESSION_KEY=<세션 키>
   CLAUDE_PLATFORM_ORG_ID=<조직 ID>
   ```

## 조회 확인

```bash
./claude-organizations-prepaid-credits.sh --summary
```

- 스크립트는 자신과 같은 폴더의 `.env`를 읽습니다. 다른 위치의 파일은 `--env-file PATH`로 지정합니다.
- 같은 이름의 환경변수가 설정되어 있으면 `.env`보다 환경변수의 값이 우선합니다.
- 각 변수의 설명은 [.env.example](.env.example)에 있습니다.

## 만료와 교체

- 확인 당시 Safari에 저장된 세션 쿠키는 생성 시각이 2026-12-03 04:45, 만료 시각이 2026-12-10 04:45(둘 다 KST)로 7일짜리였습니다.
- 스크립트는 세션 키를 갱신하지 않습니다. 키가 잘못되었으면 `Claude Platform returned HTTP 403 (permission_error).` 오류가 납니다. 만료된 키도 같은 오류일 것으로 보지만 만료된 키로 시험하지는 않았습니다.
- 교체할 때는 Safari에서 로그인되어 있는지 확인하고 방법 1을 다시 실행합니다. `.env`의 두 줄이 새 값으로 바뀝니다.
- 조직 ID가 틀리면 `Claude Platform returned HTTP 404 (not_found_error).` 오류가 납니다.

## 보안상 주의

- 세션 키는 크레딧 조회 전용이 아니라 웹 콘솔 로그인 전체와 같은 권한을 가집니다. 커밋하거나 다른 사람·서비스에 전달하지 않습니다.
- `.env`는 [.gitignore](.gitignore)로 버전 관리에서 제외되어 있습니다.
- 방법 1의 명령과 스크립트는 세션 키를 화면에 출력하지 않습니다. 스크립트는 세션 키를 curl에 표준 입력으로 넘깁니다.
- 방법 2에서 복사한 세션 키는 `.env` 외의 곳(채팅, 명령줄 인자, 다른 파일)에 붙여 넣지 않습니다.

## 확인한 것과 확인하지 않은 것

2026-12-03에 macOS 27.2.1, Safari 27.2에서 확인한 내용입니다.

- 방법 1의 명령으로 두 값을 `.env`에 저장했고, 그 `.env`로 스크립트가 HTTP 200 응답을 받았습니다.
- 조회 응답은 세션 쿠키를 다시 발급하지 않았습니다. 응답의 `Set-Cookie`는 `__cf_bm`뿐이었습니다.
- 잘못된 세션 키에는 HTTP 403, 존재하지 않는 조직 ID에는 HTTP 404가 왔습니다.

다음은 확인하지 않았습니다.

- 방법 2의 화면 절차와 "Organization ID" 항목의 실제 화면
- 전체 디스크 접근 권한이 없을 때의 오류 모양
- Safari로 사이트를 방문하면 세션 쿠키의 만료가 연장되는지
- Safari에서 로그아웃하거나 다시 로그인하면 이미 저장해 둔 세션 키가 무효가 되는지
- Safari의 기본 프로필이 아닌 프로필과 다른 브라우저에서의 추출
- claude.ai 쪽 쿠키 값으로 이 엔드포인트가 조회되는지

조회 엔드포인트는 문서화되지 않은 웹 콘솔 내부 엔드포인트이므로, 쿠키 이름과 응답 형식은 예고 없이 바뀔 수 있습니다.
