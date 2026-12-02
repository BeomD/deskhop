#!/usr/bin/env bash
# dh-setup.sh — "NIC 없는" USB vendor-bulk 브리지 준비
#
#   한 일만 한다:
#     1) configfs 에 gadget/function(ffs.<FN>) 을 만든다  (UDC 바인딩은 ffs-bridge 가 한다)
#     2) 보드 사이 1GbE 에 정적 IP / jumbo frame 을 준다 (--net)
#     3) 재실행에 안전하다 (systemd ExecStartPre 로 매번 불려도 된다)
#
# 사용:
#   sudo ./dh-setup.sh --role a --iface end0 --local 10.77.0.1/30 --net
#   sudo ./dh-setup.sh --role b --iface end0 --local 10.77.0.2/30 --net
#   sudo ./dh-setup.sh --uninstall
#
# 보드 1대에서 양쪽(OTG 2개)을 동시에 돌릴 때는 인스턴스를 분리해 두 번 실행:
#   sudo ./dh-setup.sh --name dhbridge --fn dh  --ffs /dev/ffs-dh
#   sudo ./dh-setup.sh --name dhbridge2 --fn dh2 --ffs /dev/ffs-dh2
#
# 옵션:
#   --name N    gadget 디렉터이름 (기본 dhbridge)
#   --fn N      함수 인스턴스 이름 = functionfs mount source (기본 dh)
#   --ffs DIR   functionfs 마운트 지점 (기본 /dev/ffs-dh)
#   --power P   bus(기본, PC 포트에서 급전) | self(자체 PSU) — descriptor 의 bmAttributes

set -euo pipefail

GDIR_NAME=dhbridge          # /sys/kernel/config/usb_gadget/<이름>
FN=dh                       # 함수 인스턴스 이름 → functions/ffs.<FN>, mount source
FFS_DIR=/dev/ffs-dh
ROLE=a
IFACE=""
LOCAL_CIDR=""
DO_NET=0
DO_UNINSTALL=0
POWER=bus                  # bus(기본) = PC 포트에서 급전 / self = 자체 PSU

usage() {
	sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
	case "$1" in
		--name)      GDIR_NAME=$2; shift 2 ;;
		--fn)        FN=$2; shift 2 ;;
		--ffs)       FFS_DIR=$2; shift 2 ;;
		--role)      ROLE=$2; shift 2 ;;
		--iface)     IFACE=$2; shift 2 ;;
		--local)     LOCAL_CIDR=$2; shift 2 ;;
		--net)       DO_NET=1; shift ;;
		--power)     POWER=$2; shift 2 ;;
		--uninstall) DO_UNINSTALL=1; shift ;;
		-h|--help)   usage; exit 0 ;;
		*) echo "알 수 없는 인자: $1" >&2; exit 2 ;;
	esac
done

GADGET=/sys/kernel/config/usb_gadget/$GDIR_NAME
FUNC=functions/ffs.$FN

[ "$(id -u)" = 0 ] || { echo "root 로 실행하세요" >&2; exit 1; }

unbind_udc() {
	if [ -e "$GADGET/UDC" ]; then
		local cur
		cur=$(cat "$GADGET/UDC" 2>/dev/null || true)
		[ -n "$cur" ] && { echo "" > "$GADGET/UDC" 2>/dev/null || true; sleep 0.2; }
	fi
}

teardown() {
	unbind_udc
	[ -L "$GADGET/configs/c.1/ffs.$FN" ] && rm -f "$GADGET/configs/c.1/ffs.$FN"
	umount "$FFS_DIR" 2>/dev/null || true
	rmdir "$GADGET/functions/ffs.$FN" 2>/dev/null || true
	rmdir "$GADGET/configs/c.1/strings/0x409" 2>/dev/null || true
	rmdir "$GADGET/configs/c.1" 2>/dev/null || true
	rmdir "$GADGET/strings/0x409" 2>/dev/null || true
	rmdir "$GADGET" 2>/dev/null || true
	echo "정리 완료"
}

if [ "$DO_UNINSTALL" = 1 ]; then
	systemctl stop ffs-bridge 2>/dev/null || true
	teardown
	exit 0
fi

# ---------------------------------------------------------------- 사전 확인
if [ -d /sys/class/udc ] && [ -z "$(ls -A /sys/class/udc 2>/dev/null)" ]; then
	cat >&2 <<-'EOF'
	UDC 가 없습니다: 이 커널/보드는 USB device(gadget) 모드를 지원하지 않습니다.

	  ls /sys/class/udc        # 비어 있으면 이 계획은 성립하지 않는다

	확인할 것:
	  - DT 에서 usb 포트가 peripheral/otg 로 설정됐는지 (dmesg | grep -i 'dwc2\|musb\|drd')
	  - 커널에 CONFIG_USB_CONFIGFS / CONFIG_USB_CONFIGFS_F_FS 가 있는지
	  - 보드의 USB-C 가 host-only 로 하드와이어드되지 않았는지
	EOF
	exit 1
fi

modprobe libcomposite

# ------------------------------------------------------------ 1) configfs
mkdir -p "$GADGET"
cd "$GADGET"

echo 0x1209 > idVendor            # transfer.html / probe 스크립트와 동일해야 한다
echo 0xd001 > idProduct
echo 0x0100 > bcdDevice
echo 0x0200 > bcdUSB

mkdir -p strings/0x409
echo "DeskHop"                    > strings/0x409/manufacturer
echo "DH bulk bridge (no NIC)"    > strings/0x409/product
{ cat /etc/machine-id 2>/dev/null || echo deadbeefdeadbeef; } | cut -c1-12 \
                                  > strings/0x409/serialnumber

mkdir -p configs/c.1/strings/0x409
echo "bulk"                       > configs/c.1/strings/0x409/configuration
# bmAttributes: 0x80=bus-powered, 0xc0=self-powered
# MaxPower 는 2mA 단위. 250=500mA(USB2 상한), 50=100mA
# 기본은 bus-powered(보드가 PC 포트에서 급전받는 구성) — 실제 급전 방식과 다르게 선언하면
# 호스트가 포트 전류를 제한하거나 경고한다.
if [ "$POWER" = self ]; then
	echo 0xc0 > configs/c.1/bmAttributes;  echo 0x32 > configs/c.1/MaxPower
else
	echo 0x80 > configs/c.1/bmAttributes;  echo 0xfa > configs/c.1/MaxPower
fi

mkdir -p "$FUNC"
[ -L "configs/c.1/ffs.$FN" ] || ln -s "$FUNC" configs/c.1/

# ------------------------------------------------------------------ 2) 망
if [ "$DO_NET" = 1 ]; then
	[ -n "$IFACE" ] || { echo "--net 에는 --iface 가 필요합니다" >&2; exit 2; }
	[ -n "$LOCAL_CIDR" ] || { echo "--net 에는 --local 이 필요합니다 (예: 10.77.0.1/30)" >&2; exit 2; }

	ip link set "$IFACE" up
	ip addr replace "$LOCAL_CIDR" dev "$IFACE"
	ip link set "$IFACE" mtu 9000          # 1GbE 직결이므로 jumbo 가능 (양쪽 동일해야 함)
	sysctl -qw "net.ipv6.conf.${IFACE}.disable_ipv6=1"
	sysctl -qw net.ipv6.conf.all.forwarding=0
	sysctl -qw net.ipv4.ip_forward=0       # 보드가 라우터가 될 이유가 없다
	echo "망 설정: $IFACE = $LOCAL_CIDR (mtu 9000)"
fi

echo
echo "gadget 준비 완료: $GADGET (functions/ffs.$FN → $FFS_DIR)"
echo "  다음: ffs-bridge --role $ROLE$([ "$ROLE" = b ] && echo ' --peer 10.77.0.1:5555' || echo ' --listen 5555') \\"
echo "                    --gadget $GADGET \\"
echo "                    --ffs $FFS_DIR --ffs-name $FN"
echo "  (UDC 바인딩은 ffs-bridge 가 descriptor 를 쓴 뒤에 한다)"
if [ "$DO_NET" = 0 ]; then
echo
echo "  보드 1대에서 양쪽을 동시에 돌리려면 반대쪽 인스턴스를 하나 더:"
echo "    sudo $0 --name ${GDIR_NAME}2 --fn ${FN}2 --ffs ${FFS_DIR}2"
fi
