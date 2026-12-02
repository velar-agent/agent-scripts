# OpenAI Credit grants 조회용 .env 설정

`openai-billing-credit-grants.sh`는 같은 디렉터리의 `.env`에서 결제 대시보드 세션 키와 조직 ID를 읽습니다. 내보낸 환경변수는 빈 값이어도 우선합니다. `.env`의 두 값을 사용하려면 `unset OPENAI_SESSION_KEY OPENAI_ORG_ID`를 실행하세요.

## 결제 요청에서 두 값 확인하기

1. 로그인된 브라우저에서 조회할 조직을 선택하고 [Credit grants 페이지](https://platform.openai.com/settings/organization/billing/credit-grants)를 여세요.
2. 개발자 도구의 **네트워크** 탭을 연 상태에서 페이지를 새로고침하세요. Safari에서는 **개발자용 → 웹 인스펙터 보기 → 네트워크** 순서로 여실 수 있습니다.
3. `credit_grants`를 검색해 `GET https://api.openai.com/v1/dashboard/billing/credit_grants` 요청을 여세요. 상태가 `200`인 요청의 **헤더 → 요청**에서 아래 두 값을 읽으세요.

| .env 변수 | 요청 헤더 | 저장할 값 |
| --- | --- | --- |
| `OPENAI_SESSION_KEY` | `Authorization` | `Bearer ` 뒤의 세션 키 |
| `OPENAI_ORG_ID` (선택) | `OpenAI-Organization` | 대시보드에서 선택한 조직 ID 전체. 비우면 조직 헤더를 생략합니다. |

Safari를 조작하는 에이전트는 네트워크의 요청 행을 두 번 클릭하면 **헤더** 탭을 열 수 있습니다. 접근성 트리에서는 **요청**과 **응답** 제목 사이의 `AXStaticText`에 요청 헤더가 표시됩니다. 웹 인스펙터가 줄바꿈용으로 삽입한 폭 없는 공백(`U+200B`)은 URL 대조와 값 저장 전에 제거하세요.

## 스크립트 디렉터리의 .env 작성하기

스크립트 디렉터리에서 아래 명령을 실행하면 기존 내용을 보존하면서 현재 사용자만 파일을 읽고 쓸 수 있게 합니다.

```bash
(
  umask 077
  touch .env && chmod 600 .env
)
```

위 요청에서 읽은 값을 다음 두 대입문으로 저장하세요. 이미 해당 변수가 있으면 그 줄을 갱신하고, 다른 서비스의 설정은 유지하세요. 에이전트는 읽은 두 값을 로컬 파일 작성 단계로 바로 전달하세요. 채팅, 명령줄 인자, 도구 출력에는 실제 키를 넣지 마세요.

```dotenv
OPENAI_SESSION_KEY=<세션 키>
OPENAI_ORG_ID=<조직 ID>
```

## 실제 API로 확인하기

아래 명령은 `.env`만으로 조회하고 기본 형식인 JSON으로 출력합니다. 표로 보시려면 `--table`을 붙이세요.

```bash
env -u OPENAI_SESSION_KEY -u OPENAI_ORG_ID ./openai-billing-credit-grants.sh </dev/null
```

전체 사용률(`total.used_percent`)은 만료분을 포함한 지급 완료 건의 총사용액을 총지급액으로 나누어 계산합니다. 지급 예정(`Pending`) 건은 합계에서 제외합니다.

지급 건별 사용률은 `grants[].used_percent`에서 확인하세요. `received`는 적용 시작일이므로 지급 예정 건에서는 미래 날짜일 수 있습니다. `expires`는 만료일이며 API에서 날짜를 제공하지 않으면 `null`입니다.

HTTP 401이면 로그인된 결제 페이지를 새로고침해 현재 세션 키로 갱신하세요. HTTP 403이면 선택한 조직 ID와 해당 계정의 결제 조회 권한을 확인하세요.
