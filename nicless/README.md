# NIC 없이 30 MB/s — 준비물과 절차

> 상위 문서: [`../SBC_ROUTE.md`](../SBC_ROUTE.md) §2-B
> 목표: **PC 에 NIC·COM·드라이브 문자를 만들지 않고** 1 GB 를 35~40초에 옮긴다.

```text
 PC A ══USB(HS 480M, vendor bulk)══ [보드 A] ══1GbE 직결(TCP)══ [보드 B] ══USB(HS, vendor bulk)══ PC B
        PC 가 보는 것: vendor class(0xFF) 장치 하나. 네트워크 어댑터도, 시리얼 포트도, 드라이브도 없음
```

| | 값 | 근거 |
|---|---:|---|
| 노출 클래스 | vendor bulk (`0xFF`) + MS OS descriptor | CDC ACM 은 `usbser.sys` 때문에 1~3 MB/s |
| 링크 | USB 2.0 HS 480 Mbps | **이 계획의 천장** (아래 §8) |
| 목표 실효 | **25~35 MB/s** | 1 GB ≈ 30~40초 |
| PC 쪽 소프트웨어 | `3rd/Web/transfer.html` (1줄 수정) | §7 |
| 보드 쪽 소프트웨어 | `ffs-bridge` (이 디렉터리, C 714줄 · 의존성 없음) | FunctionFS |

**이 구성이 못 하는 것**: `rsync`/`scp`/`sftp`(IP 가 없음). 전송은 기존 웹앱(`transfer.html`)이나
`UsbTransport` 를 쓰는 Go 앱으로만 한다. 250 MB/s 가 필요하면 이 문서가 아니라 `SBC_ROUTE.md` C안이다.

---

## 1. 준비물

| # | 품목 | 수량 | 단가 | 합계 | 비고 |
|---|---|---:|---:|---:|---|
| 1 | **Orange Pi Zero 3 1GB** (H618 · 1GbE · USB-C OTG) | 2 | $19 | $38 | 1순위. 2GB/4GB 아니어도 됨 |
| 2 | microSD 16 GB (A1) | 2 | $6 | $12 | 8 GB 면 충분 |
| 3 | USB-A → USB-C **데이터** 케이블 0.5 m | 2 | $4 | $8 | **충전 전용 케이블 금지** |
| 4 | 5V 2A 급전 (USB 어댑터 + 케이블) | 2 | $6 | $12 | 보드 5V 핀 또는 전원 분배 |
| 5 | Cat6 UTP 0.3 m | 1 | $2 | $2 | 크로스 케이블 불필요(MDI-X) |
| 6 | (선택) 방열판 / 케이스 | 2 | $3 | $6 | 30 MB/s 면 발열 미미 |
| | **합계** | | | **$72~78** | |

이미 있는 것: PC 의 **빈 USB-A 포트 2개**, microSD 리더, PC 2대.

**대안 보드** (선택 기준: *gadget 포트* + *유선 1GbE* 둘 다)

| 보드 | gadget | 1GbE | 판정 |
|---|---|---|---|
| Orange Pi Zero 3 / Radxa Zero 3E | USB-C OTG (USB2) | ✅ | **가능** (권장) |
| Banana Pi M4 Zero | USB-C OTG | ✅ | 가능(정보 적음) |
| Raspberry Pi Zero 2 W | ✅ (검증 많음) | ❌ | **탈락** — 보드 사이 링크가 없음 |
| Raspberry Pi 4 / 5 | ❌ (xHCI 만) | ✅ | **탈락** — `ls /sys/class/udc` 가 비어 있음 |

> 전원: 보드는 **자체 5V**로 급전하고 USB-C 는 데이터만 태우는 구성이 안전하다.
> PC 의 VBUS 와 보드 5V 레일이 만나기 때문(§9-3). 급전을 USB-C 하나로 합쳐도 동작은 하지만
> 500 mA 예산을 넘겨 브라운아웃이 나면 원인 찾기가 어려워진다.

---

## 2. 구매 전 10분 확인 (돈을 아끼는 순서)

**보드를 1대만 먼저 사서 T1 까지 끝내고, 그다음 두 번째를 산다.** T1 이 안 나오면 두 대를 사도 무의미하다.

```bash
ls /sys/class/udc                 # 비어 있으면 이 계획은 성립하지 않는다 (즉시 반품)
cat /sys/class/udc/*/state        # "not attached" 로 보이면 정상
dmesg | grep -iE 'dwc2|musb|drd|udc'   # UDC 드라이버가 잡혔는지
```

---

## 2b. 보드 1대 구성 — OTG 포트가 2개면

§1 의 보드 2대를 **1대로** 줄일 수 있다. 이더넷 케이블도, 두 번째 OS 도 필요 없다.
단, **공짜가 아니다.**

```text
 PC A ══USB3.1 Type-C(device)══ [ A7Z 1대 ] ══USB2.0 Type-C(device)══ PC B
           └─ ffs-bridge 인스턴스 2개가 127.0.0.1 TCP 로 서로 잇는다 ─┘
```

| | 보드 2대 (§1~§8) | **보드 1대 (여기)** |
|---|---|---|
| 성립 조건 | 보드마다 UDC ≥ 1 | **UDC ≥ 2** (`ls /sys/class/udc`) |
| 부품 | $72~78 | **$30 전후** (보드 1 + 케이블 2 + SD) |
| 속도 | 25~35 MB/s | **25~30 MB/s** — USB2 포트가 병목 |
| 절연 | **있음**(이더넷 트랜스포머) | **없음** (두 PC GND 가 보드에서 만남) |
| 위험 | 낮음 | 전원·접지 확인 필요 |

### 왜 코드가 그대로인가

`ffs-bridge` 는 이미 "한쪽 USB ↔ TCP" 브리지다. 인스턴스 2개를 같은 보드에서 돌리고 TCP 를
loopback 으로 묶으면 끝이다. loopback 사본 비용은 30 MB/s 에서 CPU 1~2% 다.

```bash
sudo ./dh-dual.sh --setup-only    # UDC 2개 확인 → gadget 2개 생성 → 실행 명령만 출력
sudo ./dh-dual.sh                 # 두 데몬 실행 (Ctrl-C 종료)
sudo ./dh-dual.sh --cleanup       # 정리
```

인스턴스만 분리한다:

| | A (PC A 쪽) | B (PC B 쪽) |
|---|---|---|
| gadget | `usb_gadget/dhbridge` | `usb_gadget/dhbridge2` |
| 함수 | `functions/ffs.dh` | `functions/ffs.dh2` |
| 마운트 | `/dev/ffs-dh` | `/dev/ffs-dh2` |
| UDC | `--udc-a` | `--udc-b` |

> **functionfs 의 mount source 는 configfs 함수 이름 `ffs.<name>` 의 `<name>` 과 같아야 한다.**
> 두 인스턴스가 같은 이름을 쓰면 두 번째 마운트가 첫 인스턴스를 잡아 깨진다.
> 그래서 `--ffs-name dh` / `--ffs-name dh2` 로 구분한다.

### A7Z 사실 확인 (Radxa 문서 기준)

| 포트 | 기본 역할 | device 로 쓰려면 |
|---|---|---|
| USB 2.0 Type-C (전원·FEL 겸용) | **device 기본** | 그대로 |
| USB 3.1 Type-C (DP Alt) | host 기본 | `rsetup` → Overlays 로 OTG 활성 |

- **SuperSpeed 는 이득이 없다.** 반대쪽이 USB2 라 `min(SS, HS) = HS` 다. 총합은 여전히 HS.
- **절연을 잃는다.** 보드 2대가 이더넷 트랜스포머로 공짜로 얻던 1.5 kV 가 사라진다.
  두 PC 가 같은 말티탭이면 실무상 무해하지만, 다른 회로·배터리 노트북이면 접지 루프와
  VBUS 역류가 생긴다(§1 전원 주의, §9-3). 되살리려면 HS 쪽에 USB 절연(ISOUSB211 등 $20~30)
  + 자체 PSU 가 필요한데, 그러면 2대 구성과 값이 비슷해진다.
- **전원**: 브리지 부하에서 A733 급은 2~4 W. PC USB2 포트(500 mA)로는 아슬아슬하므로
  **PC B 를 USB3 포트(900 mA)에** 꽂는다. 부족하면 자체 PSU(`dh-setup.sh --power self`).

> 판단 기준: **보드가 이미 있고 두 포트가 다 device 로 뜨는 걸 확인했다** → 1대 구성.
> 보드를 아직 안 샀고 절연이 중요하다 → 2대 구성(§1). 값은 비슷하고 위험이 적다.

### USB3.1(SuperSpeed)로 붙이면 빨라지나? — 그 구간만 빨라진다

| 구간 | 가능한 최고 |
|---|---:|
| PC A ↔ A7Z (SS 5 Gbps) | 300~400 MB/s |
| A7Z 내부 (memcpy + TCP loopback) | 수 GB/s (병목 아님) |
| **A7Z ↔ PC B (USB2 HS)** | **25~30 MB/s** |
| **끝에서 끝** | **25~30 MB/s** |

이유는 단순하다. 두 구간이 직렬이고 전송률은 `min()` 이다. 반대쪽이 USB2 인 한
SS 포트는 **속도를 주지 않는다** (포트 **개수**를 주기 때문에 1대 구성이 성립할 뿐).

또한 **현재 데몬은 SS 를 광고하지 않는다.** descriptor 플래그가
`FUNCTIONFS_HAS_FS_DESC | FUNCTIONFS_HAS_HS_DESC` 뿐이므로, SS 포트에 꽂아도
**480M 으로 붙는다.** SS 로 올리려면 다음이 필요하다:

| 항목 | 내용 |
|---|---|
| device descriptor | `bcdUSB = 0x0300` |
| SS descriptor 블롭 | `FUNCTIONFS_HAS_SS_DESC` + config/interface/endpoint(bulk 1024 B) + **endpoint companion**(`bMaxBurst≥1`) |
| BOS | 합성 계층이 붙여줌(유저스페이스 작업 불필요) |
| 포트/DT | `dr_mode=peripheral`, `maximum-speed=super-speed` |
| PC 쪽 | USB3 포트 + `lsusb -t` 에서 `5000M` 확인 |

설령 SS 로 붙여도 **그다음 병목은 앱**이다: WebUSB `transferIn` 1회 크기,
JS CRC32, File System Access 쓰기 → 브라우저로 300 MB/s 는 사실상 불가능하다(10~20 MB/s대).

> 정리: **양쪽 다 SS device 포트**인 구성(보드 2대 + SS 절연)이 아니면 SS 는 의미가 없다.
> 그 구성은 이미 커스텀 브리지 영역이고, 같은 돈이면 2.5GbE(250 MB/s, 0줄)가 낫다.

---

## 3. 설치 (보드 1대에서)

```bash
# (1) OS: Armbian minimal / Debian bookworm CLI (데스크톱 이미지 불필요)
sudo apt update && sudo apt install -y build-essential git

# (2) 코드 + 빌드
git clone https://github.com/BeomD/deskhop.git && cd deskhop/nicless
make
./ffs-bridge --dump-descs | tail -1
#   length=159  [hdr 24 | fs 50 | hs 50 | os 35]  OK     ← 하드웨어 없이 검증된다

# (3) gadget 준비 (configfs + 보드 사이 정적 IP)
sudo ./dh-setup.sh --role a --iface end0 --local 10.77.0.1/30 --net
```

### T1 — 루프백으로 USB 경로만 측정 (두 번째 보드 불필요)

```bash
sudo ./ffs-bridge --loopback --gadget /sys/kernel/config/usb_gadget/dhbridge
```

보드를 PC A 에 USB 로 연결하고, PC 에서 `bulkbench.html` 을 연다(로컬 파일로 열어도 된다).
`64 KB × 6` 을 고르고 **3초 측정** → `판정:` 줄이 **28 MB/s 이상**이면 성공.

```
[ffs-bridge] UDC=musb-hdrc.4.auto ffs=/dev/ffs-dh role=a
[ffs-bridge] descriptor 기록 완료 (159 bytes, os_desc=on)
[ffs-bridge] UDC 바인딩: musb-hdrc.4.auto
[ffs-bridge] host 가 열거를 마쳤습니다 (ENABLE)
[ffs-bridge] 엔드포인트 발견: ep1in-bulk  addr=0x81 maxp=512
[ffs-bridge] 엔드포인트 발견: ep2out-bulk addr=0x01 maxp=512
[ffs-bridge] usb in  18.42 MB/s  out  19.07 MB/s
```

여기서 28 MB/s 가 안 나오면 **여기서 멈추고** §9 의 1·4·5번을 본다.

### T1 통과 후 — 두 번째 보드

```bash
sudo install -m755 ffs-bridge dh-setup.sh /usr/local/bin/
sudo install -m644 ffs-bridge.service /etc/systemd/system/
sudo install -Dm644 README.md /usr/local/share/doc/nicless/README.md
sudo systemctl daemon-reload

# 보드마다 역할 지정
sudo tee /etc/default/ffs-bridge >/dev/null <<'EOF'
ROLE=a                 # b 보드는 b
IFACE=end0             # ip -br a 로 확인 (예: end0, eth0)
LOCAL=10.77.0.1/30     # b 보드는 10.77.0.2/30
PEER=10.77.0.2         # b 보드는 10.77.0.1
EOF
sudo systemctl enable --now ffs-bridge
```

---

## 4. 수용 테스트

| 단계 | 무엇을 | 통과 기준 | 실패하면 |
|---|---|---|---|
| **T0** | Linux PC 에서 `lsusb -t` | `480M`, 드라이버 없음(WinUSB/`-`) | 케이블·포트·OTG 설정 (§9-1,2) |
| **T1** | `--loopback` + `bulkbench.html` 64 KB×6 | **≥ 28 MB/s** | 워커/청크 ↑, PC 포트 직결 (§9-4) |
| **T2** | `ping -M do -s 8000 10.77.0.2` | 통과 (jumbo 9000) | MTU 양쪽 일치 (§9-6) |
| **T3** | `transfer.html` 로 256 MB | **≥ 25 MB/s** | `WEBUSB_RX_SIZE` 적용 여부 (§7) |
| **T4** | 1 GB 전송 + sha256 | 일치, **≤ 45초** | 전원·발열 (§9-5,12) |

T0 의 `lsusb -t` 에서 `Driver=` 가 비어 있거나 `usbfs`/`winusb` 면 정상이다.
`usb-storage` 나 `cdc_acm` 이 잡히면 descriptor 가 잘못된 것이다(`--dump-descs` 로 확인).

---

## 5. Windows 에서 드라이버 없이 붙이기

`ffs-bridge` 는 ep0 단계에서 **MS OS 1.0 확장 compat ID ("WINUSB")** 를 보낸다.
Windows 10 1803+ 는 이것만 보고 `winusb.sys` 를 자동 바인딩한다 → **Zadig 불필요, 관리자 권한 불필요.**

확인:
1. 장치 관리자에 **범용 직렬 버스 장치 → USB 장치**로 보이고 `!` 표시가 없으면 성공.
2. `chrome://device-log` 에서 `1209:d001` 이 `open` 되는지 확인.

안 되면 두 가지 중 하나다.

```
[ffs-bridge] MS OS descriptor 를 커널이 거부했습니다 — 빼고 재시도 (Windows 에서는 Zadig 로 WinUSB 1회 설치 필요)
```

- 이 로그가 보이면 커널이 ffs OS descriptor 배치를 거부한 것이다 → **Zadig** 로
  `Options → List All Devices → 1209/d001 → WinUSB` 1회 설치(관리자). 이후 영구.
- Windows 10 1803 미만이면 애초에 자동 바인딩이 없다 → 같은 방법.

Linux PC 라면 udev 규칙만 넣으면 된다.

```bash
sudo cp 99-deskhop-webusb.rules /etc/udev/rules.d/
sudo udevadm control --reload && sudo udevadm trigger
```
없으면 `requestDevice` 는 되는데 `claimInterface()` 에서 `Access denied` 가 난다.

---

## 6. 무엇이 오가는가 (프로토콜)

`ffs-bridge` 는 **DH 프레임을 해석하지 않는다.** bulk IN/OUT 바이트를 그대로 TCP 로 넘기고
반대편에서 그대로 다시 bulk 로 밀어넣는 **투명 파이프**다.

```text
PC A 앱 ──DH프레임──▶ bulk OUT ──▶ [보드A] ──TCP──▶ [보드B] ──▶ bulk IN ──▶ PC B 앱
                      (ep 0x01)                (ep 0x81)
```

- 그래서 **재전송/ARQ 가 필요 없다.** TCP 가 하고, USB 가 한다.
- 기존 DeskHop MCU 펌웨어의 go-back-N 은 이 경로에서 **한 줄도 쓰이지 않는다.**
- 흐름 제어는 자연스럽다: TCP 가 막히면 OUT read 를 멈추고 → 보드가 NAK → PC 의 `transferOut` 이 대기.

---

## 7. PC 앱: 1줄

`3rd/Web/transfer.html:432`

```diff
-const WEBUSB_RX_SIZE = 4096;
+const WEBUSB_RX_SIZE = 65536;
```

**이유**: `readLoop` 는 `await transferIn()` 을 순차로 돈다. 4 KB 씩이면 처리량이
`4096 ÷ 왕복지연` 으로 묶인다. 왕복 300 µs 면 **13 MB/s 가 상한**이고, USB 를 아무리 잘 만들어도 넘을 수 없다.
64 KB 로 늘리면 같은 왕복으로 200 MB/s 상당이 되어 병목이 사라진다.

`bulkbench.html` 의 **왕복 지연 측정** 버튼이 이 숫자를 직접 보여준다
(`왕복 320 µs → 4 KB 순차 상한 ≈ 12.8 MB/s`).

추가로 (선택, 양쪽 앱 버전이 같아야 함):

```diff
-const CHUNK_SIZE = 4096;
+const CHUNK_SIZE = 16384;
```

`WINDOW = 16` 이므로 미확인 바이트가 64 KB → 256 KB 로 늘어난다. 대신 `.part` 이어받기의
CRC 정렬 단위가 바뀌므로 **기존에 이어받던 파일은 처음부터 다시** 받게 된다.

---

## 8. 왜 35 MB/s 가 천장인가

```text
480 Mbps  = 60 MB/s  이론
  × 0.85   = 51 MB/s  bulk 전송 효율(핸드셰이크·토큰)
  × 0.75   = 38 MB/s  ffs 왕복 + 보드 relay 복사 + TCP
  × 0.9    = 34 MB/s  앱 창(64 KB / RTT)
```

**이 천장은 보드를 바꿔도 그대로다.** H618 의 device 포트는 USB 2.0 이라 480 Mbps 가 한계이고,
SuperSpeed gadget(5~10 Gbps)을 지원하는 SBC 는 가격이 3~5배가 된다. 그 돈이면 `SBC_ROUTE.md`
C안(2.5GbE 동글 2개, $40~60, 0줄, 250 MB/s)이 압도적으로 낫다.
즉 **이 문서는 "NIC 를 정말 못 쓸 때"의 답이지, 속도를 위한 답이 아니다.**

---

## 9. 함정 체크리스트

1. **충전 전용 USB 케이블** — 가장 흔하다. 데이터선이 없는 케이블이면 열거조차 안 된다.
2. **`ls /sys/class/udc` 가 비어 있음** — 커널/DT 문제. `dmesg | grep -i drd` 로 role switch 확인.
3. **VBUS 역류** — 보드를 자체 5V 로 먹이면 PC 의 VBUS 와 만난다. 브라운아웃/재열거가 반복되면
   VBUS 를 끊은 데이터 전용 케이블을 쓴다.
4. **PC 포트는 USB3 여도 HS(480)로 붙는다** — 정상이다. USB3 포트를 쓴다고 빨라지지 않는다.
5. **허브 경유 금지**(특히 버스파워 허브) — 500 mA 예산과 대역폭 공유 때문.
6. **jumbo MTU 는 양쪽 동일해야** 한다. 한쪽만 9000 이면 큰 패킷이 드롭돼 처리량이 반토막 난다.
7. **Windows 에서 `!` 표시** → §5 의 Zadig. 로그에 OS descriptor 거부 메시지가 먼저 나온다.
8. **절전** — PC 가 절전에 들어가면 bulk IN 이 stall 한다. 재개 후 앱 재연결이 필요할 수 있다.
9. **`systemctl restart ffs-bridge` 금지(전송 중)** — 데몬 재시작 = UDC 재바인딩 = USB 재열거.
   진행 중인 전송은 실패한다. 앱이 재연결하지 못하면 케이블을 뽑았다 꽂는 것과 같다.
10. **OS descriptor 는 자동 폴백** — 커널이 거부하면 `--no-os-desc` 로 다시 뜬다(치명적이지 않음).
11. **부팅 순서** — 보드가 부팅을 끝낸 뒤 케이블을 꽂는다. 반대로 하면 열거 실패 후 재시도가 없다.
12. **데이터는 SD 카드를 지나지 않는다** — 메모리→USB 이므로 SD 속도는 무관하다.
13. **1대 구성에서 `--ffs-name` 중복** — 두 번째 mount 가 첫 인스턴스를 잡아 엉뚱한 gadget 에 붙는다.
    `dh-dual.sh` 는 `dh`/`dh2` 로 자동 분리한다.
14. **1대 구성에서 UDC 순서는 물리 포트와 무관** — A/B 가 바뀌면 `--udc-a`/`--udc-b` 를 맞바꾼다.
    USB3.1 포트를 device 로 바꿨는데 `ls /sys/class/udc` 에 새 항목이 안 늘면 DT overlay 미적용이다.

---

## 10. 시간 · 비용

| 단계 | 시간 |
|---|---|
| 부품 주문 → 도착 | 3~7일 |
| OS 이미지 + 빌드 | 1시간 |
| **T1 (보드 1대, 여기서 판정)** | 30분 |
| 두 번째 보드 + T2~T4 | 1시간 |
| **합계(도착 후)** | **반나절** |

| | NIC 없음 (이 문서) | NIC 허용 (C안) |
|---|---:|---:|
| 부품 | $72~78 | $40~60 |
| 작업 | 데몬 714줄 + 보드 2대 셋업 | **0줄** |
| 속도 | 25~35 MB/s | **200~280 MB/s** |
| PC 에 생기는 것 | **없음** (vendor 장치 하나) | NIC 2개 |

**정책/보안 때문에 NIC 가 정말 안 될 때만 이 문서를 쓴다.** "장치관리자에 뭔가 뜨는 게 싫다"
정도라면 C안이 정답이다 — 8배 빠르고, 공짜이고, 오늘 바로 된다.

---

## 11. 파일

| 파일 | 역할 |
|---|---|
| `ffs-bridge.c` | FunctionFS 데몬(714줄). descriptor · ep0 · URB 큐 · TCP relay · 루프백 |
| `dh-setup.sh` | configfs gadget + 보드 사이 정적 IP (재실행 안전). `--name/--fn/--ffs/--power` 로 인스턴스 분리 |
| `dh-dual.sh` | **보드 1대(OTG 2개)** 로 양쪽을 한번에 — gadget 2개 + 데몬 2개 |
| `ffs-bridge.service` | systemd 유닛 (`/etc/default/ffs-bridge` 로 역할 지정) |
| `99-deskhop-webusb.rules` | Linux PC udev (WebUSB 접근) |
| `bulkbench.html` | **T1 측정기** — USB 경로만, 앱 없이 |
| `README.md` | 이 문서 |

```bash
make                 # ffs-bridge 빌드
./ffs-bridge --help  # 전체 옵션
./ffs-bridge --dump-descs   # descriptor 블롭 hexdump (하드웨어 불필요)
```
