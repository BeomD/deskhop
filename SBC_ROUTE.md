# 기성 SBC 구매로 파일전송 가속 — "저장소 인식 없이"

> PCB를 새로 뜨지 않고(`3rd/Web/HS_BRIDGE.md` 3.1안 대신) **기성 SBC를 사서**
> 다른 망의 PC 2대 사이에서 파일을 빠르게 옮기는 방법.
> **MSC(USB 저장소)로 인식시키지 않는 것**이 전제입니다. 즉 드라이브 문자 없음,
> 탐색기 복사 없음 → **CDC ACM(COM) 또는 RNDIS/ECM(NIC)** 중 하나로 노출합니다.

## 0. 먼저 알아야 할 구조적 사실

- PC의 USB 포트는 **호스트 전용**입니다. 그래서 PC에 붙는 쪽은 SBC가 **디바이스(gadget)** 여야 합니다.
- SBC 한 대는 보통 **gadget 포트를 1개**만 가집니다. → **SBC 한 대로는 양쪽 PC를 USB로 동시에 붙일 수 없습니다.**
- 따라서 "SBC 한 대"로 하려면 **반대쪽은 이더넷**이어야 합니다. 양쪽 다 USB(IP 없음)로 하려면 **두 대**가 필요합니다.
- 참고: 일반 미니PC/노트북의 USB-A 포트는 **device 모드가 안 됩니다**(gadget 불가). Pi·Orange Pi·Radxa 급이 필요합니다.

## 1. 세 가지 길 — 비용/속도/제약

| 안 | 필요한 것 | 대략 비용 | 실효 속도 | 1 GB | PC가 보는 것 | PC↔PC IP 경로 |
|---|---|---|---:|---:|---|---|
| **A. SBC 1대** | 1GbE + USB OTG 보드 (Orange Pi Zero 3, Radxa Zero 3W 등) | **$25~35** | **15~25 MB/s** | ~50초 | PC A: NIC(RNDIS) / PC B: NIC | 있음(USB·이더넷) |
| **B. SBC 2대** | 위 보드 ×2 + microSD ×2 + PSU ×2 + UTP 1 | **$60~90** | **25~35 MB/s** | ~35초 | 양쪽 다 **vendor bulk 장치**(NIC·COM·드라이브 없음) | **없음** (§2-B) |
| **B'. SBC 1대** | OTG 2개 보드 1대 (A7Z) + 케이블 2 | **$25~35** | **25~30 MB/s** | ~40초 | 양쪽 다 vendor bulk 장치 | 없음, **절연도 없음** (§2-C) |
| **C. SBC 0대** | USB-2.5GbE 동글 ×2 + 직결 케이블 | **$40~60** | **200~280 MB/s** | **~4초** | 양쪽 다 NIC | 있음 |
| (현재) | DeskHop 보드 2대 + UART | — | 0.67 MB/s | 25분 | COM 포트 | 없음 |

- **C가 압도적**입니다. SBC를 살 이유가 "속도"뿐이라면 C가 정답입니다. 다만 **양쪽 PC에 NIC가
  하나씩 늘어나고 IP 경로가 생깁니다**(관리 PC면 정책/권한 문제).
- **B는 PC 입장에서 IP가 아예 없습니다.** 시리얼 바이트 파이프뿐 → 현재 구조의 격리 성질을 유지.
- **A는 가장 적은 장비**로 30~40배를 얻는 타협안.

> 격리 관점: 이더넷 트랜스포머 자체가 갈바닉 절연(1.5 kV급)을 제공하므로 **전기적**으로는
> A·B·C 모두 기존 UART+절연과 동등 이상입니다. 문제는 **논리적 경로**(IP)이냐 아니냐입니다.

## 2. A안 — SBC 1대 (가장 적은 부품, 표준 도구 사용)

```text
 PC A ──USB(HS 480M, RNDIS: NIC)── [SBC] ──1GbE 직결(정적 IP)── PC B
```

SBC에서 USB gadget을 **RNDIS(NIC)** 로 만들면 PC A가 네트워크 인터페이스를 하나 얻습니다.
그러면 **앱을 만들 필요가 없습니다** — `scp`/`rsync`/`sftp`/`smb` 를 그대로 씁니다.

```bash
# --- SBC (Debian 계열), root ---
apt install -y socat rsync
modprobe libcomposite

cd /sys/kernel/config/usb_gadget
mkdir -p g1 && cd g1
echo 0x1d6b > idVendor; echo 0x0104 > idProduct
mkdir -p strings/0x409
echo "dhsbc0001"      > strings/0x409/serialnumber
echo "DeskHop"        > strings/0x409/manufacturer
echo "HS File Bridge" > strings/0x409/product
mkdir -p configs/c.1/strings/0x409
echo "RNDIS" > configs/c.1/strings/0x409/configuration
mkdir -p functions/rndis.usb0
ln -s functions/rndis.usb0 configs/c.1/
ls /sys/class/udc > UDC          # 여기서 오류 없으면 PC A에 NIC 등장

# USB 쪽 고정 IP
ip addr add 192.168.77.1/24 dev usb0
# 이더넷 쪽(PC B) 고정 IP — 스위치/DHCP 없이 직결
ip addr add 192.168.78.1/24 dev end0     # 보드마다 이름 다름(eth0/enP...)
```

- PC A: `192.168.77.2/24`, 게이트웨이 없음
- PC B: `192.168.78.2/24`, 게이트웨이 없음
- 전송: `rsync -a --info=progress2 /data/ 192.168.78.2:/data/` (PC B → SBC 경유 → PC A) 또는
  SBC에 붙여 `scp`. PC A↔SBC는 20 MB/s, SBC↔PC B는 110 MB/s → **끝에서 끝 15~25 MB/s**.
- **포워딩 금지**(다른 망으로 새지 않게): `sysctl -w net.ipv4.ip_forward=0` + `nft add table inet dh; nft add chain inet dh fwd '{type filter hook forward priority 0; policy drop;}'`

> Windows PC A는 RNDIS를 기본 드라이버로 잡습니다(드라이버 설치 불필요, 보통 관리자 권한 불필요).
> ECM/NCM을 쓰려면 Windows 10 1903+ 필요 — 확실한 건 **RNDIS**.

## 2-B. "NIC 없이" — 먼저 두 가지 해석을 갈라야 합니다

| 해석 | 가능? | 결론 |
|---|---|---|
| (a) **PC에 NIC가 안 생기게** (장치관리자에 네트워크 어댑터 추가 없음) | **가능** | 보드 2대 + **vendor bulk(WebUSB)** → **25~35 MB/s** |
| (b) **이더넷을 아예 안 쓰고** (케이블·PHY·IP 전부 배제) | **사실상 불가** | 보드 사이 링크가 사라짐 → UART/SPI로 회귀 = 0.67~10 MB/s |

> (b)가 막히는 이유: 보드 A가 host, 보드 B가 device면 되지만 **보드 B의 gadget 포트는 이미 PC B가 점유**합니다.
> 즉 보드 사이에 USB를 놓으려면 **각 보드에 gadget 포트가 2개** 필요 → §3.4에서 본 대로 기성품이 없습니다.
> 반면 **1GbE 직결은 PC에 NIC를 만들지 않습니다**(스위치도 DHCP도 필요 없음). 이 구분이 핵심입니다.

### (a) PC에 NIC 없이 = 보드 2대 + **vendor bulk**

```text
 PC A ──USB(HS, vendor bulk / WebUSB)── [SBC A] ──1GbE 직결(보드끼리만 IP)── [SBC B] ──USB(HS, vendor bulk)── PC B
                                          PC 입장에서는 "정체불명 USB 장치" 하나. NIC도 COM도 드라이브도 없음
```

노출 클래스를 바꾸는 것만으로 속도가 갈립니다. **같은 480 Mbps인데 10배 차이**가 납니다.

| 노출 클래스 | NIC | 드라이버 | 실효(HS) | 1 GB | 병목 원인 |
|---|---|---|---:|---:|---|
| `mass_storage` | 없음 | 기본 | — | — | (요청과 다름) |
| `acm` (CDC ACM) | 없음 | 기본(`usbser.sys`) | **1~3 MB/s (Win)** · 8~15 (Linux) | 6~17분 | **시리얼 드라이버** (4 KB 버퍼 + latency 타이머). USB는 놀고 있음 |
| **vendor bulk + WebUSB** | **없음** | 없음(Win10 1803+ WinUSB 자동) | **25~35 MB/s** | **30~40초** | 없음(URB 큐 깊이만) |
| RNDIS/ECM | **있음** | 기본 | 15~25 MB/s | 50초 | TCP 스택 |

**요점:** NIC를 빼는 것 자체는 손해가 아닙니다. **CDC ACM을 고르는 것이 손해**입니다.
`usbser.sys`는 4 KB 단위 WDM 드라이버라 HS 링크를 1/10도 못 씁니다. 같은 "NIC 없음"을 만족하면서
**vendor bulk(WebUSB)** 를 쓰면 HS의 60~70%가 나옵니다.

### SBC 쪽 구현 — **구현 완료**

| | |
|---|---|
| 준비물(BOM)·배선·수용 테스트 | [`nicless/README.md`](nicless/README.md) |
| 보드 데몬 | [`nicless/ffs-bridge.c`](nicless/ffs-bridge.c) (714줄, libc+pthread만) |
| gadget/IP 셋업 | [`nicless/dh-setup.sh`](nicless/dh-setup.sh) |
| T1 측정기(앱 불필요) | [`nicless/bulkbench.html`](nicless/bulkbench.html) |

- FunctionFS 기반, **커널 패치 불필요**. descriptor(FS+HS+MS OS) · ep0 이벤트 · URB 큐 · TCP relay.
- **속도를 결정하는 유일한 손잡이는 URB 큐 깊이**입니다. 1개 = 8 MB/s, **4~8개 큐잉 = 25~35 MB/s**.
  `--in-workers/--out-workers` 가 그 값이고, 엔드포인트는 이름이 아니라 ioctl로 방향을 확인해 잡습니다.
- **루프백 모드(`--loopback`)로 보드 1대에서 30 MB/s 를 먼저 검증**한 뒤 두 번째 보드를 사십시오.
- PC 쪽은 `transfer.html` 의 `UsbTransport`(WebUSB vendor bulk) 재사용 — 단
  `WEBUSB_RX_SIZE` 를 4096 → **65536** 으로 올려야 합니다(4KB 순차는 왕복 지연에 묶여 13 MB/s 상한).
- Windows: MS OS descriptor("WINUSB")로 자동 바인딩. 커널이 이를 거부하면 데몬이 자동으로 빼고 재시도하며,
  그 경우에만 **Zadig 1회** 필요(관리자).

### 대가

| | NIC 허용 (C안) | **NIC 없음 (2대 + WebUSB)** |
|---|---:|---:|
| 부품 | 동글 2개 ($40~60) | 보드 2대 ($50~90) |
| 작업 | **0줄** | 데몬 ~200줄 + 보드 2대 셋업 |
| 속도 | **200~280 MB/s** | 25~35 MB/s |

**NIC를 포기하는 값 = 속도의 약 1/8.** 보안/정책 때문에 NIC가 정말 안 된다면 위 구성이 최선이고,
"장치관리자에 뭐가 뜨는 게 싫다" 정도라면 C안이 여전히 정답입니다.

## 2-C. 보드 **1대**로 (OTG 포트가 2개인 보드)

Radxa Cubie A7Z 처럼 OTG(device) 포트가 2개인 보드는 **1대만으로 양쪽 PC**를 붙일 수 있습니다.

```text
PC A ══USB3.1 Type-C(device)══ [ A7Z 1대 ] ══USB2.0 Type-C(device)══ PC B
            └─ ffs-bridge 인스턴스 2개가 127.0.0.1 TCP 로 서로 잇는다 ─┘
```

### 결론: 가능성 높음. 단 "공짜"가 아닙니다

| | 2대 (2-B) | **1대 (2-C)** |
|---|---|---|
| 부품 | 보드 2 + 케이블 3 | **보드 1 + 케이블 2** |
| 이더넷 | 필요(직결) | **불필요** |
| 속도 | 25~35 MB/s | **25~30 MB/s** (USB2 포트가 병목) |
| 절연 | **있음** (이더넷 트랜스포머) | **없음** (두 PC GND가 보드에서 만남) |
| 소프트웨어 | ffs-bridge ×2 | **같은 바이너리 ×2** (`--ffs-name` 만 다르게) |

1. **성립 조건은 한 줄입니다.** `ls /sys/class/udc` 가 **2개**여야 합니다.
   A7Z는 두 Type-C 가 모두 OTG로 문서화되어 있고, **USB2.0 Type-C 는 기본이 device** 입니다(FEL/전원 겸용).
   USB 3.1 Type-C 는 **기본이 host** 라 Rsetup → Overlays 로 OTG를 켜야 합니다.
2. **SS(SuperSpeed)** 포트가 있어도 총합은 HS입니다. 반대쪽이 USB2라 min(SS, HS) = HS → **속도 이득 0**.
3. **절연을 잃습니다.** 2대 구성이 이더넷 트랜스포머로 공짜로 얻던 1.5 kV 절연이 사라집니다.
   두 PC가 같은 말티탭이면 실무상 문제 없지만, 다른 회로/노트북 배터리면 GND가 만나 접지 루프 + VBUS 역류 위험이 있습니다.
4. **전원도 확인 항목입니다.** 브리지 부하에서 A733은 2~4 W → PC USB2 포트(500 mA)로는 아슬아슬합니다.
   **PC B 쪽을 USB3 포트(900 mA)에 꽂으면** 대개 됩니다. 부족하면 자체 PSU + VBUS 경로 실측.

> 구현은 `nicless/` 에 있습니다 — 배선·BOM·A7Z 판정 절차·함정까지 `nicless/README.md` 참고.
> 검증: `sudo ./dh-dual.sh --setup-only` (UDC 2개 확인 → gadget 2개 생성 → 실행 명령 출력).

## 3. B안 — SBC 2대 (IP 없이, 기존 앱 그대로)

```text
 PC A ──USB(CDC ACM: COM)── [SBC A] ──1GbE 직결── [SBC B] ──USB(CDC ACM: COM)── PC B
```

> ⚠️ **속도가 목적이면 이 절을 쓰지 마세요.** CDC ACM은 Windows에서 `usbser.sys` 때문에
> **1~3 MB/s로 떨어집니다**(§2-B 표). 이 절은 "데몬을 한 줄도 안 짜고 확인만 하고 싶다"는
> 타협안입니다. 실제로 갈 때는 **§2-B의 vendor bulk**가 정답입니다.

양쪽 모두 **COM 포트**로 보이므로 `transfer.html` / Go 앱이 **수정 없이** 그대로 동작합니다.
SBC는 `DH` 프레임을 해석할 필요조차 없습니다 — **TCP가 재전송을 대신**하므로 기존 펌웨어의
go-back-N ARQ도 필요 없습니다. 즉 **펌웨어 0줄**.

```bash
# 각 SBC에서 (gadget: ACM)
#   functions/acm.usb0 을 사용 → PC에 COMx / /dev/ttyACM0
socat /dev/ttyGS0,raw,echo=0,nonblock TCP:192.168.78.2:5000     # SBC A
socat TCP-LISTEN:5000,reuseaddr,fork /dev/ttyGS0,raw,echo=0,nonblock   # SBC B
```

- 장점: **PC에 IP 인터페이스가 생기지 않음**. 격리 성질 유지.
- 단점: 보드 2대 + microSD 2장 + 전원 2개. 부팅 시간·SD 수명·현장 배선 부담.
- 속도 상한은 gadget HS(20~30 MB/s). 1GbE(110 MB/s)는 남습니다.

### B안을 두 대로 하는 대신 한 대로? — 불가
`3.4`의 후보 중 **USB device 컨트롤러가 2개인 기성 SBC**는 사실상 없습니다
(RK3399 계열 일부 보드가 dwc3 2개를 노출하지만, 둘 다 OTG 배선·전원이 보장되지 않고
커널 gadget 다중 인스턴스 설정도 직접 해야 합니다). **한 대로 하려면 §2의 이더넷 혼합**이 정답입니다.

## 4. C안 — SBC 없이 (속도가 목적이면 사실상 최선)

```text
 PC A ──USB3(2.5GbE 동글)──직결 UTP(카테고리6)──USB3(2.5GbE 동글)── PC B
      192.168.99.1/30                        192.168.99.2/30
```

- 부품: 2.5GbE USB 동글(RTL8156B 계열) ×2, Cat6 1본. 스위치·DHCP 불필요(`/30` 고정 IP).
- 실효 **200~280 MB/s**(양쪽 SSD 기준), 1 GB = **약 4초**. 현재 대비 **300~400배**.
- 조건: 양쪽 PC에 USB 3.x 여유 포트 + NIC 추가 권한(회사 관리 PC면 정책 확인).
- 이더넷 트랜스포머로 전기적 절연은 확보되지만, **IP 경로가 생기는 것**은 A안과 동일합니다.

### 동글 대신 PCB로 — RJ45/마그네틱을 없앨 수 있나

**1G에서는 정말 "그냥 됩니다". 2.5G에서는 규격이 없습니다.**

| | 백플레인 규격 | 마그네틱 | 클럭 |
|---|---|---|---|
| 1G | **1000BASE-KX** (802.3ap) 존재 — 4층 FR4 **1 m 까지** | 불필요(100 nF AC 커플링 4개) | 각자 크리스탈 OK(탄성 버퍼) |
| 2.5G | **없음**. 2500BASE-X(SGMII 계열, 3.125 Gbaud) 또는 10GBASE-KR 부품으로 우회 | 같음 | 같음 |

문제는 규격이 아니라 **MAC의 위치**입니다. 2.5GbE를 만들려면 MAC+PHY가 필요한데:

| 경로 | MAC | 결과 |
|---|---|---|
| A7Z (RTL8211F, 1G MAC) | 2.5G **없음** | PHY를 USB3에 붙여야 함 = **RTL8156B 동글 자작** |
| Orange Pi 5 Plus / ROCK 5B (2.5G 내장) | 있음 | RJ45만 빼고 백플레인 가능 |

즉 A7Z 라우트에서 PCB를 만들면 **완성품이 동글이 됩니다.**

#### 마그네틱을 빼면 남는 함정

1. **PHY 모드 강제** — 보드 기본값은 2.5GBASE-T(마그네틱 전제). `-X` 모드로 strap/레지스터를 바꿔야 AC 커플링만으로 동작.
2. **바이어스** — T 모드의 전류형 드라이버는 마그네틱 중앙탭이 바이어스를 공급. `-X` 모드에서 내부 바이어스가 없으면 인덕터/저항 네트워크로 재현.
3. **레이아웃** — 4층, 100 Ω 차동, 기준면 연속, via stub 최소. 커넥터를 없앤다고 쉬워지지 않음(2.5G는 1G의 2.5배).
4. **절연 0 · 핫플러그 불가** — 트랜스포머를 빼는 순간 두 PC GND가 만나고, 전원 인가 상태 분리는 PHY 손상 위험.

#### 그래서 실제 선택지

| 방법 | 부품비 | 개발 | 실효 | 절연 |
|---|---:|---|---:|---|
| USB 2.5G 동글 ×2 | $40~60 | 0 | 200~280 MB/s | O |
| **PCIe 2.5G 카드 ×2** | **$30~40** | 0 | **280~300 MB/s** | O |
| M.2 2280 2.5G 모듈 ×2 | $40~50 | 0 | 280~300 MB/s | O |
| 자작 PCB 백플레인(2.5G) | $25~40 | **2~6주** | 250 MB/s | **X** |
| 자작 PCB 백플레인(1G, KX) | $15~30 | 1~3주 | 110 MB/s | **X** |

> 아끼는 것은 **RJ45+마그네틱 $3** 뿐이고, 잃는 것은 절연·핫플러그·개발 기간입니다.
> 동글값을 아끼고 싶으면 **PCB가 아니라 PCIe 카드**로 가세요(더 싸고 더 빠릅니다).
> 단, 노트북은 PCIe 슬롯이 없으니 동글 1 + 카드 1 조합이 현실적입니다.

## 5. "저장소 인식 없이"의 정확한 의미

- MSC(mass storage)로 노출하지 않으면 **드라이브 문자/탐색기 복사가 사라지고, 그 대신 앱(또는 scp)이 전송**합니다.
- 노출 클래스별 정리:

| gadget 클래스 | PC가 보는 것 | 드라이버 | 앱 수정 | 속도 |
|---|---|---|---|---|
| `mass_storage` | 드라이브 문자 | 기본 | 불필요 | (요청과 다름) |
| **`ffs` + vendor bulk** | **정체불명 장치** | 없음(WinUSB 자동) | **거의 없음**(`UsbTransport`) | **25~35 MB/s** ⬅ 권장 |
| `acm` (CDC ACM) | COM 포트 | `usbser.sys` 기본 | 없음(기존 Web Serial/Go) | **1~3 MB/s** (Win 드라이버 병목) |
| `rndis` / `ecm` | NIC | 기본 | 불필요(rsync/scp) | 15~25 MB/s |
| `f_uvc`/`f_hid` | 카메라/HID | 기본 | 필요 | — |

## 6. 함정 체크리스트

- **VBUS 백피드**: gadget 포트에 5V를 밀어넣지 마세요. SBC는 자기 PSU로, 데이터선만 연결.
- **전원**: SBC + USB 동글이 같은 허브에 물리면 전압강하로 링크가 끊깁니다(5V 2A 이상 권장).
- **커널/UDC**: `ls /sys/class/udc` 가 비어 있으면 OTG가 host 모드로 고정된 보드입니다
  (일부 보드는 ID핀/DTS 수정 필요). **구매 전 확인 항목 1순위.**
- **속도 실측 우선**: `HS 이론 480 Mbps` ≠ 실효. 보드 dhcp/커널에 따라 15 MB/s까지 떨어집니다.
  결정 전에 `dd`+`rsync`로 256 MB 한 번 재보세요(부품 반품 가능 기간 내).
- **B안은 SD카드가 8~12개월 뒤 죽습니다.** 가능하면 USB 부팅 또는 overlayfs(ro) 사용.
- **PC B가 Wi-Fi만 있는 노트북**이면 A/C안은 유선 경로가 하나 더 생기는 셈입니다(라우팅 정책 확인).
