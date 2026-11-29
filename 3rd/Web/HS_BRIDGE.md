# HS 브리지 설계 메모 — BOM / 블록다이어그램

> 파일 전송만을 위한 **USB High-Speed 브리지 2대** 설계 초안입니다.
> 기존 KVM 보드는 그대로 두고, 파일 트래픽만 새 경로로 우회합니다.
> **LAN/이더넷 프로토콜·USB 스틱/MSC는 사용하지 않습니다.**

## 0.1 지금 상태 (2026-11-29 기준)

| 항목 | 상태 | 비고 |
|---|---|---|
| 호스트 앱 (`transfer.html`) | **구현 완료(미커밋)** | `Transport` 추상화 + `UsbTransport`(WebUSB vendor bulk), 전송 selector UI, 재연결. VID/PID는 임시 `0x1209:0xd001` |
| 브리지 펌웨어 | **미착수** | `src/bridge/` 없음. 5.1 작업 목록 참고 |
| 하드웨어 | **BOM 초안만** | 3.1안(STM32H7 + USB3300 ULPI PHY + ADN4651 절연) |
| 기존 KVM 보드 | UART 7.5 Mbaud / 94 B 프레임 적용(`b5afacb`) | **최협소는 여전히 UART 7.5 Mbaud = 0.67 MB/s.** 그다음이 USB FS(0.85~1.0) → §3.6 |

> ⚠️ **Pico 2(RP2350)로는 HS가 안 됩니다.** RP2350 내장 USB PHY도 Full-Speed(12 Mbps)
> 전용이고 ULPI 포트도 없습니다. HS는 **외장 ULPI PHY**(이 문서의 3.1안) 또는
> **HS FIFO 브리지 칩**(3.2안)이 달린 새 보드에서만 가능합니다.

---

## 0. 한 줄 요약

현재 병목은 PC↔Pico USB가 아니라 **KVM 보드 A↔B 사이의 6 Mbps UART**입니다.
따라서 PC 쪽 USB를 Full-Speed(12 Mbps)에서 High-Speed(480 Mbps)로, 보드 간 링크를 절연 High-Speed로 동시에 바꿔야 합니다.

```text
기존(HID 유지)   PC A ─USB FS─ [KVM A] ═6 Mbps UART═ [KVM B] ─USB FS─ PC B
신규(파일 전용)  PC A ─USB HS─ [BR  A] ═100~400 Mbps═ [BR B] ─USB HS─ PC B
                                  ↑ 절연 ↑
```

두 PC 사이에는 여전히 **전기적 경로가 없습니다**(브리지 링크만 절연).
기존 앱 프레임(`DH | type | flags | len | payload | crc32`)과
`JOB_BEGIN → (FILE_META → CHUNK×N → FILE_DONE)×N → JOB_END` 흐름,
대기열·취소·`.part` 이어받기는 **그대로 재사용**합니다.

---

## 1. 블록다이어그램

### 1.1 전체 경로

```text
                    ┌──────────────────── 절연 barrier ────────────────────┐
                    │                                                      │
┌──────────────┐    │  ┌──────────── 브리지 A ────────────┐   ┌──────────── 브리지 B ────────────┐    │  ┌──────────────┐
│ PC A         │    │  │ USB HS PHY                       │   │ USB HS PHY                       │    │  │ PC B         │
│ transfer.html│────┼─▶│   │ (CDC ACM 권장 / WebUSB 대안)  │   │   │ (동일 펌웨어)                 │◀───┼──│ transfer.html│
│ Chrome/Edge  │    │  │   ▼                              │   │   ▼                              │    │  │ Chrome/Edge  │
└──────────────┘    │  │ DMA ─ ring ─ go-back-N ARQ ─ LVDS│   │ LVDS ─ go-back-N ARQ ─ ring ─ DMA│    │  └──────────────┘
                    │  │        ▲                    ▲     │   │     ▲                    ▲        │    │
                    │  │        │                절연 DC/DC │   │ 절연 DC/DC                │        │    │
                    │  └────────┼────────────────────┼─────┘   └─────┼────────────────────┼────────┘    │
                    │           │   CAT5e 4쌍(±LVDS ×2) │◀═══════════▶│                    │             │
                    └───────────┼────────────────────┼─────────────┼────────────────────┼─────────────┘
                                └────────────────────┘             └────────────────────┘
                                  RJ45/8P8C or JST-GH 6pin          (이더넷 스위치/프로토콜 아님)
```

### 1.2 브리지 1대 내부

```text
 PC(USB HS, 480 Mbps)
   │  VBUS ── TVS/PTC ── 5V
   ▼
 USB HS PHY (ULPI 또는 내장)
   │  512 B packets, double buffering
   ▼
 MCU / FTDI  ──  RX/TX ring (≥ 64 KB 권장)
   │
   ├─ DTR 또는 vendor control → tunnel_reset()   ← 앱이 연결 시작할 때 1회
   │
   ▼
 go-back-N ARQ (기존 src/tunnel.c 재사용, MTU 상향 가능)
   │
   ▼
 LVDS 직렬화 (100~400 Mbps) ── ADN4651 등 digital isolator ── RJ45
                                      ▲
                          절연 DC/DC(5 kVrms) + isolation ground gap ≥ 6 mm
```

**원칙:** 브리지는 DH 프레임을 해석하지 않고 **양방향 바이트 파이프**로 중계합니다.
다만 기존 펌웨어처럼 링크 홉 자체의 go-back-N(시퀀스/누적 ACK/크레딧/재전송)은 유지해야 합니다.
앱 계층 ACK(청크 4개마다)는 PC의 `Tunnel` 클래스가 그대로 담당합니다.

---

## 2. 처리량 예산

| 구간 | 실효 목표 | 비고 |
|---|---:|---|
| PC ↔ 브리지 USB HS bulk | 20~40 MB/s (MCU ULPI) · 15~25 MB/s (FTDI) | 512 B 패킷, 더블 버퍼링 필수 |
| 브리지 ↔ 브리지 절연 LVDS | 100~400 Mbps = 12~50 MB/s | 병목이 되지 않게 설계 |
| 브라우저 + JS + 디스크 | **10~20 MB/s (현실 천장)** | 여기가 최종 병목 |
| 1 GB 파일 | 기존 30~50분 → **1~2분** | 목표치, 실측 필요 |

기존 CDC 실효 300~550 KB/s 대비 **약 20~40배**입니다.

> ⚠️ JS CRC32와 File System Access POST가 새 병목이 될 수 있습니다.
> `CHUNK_SIZE = 4096` 은 32~64 KB로 올리는 검토가 필요합니다(다만 `.part` 이어받기 경계가 바뀌므로
> 프로토콜 버전/호환성 검토 필요). `CompressionStream`은 zip/jpg/png/mp4에는 이득이 없어 **현재 미적용**.

---

## 3. BOM 후보

수량은 **브리지 1대 기준**입니다. 두 대에 동일 부품을 넣습니다.

### 3.1 추천안 — MCU + ULPI PHY (CDC ACM 기본)

| 항목 | 부품 예시 | 대안 | 수량 | 근거 / 주의 |
|---|---|---|---:|---|
| MCU | **STM32H743VIT6** (480 MHz M7, 1 MB Flash, 512 KB AXI SRAM) | i.MX RT1062CVL5A (600 MHz M7, 1 MB SRAM, **USB HS PHY 내장**) | 1 | H7는 ULPI PHY 외부 필요. RT1060은 PHY 내장 대신 QSPI Flash·전원 설계가 더 복잡 |
| USB HS PHY | **USB3300-EZK** (ULPI, 12~24 MHz) | USB3318 계열 확인 필요 | 1 | RT1060 선택 시 **미장착**. ULPI 24 MHz 클럭/신호 무결성 확인 |
| 클럭 | 24 MHz 크리스탈 (PHY), 25 MHz (H7 기준) | 세라믹 공진기(정밀도 확인 필요) | 2 | 데이터시트의 USB HS 클럭 요구사항 따를 것 |
| 전원 | 5V→3V3 LDO **TPS7A0333** (또는 AMS1117-3.3) | 1V2 코어 레일용 LDO(H7) | 1~2 | PHY 전류 여유 ≥ 200 mA |
| 절연 LVDS | **ADN4651BRWZ** (600 Mbps, 3.75 kVrms) + 방향 조합(ADN4652 등) | TI ISO7741(100 Mbps급) — 속도 부족 가능 | 1~2 | 양방향 full-duplex를 위해 송/수용 채널 구성 확인 필요 |
| 절연 DC/DC | **RECOM R05P05S** (5V→5V, 5 W) | SN6501 + WE 750315371 트랜스 | 1 | 브리지 B측 GND를 PC B GND와 연결, A측과는 완전 분리 |
| 신호 커넥터 | **shielded RJ45 8P8C** (CAT5e) | JST-GH 6핀 + 트위스티드 페어 | 1 | 브리지당 1개(총 2개). CAT5e 케이블은 양단 RJ45 플러그로 **별도 1개**. **이더넷 PHY 아님** |
| 보호 | USBLC6-2SC6 (USB ESD), PTC 0.5 A, Schottky | — | 1식 | VBUS 역접/서지 보호 |
| 펌웨어 저장 | 온칩 Flash(H7) 또는 QSPI **W25Q128JVSIQ**(RT1060) | — | 0~1 | |
| 디버그 | SWD 3핀 헤더, UART TX 헤더 | — | 1식 | 초기 링크 튜닝용 로그 |

### 3.2 대안 — FTDI 병렬 FIFO + CPLD (펌웨어 MCU 없이)

| 항목 | 부품 예시 | 수량 | 근거 / 주의 |
|---|---|---:|---|
| USB HS 브리지 | **FT2232H** (Channel A: sync FIFO 245 모드) | 1 | FT232H는 단일 채널이라 ~8~12 MB/s. FT2232H가 여유 있음 |
| FIFO→LVDS 직렬화 | **MachXO2 LCMXO2-1200HC** 또는 ECP5 LFE5U-25F | 1 | 8-bit FIFO를 LVDS serialize/deserialize. CPLD 로직 필요 |
| 절연 LVDS | ADN4651 + ADN4652 조합 | 1~2 | 위와 동일 |
| 절연 DC/DC | R05P05S + 로컬 3V3 LDO | 1 | CPLD/FTDI 전원 분리 |
| EEPROM | 93A56 (FTDI 설정) | 1 | VID/PID, FIFO 모드, USB 설명자 저장 |
| 드라이버 | **WinUSB 바인딩(Zadig 필요)** | — | CDC ACM이 아니므로 WebUSB 경로를 써야 함. 배포가 번거로움 |

> **기본 권장은 3.1안 + CDC ACM**입니다. Windows가 `usbser.sys`로 COM 포트를 만들어 주므로
> Zadig/드라이버 설치가 필요 없고, `transfer.html`의 기존 Web Serial 코드를 그대로 씁니다.
> 3.2안은 "WebUSB도 괜찮다"는 선택지를 살리고 싶을 때만 검토하세요.

### 3.3 절연/신호 무결성 체크

- PC A GND ↔ PC B GND 사이 **DC 연속성 없음**을 멀티미터로 확인(정상: open).
- isolation barrier를 가로지르는 신호는 **오직 LVDS 차동쌍**만. 단일 엔드 신호/전원이 건너가면 안 됨.
- CAT5e 길이 1~3 m 기준. 100 m도 규격상 가능하지만 프리앰퍼시스/종단 저항(100 Ω) 재검토.
- RJ45 사용 시 쉴드는 **각 측 자기 GND에만** 연결하고 양쪽을 직접 잇지 않음(차폐는 한쪽 종단 권장).
- 크리피지/클리어런스 ≥ 6 mm, PCB에 barrier 슬롯.
- LVDS 공통모드 전압 범위가 절연칩 사양 내인지 확인(보통 1.2 V 바이어스).

### 3.4 HS를 지원하는 프로세서 후보 (2026-11 검증)

**전제:** HS 링크 이론치가 53 MB/s라도, 실제 천장은 브라우저/WebUSB/JS CRC32/디스크에서
**10~20 MB/s**로 결정됩니다. 따라서 "가장 빠른 칩"이 아니라 **"가장 싼 HS 가능 칩"** 이 정답입니다.

| 칩 | HS 방식 | 비고 |
|---|---|---|
| **STM32F723 / F730** | **내장 HS PHY** (480 Mbps) | 외장 PHY 불필요. F722는 ULPI 외장 필요 — ST 데이터시트/앱노트 기준 |
| **CH32V307** | **내장 HS PHY** (480 Mbps) | 최저가(RISC-V QingKe V4F). HS 실효 처리량 실측치 검증 필요 |
| **ESP32-P4** | HS OTG + FS OTG 2개 | SDK 성숙, 여유 코어. 이 프로젝트엔 과할 수 있음 |
| **i.MX RT1062** | 내장 HS PHY | 고성능이나 전원/QSPI 플래시 설계가 번거로움 |
| STM32H7 (H723/H743/H750) | **외장 ULPI PHY 필요** | 코어 성능은 넘치고 부품/클럭만 늘어남 |
| FT2232H / FT232H (+CPLD) | HS FIFO | 펌웨어 없이 병렬 FIFO. 3.2안 |
| ❌ RP2040 / RP2350 / ESP32-S2 / S3 | **FS(12 Mbps) 전용** | 탈락. RP2350은 ULPI 포트도 없어 PIO 대체 불가 |

**중요 — "프로세서 교체"는 두 경우로 갈립니다:**

1. **기존 KVM 보드 드롭인** → 비추. RP2040 핀배열/PIO(키보드 USB 호스트)/듀얼코어 전제로
   HID 펌웨어가 짜여 있어 이식 비용이 크고, 보드도 FS 기준(27 Ω, 비임피던스)이라 HS 아이패턴이
   보장되지 않습니다. → 사실상 보드 재설계.
2. **파일 전용 HS 브리지(이 문서)** → 권장. DH 프레임을 해석하지 않는 **바이트 파이프**라
   펌웨어는 `tunnel.c` 의 ARQ를 재사용해 작게 끝나고, 호스트 쪽도 `UsbTransport` 가 이미 있습니다.

**검증 순서(중요):** PCB를 뜨기 전에 **개발 보드로 WebUSB bulk 실효 속도부터 측정**하세요.
- STM32F723 Nucleo / CH32V307 dev board(수만 원) + `transfer.html` 의 WebUSB 경로로
  256 MB 전송 → 20 MB/s가 안 나오면 PCB 투자 가치도 재검토.
- 이 측정이 "프로세서 선택"을 가장 싸게 확정해 줍니다.

### 3.5 USB 3.x(SuperSpeed)를 원한다면 — "OTG"와 "속도"는 별개

**흔한 오해 정정:** "USB 3.0 속도를 내려면 USB 3.0 OTG 포트가 필요하다"는 **틀렸습니다.**

- **OTG/RSP**는 "누가 호스트이고 누가 디바이스인가"를 바꾸는 **역할 교환** 기능입니다.
  USB 2.0은 HNP/SRP, USB 3.0은 RSP(Role Swap Protocol)로 규정됩니다. **속도와 무관**합니다.
- **속도**는 **SuperSpeed PHY**가 있느냐의 문제입니다. 5 Gbps는 USB 2.0의 D+/D− 위에
  **SSTX±/SSRX± 차동쌍 + 5 Gbps SerDes + 8b/10b**를 추가로 요구합니다.
- 따라서 필요한 것은 OTG가 아니라 **SuperSpeed PHY를 가진 컨트롤러**입니다. 단방향
  device 전용(FX3 등)으로도 5 Gbps는 그대로 나옵니다.

| 칩 | SS 지원 | 성격 |
|---|---|---|
| **FX3 (CYUSB3014)** | USB 3.0 5 Gbps **device 전용** | GPIF II 32-bit 병렬, ~300~400 MB/s급. 자료 풍부 |
| **FT601 / FT600** | USB 3.0 5 Gbps | FIFO 브리지, 펌웨어/드라이버 불필요 |
| STM32MP2 / i.MX 8M | USB3 DRD | Linux BSP 필요 — 과함 |
| i.MX RT1170, STM32H7, RP2040/2350, ESP32 계열 | ❌ | HS/FS까지만 |

**그런데 SS로 갈수록 병목이 뒤로 이동합니다. 순서대로 막힙니다:**

| 단계 | 5 Gbps일 때 한계 | 대책 |
|---|---|---|
| 보드↔보드 **절연 링크** | ADN4651 600 Mbps → **실효 40~60 MB/s** | **광(POF/SFP 1.25G) 또는 10G 절연** → 비용 급증 |
| **브라우저/WebUSB + JS** | 수십 MB/s대(CRC32, ArrayBuffer 복사 포함) | 네이티브 앱 필요 |
| PC측 디스크 | SATA SSD ~500 MB/s | — |

→ **결론: HS(480 Mbps)와 절연 LVDS(600 Mbps)의 조합이 이 구조의 스위트 스폿입니다.**
   약 20~40 MB/s까지는 그 조합으로 도달하고, 그 이상은 USB가 아니라 **10GbE/광** 또는
   **네이티브 앱**으로 가야 합니다. 400 MB/s가 목표면 USB를 고집할 이유가 없습니다.

### 3.6 "RP2040을 더 빠른 MCU로 교체하면 빨라지나?" → **그것만으로는 안 됩니다**

파일전송 데이터는 **세 개의 직렬 구간**을 지나고, 셋이 각각 1 MB/s 근처에서 따로 막힙니다.
MCU는 그중 **한 구간만** 담당합니다.

```
PC A ─USB FS bulk(CDC)→ 보드 A ─UART 7.5M(94/100 B)→ 보드 B ─MSC host(FS)→ 플래시드라이브
```

| 구간 | 현재 실효 | 무엇을 바꿔야 하나 | RP2040 교체로 해결? |
|---|---|---|---|
| PC ↔ 보드 A | CDC FS ≈ 0.85~1.0 MB/s | HS 지원 MCU | ✅ |
| **보드 A ↔ B** | 7.5 Mbaud × 94/100 = **0.67 MB/s** | **링크 자체**(PIO SPI/병렬, LVDS) | ❌ 링크 문제 |
| 보드 B ↔ 매체 | MSC FS ≈ 0.9~1.0 MB/s | 매체 + 호스트 속도 | ❌ 매체 문제 |

**산술 확인:** 7,500,000 baud ÷ 10 bit/B = 750 kB/s, × 94/100 = **705 kB/s (0.67 MB/s)**
→ 1 GB ≈ **26분**. (위 "기존 30~50분" 기록과 일치 → 이 계산이 실제 현상을 설명함)

**따라서 순서가 중요합니다:**

1. **펌웨어만으로** 링크를 PIO SPI/병렬로 교체 → ~1 MB/s 달성. 이때 비로소 USB FS가 벽이 됨.
   **새 보드 불필요.** RP2040 PIO는 clk_sys/2 동기 직렬이 가능해 UART보다 10배 이상 여유.
2. 그다음에야 MCU 교체가 의미를 가짐 — 단, 이때 막는 것은 보드 B가 MSC로 쓰는
   **플래시드라이브가 FS(12 Mbps)** 라는 점. **매체까지** 바꿔야 1 MB/s를 넘습니다.
3. 세 구간을 다 바꾸면 = 신제품 개발 → **§3 결론(별도 HS 브리지 보드)이 그대로 유효**합니다.

> **HID/KVM 전환은 해당 없음.** 키보드·마우스 리포트는 8~9 B × 1 kHz = **9 kB/s**로
> UART 용량의 1.2%입니다. 체감 지연은 USB **폴링 간격(1 ms)** 이 결정하며 MCU 교체로
> 좋아지지 않습니다. "전환이 굼뜨다"면 원인은 MCU가 아니라 폴링/hotkey 처리 로직입니다.

### 3.7 "USB 2.0으로 옮기면 지금보다 얼마나 빨라지나?" — 배수로 보기

용어 정리부터: **지금도 USB 2.0입니다.** Full-Speed(12 Mbps)와 High-Speed(480 Mbps)는
둘 다 USB 2.0 규격이고, 신호 속도가 40배 다른 **별개 모드**입니다. 그래서 "USB 2.0으로
옮긴다"는 말은 정확히는 **"FS에서 HS로 옮긴다"** 입니다.

현재 실효 **0.67 MB/s** (= 1 GB에 **25.5분**)를 기준으로 한 배수:

| 구성 | 실효 | 현재 대비 | 1 GB 소요 |
|---|---|---|---|
| **현재** (UART 7.5 Mbaud + FS + 플래시드라이브) | 0.67 MB/s | 1× | 25.5분 |
| 링크만 PIO SPI로 교체 (펌웨어만, 기존 보드) | ~1.0 MB/s | 1.5× | 17분 |
| + 양단 HS MCU, **매체는 그대로** | 5~10 MB/s | 7.5~15× | 1.7~3분 |
| + HS 브리지 (PC 디스크 직결) | 10~20 MB/s | 15~30× | 0.9~2분 |
| + 네이티브 앱 (브라우저 대신) | 20~40 MB/s | 30~60× | 0.4~1분 |

**참고 상한:** HS 480 Mbps의 이론 상한은 512 B × 13 packets / 125 µs = **53 MB/s**,
실측 상한은 **~40 MB/s**. 즉 HS 링크 자체만 보면 현재가 **60배 느립니다.**
그러나 **end-to-end로 40 MB/s를 내는 구성은 없습니다** — 브라우저/JS 구간이 10~20 MB/s에서
먼저 막히므로, 현실적 목표는 **15~30배**입니다.

> **한 줄:** 지금은 HS의 **1/60** 속도로 돌고 있고, HS 브리지로 바꾸면 **15~30배**
> (= 1 GB가 26분 → 1~2분)가 됩니다. 다만 그 15~30배는 **MCU 교체가 아니라 구조 교체**의 값입니다.

---

## 4. USB 인터페이스 계약 (`transfer.html` 과 맞출 값)

| 항목 | 기본(권장): CDC ACM | 대안: WebUSB vendor bulk | 코드 위치 |
|---|---|---|---|
| VID:PID | `0x1209:0xd001` (**임시 — 확정 후 갱신**) | 동일 | `BRIDGE_USB_IDS` |
| USB 클래스 | CDC ACM (usbser.sys) | Vendor specific (WinUSB) | 브리지 펌웨어/EEPROM |
| 인터페이스 | 0 (control + data) | 0 | `WEBUSB_IFACE` |
| alternate | 0 | 0 | `WEBUSB_ALT` |
| bulk OUT | `0x01` | `1` | `WEBUSB_EP_OUT` |
| bulk IN | `0x81` | `1` | `WEBUSB_EP_IN` |
| max packet | 512 B (HS) | 512 B (HS) | USB 설명자 |
| 연결 리셋 | DTR false → 150 ms → true | vendor `bmRequestType=0x41`, `bRequest=0x01`, `wIndex=iface` | `SerialTransport.reset()` / `UsbTransport.reset()` |
| 프레임 | `DH` + type + flags + len(4LE) + payload + crc32(4LE) | 동일(바이트 스트림에 적재) | `Tunnel` |
| Web Serial 포트 필터 | `0x1209:0xd001` 임시를 `DESKHOP_IDS`에 포함 | — | `DESKHOP_IDS` / `isDeskhopPort()` |
| 로그 | `CDC 속도: …` | `WebUSB 속도: …` | `Tunnel.rateTick()` |

> VID/PID·인터페이스·엔드포인트·리셋 request는 **임시 계약**입니다.
> 브리지 펌웨어가 확정되면 `transfer.html` 상수와 이 표를 **같이** 갱신하세요.
> WebUSB는 Chrome/Edge + **HTTPS 또는 `http://localhost`** + 사용자 제스처(장치 추가 클릭)가 필요합니다.

---

## 5. 작업 목록

### 5.1 펌웨어 (신규 `src/bridge/` 권장 — 기존 KVM 빌드와 분리)

- [ ] `usb_hs_cdc.c`: TinyUSB HS 디스크립터, CDC ACM class, 512 B bulk 더블 버퍼링.
- [ ] `lvds_link.c`: UART 대신 LVDS를 쓰는 `write_raw_packet()` 대역. `MAX_FRAME_LENGTH` 상향 검토.
- [ ] `src/tunnel.c` 재사용: go-back-N 상태 머신 그대로, 하위 전송만 교체.
- [ ] `tunnel_reset()`을 DTR 엣지와 vendor control 양쪽에 매핑.
- [ ] MTU 결정: 현재 32 B → 128 B → (검토) 252 B. 양쪽 펌웨어 동일 버전 필요.
- [ ] 링크 업/다운 감지 및 `HELLO` 재전송 타이밍 재튜닝( 기존 400 ms 유지 가능).
- [ ] 절연칩 enable/reset 핀 시퀀스, 오류 카운터를 디버그 UART로 출력.

### 5.2 호스트 (`3rd/Web/transfer.html`) — **이번에 적용됨**

- [x] `Transport` 계약(`open/reset/write/readLoop/close/label`) 추가.
- [x] 기존 Web Serial을 `SerialTransport`로 이관, `const Serial = SerialTransport` 호환 별칭 유지.
- [x] `UsbTransport`(vendor bulk IN/OUT, stall clear, vendor reset) 추가.
- [x] 전송 방식 selector(`transportSel`) + CDC/WebUSB 행 전환 + 장치 추가/새로고침 UI.
- [x] 자동 연결·재연결·연결 해제 로그가 선택한 전송 이름을 따르도록 일반화.
- [x] `navigator.usb` connect/disconnect 이벤트 반영.
- [x] Web Serial 포트 필터(`DESKHOP_IDS`)에 임시 브리지 PID 추가 — CDC 브리지가 [포트 추가…]에 보임.
- [ ] 실제 VID/PID 확정 후 `BRIDGE_USB_IDS` · `DESKHOP_IDS` · 이 문서의 표를 **같이** 갱신.
- [ ] `CHUNK_SIZE` 32~64 KB 상향 검토(이어받기 경계 호환성 확인 후).

### 5.3 배포

- [x] `transfer.html` 수정 반영해 `combine.ps1` 재생성(`build-combined.mjs`).
- [ ] 브리지 펌웨어 UF2/바이너리와 `HS_BRIDGE.md` 버전 표 함께 배포.
- [ ] CDC 경로는 Zadig 불필요 → README 안내 유지. WebUSB 경로만 WinUSB 안내 추가.

---

## 6. 검증 체크리스트

```bash
node 3rd/Web/test/loopback.mjs     # 프로토콜 회귀
node 3rd/Web/test/uismoke.mjs      # UI 초기화(기본 serial 경로)
node 3rd/Web/test/ps1.mjs          # serve.ps1/combine.ps1 실제 실행
node 3rd/Web/build-combined.mjs --check
```

실물 체크:

1. 브리지 두 대를 PC에 연결 → 두 PC 모두 `localhost:9000` 페이지 오픈.
2. 전송 방식 **CDC**에서 기존처럼 1 GB 파일 전송 → 기준 시간/속도 기록.
3. 전송 방식 **WebUSB**로 같은 파일 전송 → `WebUSB 속도: …` 로그 확인.
4. 송신 중 상대 브리지 USB 뽑기 → `.part` 남고 재연결 후 이어받기 성공.
5. 미러 모드 ON/OFF 조합 확인:
   - 기존 CDC(KVM 보드) 경로는 **미러 모드 ON이면 비활성화** (기존 제약).
   - HS 브리지 경로는 별도 USB이므로 미러 모드와 무관 — 실측으로 확인.
6. PC A GND ↔ PC B GND 연속성 측정 → open 이어야 함.
7. 1 GB 전송 시간 목표 1~2분 달성 여부 기록. 못 미치면 JS CRC/청크 크기부터 튜닝.

---

## 7. 열린 결정

| 항목 | 현재 값 | 결정 필요 |
|---|---|---|
| VID:PID | `0x1209:0xd001` 임시 | 실제 브리지 할당값 |
| 전송 방식 기본값 | CDC | HS 브리지 인지 시 자동 전환할지 |
| 링크 MTU | 100 B (`TUNNEL_DATA_LEN 96`, 2026-11-29 적용) | 브리지에서는 256~512 B로 상향 여부 |
| CHUNK_SIZE | 4 KB | 32~64 KB(이어받기 호환성 검토 후) |
| 목표 속도/일일 용량 | 미정 | 숫자가 정해지면 링크 등급· PHY 선택 재검토 |
| 커넥터 | RJ45 권장 | 케이블 길이/환경에 따라 JST-GH 재검토 |
| 압축 | 미적용 | 파일 헤더 기반 선택 옵션은 별도 이슈 |
