// SPDX-License-Identifier: GPL-2.0
/*
 * ffs-bridge — USB vendor-bulk ↔ TCP 브리지 (Linux FunctionFS)
 *
 *   PC A ══USB(HS bulk)══ [이 보드] ══1GbE/TCP══ [반대 보드] ══USB(HS bulk)══ PC B
 *
 * PC 쪽에서 보이는 것은 **vendor class(0xFF) 장치 하나**뿐이다.
 * NIC도, COM 포트도, 드라이브 문자도 만들지 않는다.
 *
 * 설계 요점
 *   - 노출 클래스는 vendor bulk. CDC ACM(usbser.sys)은 Windows에서 1~3MB/s로
 *     떨어지므로 쓰지 않는다.
 *   - 처리량을 결정하는 것은 링크(480Mbps)가 아니라 **동시에 큐에 들어 있는
 *     URB 수**다. 그래서 ep 파일을 여러 스레드가 각자 read()/write() 한다.
 *       IN  worker N개 = IN URB N개 상시 대기
 *       OUT worker M개 = OUT URB M개 상시 대기
 *     (1개면 8MB/s 근처, 8개면 30MB/s 근처가 나온다.)
 *   - 엔드포인트 번호는 0x01(OUT)/0x81(IN) 고정.
 *     transfer.html 의 WEBUSB_EP_OUT=1, WEBUSB_EP_IN=1 과 반드시 일치해야 한다
 *     (WebUSB API 의 ep 번호는 주소가 아니라 번호다).
 *   - Windows 바인딩: MS OS 1.0 확장 compat ID("WINUSB")를 실어 보낸다.
 *     커널이 이 배치를 거부하면 자동으로 빼고 재시도하며, 그때는 Zadig 1회 필요.
 *
 *   - **SuperSpeed 는 광고하지 않는다.** descriptor 플래그가 FS|HS 뿐이므로,
 *     SS 지원 UDC(예: A733 의 USB3.1 Type-C)에 꽂아도 480M(HS)으로 붙는다.
 *     SS 로 올리려면 bcdUSB 0x0300 + FUNCTIONFS_HAS_SS_DESC 블록
 *     (bulk 1024B + endpoint companion, bMaxBurst>=1)을 추가해야 한다.
 *     다만 이 브리지의 반대쪽이 USB2 라 end-to-end 는 HS 로 상한이 정해지므로
 *     지금은 구현하지 않았다. README §2b 참고.
 *
 * 사용
 *   ffs-bridge --role a --listen 5555 --ffs /dev/ffs-dh
 *   ffs-bridge --role b --peer 10.77.0.1:5555 --ffs /dev/ffs-dh
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#if defined(__has_include)
#  if __has_include(<linux/usb/functionfs.h>)
#    include <linux/usb/functionfs.h>
#    include <linux/usb/ch9.h>
#    define HAVE_FFS_H 1
#  endif
#endif

/* ---------- functionfs.h 폴백(헤더 없는 배포판용). 값은 UAPI 그대로 ---------- */
#ifndef HAVE_FFS_H
#define FUNCTIONFS_DESCRIPTORS_MAGIC_V2 3
#define FUNCTIONFS_HAS_FS_DESC  1
#define FUNCTIONFS_HAS_HS_DESC  2
#define FUNCTIONFS_HAS_MS_OS_DESC 8
#define FUNCTIONFS_ENABLE   2
#define FUNCTIONFS_DISABLE  3
#define FUNCTIONFS_SETUP    4
#define FUNCTIONFS_SUSPEND  5
#define FUNCTIONFS_RESUME   6
#define FUNCTIONFS_ENDPOINT_DESC _IOR('g', 130, struct usb_endpoint_descriptor)
struct usb_ctrlrequest { uint8_t bRequestType, bRequest; uint16_t wValue, wIndex, wLength; } __attribute__((packed));
struct usb_endpoint_descriptor {
	uint8_t bLength, bDescriptorType, bEndpointAddress, bmAttributes;
	uint16_t wMaxPacketSize; uint8_t bInterval;
} __attribute__((packed));
struct usb_functionfs_event {
	union { struct usb_ctrlrequest setup; } __attribute__((packed)) u;
	uint8_t type; uint8_t _pad[3];
} __attribute__((packed));
#endif

#ifndef FUNCTIONFS_ENDPOINT_DESC
#  define FUNCTIONFS_ENDPOINT_DESC _IOR('g', 130, struct usb_endpoint_descriptor)
#endif

/* ------------------------------------------------------------------ 설정값 */
#define VID                 0x1209
#define PID                 0xd001
#define EP_NUM_OUT          1          /* bEndpointAddress = 0x01 */
#define EP_NUM_IN           1          /* bEndpointAddress = 0x81 */
#define HS_MAXPACKET        512
#define FS_MAXPACKET        64
#define MAX_PACKET0         64

#define DEF_OUT_WORKERS     4
#define DEF_IN_WORKERS      8
#define DEF_IN_CHUNK        4096       /* transfer.html WEBUSB_RX_SIZE 와 동일 */
#define DEF_OUT_BUF         16384
#define MAX_WORKERS         16

static const char *g_tag = "ffs-bridge";
static atomic_int g_stop;
static atomic_ulong g_usb_in, g_usb_out;      /* 보드 기준: PC→보드 = out */

static void msg(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	fprintf(stderr, "[%s] ", g_tag);
	vfprintf(stderr, fmt, ap);
	fputc('\n', stderr);
	va_end(ap);
}

static void die(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	fprintf(stderr, "[%s] FATAL: ", g_tag);
	vfprintf(stderr, fmt, ap);
	fputc('\n', stderr);
	va_end(ap);
	exit(1);
}

/* ------------------------------------------------------- descriptor 빌더 */
struct buf { uint8_t *p; size_t len, cap; };

static void b_reserve(struct buf *b, size_t n)
{
	if (b->len + n <= b->cap)
		return;
	b->cap = (b->len + n) * 2 + 256;
	b->p = realloc(b->p, b->cap);
	if (!b->p)
		die("out of memory");
}

static void put8(struct buf *b, uint8_t v)  { b_reserve(b, 1); b->p[b->len++] = v; }
static void put16(struct buf *b, uint16_t v) { put8(b, v & 0xff); put8(b, v >> 8); }
static void put32(struct buf *b, uint32_t v) { put16(b, v & 0xffff); put16(b, v >> 16); }

/* config + interface + bulk OUT + bulk IN (총 32바이트) */
static void put_config_block(struct buf *b, uint16_t maxp)
{
	put8(b, 9); put8(b, 0x02);            /* bLength, CONFIGURATION  */
	put16(b, 9 + 9 + 7 + 7);              /* wTotalLength            */
	put8(b, 1);                           /* bNumInterfaces          */
	put8(b, 1);                           /* bConfigurationValue     */
	put8(b, 0);                           /* iConfiguration          */
	put8(b, 0xc0);                        /* self-powered, no wkup   */
	put8(b, 0x32);                        /* bMaxPower = 100 mA      */

	put8(b, 9); put8(b, 0x04);            /* INTERFACE               */
	put8(b, 0);  put8(b, 0);              /* iface 0, alt 0          */
	put8(b, 2);                           /* bNumEndpoints           */
	put8(b, 0xff); put8(b, 0); put8(b, 0);/* vendor-specific         */
	put8(b, 0);                           /* iInterface              */

	put8(b, 7); put8(b, 0x05);            /* ENDPOINT (OUT)          */
	put8(b, EP_NUM_OUT); put8(b, 0x02);   /* bulk                    */
	put16(b, maxp); put8(b, 0);

	put8(b, 7); put8(b, 0x05);            /* ENDPOINT (IN)           */
	put8(b, 0x80 | EP_NUM_IN); put8(b, 0x02);
	put16(b, maxp); put8(b, 0);
}

/* MS OS 1.0 "extended compat ID" — Windows 가 winusb.sys 를 자동 바인딩하게 한다.
 * dwLength 는 Windows 가 보는 길이(16 + 24)이지, 이 헤더 구조체 크기가 아니다. */
static void put_os_compat_block(struct buf *b)
{
	put8(b, 0);            /* interface number */
	put32(b, 16 + 24);     /* dwLength */
	put16(b, 0x0100);      /* bcdVersion 1.0 */
	put16(b, 4);           /* wIndex = 4 (extended compat ID) */
	put8(b, 1); put8(b, 0);/* bCount = 1, reserved */
	/* ExtCompat[1] */
	put8(b, 0);            /* bFirstInterfaceNumber */
	put8(b, 1);            /* reserved (1) */
	put8(b, 'W'); put8(b, 'I'); put8(b, 'N'); put8(b, 'U');
	put8(b, 'S'); put8(b, 'B'); put8(b, 0); put8(b, 0);
	for (int i = 0; i < 8; i++) put8(b, 0);   /* SubCompatibleID */
	for (int i = 0; i < 6; i++) put8(b, 0);   /* reserved */
}

static void put_device_desc(struct buf *b)
{
	put8(b, 18); put8(b, 0x01);
	put16(b, 0x0200);                 /* bcdUSB 2.0 */
	put8(b, 0xff); put8(b, 0); put8(b, 0);  /* vendor specific */
	put8(b, MAX_PACKET0);
	put16(b, VID); put16(b, PID);
	put16(b, 0x0100);                 /* bcdDevice */
	put8(b, 0); put8(b, 0); put8(b, 0);     /* iManufacturer/Product/Serial */
	put8(b, 1);                       /* bNumConfigurations */
}

/*
 * FUNCTIONFS_DESCRIPTORS_MAGIC_V2 블록.
 *   magic, length, flags, [fs_count, hs_count, (os_count)] , fs.., hs.., (os..)
 * flag 을 세운 항목의 count 만 순서대로 들어간다(fs, hs, ss, os).
 */
static size_t build_desc_blob(uint8_t **out, int with_os)
{
	struct buf b = {0};
	uint32_t flags = FUNCTIONFS_HAS_FS_DESC | FUNCTIONFS_HAS_HS_DESC |
			 (with_os ? FUNCTIONFS_HAS_MS_OS_DESC : 0);

	put32(&b, FUNCTIONFS_DESCRIPTORS_MAGIC_V2);
	put32(&b, 0);                     /* length — 아래에서 채운다 */
	put32(&b, flags);
	put32(&b, 5);                     /* fs_count: dev, config, iface, ep, ep */
	put32(&b, 5);                     /* hs_count (같은 5개, wMaxPacketSize 만 다름) */
	if (with_os)
		put32(&b, 1);             /* os_count */

	/* FS/HS 배열은 **각각 device descriptor 로 시작**해야 한다. */
	put_device_desc(&b);
	put_config_block(&b, FS_MAXPACKET);

	put_device_desc(&b);
	put_config_block(&b, HS_MAXPACKET);
	if (with_os)
		put_os_compat_block(&b);

	uint32_t len = (uint32_t)b.len;
	memcpy(b.p + 4, &len, 4);         /* length 필드 채우기(LE 가정) */

	*out = b.p;
	return b.len;
}

/* -------------------------------------------------------------- functionfs */
/*
 * functionfs 의 mount source 는 configfs 함수 이름 `ffs.<name>` 의 <name> 과
 * 일치해야 한다. (Documentation/usb/functionfs.rst)
 * 보드 1대에서 양쪽을 동시에 돌리려면 인스턴스가 둘이므로 name 이 달라야 한다:
 *   functions/ffs.dh  → mount -t functionfs dh  /dev/ffs-dh
 *   functions/ffs.dh2 → mount -t functionfs dh2 /dev/ffs-dh2
 */
static int ffs_mount(const char *dir, const char *name)
{
	if (mkdir(dir, 0755) && errno != EEXIST)
		return -1;
	if (mount(name, dir, "functionfs", 0, NULL) == 0)
		return 0;
	if (errno == EBUSY)               /* 이미 마운트됨 */
		return 0;
	return -1;
}

static int write_all(int fd, const void *data, size_t len)
{
	const uint8_t *p = data;
	while (len) {
		ssize_t n = write(fd, p, len);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		p += n; len -= (size_t)n;
	}
	return 0;
}

/*
 * 엔드포인트 파일은 커널이 붙여준 이름에 의존하지 않고
 * FUNCTIONFS_ENDPOINT_DESC ioctl 로 방향을 확인해 분류한다.
 * (이름 규칙이 커널 버전마다 다르고, 문서화된 적도 없다.)
 */
static int ffs_open_eps(const char *dir, int *ep_in, int *ep_out)
{
	DIR *d = opendir(dir);
	if (!d)
		return -1;
	struct dirent *de;
	*ep_in = *ep_out = -1;

	while ((de = readdir(d))) {
		if (de->d_name[0] == '.')
			continue;
		char path[512];
		snprintf(path, sizeof path, "%s/%s", dir, de->d_name);
		int fd = open(path, O_RDWR | O_CLOEXEC);
		if (fd < 0)
			continue;
		struct usb_endpoint_descriptor ed;
		if (ioctl(fd, FUNCTIONFS_ENDPOINT_DESC, &ed) < 0) {
			close(fd);        /* ep 파일이 아니다 (os_desc 등) */
			continue;
		}
		if ((ed.bmAttributes & 0x03) != 0x02) {   /* bulk 아니면 무시 */
			close(fd);
			continue;
		}
		if (ed.bEndpointAddress & 0x80)
			*ep_in = fd;
		else
			*ep_out = fd;
		msg("엔드포인트 발견: %s addr=0x%02x maxp=%u",
		    de->d_name, ed.bEndpointAddress, ed.wMaxPacketSize);
	}
	closedir(d);
	return (*ep_in >= 0 && *ep_out >= 0) ? 0 : -1;
}

/* gadget 디렉터리의 UDC 파일에 이름을 써서 바인딩한다 */
static int udc_bind(const char *udc)
{
	const char *gadget_dir = getenv("DH_GADGET_DIR");
	if (!gadget_dir) {
		msg("--gadget DIR 을 지정하세요 (예: /sys/kernel/config/usb_gadget/dhbridge)");
		return -1;
	}
	char f[600];
	snprintf(f, sizeof f, "%s/UDC", gadget_dir);

	int fd = open(f, O_WRONLY);
	if (fd < 0) {
		msg("%s 열기 실패: %s", f, strerror(errno));
		return -1;
	}
	size_t n = strlen(udc);
	int rc = (write(fd, udc, n) == (ssize_t)n) ? 0 : -1;
	if (rc)
		msg("UDC 쓰기 실패: %s", strerror(errno));
	else
		msg("UDC 바인딩: %s", udc);
	close(fd);
	return rc;
}

/* --------------------------------------------------------------- TCP 연결 */
static int tcp_setup(int fd)
{
	int one = 1, bufsz = 4 << 20;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
	setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufsz, sizeof bufsz);
	setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufsz, sizeof bufsz);
	setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
	return fd;
}

static int tcp_listen(int port)
{
	int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
	int one = 1;
	if (fd < 0)
		return -1;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in sa = { .sin_family = AF_INET,
				  .sin_port = htons((uint16_t)port),
				  .sin_addr.s_addr = htonl(INADDR_ANY) };
	if (bind(fd, (void *)&sa, sizeof sa) || listen(fd, 1)) {
		close(fd);
		return -1;
	}
	return fd;
}

static int tcp_accept_forever(int lfd)
{
	for (;;) {
		int fd = accept(lfd, NULL, NULL);
		if (fd < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		return tcp_setup(fd);
	}
}

static int tcp_connect_forever(const char *host, int port)
{
	for (int i = 0; !atomic_load(&g_stop); i++) {
		int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
		struct sockaddr_in sa = { .sin_family = AF_INET,
					  .sin_port = htons((uint16_t)port) };
		if (fd >= 0 && inet_pton(AF_INET, host, &sa.sin_addr) == 1 &&
		    connect(fd, (void *)&sa, sizeof sa) == 0) {
			msg("상대 보드 연결됨 %s:%d", host, port);
			return tcp_setup(fd);
		}
		if (fd >= 0)
			close(fd);
		if (i % 5 == 0)
			msg("상대 보드 대기중 %s:%d (%s)", host, port, strerror(errno));
		sleep(1);
	}
	return -1;
}

/* ------------------------------------------------------------------ relay */
struct relay {
	int ep, tcp;               /* tcp: 대상 fd (OUT: 쓰기, IN: 읽기 소스) */
	int in_dir;                /* 1: tc p→USB(IN), 0: USB(OUT)→tcp */
	size_t bufsize;
	atomic_ulong *counter;
	pthread_mutex_t *tcp_lock;
};

static void *relay_thread(void *arg)
{
	struct relay *r = arg;
	uint8_t *buf = malloc(r->bufsize);
	if (!buf)
		return NULL;

	while (!atomic_load(&g_stop)) {
		ssize_t n;

		if (r->in_dir) {                       /* TCP → USB IN */
			n = read(r->tcp, buf, r->bufsize);
			if (n <= 0)
				break;
			if (write_all(r->ep, buf, (size_t)n)) {
				if (errno == ESHUTDOWN || errno == ENODEV)
					break;
				continue;
			}
		} else {                               /* USB OUT → TCP */
			n = read(r->ep, buf, r->bufsize);
			if (n <= 0) {
				if (n < 0 && (errno == ESHUTDOWN || errno == ENODEV))
					break;
				if (n < 0 && errno == EINTR)
					continue;
				if (n < 0 && errno == EPIPE)
					continue;
				break;
			}
			pthread_mutex_lock(r->tcp_lock);
			int rc = write_all(r->tcp, buf, (size_t)n);
			pthread_mutex_unlock(r->tcp_lock);
			if (rc)
				break;
		}
		atomic_fetch_add(r->counter, (unsigned long)n);
	}
	free(buf);
	return NULL;
}

/* -------------------------------------------------------------------- main */
static int g_out_workers = DEF_OUT_WORKERS;
static int g_in_workers = DEF_IN_WORKERS;
static int g_in_chunk = DEF_IN_CHUNK;
static int g_out_buf = DEF_OUT_BUF;
static int g_stats = 1;
static int g_no_os_desc;
static int g_loopback;      /* 두 번째 보드 없이 USB 경로만 측정(T1) */

static void *stats_loop(void *arg)
{
	(void)arg;
	unsigned long pi = 0, po = 0;
	struct timespec ts = { .tv_sec = 1 };
	while (!atomic_load(&g_stop)) {
		nanosleep(&ts, NULL);
		unsigned long ci = atomic_load(&g_usb_in);
		unsigned long co = atomic_load(&g_usb_out);
		if (!g_stats)
			continue;
		msg("usb in %6.2f MB/s  out %6.2f MB/s",
		    (double)(ci - pi) / 1048576.0, (double)(co - po) / 1048576.0);
		pi = ci; po = co;
	}
	return NULL;
}

static void on_signal(int sig) { (void)sig; atomic_store(&g_stop, 1); }

static void usage(void)
{
	fprintf(stderr,
"사용: ffs-bridge --role a|b [옵션]\n"
"  --role a            TCP 서버(먼저 켜지는 쪽)\n"
"  --role b            TCP 클라이언트\n"
"  --listen PORT       a 역할 포트 (기본 5555)\n"
"  --peer IP[:PORT]    b 역할 상대 주소\n"
"  --ffs DIR           functionfs 마운트 지점 (기본 /dev/ffs-dh)\n"
"  --ffs-name NAME     configfs 함수 이름의 접미사 = mount source (기본 dh)\n"
"                      한 보드에서 양쪽을 돌릴 때 두 인스턴스를 구분한다(dh / dh2)\n"
"  --gadget DIR        configfs gadget 디렉터리 (UDC 파일 위치)\n"
"  --udc NAME          UDC 이름 (기본 /sys/class/udc 의 첫 항목)\n"
"  --in-workers N      IN URB 동시 대기 수 (기본 %d, 최대 %d)\n"
"  --out-workers N     OUT URB 동시 대기 수 (기본 %d)\n"
"  --in-chunk BYTES    IN 전송 1회 크기 (기본 %d)\n"
"  --out-buf BYTES     OUT read 버퍼 (기본 %d)\n"
"  --loopback          상대 보드 없이 USB 경로만 측정(수용 테스트 T1)\n"
"  --no-os-desc        MS OS descriptor 를 보내지 않는다(커널이 거부할 때)\n"
"  --dump-descs        descriptor 블롭을 hexdump 하고 종료(하드웨어 불필요)\n"
"  --no-stats          초당 통계 끄기\n",
		DEF_IN_WORKERS, MAX_WORKERS, DEF_OUT_WORKERS, DEF_IN_CHUNK, DEF_OUT_BUF);
}

int main(int argc, char **argv)
{
	const char *role = NULL, *peer = NULL, *ffs = "/dev/ffs-dh", *gadget = NULL, *udc = NULL;
	const char *ffs_name = "dh";
	int port = 5555;

	for (int i = 1; i < argc; i++) {
		const char *a = argv[i];
		const char *v = (i + 1 < argc) ? argv[i + 1] : NULL;
		if (!strcmp(a, "--role") && v)            { role = v; i++; }
		else if (!strcmp(a, "--peer") && v)       { peer = v; i++; }
		else if (!strcmp(a, "--listen") && v)     { port = atoi(v); i++; }
		else if (!strcmp(a, "--ffs") && v)        { ffs = v; i++; }
		else if (!strcmp(a, "--ffs-name") && v)   { ffs_name = v; i++; }
		else if (!strcmp(a, "--gadget") && v)     { gadget = v; i++; }
		else if (!strcmp(a, "--udc") && v)        { udc = v; i++; }
		else if (!strcmp(a, "--in-workers") && v) { g_in_workers = atoi(v); i++; }
		else if (!strcmp(a, "--out-workers") && v){ g_out_workers = atoi(v); i++; }
		else if (!strcmp(a, "--in-chunk") && v)   { g_in_chunk = atoi(v); i++; }
		else if (!strcmp(a, "--out-buf") && v)    { g_out_buf = atoi(v); i++; }
		else if (!strcmp(a, "--no-os-desc"))      { g_no_os_desc = 1; }
		else if (!strcmp(a, "--dump-descs")) {
			uint8_t *b; size_t n = build_desc_blob(&b, 1);
			for (size_t k = 0; k < n; k++) {
				if (k % 16 == 0) printf("%04zu  ", k);
				printf("%02x ", b[k]);
				if (k % 16 == 15) putchar('\n');
			}
			if (n % 16) putchar('\n');
			printf("length=%zu  [hdr 24 | fs 50 | hs 50 | os 35]  %s\n",
			       n, n == 159 ? "OK" : "예상과 다름!");
			return 0;
		}
		else if (!strcmp(a, "--loopback"))        { g_loopback = 1; }
		else if (!strcmp(a, "--no-stats"))        { g_stats = 0; }
		else if (!strcmp(a, "-h") || !strcmp(a, "--help")) { usage(); return 0; }
		else die("알 수 없는 인자: %s (--help)", a);
	}
	if (!g_loopback && (!role || (strcmp(role, "a") && strcmp(role, "b"))))
		die("--role a|b 또는 --loopback 이 필요합니다");
	if (!role)
		role = "a";
	if (g_in_workers  < 1 || g_in_workers  > MAX_WORKERS) g_in_workers = DEF_IN_WORKERS;
	if (g_out_workers < 1 || g_out_workers > MAX_WORKERS) g_out_workers = DEF_OUT_WORKERS;
	if (g_in_chunk < HS_MAXPACKET || g_in_chunk > (1 << 20)) g_in_chunk = DEF_IN_CHUNK;

	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	signal(SIGPIPE, SIG_IGN);

	if (gadget)
		setenv("DH_GADGET_DIR", gadget, 1);

	/* UDC 이름 자동 선택 */
	char udcbuf[300];
	if (!udc) {
		DIR *d = opendir("/sys/class/udc");
		if (!d)
			die("/sys/class/udc 를 열 수 없습니다 (root 권한 필요?)");
		struct dirent *de;
		while ((de = readdir(d))) {
			if (de->d_name[0] == '.')
				continue;
			snprintf(udcbuf, sizeof udcbuf, "%s", de->d_name);
			udc = udcbuf;
			break;
		}
		closedir(d);
		if (!udc)
			die("UDC 가 없습니다 — 이 보드는 gadget(device) 모드를 지원하지 않습니다.\n"
			    "        ls /sys/class/udc 가 비어 있으면 이 계획은 성립하지 않습니다.");
	}
	msg("UDC=%s ffs=%s(ffs.%s) role=%s", udc, ffs, ffs_name, role);

	/* 1) functionfs 마운트 */
	if (ffs_mount(ffs, ffs_name))
		die("%s 마운트 실패: %s (mount -t functionfs %s %s 로 직접 확인해 보세요)",
		    ffs, strerror(errno), ffs_name, ffs);

	char ep0path[256];
	snprintf(ep0path, sizeof ep0path, "%s/ep0", ffs);
	int ep0 = open(ep0path, O_RDWR | O_CLOEXEC);
	if (ep0 < 0)
		die("%s 열기 실패: %s (configfs 에서 ffs.dh 를 config 에 링크했는지 확인)",
		    ep0path, strerror(errno));

	/* 2) descriptor 기록 (OS descriptor 는 커널이 거부하면 빼고 재시도) */
	uint8_t *blob;
	size_t blob_len;
	int with_os = !g_no_os_desc;
	for (;;) {
		blob_len = build_desc_blob(&blob, with_os);
		ssize_t n = write(ep0, blob, blob_len);
		free(blob);
		if (n == (ssize_t)blob_len) {
			msg("descriptor 기록 완료 (%zu bytes, os_desc=%s)",
			    blob_len, with_os ? "on" : "off");
			break;
		}
		if (with_os) {
			msg("MS OS descriptor 를 커널이 거부했습니다 — 빼고 재시도"
			    " (Windows 에서는 Zadig 로 WinUSB 1회 설치 필요)");
			with_os = 0;
			continue;
		}
		die("descriptor 기록 실패: %s", strerror(errno));
	}

	/* 3) UDC 바인딩 → 호스트가 열거한다 */
	if (udc_bind(udc))
		die("UDC 바인딩 실패 (%s) — --gadget 경로를 확인하세요", strerror(errno));

	/* 4) TCP 링크 (아직 없어도 USB 이벤트는 계속 처리한다) */
	int lfd = -1, tcp = -1, in_src = -1, sp[2] = { -1, -1 };
	if (g_loopback) {
		if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sp))
			die("socketpair: %s", strerror(errno));
		int big = 4 << 20;
		setsockopt(sp[0], SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
		setsockopt(sp[1], SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
		msg("루프백 모드 — PC↔USB 경로만 측정합니다(상대 보드/TCP 없음)");
	} else if (role[0] == 'a') {
		lfd = tcp_listen(port);
		if (lfd < 0)
			die("listen(%d) 실패: %s", port, strerror(errno));
		msg("상대 보드 접속 대기 :%d", port);
	} else {
		if (!peer)
			die("--role b 는 --peer IP[:PORT] 가 필요합니다");
	}

	pthread_t stat_th;
	pthread_create(&stat_th, NULL, stats_loop, NULL);

	/* 5) 이벤트 루프: ENABLE 마다 워커를 띄운다 */
	for (;;) {
		struct usb_functionfs_event ev;
		ssize_t n = read(ep0, &ev, sizeof ev);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			if (atomic_load(&g_stop))
				break;
			die("ep0 read: %s", strerror(errno));
		}
		if (n < (ssize_t)sizeof ev)
			continue;

		if (ev.type == FUNCTIONFS_SETUP) {
			/* transfer.html UsbTransport.reset() 이 보내는 vendor 요청
			 * (bmRequestType=0x41, bRequest=0x01) → status stage 만 ack */
			if (ev.u.setup.bRequestType == 0x41 && ev.u.setup.bRequest == 0x01) {
				write_all(ep0, "", 0);
				atomic_store(&g_usb_in, 0);
				atomic_store(&g_usb_out, 0);
			} else {
				write_all(ep0, "", 0);   /* 그 외는 전부 ack */
			}
			continue;
		}
		if (ev.type == FUNCTIONFS_ENABLE) {
			msg("host 가 열거를 마쳤습니다 (ENABLE)");
			break;
		}
		if (ev.type == FUNCTIONFS_DISABLE || ev.type == FUNCTIONFS_UNBIND)
			msg("host 연결 해제");
	}

	int ep_in = -1, ep_out = -1;
	if (ffs_open_eps(ffs, &ep_in, &ep_out))
		die("엔드포인트를 찾지 못했습니다 (descriptor 불일치?)");

	if (g_loopback) {
		tcp = sp[0];
		in_src = sp[1];
	} else if (role[0] == 'a') {
		tcp = tcp_accept_forever(lfd);
	} else {
		char host[128] = {0};
		int p = port;
		const char *colon = strchr(peer, ':');
		if (colon) {
			snprintf(host, sizeof host, "%.*s", (int)(colon - peer), peer);
			p = atoi(colon + 1);
		} else {
			snprintf(host, sizeof host, "%s", peer);
		}
		tcp = tcp_connect_forever(host, p);
	}
	if (tcp < 0)
		die("TCP 연결 실패");
	if (in_src < 0)
		in_src = tcp;

	/* 6) IN/OUT 워커 = URB 큐 깊이 */
	pthread_mutex_t tcp_lock = PTHREAD_MUTEX_INITIALIZER;
	pthread_t th[MAX_WORKERS * 2];
	struct relay rl[MAX_WORKERS * 2];
	int nthreads = 0;

	for (int i = 0; i < g_out_workers; i++) {
		rl[nthreads] = (struct relay){ .ep = ep_out, .tcp = tcp, .in_dir = 0,
					      .bufsize = (size_t)g_out_buf,
					      .counter = &g_usb_out, .tcp_lock = &tcp_lock };
		pthread_create(&th[nthreads], NULL, relay_thread, &rl[nthreads]);
		nthreads++;
	}
	for (int i = 0; i < g_in_workers; i++) {
		rl[nthreads] = (struct relay){ .ep = ep_in, .tcp = in_src, .in_dir = 1,
					      .bufsize = (size_t)g_in_chunk,
					      .counter = &g_usb_in, .tcp_lock = &tcp_lock };
		pthread_create(&th[nthreads], NULL, relay_thread, &rl[nthreads]);
		nthreads++;
	}
	msg("가동: OUT worker %d (buf %d), IN worker %d (chunk %d)",
	    g_out_workers, g_out_buf, g_in_workers, g_in_chunk);

	for (int i = 0; i < nthreads; i++)
		pthread_join(th[i], NULL);

	atomic_store(&g_stop, 1);
	close(tcp);
	close(ep0);
	return 0;
}
