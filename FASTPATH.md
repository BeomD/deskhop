# 고속 파일 전송 대안 검토 — UART 병목을 어떻게 넘을까

> 전제: **USB 저장소(MSC) 사용 불가**, **유선/무선 LAN 사용 불가**.
> 그 상태에서 DeskHop Transfer(CDC 터널)를 더 빠르게 만들 수 있는 방법을 정리한 문서입니다.
> 관련 문서: [`TUNNEL.md`](TUNNEL.md) (현재 구현), [`3rd/Web/HS_BRIDGE.md`](3rd/Web/HS_BRIDGE.md) (전용 HS 브리지 BOM)

---

## 0. 결론 요약 (TL;DR)

1. **지금 구조의 진짜 상한은 UART가 아니라 RP2040의 USB Full-Speed(12 Mbps)입니다.**
   이론 1.19 MB/s, 실효 0.85~1.0 MB/s. UART를 아무리 올려도 이 벽에서 다시 막힙니다.
2. 따라서 "다른 방식"은 세 갈래뿐입니다.
   | 갈래 | 얻는 속도 | 비용 | 비고 |
   |---|---:|---|---|
   | ① 소프트웨어 최적화 (baud 7.5 M, 프레임 확대, ACK 즉시화) | **0.8~0.9 MB/s** (현재의 약 2배) | 0원, 펌웨어만 | 양쪽 보드 재플래시 필요 |
   | ② 압축 / 델타 전송 (PC에서 처리) | 텍스트·로그·소스 **실효 2~4배**, 미디어 1배 | 0원, 호스트 앱만 | 펌웨어 무변경 |
   | ③ USB를 High-Speed로 교체 (외장 ULPI PHY 보드 또는 전용 브리지) | **10~40 MB/s** | 신규 PCB | 링크도 함께 올려야 함 (Pico 2만으로는 HS 불가 — 4장) |
3. **"링크만 빠른" 대안(baud 상향, 병렬 절연, LVDS)은 현재 보드에서는 무의미합니다.**
   USB FS에서 막히기 때문에 1 MB/s 이상은 나오지 않습니다. 링크를 올리는 투자는
   ③과 같이 해야만 값을 합니다.

> **적용 완료 (2026-11-29)**: ①(대안 A)을 실제 펌웨어에 반영하고 빌드했습니다.
> `SERIAL_BAUDRATE 7.5 M`, `TUNNEL_DATA_LEN 96`, 버퍼 8 KB, `TUNNEL_ACK_EVERY 8`.
> 상세는 [2장](#2-대안-a--펌웨어만으로-약-2배-0원-오늘-가능), 변경 이력은 커밋 참고.

---

## 1. 지금 왜 300~550 KB/s 인가 — 병목 분해

코드에 박힌 값으로 계산하면 실측치가 그대로 설명됩니다.

| 단계 | 계산 | 결과 |
|---|---|---:|
| UART 회선 속도 | 6 Mbps ÷ 8 | 750 KB/s |
| 프레임 효율 | `TUNNEL_DATA_LEN=32` → 36 B 프레임 중 페이로드 30 B | 83.3% → 625 KB/s |
| CTRL 프레임 | 1 ms 마다 12 B (`TUNNEL_CTRL_PERIOD_US`) | −1.6% → 615 KB/s |
| **창/ACK 지연** | 창 = `TUNNEL_WINDOW 64` × 30 B = 1,920 B → 2.56 ms어치. ACK는 `tunnel_task`(1 kHz)에서만 나감 → 매 창마다 최대 1 ms 정지 | 84% → **≈520 KB/s** |
| 재전송·KVM 경합·USB 지터 | RTO 12 ms 오발동, 키보드/마우스 우선 | −10~40% → **300~550 KB/s** |

즉 **① 프레임 오버헤드 17%, ② ACK 주기에 묶인 창 정지 ~16%** 가 가장 큰 두 덩어리이고,
둘 다 펌웨어 설정만으로 회수 가능합니다.

관련 코드 위치:

| 항목 | 위치 | 현재 값 |
|---|---|---|
| UART 속도 | `src/include/serial.h:24` | `SERIAL_BAUDRATE 6000000` |
| 프레임 페이로드 | `src/include/packet.h` | `TUNNEL_DATA_LEN 32` |
| 창 / 큐 상한 | `src/include/tunnel.h` | `TUNNEL_WINDOW 64`, `TUNNEL_MAX_QUEUED 64` |
| 버퍼 | `src/include/tunnel.h` | TX/RX 2048 B |
| ACK 주기 | `src/include/tunnel.h` | `TUNNEL_CTRL_PERIOD_US 1000` |
| ACK 발생 지점 | `src/tunnel.c` `tunnel_task()` 3) | 1 kHz 태스크 |
| DMA 링버퍼 | `src/include/dma.h` | TX 64 B, RX 1024 B |

> 참고: 호스트 앱은 이미 충분히 넓습니다 (`3rd/Web/transfer.html`: `CHUNK_SIZE 4096`,
> `WINDOW 16` = 64 KB in flight, `ACK_EVERY 4`). **병목은 앱이 아니라 펌웨어 쪽**입니다.

---

## 2. 대안 A — 펌웨어만으로 약 2배 (0원, 오늘 가능)

### 2.1 적용한 변경 (커밋 반영)

| # | 변경 | 위치 | 효과 |
|---|---|---|---|
| A1 | `SERIAL_BAUDRATE` 6 M → **7.5 M** (clk_peri 120 MHz ÷ 16 = PL011 한계) | `serial.h` | +25% |
| A2 | `TUNNEL_DATA_LEN` 32 → **96** (프레임 100 B, 페이로드 94 B) | `packet.h` | 프레임 효율 83→94% |
| A3 | 터널 TX/RX 링 2048 → **8192**, DMA RX 링 1024 → **2048**, DMA TX 64 → **128** | `tunnel.h`, `dma.h`, `setup.c`, `utils.c` | 창·지터 여유 |
| A4 | 크레딧 상한 `rx_free()/payload` (64프레임=6 KB) + `TUNNEL_MAX_QUEUED 64` | `tunnel.c` `tunnel_send_ctrl()` | in-flight 1.9 KB → **6 KB** |
| A5 | **ACK을 core 1 수신 경로에서 즉시 전송** (`TUNNEL_ACK_EVERY 8`), 1 ms 타이머 ACK은 안전망 | `tunnel.c` `handle_tunnel_data()` | 창 정지 16% → ~2% |
| A6 | `UART_QUEUE_LENGTH` 256 → **128** (`uart_packet_t`가 커졌으므로) | `packet.h` | 힙 -12.6 KB |

> A3의 DMA RX 링 비트 수는 `DMA_RX_RING_BITS` 로 뽑아 `channel_config_set_ring()` 과
> `NEXT_RING_IDX()` / `get_ptr_delta()` 가 같은 값을 쓰도록 했습니다(기존에는 10비트/0x3FF 하드코딩).

### 2.2 RAM 예산 (빌드 실측)

| 항목 | 이전 | 이후 |
|---|---:|---:|
| 정적 RAM (`.data`+`.bss`+heap 마커) | 189,044 B (72.1%) | **207,604 B (79.2%)** |
| 남은 공간(=힙) | 73,100 B | **54,540 B** |
| 그중 큐 할당(`calloc`) | ~17 KB | **~20 KB** (uart 128×98 = 12.6 KB + mouse 4.1 KB + hid 2.2 KB + kbd 1.0 KB) |
| 실질 여유 | ~56 KB | **~34 KB** |

`uart_tx_queue` 는 정적 배열이 아니라 `queue_init()` 의 `calloc` 이므로, 링커가 아니라
**힙**을 먹습니다. `TUNNEL_DATA_LEN` 을 128로 올리면 큐가 33 KB가 되어 여유가 ~25 KB로
줄고, 효율 이득은 94→95.5%(이론 +14 KB/s)뿐이라 **96을 선택**했습니다.
그 이상은 터널 전용 큐 분리가 필요하고, 그 시점부터는 4장(HS)이 맞습니다.

### 2.3 기대치

| 구성 | 이론 goodput | 예상 실측 |
|---|---:|---:|
| 이전 (6 M / 32 B / 1 ms ACK) | 520 KB/s | 300~550 KB/s |
| A1+A2 만 | 700~760 KB/s | 600~700 KB/s |
| **A1~A6 적용(현재 빌드)** | **~880 KB/s** | **700~850 KB/s** (USB FS 벽 근접) |

> A5까지 하면 UART 측 이론치가 USB FS 이론치(1.19 MB/s)에 근접하므로,
> **그 다음 병목은 브라우저/Web Serial**이 됩니다. `transfer.html` 로그의
> `전송 완료: … (bytes, rate)` 로 확인하고, 필요하면 CLI(`3rd/Go`)로 교차 측정하세요.

### 2.4 주의

- A2는 **와이어 포맷 변경**입니다. 양쪽 보드를 **같은 빌드로 동시에** 올려야 하며,
  구/신 펌웨어가 섞이면 터널이 깨집니다(버전 필드 없음). `packet.h`에 컴파일 타임
  상수로 남겨 두고 릴리스 노트에 명시하는 것을 권합니다.
- A5는 core1에서 `queue_try_add(&state->uart_tx_queue, ...)` 를 호출합니다.
  이 큐는 이미 core0/core1 양쪽에서 쓰이고 있으므로(기존 `handle_*` 경로와 동일)
  추가 락은 필요 없습니다. 다만 **큐가 가득 찼을 때 ACK을 잃지 않도록**
  `tunnel_send_ctrl()` 이 성공 여부를 돌려주고, 성공했을 때만 `ack_pending` 을
  지우도록 구현했습니다(실패하면 다음 프레임에서 재시도).

---

## 3. 대안 B — 압축 / 델타 (0원, 펌웨어 무변경)

회선이 750 KB/s로 고정이라면, **보내는 바이트 수를 줄이는 것**이 가장 싼 배속입니다.
CPU는 PC가 하므로 RP2040 부담은 0입니다.

- **B1 압축**: `transfer.html` 에서 청크를 `CompressionStream('deflate-raw')` 로 압축,
  `CHUNK` 프레임 `flags` 비트 하나를 "압축됨"으로 사용. 압축률이 5% 미만이면
  (zip/jpg/png/mp4/이미 압축된 것) 자동으로 원본 전송으로 폴백.
  텍스트·로그·소스·CSV·JSON은 **2~4배** 이득. `CHUNK_ACK`/이어받기 경계는
  "압축 전 오프셋" 기준으로 유지하면 `.part` 이어받기 로직은 그대로 동작합니다.
- **B2 델타**: 같은 폴더를 반복 전송하는 워크플로(빌드 산출물, 로그 수집)라면
  `FILE_META` 에 "이미 있는 파일" 정보를 실어 보내고, 수신측이 4 KB 블록 해시를
  돌려주면 송신측이 **바뀐 블록만** CHUNK 으로 보냅니다(rsync 축소판).
  파일이 거의 같을 때 실효 10배 이상. 프로토콜 확장이 필요해 B1보다 작업량이 큽니다.
- 압축은 **미디어 파일에는 이득이 0**이므로, 사용자가 "압축 우선" 토글로 제어하는 편이 좋습니다.

---

## 4. 대안 C — Pico 2(RP2350) 드롭인 (USB FS 벽에 붙이기, PCB 무변경)

> ❗ **정정(중요)**: 이전 판에서 "Pico 2 = USB HS 480 Mbps(내장 PHY), 3~6 MB/s"라고 적었는데
> **틀린 내용입니다.** RP2350도 내장 USB PHY는 **Full-Speed 전용**이고 ULPI 포트도 노출되지
> 않습니다(Raspberry Pi 하드웨어 설계 가이드: "RP2350 is limited to full speed data rate
> (12 Mbps)"). HS(480 Mbps)는 400 mV 차동 + 60 MHz DDR이라 PIO로 대체할 수도 없어,
> **외장 ULPI PHY(TUSB1210 / USB3300 등)를 붙인 새 PCB**가 필요합니다. 즉 HS는 하드웨어
> 문제이지 펌웨어 설정 문제가 아닙니다.

그래도 Pico 2는 Pico 1과 **핀 호환**이라 기존 PCB에 그대로 꽂히고, **보드 간 링크와
여유 RAM**을 싸게 늘려 줍니다. 다만 PC↔보드는 FS에 그대로 묶입니다.

| 항목 | 현재(RP2040) | Pico 2(RP2350) 교체 후 |
|---|---|---|
| PC ↔ 보드 | USB FS 12 Mbps | **FS 그대로** → 이론 1.19 MB/s / 실효 0.85~1.0 MB/s |
| 보드 ↔ 보드 | PL011 7.5 Mbps (≈0.88 MB/s) | **PL011 9.375 Mbaud**(clk_peri 150 MHz) 또는 **PIO NRZ 25~50 Mbps** |
| 절연 | ADuM1201BR 10 Mbps / ISO7721 100 Mbps | PIO 링크를 쓰면 **ISO7721 필수** (ADuM1201BR은 10 Mbps에서 막힘) |
| RAM | 264 KB (현재 79% 사용) | 520 KB → 프레임 256 B·압축 버퍼 여유 |
| 결론 | 0.7~0.85 MB/s (오늘 커밋 기준) | **0.9~1.0 MB/s** — FS 벽에 딱 붙는 수준(+15~30%) |

작업량과 리스크:

- PIO 링크는 기존 `write_raw_packet()` / `packet_receiver_task()` 를 그대로 두고
  하위 전송만 교체하면 됩니다(`tunnel.c` 의 ARQ 상태 머신은 재사용 가능).
- **PCB 리스크**: v1.0/v1.1 보드는 FS 기준(27 Ω 직렬저항, ~107 Ω 차동 트레이스)이라
  HS 아이패턴이 보장되지 않습니다(어차피 Pico 2 단독으로는 HS가 안 되므로 무관).
- 절연 아이솔레이터가 ADuM1201BR이면 PIO 링크 사용 시 **ISO7721DR로 교체**(핀 호환, README 참고)가 전제입니다.
- **판단**: 보드 2개 + 펌웨어 1~2주를 들여 +15~30%라면 우선순위가 낮습니다.
  같은 돈이면 5장(ULPI PHY를 넣은 새 보드)으로 가는 편이 낫습니다.

## 5. 대안 D — 전용 HS 브리지 (10~40 MB/s)

[`3rd/Web/HS_BRIDGE.md`](3rd/Web/HS_BRIDGE.md) 의 설계. KVM 보드는 그대로 두고
파일 트래픽만 별도 브리지 2대 + 절연 링크로 우회합니다. **HS를 원할 때의 정공법**입니다.

HS를 얻는 방법은 두 가지뿐이고 둘 다 새 하드웨어입니다:

1. **내장 HS PHY를 가진 MCU**(외장 칩 불필요) — STM32F723/F730, CH32V307, ESP32-P4,
   i.MX RT1062 등. **외장 ULPI PHY를 붙이는 방식**(STM32H7 + USB3300/TUSB1210)도 있지만
   부품·클럭·라우팅이 늘어나므로 내장형이 낫습니다. RP2350은 ULPI 포트를 노출하지 않고,
   ESP32-S2/S3도 **FS(12 Mbps) 전용**이라 둘 다 해당 없습니다.
2. **USB HS FIFO 브리지 칩**(FT232H 단일채널 ≈8 MB/s, FT2232H 듀얼 ≈25 MB/s, FT600/FT601은
   SuperSpeed) + CPLD — MCU 펌웨어 없이 병렬 FIFO로 붙입니다. 같은 FTDI라도 FT232R/FT2232D는
   FS(12 Mbps)라 해당 없습니다.

부수 비용: 절연(ADN4651 등 디지털 아이솔레이터 + 절연 DC/DC), 신규 PCB, 그리고
브라우저 + JS + 디스크가 **10~20 MB/s 천장**이라는 점(JS CRC32, `CHUNK_SIZE` 상향 필요).
호스트 앱은 이미 `Transport` 추상화 + `UsbTransport`(WebUSB vendor bulk)가 있어 재사용됩니다.

---

## 6. 검토 후 제외한 대안 (왜 안 되는지)

| 대안 | 왜 제외 |
|---|---|
| USB 저장소(MSC) 에뮬레이션 / USB 스틱 릴레이 | 전제에서 제외. 게다가 데이터는 **여전히 같은 UART 홉**을 지나므로 속도 이득이 없습니다. |
| 유선 LAN / Wi-Fi / ESP32 모듈(UART 연결) | 전제에서 제외. ESP32-C3를 UART 3 Mbps로 붙여도 **200~400 KB/s** 로 지금보다 느립니다. |
| BLE / ESP-NOW | 실효 100~300 KB/s. 역효과. |
| USB gadget ↔ gadget 직접 연결 | RP2040은 USB 컨트롤러가 **1개**입니다. 네이티브는 PC와의 device로 이미 사용 중이고, `Pico-PIO-USB` 는 **호스트 전용**이라 device 포트를 하나 더 만들 수 없습니다. |
| 병렬(8-bit) 링크 | 절연 채널이 필요합니다. ADuM1201/ISO7721은 **2채널(1/1)** 이고 이미 TX/RX로 다 씁니다. 채널을 늘리려면 아이솔레이터 추가 = PCB 개조. |
| 절연 제거 후 직결 | 속도 이득 0(PL011 한계 7.5 Mbps 그대로) + 감전/그라운드 루프 위험. |
| 오디오 잭/IR/광 링크 | 대역폭이 더 낮음. |
| Pico 플래시에 임시 저장 후 나중에 전송 | store-and-forward일 뿐, 전송 시간은 동일. |

---

## 7. 권장 로드맵

| 단계 | 내용 | 기대 속도 | 비용 | 기간 |
|---|---|---:|---|---|
| 1 | ~~A1+A2 (baud 7.5 M, 프레임 96)~~ — **적용/빌드 완료** | 600~700 KB/s | 0원 | ✅ |
| 2 | ~~A3~A6 (버퍼·창·즉시 ACK)~~ — **적용/빌드 완료** | 700~850 KB/s | 0원 | ✅ |
| 3 | **B1 압축** (+필요 시 B2 델타) | 텍스트 실효 1.5~3 MB/s 상당 | 0원 | 1일 |
| 4 | **C Pico 2 드롭인 + PIO 링크** (FS 벽에 붙이기, ISO7721 확인) | 0.9~1.0 MB/s | 보드 2개 | 1~2주 |
| 5 | **D 새 PCB: MCU + 외장 ULPI PHY(TUSB1210/USB3300) + 절연 링크** | 10~40 MB/s | 신규 PCB | 수 주 |

> 1~3단계만으로 **체감 2~6배**(콘텐츠에 따라)를 하드웨어 0원으로 얻습니다.
> 4단계는 **USB FS 벽을 넘지 못합니다**(RP2350 내장 PHY도 FS 전용). FS 벽을 넘으려면
> 외장 ULPI PHY가 달린 5단계가 사실상 유일한 길이고, 그래서 5단계는 "속도 최우선일 때만"이
> 아니라 "HS를 원할 때의 정공법"입니다.

## 8. 실측 계획 (변경 전/후 비교)

1. 고정 파일 256 MB(비압축 랜덤) + 256 MB(텍스트/소스) 두 개를 준비.
2. `transfer.html` 로그의 `전송 완료: … (bytes, rate)` 를 3회 평균. CLI(`3rd/Go`)로도 교차 측정.
3. 판정 기준
   - rate ≈ 520 KB/s 고정 → 펌웨어(창/ACK) 병목 → 1~2단계
   - rate < 400 KB/s & 전송 중 입력 지연 → UART 큐 경합(`TUNNEL_MAX_QUEUED`)
   - rate 가 파일 종류에 따라 크게 다름 → 호스트/JS 병목 → 앱 쪽 튜닝
   - 텍스트만 빠름 → 이미 압축 효과 → 3단계
4. 전이중 확인: 양쪽에서 동시에 전송해도 각 방향 속도가 유지되는지(=`TUNNEL_*` 큐가
   방향별로 독립인지) 확인.

## 9. 참고 수치

| 항목 | 값 |
|---|---|
| PL011 최대 baud | `clk_peri / 16` = 7.5 Mbaud (clk_peri 120 MHz), RP2350은 9.375 Mbaud |
| USB FS bulk 이론 최대 | 19 transaction × 64 B / 1 ms = **1.19 MB/s** (실효 0.85~1.0) |
| USB HS bulk 이론 최대 | 13 transaction × 512 B / 125 µs ≈ **53 MB/s** (실효 20~35) |
| ISO7721 | 100 Mbps (2채널 1/1) |
| ADuM1201BR | 10 Mbps (2채널 1/1) |
| 프레임 효율 | `(TUNNEL_DATA_LEN-2) / (TUNNEL_DATA_LEN+4)` |
| HS 시 현실 병목 | 브라우저/WebUSB/JS CRC32/디스크 → **10~20 MB/s 천장** (칩 성능이 아님) |
| 현재 RAM 여유 | 73,100 B / 262,144 B (27.9%) |
