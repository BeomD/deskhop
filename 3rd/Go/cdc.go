package main

// =============================================================================
//  Windows CDC 시리얼 계층 (Transfer 전용)
//
//  DeskHop 보드의 CDC 포트는 이제 파일 전송 터널 전용이다. 예전에는 같은
//  포트를 "KI"(가상 키보드 주입)와 "DW"(보드 USB 메모리 Writer)가 나눠 썼고,
//  그 두 경로에 필요한 준비 코드(키 주입 시작, HID 리포트 변환, 접근성 단축키
//  차단, TextEdit 서브클래싱 등)가 이 파일에 함께 있었다. 두 기능을 제거하면서
//  포트를 열고/읽고/쓰는 데 실제로 필요한 것만 남겼다.
// =============================================================================

import (
	"fmt"
	"os"
	"strings"
	"syscall"
	"unsafe"
)

var (
	advapi32 = syscall.NewLazyDLL("advapi32.dll")
	kernel32 = syscall.NewLazyDLL("kernel32.dll")

	procCreateFileW        = kernel32.NewProc("CreateFileW")
	procWriteFile          = kernel32.NewProc("WriteFile")
	procCloseHandle        = kernel32.NewProc("CloseHandle")
	procEscapeCommFunction = kernel32.NewProc("EscapeCommFunction")
	procGetCommState       = kernel32.NewProc("GetCommState")
	procSetCommState       = kernel32.NewProc("SetCommState")

	procRegOpenKeyExW    = advapi32.NewProc("RegOpenKeyExW")
	procRegEnumValueW    = advapi32.NewProc("RegEnumValueW")
	procRegEnumKeyExW    = advapi32.NewProc("RegEnumKeyExW")
	procRegQueryValueExW = advapi32.NewProc("RegQueryValueExW")
	procRegCloseKey      = advapi32.NewProc("RegCloseKey")
)

// Windows 레지스트리 SERIALCOMM 에서 COM 포트 목록을 읽어온다.
func listComPorts() []string {
	const (
		hkeyLocalMachine = 0x80000002
		keyRead          = 0x20019
	)

	sub, err := syscall.UTF16PtrFromString(`HARDWARE\DEVICEMAP\SERIALCOMM`)
	if err != nil {
		return nil
	}

	var hKey syscall.Handle
	if ret, _, _ := procRegOpenKeyExW.Call(hkeyLocalMachine,
		uintptr(unsafe.Pointer(sub)), 0, keyRead,
		uintptr(unsafe.Pointer(&hKey))); ret != 0 {
		return nil
	}
	defer procRegCloseKey.Call(uintptr(hKey))

	var ports []string
	var nameBuf [256]uint16
	var dataBuf [256]uint16

	for i := uint32(0); ; i++ {
		nameLen := uint32(len(nameBuf))
		dataLen := uint32(len(dataBuf) * 2)
		ret, _, _ := procRegEnumValueW.Call(uintptr(hKey), uintptr(i),
			uintptr(unsafe.Pointer(&nameBuf[0])), uintptr(unsafe.Pointer(&nameLen)),
			0, 0,
			uintptr(unsafe.Pointer(&dataBuf[0])), uintptr(unsafe.Pointer(&dataLen)))
		if ret != 0 {
			break // ERROR_NO_MORE_ITEMS
		}
		if p := syscall.UTF16ToString(dataBuf[:]); p != "" {
			ports = append(ports, p)
		}
	}
	return ports
}

// ---- DeskHop CDC 포트 자동 감지 ----
//
// COM 번호는 꽂을 때마다 바뀔 수 있고(다른 USB 시리얼 장치도 함께 잡힌다),
// 사람이 매번 고르게 하는 대신 USB 열거 레지스트리에서 VID/PID 로 찾는다.
// DeskHop 펌웨어의 CDC 는 Raspberry Pi(Pico) VID 0x2E8A + PID 0x107C 이다
// (src/usb_descriptors.c: DEVICE_DESCRIPTOR(0x2e8a, 0x107c)).
const (
	deskhopUsbVid = "VID_2E8A"
	deskhopUsbPid = "PID_107C"
)

// openRegKey 는 HKLM 아래 경로를 읽기 전용으로 연다.
func openRegKey(path string) (syscall.Handle, bool) {
	const (
		hkeyLocalMachine = 0x80000002
		keyRead          = 0x20019
	)
	p, err := syscall.UTF16PtrFromString(path)
	if err != nil {
		return 0, false
	}
	var h syscall.Handle
	if ret, _, _ := procRegOpenKeyExW.Call(hkeyLocalMachine,
		uintptr(unsafe.Pointer(p)), 0, keyRead,
		uintptr(unsafe.Pointer(&h))); ret != 0 {
		return 0, false
	}
	return h, true
}

// regSubKeys 는 키의 하위 키 이름 목록을 돌려준다.
func regSubKeys(h syscall.Handle) []string {
	var out []string
	var nameBuf [256]uint16
	for i := uint32(0); ; i++ {
		n := uint32(len(nameBuf))
		ret, _, _ := procRegEnumKeyExW.Call(uintptr(h), uintptr(i),
			uintptr(unsafe.Pointer(&nameBuf[0])), uintptr(unsafe.Pointer(&n)),
			0, 0, 0, 0)
		if ret != 0 {
			break // ERROR_NO_MORE_ITEMS
		}
		out = append(out, syscall.UTF16ToString(nameBuf[:n]))
	}
	return out
}

// regStringValue 는 키의 문자열 값을 읽는다. 없으면 "".
func regStringValue(h syscall.Handle, name string) string {
	vn, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return ""
	}
	const regSZ = 1
	var buf [256]uint16
	sz := uint32(len(buf) * 2)
	var typ uint32
	ret, _, _ := procRegQueryValueExW.Call(uintptr(h),
		uintptr(unsafe.Pointer(vn)), 0, uintptr(unsafe.Pointer(&typ)),
		uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&sz)))
	if ret != 0 || typ != regSZ {
		return ""
	}
	return syscall.UTF16ToString(buf[:])
}

// findDeskHopPort 는 지금 연결된 DeskHop 보드의 CDC COM 포트 이름을 찾는다.
// 1순위는 VID_2E8A&PID_107C, 2순위는 같은 VID 의 다른 PID(펌웨어 PID 변경 대비).
// 못 찾으면 ok=false.
func findDeskHopPort() (string, bool) {
	const usbEnum = `SYSTEM\CurrentControlSet\Enum\USB`

	root, ok := openRegKey(usbEnum)
	if !ok {
		return "", false
	}
	defer procRegCloseKey.Call(uintptr(root))

	// 인터페이스(복합 장치) 키까지 훑는다: VID_2E8A&PID_107C&MI_02 같은 이름.
	fallback := ""
	for _, dev := range regSubKeys(root) {
		u := strings.ToUpper(dev)
		if !strings.HasPrefix(u, deskhopUsbVid) {
			continue
		}
		isDeskhopPid := strings.Contains(u, deskhopUsbPid)

		devKey, ok := openRegKey(usbEnum + `\` + dev)
		if !ok {
			continue
		}
		for _, inst := range regSubKeys(devKey) {
			for _, path := range []string{
				usbEnum + `\` + dev + `\` + inst + `\Device Parameters`,
				usbEnum + `\` + dev + `\` + inst,
			} {
				h, ok := openRegKey(path)
				if !ok {
					continue
				}
				port := regStringValue(h, "PortName")
				procRegCloseKey.Call(uintptr(h))
				if port == "" {
					continue
				}
				if isDeskhopPid {
					procRegCloseKey.Call(uintptr(devKey))
					return port, true
				}
				if fallback == "" {
					fallback = port
				}
			}
		}
		procRegCloseKey.Call(uintptr(devKey))
	}
	if fallback != "" {
		return fallback, true
	}
	return "", false
}

type cdcPort struct {
	h    syscall.Handle
	name string
	baud uint32 // 포트에 실제로 설정된 라인레이트 (0 = 설정하지 못함)
}

// Win32 DCB (커널32 comm API). fBinary/fDtrControl 등 비트필드는 Flags DWORD
// 하나로 다룬다. 바이트 레이아웃은 네이티브 DCB 와 동일하다(총 28바이트).
type dcb struct {
	DCBlength  uint32
	BaudRate   uint32
	Flags      uint32
	wReserved  uint16
	XonLim     uint16
	XoffLim    uint16
	ByteSize   uint8
	Parity     uint8
	StopBits   uint8
	XonChar    byte
	XoffChar   byte
	ErrorChar  byte
	EofChar    byte
	EvtChar    byte
	wReserved1 uint16
}

const (
	dcbFBinary = 1 << 0 // fBinary
	dcbDtrMask = 0x3 << 4
	dcbDtrOn   = 1 << 4 // fDtrControl = DTR_CONTROL_ENABLE (비트 4..5 = 01)
)

// Windows usbser.sys 는 포트 기본 line coding(장치 기본값 115200)으로 전송을
// 페이싱하는 경우가 있어, USB CDC 파일 터널이 그 상한에 걸린다. USB CDC 는 장치가
// baud 를 무시하므로 값 자체가 속도를 정하지는 않지만, 드라이버의 라인레이트
// 페이싱을 풀기 위해 포트를 열 때 높은 값으로 재설정한다. 앞의 값부터 시도한다.
//
// 펌웨어의 SERIAL_BAUDRATE 는 7.5 M 로 올라갔다(src/include/serial.h). 여기서는
// 그 값부터 시도하고, 안 되면 예전 값으로 내려간다. CDC 는 baud 를 무시하므로
// 실패해도 동작에는 지장이 없지만, 드라이버 페이싱이 기본값에 묶이는 것을 막는다.
var cdcBaudCandidates = []uint32{7500000, 6000000, 3000000, 921600}

// configureCDC 는 DCB 를 읽어 8N1 + DTR on + 높은 baud 로 설정하고, 적용된 baud 를
// 돌려준다. 실패하면 0. DTR 은 항상 켜진 상태로 유지한다(펌웨어가 DTR 로 연결을 판단).
func configureCDC(h uintptr) uint32 {
	var d dcb
	d.DCBlength = uint32(unsafe.Sizeof(d))

	if ok, _, _ := procGetCommState.Call(h, uintptr(unsafe.Pointer(&d))); ok == 0 {
		// DCB 를 읽지 못하는 장치를 위해 표준 8N1/DTR-on 으로 직접 구성한다.
		d = dcb{
			DCBlength: uint32(unsafe.Sizeof(dcb{})),
			Flags:     dcbFBinary | dcbDtrOn,
			ByteSize:  8,
			Parity:    0,
			StopBits:  0, // 0 = 1 stop bit
		}
	}
	d.ByteSize = 8
	d.Parity = 0
	d.StopBits = 0
	d.Flags |= dcbFBinary
	d.Flags = (d.Flags &^ dcbDtrMask) | dcbDtrOn // DTR 를 켠 채로 유지

	for _, baud := range cdcBaudCandidates {
		d.BaudRate = baud
		if ret, _, _ := procSetCommState.Call(h, uintptr(unsafe.Pointer(&d))); ret != 0 {
			return baud
		}
	}
	return 0
}

func openCDC(port string) (*cdcPort, error) {
	name := port
	if !strings.HasPrefix(name, `\\.\`) {
		name = `\\.\` + name
	}

	p, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return nil, err
	}

	const (
		genericRead  = 0x80000000
		genericWrite = 0x40000000
		openExisting = 3
	)
	h, _, callErr := procCreateFileW.Call(uintptr(unsafe.Pointer(p)),
		genericRead|genericWrite, 0, 0, openExisting, 0, 0)
	if syscall.Handle(h) == syscall.InvalidHandle {
		return nil, fmt.Errorf("%s 열기 실패: %v", port, callErr)
	}

	// DTR 을 올려야 일부 CDC 스택(TinyUSB 포함)이 연결된 것으로 본다.
	const setDTR = 5
	procEscapeCommFunction.Call(h, setDTR)

	// 포트 라인레이트를 높게 설정해 usbser.sys 의 라인레이트 페이싱 상한을 푼다.
	// (DTR 은 configureCDC 가 켠 상태로 유지한다.)
	baud := configureCDC(h)

	// 읽기는 "가용한 만큼 즉시 반환"하도록, 쓰기는 5초 타임아웃을 두도록 설정한다.
	to := commTimeouts{ReadIntervalTimeout: 0xFFFFFFFF, WriteTotalTimeoutConstant: 5000}
	procSetCommTimeouts.Call(h, uintptr(unsafe.Pointer(&to)))

	return &cdcPort{h: syscall.Handle(h), name: port, baud: baud}, nil
}

func (c *cdcPort) write(frame []byte) error {
	var written uint32
	ret, _, callErr := procWriteFile.Call(uintptr(c.h),
		uintptr(unsafe.Pointer(&frame[0])), uintptr(len(frame)),
		uintptr(unsafe.Pointer(&written)), 0)
	if ret == 0 {
		return fmt.Errorf("%s 쓰기 실패: %v", c.name, callErr)
	}
	return nil
}

// read 는 현재 버퍼에 있는 만큼(최대 len(buf)) 즉시 읽어 반환한다.
// 데이터가 없으면 n=0, err=nil 을 돌려준다.
func (c *cdcPort) read(buf []byte) (int, error) {
	var n uint32
	ret, _, callErr := procReadFile.Call(uintptr(c.h),
		uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)),
		uintptr(unsafe.Pointer(&n)), 0)
	if ret == 0 {
		return 0, fmt.Errorf("%s 읽기 실패: %v", c.name, callErr)
	}
	return int(n), nil
}

func (c *cdcPort) close() {
	if c.h != 0 {
		procCloseHandle.Call(uintptr(c.h))
		c.h = 0
	}
}

// 보드 역할(A/B)을 사람이 읽는 라벨로.
// A보드는 송신(키보드/마우스가 붙어 상대 보드로 전달하는 쪽), B보드는 수신.
func sideName(r string) string {
	switch r {
	case "A":
		return "송신(A보드)"
	case "B":
		return "수신(B보드)"
	default:
		return "?"
	}
}

// attachParentConsole는 이 프로그램이 Windows GUI 서브시스템(-H=windowsgui)으로
// 빌드되어 기본적으로 콘솔 창이 없어도, 터미널(cmd/PowerShell)에서 실행했을 때는
// 부모 프로세스의 콘솔에 붙어서 표준 입출력을 되살립니다.
// 덕분에 더블클릭 시에는 창만 뜨고, 헤드리스 CLI(tunnel send/recv)는 터미널에서 정상 동작합니다.
func attachParentConsole() {
	const attachParentProcess = ^uintptr(0) // (DWORD)-1
	k32 := syscall.NewLazyDLL("kernel32.dll")
	if r, _, _ := k32.NewProc("AttachConsole").Call(attachParentProcess); r == 0 {
		return
	}
	// 라우팅(파일/파이프)이 이미 걸려 있으면 그대로 두고, 그렇지 않을 때만
	// 새로 붙은 콘솔(CONOUT$/CONIN$)로 표준 입출력을 연결합니다.
	if !handleUsable(os.Stdout) {
		if out, err := os.OpenFile("CONOUT$", os.O_WRONLY, 0); err == nil {
			os.Stdout = out
		}
	}
	if !handleUsable(os.Stderr) {
		if out, err := os.OpenFile("CONOUT$", os.O_WRONLY, 0); err == nil {
			os.Stderr = out
		}
	}
	if !handleUsable(os.Stdin) {
		if in, err := os.OpenFile("CONIN$", os.O_RDONLY, 0); err == nil {
			os.Stdin = in
		}
	}
}

// hideStrayConsole 은 GUI 로 실행될 때 따라붙는 콘솔 창을 숨긴다. 정상적인 GUI
// 빌드(-H=windowsgui)에서는 콘솔이 없어 아무 동작도 하지 않지만, 실수로 콘솔
// 서브시스템으로 빌드된 exe 를 실행해도 터미널 창이 뜨지 않게 한다.
func hideStrayConsole() {
	// GetConsoleWindow / FreeConsole 는 kernel32, ShowWindow 는 user32 에 있다.
	k32 := syscall.NewLazyDLL("kernel32.dll")
	u32 := syscall.NewLazyDLL("user32.dll")
	if hwnd, _, _ := k32.NewProc("GetConsoleWindow").Call(); hwnd != 0 {
		u32.NewProc("ShowWindow").Call(hwnd, 0 /* SW_HIDE */)
	}
	k32.NewProc("FreeConsole").Call()
}

// handleUsable는 표준 스트림 핸들이 실제로 열려 있는지(콘솔/파일/파이프) 확인합니다.
func handleUsable(f *os.File) bool {
	if f == nil {
		return false
	}
	_, err := f.Stat()
	return err == nil
}
