# Transfer (Web) — DeskHop CDC 파일 터널 웹 버전

기존 Go(`Transfer.exe` / `3rd/Go/tunnel.go`) 프로그램을 **브라우저에서 그대로** 쓰는 버전입니다.
설치·빌드가 필요 없고, 두 PC 의 브라우저에서 이 페이지를 엽니다(로컬 서버 필요 — 아래 "실행 방법").

> **`3rd/Go` 는 더 이상 쓰지 않습니다** — 이후 유지보수는 이 웹 버전(`3rd/Web`)에서만 진행합니다.

```
 PC A <--USB CDC--> Pico A <--UART(ARQ)--> Pico B <--USB CDC--> PC B
        (바이트 파이프)                        (바이트 파이프)
```

- 하위 통신은 **Web Serial API**(`navigator.serial`)로 DeskHop CDC(COM) 포트를 열고,
- 그 위에 Go 버전과 **동일한 앱 프레임**(`"DH" | type | flags | len(4LE) | payload | crc32(4LE)`)을
  올려 파일/폴더/이어받기를 처리합니다.
- 펌웨어는 수정할 필요가 없습니다(기존 CDC 터널 펌웨어 그대로).

> **고속 전송 옵션**: 파일 전송 전용 **USB High-Speed 브리지 2대**를 추가하면 PC↔보드 구간과
> 보드↔보드 링크를 동시에 올릴 수 있습니다. 브리지 사이는 여전히 절연되어 전기적 경로는 없습니다.
> 페이지 상단의 **전송 방식**에서 `CDC / Web Serial`(기본) 또는 `USB HS 브리지 / WebUSB`를 고르면 됩니다.
> 브리지를 CDC 모드로 쓰면 **기존과 같은 [포트 추가…]** 화면에 브리지 COM 포트가 같이 보입니다.
> BOM·블록다이어그램·인터페이스 계약은 **[HS_BRIDGE.md](HS_BRIDGE.md)** 참고.

## 목적지 — 상대 PC / 보드 USB 메모리

상단 **목적지** 선택으로 두 가지를 고를 수 있습니다. 두 목적지는 같은 CDC 포트를 쓰고
포트는 배타적으로 열리므로, **연결할 때 목적지가 정해집니다**(바꾸면 해제 후 재연결).

| 목적지 | 프로토콜 | 하는 일 |
|---|---|---|
| **상대 PC (CDC 터널)** | `DH` | 반대편 PC 로 보내기 / 받기(기본, 아래 설명은 모두 이쪽) |
| **보드 USB 메모리 (Writer)** | `DW` | 보드에 꽂힌 USB 스틱에 바로 쓰기 · 수신 없음 |

- 보드는 **CDC 포트의 첫 두 바이트**로 스트림을 정합니다. `"DH"`=터널, `"DW"`=디스크 세션,
  `"KI"`=가상 키보드 주입(KeyTyper). **미러 모드 토글은 없어졌습니다.**
- 디스크 세션이 사는 동안 보드는 터널 바이트를 호스트로 내보내지 않으므로,
  **한 연결에서는 한 프로토콜만** 쓰세요(한쪽을 찍어 보는 식으로 둘 다 쓰지 않기).
- Writer 쪽 세부(이어받기·잘못된 경로·CRC 규약·속도)는 [../../WRITER.md](../../WRITER.md)
  (= 저장소 루트 `WRITER.md`) 가 원본입니다. 웹은 그 프로토콜을 그대로 옮긴 것입니다.
- Writer 모드에서도 **[디스크 상태] · [안전 제거(EJECT)]** 버튼과 **보드 메모리 경로** 입력창이 쓰입니다.

> 같은 일을 Go 프로그램으로도 할 수 있습니다 — `Transfer.exe` 가 목적지 선택을 지원하고,
> `Transfer.exe stick --port COM7 --dir backup <파일>` CLI 도 있습니다. 두 구현은
> 바이트 단위로 호환되므로 서로 섞어 써도 됩니다.

## 요구 사항

| 항목 | 내용 |
|---|---|
| 브라우저 | **Chrome / Edge / Opera** (Web Serial) · Firefox 151+ 는 송신 가능 · Safari ❌ |
| 수신 | `serve.ps1`(`combine.ps1`) 로 열면 **폴더 선택 없이 서버 폴더에 저장**(권장) · 그 외 경로(`file://`·다른 정적 서버)는 **File System Access** 로 폴더 지정 필요 → **Chromium 계열 전용** |
| OS | Windows 11 · macOS · Linux 데스크톱 |
| 컨텍스트 | **보안 컨텍스트 필요** → HTTPS 또는 `http://localhost` (**`file://` 차단됨**) |
| 펌웨어 | 기존 CDC 터널 펌웨어(수정 불필요). Writer(`DH_USB_DISK`) 기본 빌드도 OK |
| 전송 방식 | 기본 **CDC(Web Serial)** · 선택적으로 **USB HS 브리지(WebUSB vendor bulk)** — WebUSB는 HTTPS/localhost + WinUSB 바인딩 필요 |
| 주의 | **COM 포트는 배타 점유** — `Transfer.exe`/`KeyTyper.exe`/터미널이 잡고 있으면 브라우저에서 열 수 없음 |

> Windows 11 은 Edge/Chrome 을 쓰면 됩니다. DeskHop CDC 는 usbser.sys 로 COM 포트로 잡히고
> Web Serial 이 그 포트를 그대로 엽니다.

## 실행 방법

Web Serial 은 **보안 컨텍스트(HTTPS 또는 `http://localhost`)에서만** 동작합니다.
**`file://`(html 을 더블클릭)로는 브라우저가 시리얼 접근을 차단**하므로 반드시 로컬 서버를 씁니다.

### A. 설치 불필요 (권장 · 폐쇄망/오프라인) — Windows 내장 PowerShell

Python/Node 없이, Windows 에 기본 내장된 PowerShell 만으로 로컬 서버를 띄웁니다.

```powershell
# 이 폴더(serve.ps1 + transfer.html)에서
powershell -NoProfile -ExecutionPolicy Bypass -File .\serve.ps1
```

- 같은 폴더를 `http://localhost:9000/` 로 서빙하고 **Edge/Chrome 을 자동으로 엽니다.**
- 관리자 권한 불필요(tcp 직접 바인딩). 창을 닫거나 `Ctrl+C` 로 종료.
- **수신 파일은 `serve.ps1` 을 실행한 폴더에 바로 저장됩니다** — 저장 폴더를 고를 필요가 없습니다
  (페이지가 `/upload/*` 로 그 PC 의 서버에 직접 기록). 다른 곳에 받고 싶을 때만 **[다른 곳에 저장…]**.
- `-Port 9001` 로 포트 변경, `-NoBrowser` 로 브라우저 자동 열기만 생략.
- (`serve.ps1` 우클릭 → "PowerShell에서 실행" 도 가능하지만, 실행정책이 열려 있어야 합니다.
  위처럼 `-ExecutionPolicy Bypass` 를 붙이는 쪽이 항상 안전합니다.)

**`serve` 는 COM 포트를 찾는 역할이 아닙니다.** COM 포트(DeskHop CDC)는 브라우저의 Web Serial 권한으로
직접 열리고, `serve` 는 그 API 가 요구하는 **`http://localhost` 보안 컨텍스트**만 제공합니다.
따라서 **PC 2대 각각 자기 자신의 `localhost` 서버**가 필요합니다(상대 PC 의 서버에 접속하는 구조가 아님).
**필요한 파일은 딱 2개**입니다:

```
serve.ps1  +  transfer.html   ← 페이지는 단일 자체완결(외부 파일 참조 없음)
combine.ps1                   ← 위 둘을 합친 1개 파일(선택 · 아래 A′)
```

> 이미 서버가 떠 있는 상태에서 `serve.ps1` 을 또 실행해도 안전합니다 — 포트가 사용 중이면 기존 서버를
> 그대로 쓰고 브라우저만 엽니다.
> 파일 2개도 싫으면 아래 **A′** 의 `combine.ps1` 하나만 있으면 됩니다.

로그인 시 자동으로 켜고 싶다면 Windows **작업 스케줄러**에 아래를 "로그온할 때" 트리거로 등록하면 됩니다
(관리자 권한 불필요, 창 없이 실행):

```
powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "<경로>\serve.ps1" -NoBrowser
```

## 테스트

```bash
node 3rd/Web/test/uismoke.mjs        # DOM 스모크 (init() 까지 완주 — 미정의 id/함수 검출)
node 3rd/Web/test/loopback.mjs       # 상대 PC(DH) 루프백 + 수신 이어받기
#   이어받기 관련: testHttpResume / testHttpResumeMismatchRestarts / testResume /
#   testHttpResumeViaCheckpoint(재개 시 다시 읽은 바이트 수로 상수 시간 검증) /
#   testHttpResumeCheckpointStaleFallsBack(손상된 prefix → 정밀 검사 폴백)
node 3rd/Web/test/dw_loopback.mjs    # 보드 USB(DW) 프로토콜 루프백 — 목적지 'Writer'
node 3rd/Web/build-combined.mjs --check   # combine.ps1 이 최신인지
```

`transfer.html` **하나가 소스이자 배포본**입니다 — 빌드 단계도, 별도 `.css`/`.js` 파일도 없습니다.
`serve.ps1` 은 `/` 요청을 `transfer.html` 로 연결합니다.

> 수정할 때도 `transfer.html` 을 직접 고치면 그대로 반영됩니다. (예전 `index.html`+`style.css`+`app.js`+`ui.js`
> 4파일 + `build-single.mjs` 생성 구조는 같은 내용이 두 벌 존재해 한쪽만 고치는 사고가 생길 수 있어 폐지했습니다.)

### A′. 파일 1개로 배포 — `combine.ps1` (선택)

`transfer.html` 을 스크립트 안에 넣어 둔 판본입니다. 이 파일 **하나만** 있으면 됩니다.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\combine.ps1
```

- 하는 일은 `serve.ps1` 과 **완전히 같습니다** — 같은 코드 구간, 같은 `/upload/*` API, 같은 옵션
  (`-Port` / `-NoBrowser` / `-SaveDir`).
- 내장 페이지는 실행할 때 `%TEMP%\deskhop-web-<PID>\transfer.html` 로 풀려서 서빙되고, 종료할 때 지워집니다.
  **수신 파일은 이 임시 폴더가 아니라 `-SaveDir`(기본: `combine.ps1` 이 있는 폴더)에 저장**됩니다.
- `combine.ps1` 은 **생성물**입니다. 서버 코드의 원본은 `serve.ps1` 의 `BODY:BEGIN ~ BODY:END` 구간이므로
  그쪽을 고친 뒤 다시 만드세요.

```bash
node 3rd/Web/build-combined.mjs           # combine.ps1 재생성(내장 페이지도 함께 갱신)
node 3rd/Web/build-combined.mjs --check   # 최신인지 확인 — 다르면 exit 1
```

> **HTML 한 파일만으로는 왜 안 되나**: Web Serial 은 `http://localhost` 같은 보안 컨텍스트에서만 열리고
> `file://` 은 차단됩니다. 즉 "포트를 여는 무언가"는 반드시 필요합니다. 그 무언가에 페이지를 넣어
> 배포 파일을 1개로 줄인 것이 `combine.ps1` 입니다.

### B. Python / Node 가 있을 때

```bash
# 이 폴더에서
python3 -m http.server 9000          # 또는: npx --yes serve -l 9000
# 브라우저에서 http://localhost:9000/transfer.html
# (이 경우 `/` 는 파일 목록이므로 파일명까지 지정. serve.ps1 은 `/` 로 바로 연결해 줍니다)
```

### C. HTTPS 호스팅

GitHub Pages 등 HTTPS 로 올리면 로컬 서버 없이도 됩니다. (보드가 웹 서버는 아니므로 페이지는 보드에서
서빙되지 않습니다. 정상 동작 중 보드는 CDC+HID 장치입니다.)

## 사용법

처음 **한 번만** 아래 1개(포트 추가)를 하면, 그 다음부터는 페이지를 열기만 해도 **자동으로 연결**됩니다.

1. 양쪽 PC 에서 `http://localhost:9000/` 을 엽니다. (포트를 바꾸려면 `serve.ps1 -Port 8080` 처럼 지정)
2. **한 번만**: **포트 추가…** → 목록에 **DeskHop 보드만** 뜹니다(USB ID 필터) → 선택.
   목록이 비어 있으면 USB 연결을 확인하거나 **Shift+클릭** 으로 전체 포트를 보세요.
3. 저장 위치는 **기본값 그대로** 쓰면 됩니다 — `serve.ps1` 을 실행한 폴더가 수신 폴더이고, 화면의
   `저장 위치:` 칸에 실제 경로가 표시됩니다. 다른 곳에 받고 싶을 때만 **[다른 곳에 저장…]** 으로 폴더를
   고르고, 되돌릴 때는 **[서버 폴더로]** 를 누릅니다.
   (`file://`·다른 정적 서버로 열었다면 `/upload` 서버가 없으므로 **[다른 곳에 저장…]** 이 필요합니다.)
4. 이후에는 **자동 연결**(기본 켜짐)이 포트 권한과 저장 위치를 기억해 알아서 터널을 엽니다.
   상대편이 늦어도 **연결 대기** 로 계속 기다리고, 끊기면 자동으로 다시 연결합니다.
   수동으로 **터널 해제** 를 누르면 자동 연결이 꺼집니다(원하면 체크를 다시 켜면 됨).
5. **파일 선택 / 폴더 선택** 후:
   - **터널로 전송**: 즉시 전송
   - **대기열에 추가** → **대기열 전송 시작**: 순서대로 전송
   - **전송 취소**: 중단(수신측 `.part` 보존 → 다음에 이어받기)
6. 수신측은 **저장 위치**에 자동 저장됩니다(기본 = `serve.ps1` 폴더, 필요하면 고른 폴더).

## 자동 연결 · 포트 선택

| 항목 | 동작 |
|---|---|
| **자동 연결** 체크(기본 켬) | 페이지를 열면 포트 자동 선택 + 저장 폴더 복원 + 터널 시작(`connectWait` 로 상대 무한 대기) |
| 포트 자동 선택 | 권한이 남아 있는 포트 중 **DeskHop(0x1209:0xc000 / 0x2e8a:0x107c)** 및 **HS 브리지(0x1209:0xd001 임시)** 우선 |
| **포트 추가…** | 선택 창을 **DeskHop 보드/HS 브리지로 필터**(다른 장치 안 보임) · **Shift+클릭 = 전체 포트** |
| 저장 폴더 기억 | **다른 곳에 저장**을 고른 경우에만: 핸들을 IndexedDB(`dhweb`)에 저장 → 다음 방문에 권한이 남아 있으면 클릭 없이 복원 (기본값인 서버 폴더는 기억할 필요 없음) |
| 연결 끊김 | 자동 연결이 켜져 있으면 포트 재조회 후 자동 재연결(4–15초 간격, 최대 20회) |
| 수동 **터널 해제** | 자동 연결을 함께 끔(사용자 의도 존중) |

**브라우저 정책상 클릭이 반드시 필요한 경우**가 두 가지 있습니다.

- **최초 1회**: `navigator.serial.requestPort()` 와 `showDirectoryPicker()` 는 사용자 제스처(클릭) 없이는
  호출할 수 없습니다. 권한이 한 번 부여되면 이후에는 `getPorts()` 로 자동 복원됩니다.
- **저장 폴더 권한 만료**(FsSink 사용 시): 권한이 `prompt` 로 돌아가면 조용한 복원이 불가능해, 다시
  **[다른 곳에 저장…]** 을 눌러야 합니다(로그에 안내가 나옵니다). Chrome 은 사이트를 다시 방문할 때 이 핸들
  권한을 대개 유지하지만, 시크릿 창·사이트 데이터 삭제 후에는 초기화됩니다. `serve.ps1` 의 서버 폴더로
  받는 경우(기본값)에는 이 문제가 없습니다.

> `autoConnect` 를 끄고 쓰려면 브라우저에 저장된 선호(`localStorage: dhweb.autoConnect`)를 따르므로,
> 체크 해제 상태가 다음 방문에도 유지됩니다.

## 붙여넣기 · 드롭 규칙 — **파일이 1개일 때만 전송**

이 창에 **파일 1개를 드롭**하거나 **Ctrl+V** 하면 그 파일을 곧바로 터널 전송으로 넘깁니다.
그 외는 **가로채지 않고 브라우저 기본 동작(일반 붙여넣기)** 에 그대로 맡깁니다.

| 클립보드 / 드롭 내용 | 동작 |
|---|---|
| **파일 정확히 1개** | 현재 전송 대상으로 잡고 즉시 전송(미연결이면 대상만 설정) |
| 파일 0개 (문자열·이미지 텍스트) | 아무 것도 하지 않음 → 일반 Ctrl+V |
| 파일 2개 이상 | 무시하고 로그만 남김 → 일반 동작 |
| 폴더 | 대상 아님(무시) → 일반 동작 |

- 판정은 `DataTransfer`/`ClipboardData` 의 `files.length === 1` 이고, `items[0].kind === 'file'` 이며
  `webkitGetAsEntry().isDirectory` 가 아닐 때만 성립합니다.
- 여러 파일·폴더는 기존처럼 **파일 선택 / 폴더 선택 → 대기열** 로 보내면 됩니다(수동 경로는 그대로).

## 기능 (Go 버전과 동일)

- **파일 1개 드롭/Ctrl+V 즉시 전송**, 파일 1개 / **폴더 전체(하위 포함)** 전송(수동 선택), 수신측에서 **같은 트리로 재생성**
- **대기열**(여러 파일·폴더 순차), **전송 취소**
- **이어받기(resume)**: 수신측 `.part` 의 정렬된 prefix CRC 를 `META_ACK` 로 제안 → 송신측이
  자기 파일의 같은 구간 CRC 와 일치할 때만 그 지점부터 재개
  - 재개 비용은 **상수 시간**입니다: 수신 중 4 MB 마다 `{여기까지 CRC, 마지막 4 KB CRC}` 를
    체크포인트(IndexedDB)로 남기고, 재개 시에는 **꼬리 4 KB(+체크포인트 이후 최대 32 KB)** 만
    대조합니다. 예전에는 매번 `.part` 앞부분 전체를 다시 읽어서, 2 GB 지점에서 재개하면
    `serve.ps1` 에서 2 GB 를 다시 내려받고 그 메모리까지 썼습니다.
  - 64 MB 미만은 다시 읽어도 부담이 없으므로 항상 **정밀 검사**(전체 prefix CRC)를 합니다.
  - 체크포인트가 실제 파일과 어긋나면(꼬리 CRC 불일치) 자동으로 정밀 검사로 폴백하고,
    그래도 안 맞으면 처음부터 받습니다. 검사가 실패한 파일이 저장되는 일은 없습니다.
- **전이중**(송신/수신 독립), 진행률(전송/수신 별도)
- 역할(A/B) 배너 표시

## 파일 저장 방식

수신은 **저장소(sink) 두 가지** 중 하나로 기록합니다. 브라우저 다운로드 폴백은 없습니다.

| sink | 언제 쓰나 | 저장 위치 | 필요한 브라우저 |
|---|---|---|---|
| **HttpSink**(기본) | 페이지를 `serve.ps1` 이 서빙 중(`GET /upload/config` 성공) | **`serve.ps1` 을 실행한 폴더** | Web Serial 이 되는 브라우저 전부 |
| **FsSink**(보조) | **[다른 곳에 저장…]** 으로 폴더를 고른 경우 | 사용자가 고른 폴더(File System Access) | Chromium 계열(Chrome/Edge/Opera) |

- 두 sink 모두 **폴더 구조 재생성 · 이어받기(`.part`) · 중복 이름 회피(`name-1.ext`)** 를 지원합니다.
- HttpSink 의 재개는 `GET /upload/status`(크기) + `GET /upload/part[&from=&max=]`(구간 읽기)를 씁니다.
  `from` 은 나중에 추가된 파라미터이므로, **예전 `serve.ps1` 을 띄워 둔 채라면** 꼬리 대조가 404 로
  실패해 정밀 검사로 폴백합니다(동작은 하지만 느림). 페이지를 새로고침한 뒤 서버도 재시작하세요.
- 저장은 **ACK 를 보내기 전에** 실제로 끝냅니다(FsSink 는 즉시, HttpSink 는 받은 조각을 모아 POST).
  그래서 "송신측이 확인받은 바이트는 항상 저장돼 있다"가 성립하고, 끊겨도 이어받기가 안전합니다.
- 브라우저 다운로드 목록에는 남지 않습니다(둘 다 페이지가 직접 씀).
- `file://`·다른 정적 서버·HTTPS 호스팅에는 `/upload` 서버가 없으므로 **FsSink** 를 씁니다. Firefox 는 **송신만**
  가능하고(수신 sink 없음) 수신이 필요하면 Chromium 계열을 쓰세요.

### `serve.ps1` 업로드 API (HttpSink 가 호출하는 계약)

기준 폴더는 **`serve.ps1` 을 실행한 폴더**이고, `path` 는 그 기준 상대경로입니다(`d/sub/a.txt`).
`..`·`.` 세그먼트, 금지 문자, 기준 폴더 밖으로 나가는 경로는 서버가 400 으로 거절합니다.

| 메서드 · 경로 | 응답 | 설명 |
|---|---|---|
| `GET /upload/config` | `{ok,root,port}` | 페이지 로드 시 저장 위치 확인(폴더 선택이 필요 없는지 판정) |
| `GET /upload/status?path=` | `{ok,part}` | 남아 있는 `.part` 크기(바이트) — 이어받기 협상용 |
| `GET /upload/part?path=&max=` | `application/octet-stream` | `.part` 앞 `max` 바이트 원본 — prefix CRC 계산용(없으면 404) |
| `POST /upload?path=&offset=` | `{ok,size}` | 본문을 `offset` 위치에 기록. `offset > 현재` 면 **409 `offset gap`**, `offset < 현재` 면 그 지점으로 잘라냄 |
| `POST /upload/finalize?path=` | `{ok,name,size}` | `.part` → 최종 이름 확정(중복이면 `name-1.ext`) |
| `POST /upload/abort?path=` | `{ok}` | `.part` 삭제(수신 취소 · CRC 불일치) |
| `POST /upload/mkdir?path=` | `{ok}` | 폴더 생성 |

POST 응답은 **본문을 다 읽은 뒤**에 나가고, 헤더를 읽을 때 본문을 앞질러 소비하지 않습니다.
`HttpSink` 는 POST 실패를 3회까지 같은 offset 으로 재시도하며, 성공한 뒤에만 ACK 를 보냅니다.

## Go 버전과의 차이

| 항목 | Go(Transfer) | Web(웹) |
|---|---|---|
| 설치 | .exe 빌드/배포 | 없음(정적 페이지) |
| OS | Windows | Win/mac/Linux(브라우저) |
| CLI | `Transfer.exe tunnel send/recv` | 없음(GUI만) |
| 저장 위치 | OS 폴더 자동(Downloads) | `serve.ps1` 실행 폴더가 기본(필요하면 다른 폴더 선택) |

## 파일 구성

| 파일 | 설명 |
|---|---|
| `transfer.html` | **단일 소스 + 배포본.** 마크업 + 인라인 `<style>` + 인라인 `<script>` 2개(① 프로토콜·시리얼·파일 전송, ② DOM 컨트롤러) |
| `serve.ps1` | 설치 불필요 로컬 서버(Windows 내장 PowerShell) · `/` → `transfer.html` · `-Port`/`-NoBrowser`/`-SaveDir` · `/upload/*` 로 수신 파일 기록 |
| `combine.ps1` | **배포용 단일 파일(생성물).** `serve.ps1` + `transfer.html`(base64 내장) — 이 1개만 있으면 동작 |
| `build-combined.mjs` | `combine.ps1` 생성기 — `serve.ps1` 의 `BODY:BEGIN~BODY:END` 구간을 복사하고 페이지를 base64 로 넣음 · `--check` 로 최신 여부 확인 |
| `test/load-source.mjs` | `transfer.html` 에서 마크업/스타일/스크립트 블록을 추출하는 공용 로더 |
| `test/loopback.mjs` | Node 루프백 테스트 — FsSink·HttpSink 두 경로(핸드셰이크/파일/폴더/빈 파일/이어받기/업로드 재시도) |
| `test/fakefs.mjs` | 인메모리 File System Access 대역(FsSink 검증용) |
| `test/fakeupload.mjs` | 인메모리 `/upload` 서버 대역(serve.ps1 API 계약 재현 + 실패 주입) |
| `test/uismoke.mjs` | UI 초기화 스모크 테스트(가짜 DOM, 포트 0개) |
| `test/ps1.mjs` | **실제 `serve.ps1` / `combine.ps1` 을 띄워** `/upload/*` 계약 + 페이지 바이트 일치 검증(`pwsh` 없으면 SKIP) |

## 테스트

브라우저·보드 없이 프로토콜을 검증합니다.

```bash
node 3rd/Web/test/loopback.mjs   # 프로토콜 + 저장소 두 경로(File System Access / serve.ps1 업로드)
node 3rd/Web/test/uismoke.mjs    # UI 초기화 경로(DOM 대역 + Web Serial 스텁)
node 3rd/Web/test/ps1.mjs        # serve.ps1·combine.ps1 을 실제로 띄워 API/페이지 검증(pwsh 필요)
# ALL TESTS PASSED / UI SMOKE OK / PS1 SERVER TESTS PASSED

VERBOSE=1 node 3rd/Web/test/loopback.mjs          # 송수신 로그까지 출력
ONLY=testHttpResume node 3rd/Web/test/loopback.mjs # 특정 케이스만 실행(쉼표로 여러 개)
```

`test/ps1.mjs` 는 `pwsh`(또는 `powershell`)로 스크립트를 실제로 실행해 `config`/`status`/`part`/`chunk`/
`finalize`(중복 이름)/`mkdir`/`abort`, offset 구멍(409)·저장 폴더 밖 경로(400)·404 를 확인하고, 서빙된
페이지가 `transfer.html` 과 **바이트 단위로 같은지** 비교합니다. `combine.ps1` 은 `transfer.html` 이 없는
폴더에 단독으로 놓고 돌려(내장 페이지 사용) 기본 저장 위치가 스크립트 폴더인지까지 봅니다.
실행기를 찾지 못하면 `SKIP` 하고 종료합니다(`PWSH=<경로>` 로 지정 가능).

나머지 두 테스트는 `test/load-source.mjs` 를 통해 `transfer.html` 에서 스크립트 블록을 꺼내 실행합니다
(소스가 1개 파일이므로 테스트도 파일 1개만 봅니다). `uismoke.mjs` 는 가짜 DOM 과 "포트 0개" Web Serial
스텁으로 ①+② 블록을 `vm` 에서 그대로 실행해, 페이지 로드 시 `init()` 이 예외 없이 끝나는지(자동 연결이
조용히 실패하지 않는지) + 외부 참조가 남아 있지 않은지까지 검사합니다. 보드·브라우저 없이 자동 연결
경로의 회귀를 잡기 위한 용도입니다.

두 `Tunnel` 을 메모리 파이프로 연결해 HELLO 핸드셰이크(늦은 참여 포함), 단일/폴더/빈 파일 전송,
이어받기 성공·불일치 재시작을 검증하고, 수신은 인메모리 가상 폴더에 기록해 무결성을 확인합니다.
같은 케이스를 **HttpSink 경로로 한 번 더** 돌립니다(`test/fakeupload.mjs` 가 serve.ps1 의 `/upload` API 를
그대로 흉내 냅니다). 이어받기(`status`/`part`), 중복 이름(`finalize`), **POST 실패 후 재시도**까지 포함하고,
마지막에 서버가 받은 바이트·최종 파일명·남은 `.part` 를 직접 검사합니다.

## 참고

- 연결이 가끔 실패하던 문제는 펌웨어의 ARQ 재동기화(`rx_synced`)와 호스트 핸드셰이크 보강으로
  수정되었습니다(커밋 `firmware,host: fix CDC tunnel connect wedging…`). 웹 버전도 HELLO 재전송
  400ms·상대 HELLO 수신 시 연결 성립·DTR 150ms 리셋을 동일하게 적용합니다.
- 미러 모드(입력 미러링)가 켜져 있으면 **기존 CDC(KVM 보드) 터널**이 키 주입에 쓰여 동작하지 않습니다.
  별도 USB를 쓰는 **HS 브리지 경로는 미러 모드와 무관**합니다(실측 확인 권장).
