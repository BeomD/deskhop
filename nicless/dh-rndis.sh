#!/usr/bin/env bash
# dh-rndis.sh — OTG 포트 2개 보드 1대로 양쪽 PC에 "USB 이더넷 어댑터"를 하나씩 만들어 준다
#
#   PC A ══USB══ [ OTG#1 ]  [ 보드 1대 ]  [ OTG#2 ] ══USB══ PC B
#                    usb0 ───── br0 (L2 브리지) ───── usb1
#
# 왜 이게 "드라이버 설치 차단"을 통과하나:
#   RNDIS 는 Windows 2000 부터 OS 에 들어 있는 클래스(usb8023.sys + rndis.sys)다.
#   장치를 꽂으면 INF 패키지를 "설치"하는 게 아니라 이미 있는 드라이버가 클래스로
#   매칭되어 바인딩된다. → 설치 이벤트 0, 관리자 0, 재부팅 0, 서명 0.
#   (벤더 bulk + MS OS descriptor 를 쓰는 dh-setup.sh/ffs-bridge 쪽도 같은 원리다.
#    차이는 "PC 가 NIC 로 보느냐" 뿐 — 이쪽은 SMB·탐색기를 그대로 쓸 수 있다.)
#
# 사용:
#   sudo ./dh-rndis.sh                  # gadget 2개 + br0 생성 (대화형 아님, 바로 완료)
#   sudo ./dh-rndis.sh --setup-only     # 만들고 상태/명령만 출력
#   sudo ./dh-rndis.sh --udc-a 4100000.usb --udc-b 4200000.usb
#   sudo ./dh-rndis.sh --osdesc         # Windows 에서 "!" 가 뜰 때만
#   sudo ./dh-rndis.sh --no-bridge      # 브리지 없이 usb0/usb1 만 (라우팅으로 쓸 때)
#   sudo ./dh-rndis.sh --cleanup
#
# 확인:
#   ls /sys/class/udc                     # 2개여야 성립
#   ip -br addr show br0 usb0 usb1
#   Windows: ipconfig → 169.254.x.x 자동 부여

set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

PREFIX=dhnic
BR=br0
UDC_A=""
UDC_B=""
SETUP_ONLY=0
CLEANUP=0
DO_BRIDGE=1
WANT_OSDESC=0
POWER=bus

# MAC 은 양쪽이 겹치지 않게 4개를 따로 준다.
MAC_DEV_A=02:11:22:33:44:01
MAC_HOST_A=02:11:22:33:44:02
MAC_DEV_B=02:11:22:33:44:03
MAC_HOST_B=02:11:22:33:44:04

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
	case "$1" in
		--udc-a)      UDC_A=$2; shift 2 ;;
		--udc-b)      UDC_B=$2; shift 2 ;;
		--setup-only) SETUP_ONLY=1; shift ;;
		--cleanup)    CLEANUP=1; shift ;;
		--no-bridge)  DO_BRIDGE=0; shift ;;
		--osdesc)     WANT_OSDESC=1; shift ;;
		--power)      POWER=$2; shift 2 ;;
		-h|--help)    usage; exit 0 ;;
		*) echo "알 수 없는 인자: $1 (--help)" >&2; exit 2 ;;
	esac
done

[ "$(id -u)" = 0 ] || { echo "root 로 실행하세요" >&2; exit 1; }

GDIR_A=${PREFIX}a
GDIR_B=${PREFIX}b
FN_A=usb0
FN_B=usb1

gdir() { echo "/sys/kernel/config/usb_gadget/$1"; }

# ------------------------------------------------------------------ 정리 모드
if [ "$CLEANUP" = 1 ]; then
	for D in "$GDIR_A" "$GDIR_B"; do
		G=$(gdir "$D")
		[ -d "$G" ] || continue
		IF=$(cat "$G/functions/rndis.$([ "$D" = "$GDIR_A" ] && echo $FN_A || echo $FN_B)/ifname" 2>/dev/null || true)
		echo "" > "$G/UDC" 2>/dev/null || true
		if [ "$DO_BRIDGE" = 1 ] && [ -n "$IF" ]; then
			ip link set "$IF" nomaster 2>/dev/null || true
		fi
		rm -f "$G/configs/c.1/rndis.$([ "$D" = "$GDIR_A" ] && echo $FN_A || echo $FN_B)" 2>/dev/null || true
		rmdir "$G/configs/c.1/strings/0x409" 2>/dev/null || true
		rmdir "$G/configs/c.1" 2>/dev/null || true
		rmdir "$G/functions/rndis.$([ "$D" = "$GDIR_A" ] && echo $FN_A || echo $FN_B)" 2>/dev/null || true
		rmdir "$G/strings/0x409" 2>/dev/null || true
		rmdir "$G" 2>/dev/null || true
	done
	ip link del "$BR" 2>/dev/null || true
	echo "정리 완료."
	exit 0
fi

# ------------------------------------------------------------------ 사전 확인
modprobe libcomposite 2>/dev/null || true
if ! modprobe usb_f_rndis 2>/dev/null; then
	[ -d /sys/module/usb_f_rndis ] || [ -d /sys/kernel/config/usb_gadget ] || true
fi
[ -d /sys/kernel/config/usb_gadget ] || {
	echo "configfs gadget 이 없습니다: CONFIG_USB_CONFIGFS / libcomposite 확인" >&2
	exit 1
}

mapfile -t UDCS < <(ls /sys/class/udc 2>/dev/null || true)
if [ "${#UDCS[@]}" -lt 2 ]; then
	cat >&2 <<-EOF
	UDC 가 ${#UDCS[@]}개입니다: [${UDCS[*]:-없음}]

	1대 구성은 device(peripheral) 모드 USB 컨트롤러가 2개여야 성립합니다.
	  ls /sys/class/udc
	  dmesg | grep -iE 'dwc3|dwc2|musb|drd|role'
	0개 → gadget 불가 / 1개 → 보드 2대 구성으로 / 2개 → 그대로 진행
	EOF
	exit 1
fi

UDC_A=${UDC_A:-${UDCS[0]}}
UDC_B=${UDC_B:-${UDCS[1]}}
[ "$UDC_A" != "$UDC_B" ] || { echo "UDC_A 와 UDC_B 가 같습니다: $UDC_A" >&2; exit 1; }

echo "UDC 후보: ${UDCS[*]}"
echo "  A(PC A) = $UDC_A    B(PC B) = $UDC_B"
echo "  ※ 물리 포트 대응은 보드마다 다릅니다. 반대면 --udc-a/--udc-b 를 맞바꾸세요."
echo

# ------------------------------------------------------------------ gadget 생성
# $1 = 디렉터리명, $2 = 함수 인스턴스명, $3 = 보드측 MAC, $4 = 호스트측 MAC,
# $5 = UDC, $6 = 표시 이름
mk_gadget() {
	local DIR=$1 FN=$2 MACDEV=$3 MACHOST=$4 UDC=$5 LABEL=$6
	local G
	G=$(gdir "$DIR")

	[ -d "$G" ] || mkdir -p "$G"

	echo 0x1d6b > "$G/idVendor"      # Linux Foundation
	echo 0x0104 > "$G/idProduct"     # Multifunction Composite Gadget
	echo 0x0100 > "$G/bcdDevice"
	echo 0x0200 > "$G/bcdUSB"

	mkdir -p "$G/strings/0x409"
	echo "dh-rndis-$FN"          > "$G/strings/0x409/serialnumber"
	echo "DeskHop"               > "$G/strings/0x409/manufacturer"
	echo "DeskHop USB Ethernet $LABEL" > "$G/strings/0x409/product"

	mkdir -p "$G/configs/c.1/strings/0x409"
	echo "RNDIS" > "$G/configs/c.1/strings/0x409/configuration"
	echo 250     > "$G/configs/c.1/MaxPower"
	if [ "$POWER" = self ]; then
		echo 0xC0 > "$G/configs/c.1/bmAttributes"   # self-powered
	else
		echo 0x80 > "$G/configs/c.1/bmAttributes"   # bus-powered
	fi

	mkdir -p "$G/functions/rndis.$FN"
	echo "$MACDEV"  > "$G/functions/rndis.$FN/dev_addr"
	echo "$MACHOST" > "$G/functions/rndis.$FN/host_addr"

	[ -e "$G/configs/c.1/rndis.$FN" ] || ln -s "$G/functions/rndis.$FN" "$G/configs/c.1/"

	# Windows 에서 "!" 가 뜰 때만: MS OS descriptor 로 CompatibleID=RNDIS 를 알려준다
	if [ "$WANT_OSDESC" = 1 ]; then
		mkdir -p "$G/os_desc"
		echo 1        > "$G/os_desc/use"
		echo 0xcd     > "$G/os_desc/b_vendor_code"   # 'MSFT100' 의 코드
		echo MSFT100  > "$G/os_desc/qw_sign"
		ln -sfn "$G/configs/c.1" "$G/os_desc" 2>/dev/null || true
	fi

	echo "$UDC" > "$G/UDC"
	echo "  [$LABEL] $G  →  UDC=$UDC  netdev=$(cat "$G/functions/rndis.$FN/ifname" 2>/dev/null || echo '(아직 없음)')"
}

echo "1) gadget 생성"
mk_gadget "$GDIR_A" "$FN_A" "$MAC_DEV_A" "$MAC_HOST_A" "$UDC_A" "A"
mk_gadget "$GDIR_B" "$FN_B" "$MAC_DEV_B" "$MAC_HOST_B" "$UDC_B" "B"
echo

IF_A=$(cat "$(gdir "$GDIR_A")/functions/rndis.$FN_A/ifname" 2>/dev/null || echo usb0)
IF_B=$(cat "$(gdir "$GDIR_B")/functions/rndis.$FN_B/ifname" 2>/dev/null || echo usb1)

# ------------------------------------------------------------------ L2 브리지
if [ "$DO_BRIDGE" = 1 ]; then
	echo "2) L2 브리지 $BR = $IF_A + $IF_B (보드가 허브처럼 동작, L3 설정 불필요)"
	ip link show "$BR" >/dev/null 2>&1 || ip link add "$BR" type bridge
	for IF in "$IF_A" "$IF_B"; do
		ip link set "$IF" up
		ip link set "$IF" master "$BR"
	done
	ip link set "$BR" up
	# 링크로컬(169.254/16)로 Windows 끼리 바로 통신하므로 IP 부여는 선택.
	ip addr replace 169.254.77.1/16 dev "$BR" 2>/dev/null || true
else
	echo "2) 브리지 생략 — usb0/usb1 에 직접 IP 를 주고 라우팅하세요"
	ip link set "$IF_A" up 2>/dev/null || true
	ip link set "$IF_B" up 2>/dev/null || true
fi
echo

echo "3) 상태"
ip -br addr show "$BR" 2>/dev/null || true
ip -br addr show "$IF_A" 2>/dev/null || true
ip -br addr show "$IF_B" 2>/dev/null || true
echo
cat <<-EOF
Windows 쪽에서 할 일 (둘 다 자동):
  1. 꽂으면 장치 관리자 → 네트워크 어댑터에 "USB Ethernet/RNDIS Gadget" 자동 생성
  2. ipconfig → 169.254.x.x 자동(APIPA). DHCP 불필요, 관리자 불필요
  3. 상대 PC 확인:  arp -a  /  ping 169.254.x.x  /  탐색기에 \\\\169.254.x.x
     ※ 네트워크 프로필이 '공용'이면 인바운드가 막힌다 →
        잠긴 PC 쪽에서 상대에게 접속(아웃바운드)하면 방화벽 규칙 없이 통과한다.

속도 기대: 25~33 MB/s (USB2 HS 480 Mbps, RNDIS 프레임 오버헤드 포함)
종료: sudo $0 --cleanup
EOF

[ "$SETUP_ONLY" = 1 ] && exit 0
exit 0
