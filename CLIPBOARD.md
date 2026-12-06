# 트레이 상주 + 클립보드 공유 (설계안)

> **구현 방향이 바뀌었습니다.** 이 문서는 Transfer(Go) 앱을 트레이 모드로 확장하는
> 안을 검토한 기록입니다. 실제 구현은 **Transfer와 별개의 PowerShell 에이전트**로
> 갔습니다 → [`agent/README.md`](agent/README.md).
> 아래 "제약 1(COM 포트 배타 점유)"과 "제약 2(UART 대역 공유)"는 두 방식 모두에
> 그대로 적용되는 결론이므로 남겨 둡니다.

Transfer 앱을 **트레이에 상주**시키고, 두 PC 사이에 **클립보드를 자동 공유**하는 기능의
설계안입니다. 결론부터: **기술적으로 가능하고, 지금 구조가 오히려 유리합니다.**

---

## 1. 왜 가능한가 — 브라우저가 아니라 네이티브 Win32 앱이기 때문

가장 흔한 오해가 "브라우저에서 클립보드 공유는 안 된다"인데, 여기엔 해당하지 않습니다.

| 확인한 사실 | 위치 | 의미 |
|---|---|---|
| Transfer는 **Go + `lxn/walk`** 네이티브 Win32 GUI | `3rd/Go/main_transfer.go`, `go.mod` | Win32 API를 그대로 호출 가능 |
| 이미 `lxn/win`을 의존성으로 보유 | `go.mod` (indirect) | **새 의존성 없이** 트레이/클립보드 구현 가능 |
| 터널은 GUI와 독립된 고루틴 | `tunnel.go` (`NewTunnel`, `readLoop`, `recvLoop`) | 창을 숨겨도 전송이 계속 돎 |
| 프레임 계층이 **타입 필드로 열려 있음** | `tunnel.go:16` `"DH" \| type \| flags \| len \| payload \| crc32` | 새 메시지 타입 추가가 국소적 |

브라우저 기반이었다면 `navigator.clipboard`는 사용자 제스처 없이는 읽기 불가이고,
백그라운드 탭은 스로틀링되며, 트레이 아이콘은 아예 불가능합니다. **네이티브 앱이라
세 가지 모두 자유롭습니다.** `3rd/Web/transfer.html`은 별개의 웹 경로이고, 이 설계는
`3rd/Go` 쪽에 해당합니다.

---

## 2. 하드 제약 두 가지 (설계를 여기서부터 시작해야 함)

### 제약 1 — COM 포트는 **배타 점유**입니다. 프로세스는 하나만.

`3rd/Go/cdc.go` `openCDC`:

```go
h, _, callErr := procCreateFileW.Call(uintptr(unsafe.Pointer(p)),
    genericRead|genericWrite, 0, 0, openExisting, 0, 0)
//                            ^^^ dwShareMode = 0
```

`dwShareMode = 0`이므로 **한 프로세스만 포트를 잡습니다.** 따라서:

- ❌ "트레이 데몬"과 "Transfer GUI"를 **따로 띄우는 구조는 불가능**합니다.
- ✅ **한 프로세스가 포트를 소유**하고, 창은 그 프로세스의 뷰여야 합니다.
- ⚠️ 트레이에 상주 중이면 Transfer GUI(두 번째 인스턴스)는 포트를 못 엽니다.
  → **단일 인스턴스 가드**가 선택이 아니라 필수입니다.

### 제약 2 — 터널은 **KVM 입력과 UART 대역을 공유**합니다.

`TUNNEL.md:169`:

> KVM 입력과 대역을 공유하므로, 터널은 UART 송신 큐의 64개 슬롯까지만 사용해
> 키보드/마우스 지연을 억제합니다.

즉 클립보드 트래픽은 마우스/키보드와 **같은 7.5 Mbps 파이프**를 나눠 씁니다.
클립보드 자동 동기화는 "가끔 몇 KB"라면 문제없지만, **이미지나 대용량을 자동으로
밀어버리면 마우스가 끊깁니다.** 이게 이 기능의 진짜 설계 포인트입니다.

| 클립보드 내용 | 크기 | 판단 |
|---|---|---|
| 텍스트 (URL, 코드, 문장) | 수십 B ~ 수 KB | ✅ 자동 동기화 적합 |
| 대용량 텍스트 | 수십 KB ~ 수 MB | ⚠️ 상한 필요 (4 KB 초과 시 파일 경로로 우회) |
| 파일 (CF_HDROP) | 가변 | ⚠️ 자동 금지, **명시적 동작**으로 |
| 이미지 (CF_DIB) | 수 MB | ❌ v1 제외 (마우스 끊김) |

---

## 3. 설계 — 숨은 메시지 창 하나가 트레이와 클립보드를 모두 담당

Win32에서는 **트레이 아이콘도, 클립보드 변경 알림도 "창 메시지"로 옵니다.** 그래서
숨은 창 하나만 만들면 둘 다 해결됩니다. walk의 메인 윈도우를 그대로 써도 되지만,
창을 숨겼다 살렸다 하는 구조라면 **전용 숨은 창**이 깔끔합니다.

```
[Transfer.exe 단일 프로세스]
 ├─ walk MainWindow (보이는 창, 숨김/복원 가능)
 ├─ 숨은 메시지 창 (HWND)
 │    ├─ Shell_NotifyIcon      → 트레이 아이콘 + 우클릭 메뉴
 │    ├─ AddClipboardFormatListener → WM_CLIPBOARDUPDATE 수신
 │    └─ WM_APP+1 (단일 인스턴스 신호) → 기존 창 복원
 └─ Tunnel (고루틴) — 창 숨김과 무관하게 계속 동작
```

### 3.1 트레이 아이콘

`lxn/win`으로 직접 구현합니다 (`Shell_NotifyIcon` + `RegisterClassEx`/`CreateWindowEx`).

- `getlantern/systray` 같은 라이브러리는 **자체 메시지 루프**를 돌려 walk와 충돌합니다.
  `lxn/win`은 이미 의존성에 있으므로 새 패키지 없이 ~200줄로 끝납니다.
- 우클릭 메뉴: **창 열기 / 연결 상태 / 클립보드 공유 켜기·끄기 / 종료**
- 좌클릭: 창 복원
- 아이콘 상태 3종: 연결됨(초록) / 대기(회색) / 전송 중(파랑)

### 3.2 창을 닫으면 종료가 아니라 숨김

walk의 `Closing` 이벤트에서 `cancel = true` + `SetVisible(false)`:

```go
mw.Closing().Attach(func(canceled *bool, reason walk.CloseReason) {
    if !u.quitting {          // 트레이 "종료"로만 실제 종료
        *canceled = true
        u.mw.SetVisible(false)
    }
})
```

### 3.3 단일 인스턴스 가드 (제약 1 대응)

```go
h, _ := CreateMutexW(nil, false, "Global\\DeskHopTransferTray")
if GetLastError() == ERROR_ALREADY_EXISTS {
    // 이미 실행 중 → 그 창을 깨우고 이 인스턴스는 즉시 종료
    hwnd := FindWindowW(className, nil)
    PostMessageW(hwnd, WM_APP+1, 0, 0)   // 기존 창 복원
    return
}
```

### 3.4 클립보드 읽기/쓰기

Win32 API 직접 호출. `golang.design/x/clipboard` 같은 패키지도 있지만, **파일(CF_HDROP)을
다루려면 결국 Win32를 직접 써야 하므로** 처음부터 직접 쓰는 편이 낫습니다.

| 동작 | API |
|---|---|
| 변경 감지 | `AddClipboardFormatListener(hwnd)` → `WM_CLIPBOARDUPDATE` |
| 텍스트 읽기 | `OpenClipboard` → `GetClipboardData(CF_UNICODETEXT)` |
| 텍스트 쓰기 | `EmptyClipboard` → `SetClipboardData(CF_UNICODETEXT, ...)` |
| 파일 읽기 | `GetClipboardData(CF_HDROP)` → `DragQueryFile` |
| 파일 쓰기 | `SetClipboardData(CF_HDROP, DROPFILES)` |

실무 주의점 두 가지:
- **`OpenClipboard` 실패가 정상 상황입니다.** 다른 앱이 잡고 있으면 실패하므로
  20~50 ms 간격으로 3~5회 재시도해야 합니다.
- **에코 루프 방지가 필수입니다.** 내가 쓴 클립보드도 `WM_CLIPBOARDUPDATE`를
  발생시킵니다. → "마지막으로 적용한 내용의 해시"를 보관하고, 들어온 내용과 같으면 무시.
  프레임에 **출발지 ID + 시퀀스 번호**를 넣어 양쪽 PC 간 핑퐁도 막습니다.

---

## 4. 프로토콜 추가 — 타입 하나면 충분합니다

기존 프레임(`"DH" | type | flags | len(4 LE) | payload | crc32`)에 타입만 추가합니다.
현재 `0x01~0x18`이 쓰이고 있으므로 `0x20`부터 비어 있습니다.

```go
const (
    tunClipText byte = 0x20 // 클립보드 텍스트 동기화
    tunClipAck  byte = 0x21 // 적용 확인 (선택)
)
```

payload 구조 (v1):

```
[originID u8][seq u32][flags u8][utf8 text ...]
```

- `originID` + `seq` → 에코 루프 방지
- `flags` bit0 → 적용 성공/실패 보고용

**크기 정책 (제약 2 대응):**

- **4 KB 이하** → `tunClipText` 한 프레임으로 인라인 전송 (`tunChunkSize`와 동일)
- **4 KB 초과** → 인라인 전송하지 않고 **기존 파일 경로를 재사용**:
  임시 파일로 저장 → `SendPath` → 수신측이 저장 폴더에 넣고 그 경로를 클립보드에
  `CF_HDROP`으로 올림. 이미 검증된 코드를 그대로 쓰므로 추가 리스크가 없습니다.
- **이미지** → v1 제외. 필요하면 위 임시 파일 방식으로 확장.

`dispatch()`의 `default` 분기는 이미 미지 타입을 `incoming`으로 흘려보내므로
(`tunnel.go:670`), `recvLoop`에 `case tunClipText:` 하나만 추가하면 됩니다.

---

## 5. 자동 연결 — 트레이 상주에는 필수

지금은 사용자가 COM 포트를 **손으로 고르고** 연결 버튼을 누릅니다. 트레이 상주에서는
그게 불가능하므로 자동화가 필요합니다.

- `listComPorts()`는 `HARDWARE\DEVICEMAP\SERIALCOMM`만 읽어 **VID/PID를 모릅니다**
  (3rd/Go/cdc.go `listComPorts`). 따라서 **포트를 열어 배너를 읽어 판별**해야 합니다.
  펌웨어가 부팅 시 배너를 출력하고(`extractRoleBanner`, `tunnel.go:584`), 그 배너에는
  `"DH"` 매직이 없어 프레임과 충돌하지 않습니다. → 이 배너로 후보를 식별.
- 판별된 포트로 **`ConnectWait()`**(연결 대기 모드)를 걸어 두고, 상대가 나타나면 자동 연결.
- 끊기면 지수 백오프로 재연결. 트레이 아이콘으로 상태 표시.

---

## 6. 작업량 추정

| 항목 | 내용 | 예상 |
|---|---|---|
| 숨은 메시지 창 + 트레이 아이콘 + 메뉴 | `Shell_NotifyIcon`, 상태 3종 | 1일 |
| 창 닫기 → 숨김, 트레이 → 복원 | walk `Closing` 훅 | 0.5일 |
| 단일 인스턴스 가드 | 뮤텍스 + `PostMessage` | 0.5일 |
| 클립보드 텍스트 읽기/쓰기 + 에코 방지 | Win32 + 해시/시퀀스 | 1일 |
| 프로토콜 `tunClipText` + `recvLoop` 처리 | 프레임 1종 | 0.5일 |
| 대용량 → 임시 파일 우회 | 기존 `SendPath` 재사용 | 0.5일 |
| 자동 포트 판별 + 자동 재연결 | 배너 스캔 | 0.5일 |
| 설정 UI + 테스트(양쪽 PC 필요) | | 1일 |
| **합계** | | **약 5~6일** |

**선행 조건:** 양쪽 PC에 앱이 모두 떠 있어야 합니다(현재 터널이 HELLO 핸드셰이크로
양방향 연결을 요구). 즉 이 기능은 **양쪽 PC에 설치하는 도구**가 됩니다.

---

## 7. 단계별 계획 (위험한 것부터)

1. **트레이 + 숨김만** (클립보드 없이). 포트 점유와 단일 인스턴스 문제를 먼저 검증.
   여기서 막히면 나머지는 의미가 없습니다.
2. **클립보드 텍스트 수동 동기화** (버튼/단축키로 보내기). 자동화 없이 왕복만 확인.
3. **자동 동기화 + 에코 루프 방지**. 여기서 핑퐁 버그가 가장 많이 나옵니다.
4. **대용량 → 임시 파일 우회**, **파일 클립보드(CF_HDROP)**.
5. 자동 포트 판별, 재연결, 아이콘 상태.

---

## 8. 리스크

| 리스크 | 영향 | 대응 |
|---|---|---|
| 에코 루프 (양쪽이 서로 되쏨) | 클립보드가 무한 왕복 | originID + seq + 해시 비교. 3번 단계에서 집중 검증 |
| 대용량 자동 동기화 | **마우스/키보드 끊김** | 4 KB 상한, 초과분은 파일 경로로. 이미지 v1 제외 |
| 트레이 상주 중 다른 앱이 포트 사용 불가 | Transfer GUI 실행 실패 | 단일 인스턴스 가드로 "기존 창 복원" |
| `OpenClipboard` 경합 | 클립보드 읽기 실패 | 재시도 + 실패 시 조용히 skip |
| 자동 연결 오판 | 엉뚱한 포트 점유 | 배너 검증 후에만 연결, 실패 시 수동 선택으로 폴백 |

---

## 9. 한 줄 요약

**가능합니다.** 브라우저가 아니라 네이티브 Win32 앱이라 트레이도 클립보드도 자유롭고,
프레임 계층에 타입 하나만 추가하면 됩니다. 다만 **COM 포트가 배타 점유**라서
"데몬 + GUI 분리"는 안 되고 **단일 프로세스 + 단일 인스턴스 가드**가 전제이며,
**UART 대역을 마우스와 공유**하므로 클립보드는 **텍스트 위주 + 4 KB 상한**으로
설계해야 합니다. 예상 **5~6일**.
