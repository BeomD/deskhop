#!/usr/bin/env bash
# dh-dual.sh — OTG 포트가 2개인 보드 **1대**로 양쪽 PC를 붙인다
#
#   PC A ══USB══ [ OTG#1 ]  [ 보드 1대 ]  [ OTG#2 ] ══USB══ PC B
#                  └──── ffs-bridge 인스턴스 2개가 127.0.0.1 TCP 로 잇는다 ────┘
#
# 왜 이더넷이 없어도 되나:
#   ffs-bridge 는 이미 "한쪽 USB ↔ TCP" 브리지다. 두 인스턴스를 같은 보드에서
#   돌리고 TCP 를 loopback 으로 묶으면, 이더넷/NIC/2번째 보드 없이 같은 코드가
#   그대로 동작한다. loopback 사본 비용은 30 MB/s 에서 CPU 1~2% 수준이다.
#
# 사용:
#   sudo ./dh-dual.sh --setup-only          # gadget 2개만 만들고 명령만 출력
#   sudo ./dh-dual.sh                       # 만들고 두 데몬 실행 (Ctrl-C 로 종료)
#   sudo ./dh-dual.sh --udc-a 4100000.usb --udc-b 4200000.usb
#   sudo ./dh-dual.sh --cleanup
#
# 어느 UDC 가 어느 물리 포트인지 모를 때:
#   sudo ./dh-dual.sh --setup-only 후, 데몬 하나만 켜고 어느 PC 가 인식하는지 본다.
#   반대라면 --udc-a/--udc-b 를 맞바꾼다.

set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
FFS_BRIDGE=${FFS_BRIDGE:-$HERE/ffs-bridge}
PORT_A=5555

GDIR_A=dhbridge
GDIR_B=dhbridge2
FN_A=dh
FN_B=dh2
FFS_A=/dev/ffs-dh
FFS_B=/dev/ffs-dh2
UDC_A=""
UDC_B=""
SETUP_ONLY=0
CLEANUP=0

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
	case "$1" in
		--udc-a)      UDC_A=$2; shift 2 ;;
		--udc-b)      UDC_B=$2; shift 2 ;;
		--setup-only) SETUP_ONLY=1; shift ;;
		--cleanup)    CLEANUP=1; shift ;;
		-h|--help)    usage; exit 0 ;;
		*) echo "알 수 없는 인자: $1 (--help)" >&2; exit 2 ;;
	esac
done

[ "$(id -u)" = 0 ] || { echo "root 로 실행하세요" >&2; exit 1; }

# ------------------------------------------------------------------ 정리 모드
if [ "$CLEANUP" = 1 ]; then
	pkill -f 'ffs-bridge .*--role' 2>/dev/null || true
	"$HERE/dh-setup.sh" --uninstall --name "$GDIR_A" --fn "$FN_A" --ffs "$FFS_A" || true
	"$HERE/dh-setup.sh" --uninstall --name "$GDIR_B" --fn "$FN_B" --ffs "$FFS_B" || true
	exit 0
fi

# --------------------------------------------------------------- UDC 2개 확인
mapfile -t UDCS < <(ls /sys/class/udc 2>/dev/null || true)
if [ "${#UDCS[@]}" -lt 2 ]; then
	cat >&2 <<-EOF
	UDC 가 ${#UDCS[@]}개입니다: [${UDCS[*]:-없음}]

	1대 구성은 **device(peripheral) 모드를 지원하는 USB 컨트롤러가 2개**여야 성립합니다.
	확인:
	  ls /sys/class/udc
	  dmesg | grep -iE 'dwc3|dwc2|musb|drd|role'

	- 0개: 이 보드는 gadget 자체가 불가 (2대 구성도 불가)
	- 1개: 2대 구성(보드 2대 + 1GbE)으로 가야 합니다 → SBC_ROUTE.md §2-B
	- 2개: 이 스크립트를 그대로 쓰면 됩니다

	한 포트가 host 로 고정돼 있으면 DT overlay 로 dr_mode/usb_port_type 을
	otg 또는 peripheral 로 바꿔야 합니다 (Radxa A7Z 는 Rsetup → Overlays).
	EOF
	exit 1
fi

UDC_A=${UDC_A:-${UDCS[0]}}
UDC_B=${UDC_B:-${UDCS[1]}}
if [ "$UDC_A" = "$UDC_B" ]; then
	echo "UDC_A 와 UDC_B 가 같습니다 ($UDC_A). --udc-a/--udc-b 로 지정하세요." >&2
	exit 1
fi

echo "UDC 후보: ${UDCS[*]}"
echo "  A(PC A 쪽) = $UDC_A     B(PC B 쪽) = $UDC_B"
echo "  ※ 물리 포트와의 대응은 보드마다 다릅니다. 반대면 두 값을 맞바꿔 다시 실행하세요."
echo

# ------------------------------------------------------------------ 1) gadget
"$HERE/dh-setup.sh" --name "$GDIR_A" --fn "$FN_A" --ffs "$FFS_A" --role a
echo
"$HERE/dh-setup.sh" --name "$GDIR_B" --fn "$FN_B" --ffs "$FFS_B" --role b
echo

CMD_A=("$FFS_BRIDGE" --role a --listen "$PORT_A"
       --gadget "/sys/kernel/config/usb_gadget/$GDIR_A"
       --ffs "$FFS_A" --ffs-name "$FN_A" --udc "$UDC_A")
CMD_B=("$FFS_BRIDGE" --role b --peer "127.0.0.1:$PORT_A"
       --gadget "/sys/kernel/config/usb_gadget/$GDIR_B"
       --ffs "$FFS_B" --ffs-name "$FN_B" --udc "$UDC_B")

echo "실행할 명령:"
printf '  %q' "${CMD_A[@]}"; echo
printf '  %q' "${CMD_B[@]}"; echo

if [ "$SETUP_ONLY" = 1 ]; then
	exit 0
fi

[ -x "$FFS_BRIDGE" ] || { echo "$FFS_BRIDGE 가 없습니다. 'make' 먼저." >&2; exit 1; }

# --------------------------------------------------------------- 2) 두 데몬
# A 를 먼저 띄워 listen 소켓을 만들고, B 가 127.0.0.1 로 붙는다.
"${CMD_A[@]}" & PID_A=$!
sleep 1
"${CMD_B[@]}" & PID_B=$!

cleanup() {
	trap - INT TERM EXIT
	kill "$PID_A" "$PID_B" 2>/dev/null || true
	wait "$PID_A" "$PID_B" 2>/dev/null || true
}
trap cleanup INT TERM EXIT

echo
echo "가동 중 (A=$PID_A, B=$PID_B). Ctrl-C 로 종료."
echo "각 PC 에서 transfer.html 을 열어 0x1209:0xd001 을 선택하세요."
wait "$PID_A" "$PID_B" || true
