# 평소에는 단축키 하나로 — 선택한 파일을 상대 PC 다운로드 폴더로

탐색기에서 파일을 클릭하고 **Ctrl+Alt+D** 만 누르면, 반대편 PC 의
실제 "다운로드" 폴더에 저장된다. 발신측에 상주 프로세스는 없다.
Transfer GUI 는 그대로 쓸 수 있다(단, 포트를 비켜야 함 — §4).

```
   [PC1]  파일 클릭 → Ctrl+Alt+D
            │
            │  dh-send.ps1  (그때만 실행, 끝나면 사라짐)
            ▼
      Transfer.exe tunnel send COM7 <선택한 파일들>
            │  USB CDC
            ▼
        DeskHop 보드 A ── UART 7.5M ── DeskHop 보드 B
                                            │  USB CDC
                                            ▼
                                   Transfer.exe tunnel recv COM7 "%USERPROFILE%\Downloads"
                                   (로그온 시 자동 시작, 창 없음)
                                            │
                                            ▼
                              [PC2]  다운로드\파일명  (충돌 시 name-1.ext)
```

## 1. 왜 상주 프로세스가 없어도 되나

Windows 는 **바탕화면 / 시작 메뉴에 있는 .lnk 의 "바로 가기 키"를 탐색기가 직접 등록**한다.
그래서 단축키를 잡아두는 감시 프로그램이 필요 없다. 눌리면 그때 대상 프로세스가 뜬다.

`install-sender.ps1` 이 이 바로가기를 만들어 준다.
(`$sc.Hotkey = 'CTRL+ALT+D'` — `WScript.Shell` 의 표준 기능)

## 2. 설치

### 수신측 PC 에서 먼저

```powershell
cd <이 폴더>
powershell -ExecutionPolicy Bypass -File .\install-receiver.ps1
```

- `Transfer.exe tunnel recv <COM> <다운로드 폴더>` 를 **로그온 시 자동 시작**하는 예약 작업을 등록한다.
- 작업 이름 `DeskHop 수신기`, 숨김, 실패 시 1분마다 재시작, 실행 시간 제한 없음.
- 다운로드 폴더는 `%USERPROFILE%\Downloads` 를 그냥 쓰지 않고 셸 폴더 GUID
  `{374DE290-...}` 를 읽는다 — OneDrive 로 리디렉션된 PC 에서도 맞는다.

해제: `.\install-receiver.ps1 -Uninstall`

### 발신측 PC 에서

```powershell
powershell -ExecutionPolicy Bypass -File .\install-sender.ps1
# 다른 조합을 원하면:  .\install-sender.ps1 -Hotkey 'CTRL+ALT+F9'
# 바탕화면에 만들려면:  .\install-sender.ps1 -Desktop
```

**로그오프/로그온 1회** 해야 단축키가 등록된다.

### 파일

| 파일 | 역할 |
|---|---|
| `dh-common.ps1` | 포트 탐색(VID/PID + MI), Transfer.exe 탐색, 다운로드 폴더, 로그 |
| `dh-send.ps1` | 선택 항목 → `Transfer tunnel send`. **상주 안 함** |
| `install-sender.ps1` | 시작 메뉴 바로가기 + 단축키 등록 |
| `install-receiver.ps1` | 수신기 예약 작업 등록/해제 |

로그: `%LOCALAPPDATA%\DeskHop\deskhp.log`

## 3. 파일은 어떻게 고르나

1. 인자로 준 경로 (바로가기 위로 **드래그&드롭** 가능)
2. **지금 앞에 있는 탐색기 창의 선택 항목** (여러 개 OK — `Shell.Application` 의 `SelectedItems`)
3. 클립보드에 복사해 둔 파일 (`Ctrl+C` → 단축키)

## 4. 제약 — 이게 유일한 진짜 문제다

**COM 포트는 배타적이다.** 수신기가 포트를 계속 쥐고 있으므로, 그동안
Transfer GUI 는 같은 포트를 열 수 없다.

| 해법 | 내용 | 비용 |
|---|---|---|
| **D. 브로커 하나로 통합** (최선) | Transfer 에 `--broker` 를 넣어 **한 프로세스가 포트를 소유**하고, named pipe `\\.\pipe\deskhp` 로 명령을 받는다. 핫키 스크립트는 파이프에 경로만 던지고, GUI 도 같은 프로세스라 충돌이 **원리적으로 사라짐** | Go ~150줄 |
| **A. 두 번째 CDC** | 펌웨어에 CDC 인터페이스 추가 → 수신기는 `MI_02`, GUI 는 `MI_00`. `install-receiver.ps1 -MI 2` 로 갈라주면 끝 | 펌웨어 수정 + 앱 포트 지정 |
| **B. 번갈아 쓰기** | `Stop-ScheduledTask -TaskName 'DeskHop 수신기'` → GUI 사용 → `Start-ScheduledTask ...` | 수동, 그 사이 수신 불가 |
| **C. 수신기 안 쓰기** | 핫키 경로를 포기하고 GUI 만 | — |

이 폴더의 스크립트는 **오늘 바로 쓰는 최소 구성**(예약 작업 + MI_00)이다.
D 를 넣으면 `install-receiver.ps1` 이 필요 없어지고(작업 제거), `dh-send.ps1` 은
`Transfer.exe` 대신 파이프에 경로를 쓰는 3줄로 줄어든다.

### 그 밖의 제약

- **속도**: 보드↔보드 UART 가 병목이라 실효 **0.67 MB/s**.
  10 MB ≈ 15초, 100 MB ≈ 2.5분, 1 GB ≈ 25분.
  → 핫키 경로는 **수십 MB 이하**에 적합. 그 이상은 LAN(OpenCloud/SMB)이 답이다.
- **단축키 규칙**: 포커스된 앱이 같은 조합을 쓰면 그 앱이 이긴다. `Ctrl+Alt+D` 는 충돌이 드물다.
- **EOF 없음**: 수신기는 계속 살아 있고 파일 단위로 완결된다(Transfer 가 `FILE_DONE`/`DONE_ACK`).
- **탐색기 탭**: 최신 탐색기는 탭마다 창 객체가 다르다. 앞 창의 선택을 우선 읽고, 실패하면 다른 창의 선택으로 폴백한다.

## 5. 테스트 체크리스트

- [ ] 수신측: 작업 상태 `Running`, 로그에 `수신 대기 중`
- [ ] 발신측: 파일 1개 선택 → 단축키 → 상대 다운로드 폴더에 도착
- [ ] 여러 개 선택(10개) → 전부 도착
- [ ] 같은 이름 파일 재전송 → `name-1.ext` 로 저장
- [ ] 한글 파일명 / 공백 포함 경로 / 100 MB 파일
- [ ] 로그오프 후 재로그온 → 단축키 여전히 동작
- [ ] 수신기 켜진 상태에서 Transfer GUI 실행 → **포트 점유 오류 확인** (예상된 동작)

## 6. 트러블슈팅

| 증상 | 원인 / 조치 |
|---|---|
| 단축키 무반응 | 로그오프/로그온 안 함. 또는 포커스된 앱이 선점. `.lnk` 위치가 시작 메뉴/바탕화면인지 확인 |
| "보낼 파일이 없습니다" | 탐색기가 아닌 창이 앞에 있음 → 파일을 클릭한 뒤 누르기 |
| "DeskHop CDC 포트를 찾지 못했습니다" | 보드 미연결/드라이버 문제. `Get-DeskHopPorts` 로 VID_1209&PID_C000 확인 |
| 전송 실패(포트 사용 중) | 수신기가 잡고 있음 → §4 의 A 또는 B |
| `$LASTEXITCODE` 1 | `%LOCALAPPDATA%\DeskHop\deskhp.log` 확인 |
