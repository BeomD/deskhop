package main

// =============================================================================
//  Transfer GUI 의 상태 + 핸들러
//
//  파일 전송(CDC 터널) 전용 UI 코드. 목적지 선택(터널 / 보드 USB 메모리)과
//  Writer 세션 연동은 제거되어 터널 하나만 다룬다. 시리얼 계층은 cdc.go,
//  프로토콜/터널은 tunnel.go 에 있다.
// =============================================================================

import (
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/lxn/walk"
)

// transferUI 는 Transfer 창의 위젯과 터널/대기열 상태를 담는다.
type transferUI struct {
	mw         *walk.MainWindow
	portCombo  *walk.ComboBox
	refreshBtn *walk.PushButton

	// CDC 파일 터널
	tunnel     *Tunnel
	connecting *Tunnel // 연결 시도 중인 인스턴스(해제 시 중단용), tunnelMu 로 보호
	tunnelMu   sync.Mutex
	tunnelBtn  *walk.PushButton
	tunnelRole *walk.Label
	tunnelBusy int32
	// autoOn = 1 이면 자동 연결. 창이 뜨면 기본으로 켜지고, 사용자가 버튼으로 끌 때만 꺼진다.
	autoOn int32
	// missingLogged 는 "포트 없음" 로그를 한 번만 남기기 위한 플래그(UI 스레드 전용).
	missingLogged bool
	// lastOpenFail 은 포트 열기 실패 로그 스로틀(오픈 실패가 반복될 때 로그 홍수 방지).
	lastOpenFail atomic.Int64

	filePath *walk.LineEdit
	saveDir  *walk.LineEdit

	sendBar  *walk.ProgressBar
	sendInfo *walk.Label
	recvBar  *walk.ProgressBar
	recvInfo *walk.Label
	sendLast time.Time
	recvLast time.Time

	// 전송 대기열 / 취소
	queue     []string
	queueList *walk.ListBox
	queueInfo *walk.Label
	cancelCh  chan struct{}
	cancelMu  sync.Mutex

	result *walk.TextEdit
}

func (u *transferUI) log(s string) {
	u.mw.Synchronize(func() { u.result.AppendText(s + "\r\n") })
}

// 시스템에 존재하는 COM 포트 목록을 콤보박스에 채운다. 기본 선택은 USB 열거에서
// 찾은 DeskHop 보드 포트다(VID 0x2E8A). 못 찾으면 비워두고, 사용자가 직접
// 고르거나 보드를 꽂으면 자동 연결이 그 포트를 잡아간다.
func (u *transferUI) refreshPorts() {
	ports := listComPorts()
	u.portCombo.SetModel(ports)

	cur := strings.TrimSpace(u.portCombo.Text())
	if p, ok := findDeskHopPort(); ok {
		u.portCombo.SetText(p)
	} else if cur != "" {
		found := false
		for _, q := range ports {
			if strings.EqualFold(q, cur) {
				found = true
				break
			}
		}
		if !found {
			u.portCombo.SetText("")
		}
	}

	u.log(fmt.Sprintf("COM 포트 %d개 감지: %s", len(ports), strings.Join(ports, ", ")))
}

// 바이트 수를 보기 좋게 표시.
func humanBytes(n int64) string {
	if n < 1024 {
		return fmt.Sprintf("%d B", n)
	}
	div, exp := int64(1024), 0
	for m := n / 1024; m >= 1024 && exp < 3; m /= 1024 {
		div *= 1024
		exp++
	}
	return fmt.Sprintf("%.1f %cB", float64(n)/float64(div), "KMGT"[exp])
}

// 진행률 표시(스로틀). last 는 해당 방향 고루틴에서만 접근한다.
func (u *transferUI) updateProgress(bar *walk.ProgressBar, info *walk.Label, p Progress, last *time.Time) {
	if !p.Complete && time.Since(*last) < 100*time.Millisecond {
		return
	}
	*last = time.Now()

	pct := p.Percent()
	prefix := ""
	if p.QueueTotal > 0 {
		prefix = fmt.Sprintf("대기열[%d/%d] ", p.QueueIndex, p.QueueTotal)
	}
	resumed := ""
	if p.Resumed {
		resumed = " (이어받기)"
	}
	text := fmt.Sprintf("%s[%d/%d] %s  %s / %s%s", prefix, p.Index, p.Total, p.Name,
		humanBytes(p.OverallDone), humanBytes(p.OverallTotal), resumed)
	if p.Complete {
		text = fmt.Sprintf("%s완료 [%d/%d] %s%s", prefix, p.Index, p.Total, p.Name, resumed)
	}
	u.mw.Synchronize(func() {
		bar.SetValue(pct)
		info.SetText(text)
	})
}

// ---- 파일/폴더 선택 ----

func (u *transferUI) onPickFile() {
	dlg := &walk.FileDialog{Title: "전송할 파일 선택"}
	if ok, err := dlg.ShowOpen(u.mw); err != nil {
		u.log("파일 선택 오류: " + err.Error())
	} else if ok {
		u.filePath.SetText(dlg.FilePath)
	}
}

func (u *transferUI) onPickSendFolder() {
	dlg := &walk.FileDialog{Title: "전송할 폴더 선택"}
	if ok, err := dlg.ShowBrowseFolder(u.mw); err != nil {
		u.log("폴더 선택 오류: " + err.Error())
	} else if ok {
		u.filePath.SetText(dlg.FilePath)
	}
}

func (u *transferUI) onPickSaveDir() {
	dlg := &walk.FileDialog{Title: "저장 폴더 선택"}
	if ok, err := dlg.ShowBrowseFolder(u.mw); err != nil {
		u.log("폴더 선택 오류: " + err.Error())
	} else if ok {
		u.saveDir.SetText(dlg.FilePath)
	}
}

// 저장 폴더 경로.
//
// 예전에는 mw.Synchronize 로 감싸 값을 받아오려 했는데, walk 의 Synchronize 는
// 비동기(post)라 그 블록이 나중에 실행된다 — 즉 s 는 항상 빈 문자열이었고 저장
// 폴더는 늘 기본값으로 떨어졌다. 이 함수는 UI 스레드(핸들러)에서만 불리므로
// 그냥 바로 읽는다.
func (u *transferUI) saveDirPath() string {
	s := strings.TrimSpace(u.saveDir.Text())
	if s == "" {
		s = defaultSaveDir()
	}
	return s
}

// ---- 터널 연결 ----

// 자동 연결: 창이 뜨면 사람이 아무것도 누르지 않아도 DeskHop CDC 포트를 찾아
// 터널을 열고, 상대편이 나타날 때까지 HELLO 를 계속 보낸다. 상대도 이 프로그램을
// 실행하면 그 순간 자동으로 맞물린다(양쪽이 대칭으로 HELLO 를 보내므로 순서 무관).
// 버튼은 "자동 연결 끄기/켜기" 용도로만 남는다.

// 자동 연결 재시도 간격. 포트가 없거나 장치가 뽑힌 뒤 다시 꽂히는 것을
// 이 주기로 확인한다(사람이 새로고침을 누를 필요 없음).
const autoRetryInterval = 700 * time.Millisecond

// startAutoTunnel 은 자동 연결을 켜고 감시 고루틴을 띄운다. UI 스레드에서 호출한다.
func (u *transferUI) startAutoTunnel() {
	atomic.StoreInt32(&u.autoOn, 1)
	u.tunnelBtn.SetText("자동 연결 끄기")
	u.log("자동 연결: DeskHop CDC 포트를 찾는 중…")
	go u.autoSupervisor()
}

// autoSupervisor 는 주기적으로 UI 스레드에서 autoTick 을 돌린다(위젯은 UI 스레드에서만).
func (u *transferUI) autoSupervisor() {
	for {
		time.Sleep(autoRetryInterval)
		u.mw.Synchronize(u.autoTick)
	}
}

// autoTick 은 자동 연결 점검 1회. UI 스레드에서 실행된다.
func (u *transferUI) autoTick() {
	if atomic.LoadInt32(&u.autoOn) == 0 {
		return
	}
	u.tunnelMu.Lock()
	busy := u.tunnel != nil || u.connecting != nil
	u.tunnelMu.Unlock()
	if busy {
		return
	}

	port := u.autoPort()
	if port == "" {
		if !u.missingLogged {
			u.log("DeskHop CDC 포트를 찾을 수 없습니다 — 보드 연결을 기다리는 중입니다.")
			u.missingLogged = true
		}
		return
	}
	u.missingLogged = false
	u.startTunnelConnect(port)
}

// autoPort 는 자동 연결에 쓸 COM 포트를 정한다. 콤보에 사람이 골라둔(또는 지난번에
// 잡아둔) 포트가 지금도 있으면 그것을 쓰고, 아니면 USB 열거에서 DeskHop 를 찾는다.
func (u *transferUI) autoPort() string {
	ports := listComPorts()
	if len(ports) == 0 {
		return ""
	}

	if cur := strings.TrimSpace(u.portCombo.Text()); cur != "" {
		for _, p := range ports {
			if strings.EqualFold(p, cur) {
				return p
			}
		}
	}

	if p, ok := findDeskHopPort(); ok {
		for _, q := range ports {
			if strings.EqualFold(q, p) {
				u.portCombo.SetText(q)
				return q
			}
		}
	}
	return ""
}

// 버튼: 자동 연결을 끄거나 다시 켠다(연결 자체는 기본값으로 자동).
func (u *transferUI) onTunnelConnect() {
	if atomic.LoadInt32(&u.autoOn) != 0 {
		atomic.StoreInt32(&u.autoOn, 0)
		u.disconnectTunnel()
		u.tunnelBtn.SetText("자동 연결 켜기")
		u.log("자동 연결을 껐습니다. (다시 켜면 자동으로 연결됩니다)")
		return
	}
	atomic.StoreInt32(&u.autoOn, 1)
	u.tunnelBtn.SetText("자동 연결 끄기")
	u.log("자동 연결을 켰습니다 — DeskHop CDC 포트를 찾는 중입니다.")
}

// 연결 해제: 연결 중/시도 중인 인스턴스를 모두 닫고 UI 상태를 되돌린다.
func (u *transferUI) disconnectTunnel() {
	u.tunnelMu.Lock()
	cur := u.tunnel
	con := u.connecting
	u.tunnel = nil
	u.connecting = nil
	u.tunnelMu.Unlock()

	if cur != nil {
		cur.Close()
	}
	if con != nil && con != cur {
		con.Close() // 연결 대기 루프를 중단시킨다
	}

	u.mw.Synchronize(func() {
		u.tunnelRole.SetText("역할: (미연결)")
		u.sendBar.SetValue(0)
		u.recvBar.SetValue(0)
		u.sendInfo.SetText("")
		u.recvInfo.SetText("")
	})
	u.log("CDC 터널 연결을 해제했습니다.")
}

// 이 창의 보드 역할과 상대 보드 역할을 라벨에 표시한다.
func (u *transferUI) updateRoleLabel(t *Tunnel) {
	local, peer := t.Roles()
	txt := fmt.Sprintf("역할: 이 창=%s · 상대=%s", sideName(local), sideName(peer))
	if local != "" && local == peer {
		txt += "  ⚠ 양쪽이 같은 역할(자동 판정 확인 필요)"
	}
	u.mw.Synchronize(func() { u.tunnelRole.SetText(txt) })
}

// 연결된 동안 역할 라벨을 주기적으로 갱신한다(상대 역할이 조금 늦게 올 수 있음).
func (u *transferUI) watchRoles(t *Tunnel) {
	tick := time.NewTicker(500 * time.Millisecond)
	defer tick.Stop()
	for range tick.C {
		u.tunnelMu.Lock()
		cur := u.tunnel
		u.tunnelMu.Unlock()
		if cur != t {
			return
		}
		u.updateRoleLabel(t)
	}
}

// startTunnelConnect 는 포트를 열고 상대편이 나타날 때까지(무기한) HELLO 를
// 보내는 세션을 시작한다. 실제 연결은 백그라운드 고루틴에서 진행된다.
// 반환값 false 는 "이미 연결/전송 중" 또는 빈 포트.
func (u *transferUI) startTunnelConnect(port string) bool {
	port = strings.TrimSpace(port)
	if port == "" {
		return false
	}
	if !atomic.CompareAndSwapInt32(&u.tunnelBusy, 0, 1) {
		return false
	}
	saveDir := u.saveDirPath()
	u.log("CDC 터널 연결 시도: " + port + " — 상대편 Transfer 가 실행되면 자동으로 이어집니다.")

	recvProg := func(p Progress) {
		u.updateProgress(u.recvBar, u.recvInfo, p, &u.recvLast)
	}

	go func() {
		defer atomic.StoreInt32(&u.tunnelBusy, 0)

		nt, err := NewTunnel(port, saveDir, u.log, recvProg)
		if err != nil {
			// 포트가 다른 프로그램에 잡혀 있거나 아직 열거 전이면 700ms 뒤 재시도된다.
			// 로그가 홍수나지 않도록 5초에 한 번만 남긴다.
			now := time.Now().UnixNano()
			if last := u.lastOpenFail.Load(); last == 0 || now-last > int64(5*time.Second) {
				u.lastOpenFail.Store(now)
				u.log("터널 열기 실패: " + err.Error() + " — 잠시 후 자동으로 다시 시도합니다.")
			}
			return
		}
		u.lastOpenFail.Store(0)

		// 연결 시도 중에도 해제가 가능하도록 등록해 둔다.
		u.tunnelMu.Lock()
		u.connecting = nt
		u.tunnelMu.Unlock()

		cerr := nt.ConnectWait()

		u.tunnelMu.Lock()
		u.connecting = nil
		if cerr == nil {
			u.tunnel = nt
		}
		u.tunnelMu.Unlock()

		if cerr != nil {
			nt.Close()
			// 사용자가 자동 연결을 끈 경우(수동 해제)는 오류가 아니므로 조용히 넘어간다.
			if atomic.LoadInt32(&u.autoOn) != 0 {
				u.log("터널 연결 실패: " + cerr.Error())
			}
			return
		}

		u.mw.Synchronize(func() {
			u.sendBar.SetValue(0)
			u.recvBar.SetValue(0)
			u.sendInfo.SetText("")
			u.recvInfo.SetText("")
		})
		u.log("CDC 터널 연결됨: " + port + "  (수신 대기 중, 저장 폴더: " + saveDir + ")")
		if local, _ := nt.Roles(); local == "" {
			u.log("역할 배너를 받지 못했습니다 — 양쪽 펌웨어를 새 버전으로 재플래시했는지 확인하세요.")
		}
		u.updateRoleLabel(nt)
		go u.watchRoles(nt)
		go u.watchTunnel(nt)
	}()
	return true
}

// watchTunnel 은 세션이 끊길 때(장치 분리·오류·수동 해제) 상태를 되돌리고,
// 자동 연결이 켜져 있으면 다시 포트를 찾아 재연결하게 둔다.
func (u *transferUI) watchTunnel(t *Tunnel) {
	<-t.Done()

	u.tunnelMu.Lock()
	wasCurrent := u.tunnel == t
	if wasCurrent {
		u.tunnel = nil
	}
	u.tunnelMu.Unlock()

	u.mw.Synchronize(func() {
		u.recvBar.SetValue(0)
		u.recvInfo.SetText("")
		u.tunnelRole.SetText("역할: (미연결)")
	})
	if wasCurrent && atomic.LoadInt32(&u.autoOn) != 0 {
		u.log("CDC 연결이 끊겼습니다 — 자동으로 다시 연결합니다 (포트를 다시 찾는 중)")
	}
}

// ---- 취소 채널 관리 ----
func (u *transferUI) beginCancel() chan struct{} {
	u.cancelMu.Lock()
	defer u.cancelMu.Unlock()
	u.cancelCh = make(chan struct{})
	return u.cancelCh
}

func (u *transferUI) doCancel() {
	u.cancelMu.Lock()
	ch := u.cancelCh
	u.cancelMu.Unlock()
	if ch != nil {
		select {
		case <-ch:
		default:
			close(ch)
		}
	}
}

func (u *transferUI) onQueueCancel() {
	u.doCancel()
	u.log("전송 취소를 요청했습니다. (부분 파일은 이어받기용으로 보존)")
}

// ---- 전송 대기열 ----
func (u *transferUI) queueRefresh() {
	items := make([]string, len(u.queue))
	for i, p := range u.queue {
		items[i] = fmt.Sprintf("%d) %s", i+1, p)
	}
	u.queueList.SetModel(items)
	if u.queueInfo != nil {
		u.queueInfo.SetText(fmt.Sprintf("대기열 %d개", len(u.queue)))
	}
}

func (u *transferUI) onQueueAdd() {
	path := strings.TrimSpace(u.filePath.Text())
	if path == "" {
		u.log("먼저 보낼 파일/폴더를 선택하세요.")
		return
	}
	u.queue = append(u.queue, path)
	u.queueRefresh()
	u.log("대기열에 추가: " + path)
}

func (u *transferUI) onQueueRemove() {
	i := u.queueList.CurrentIndex()
	if i < 0 || i >= len(u.queue) {
		return
	}
	u.queue = append(u.queue[:i], u.queue[i+1:]...)
	u.queueRefresh()
}

func (u *transferUI) onQueueClear() {
	u.queue = nil
	u.queueRefresh()
}

func (u *transferUI) onQueueSend() {
	u.tunnelMu.Lock()
	t := u.tunnel
	u.tunnelMu.Unlock()
	if t == nil {
		u.log("터널이 아직 연결되지 않았습니다 — 상대편 Transfer 실행을 기다리는 중입니다.")
		return
	}
	if len(u.queue) == 0 {
		u.log("대기열이 비어 있습니다.")
		return
	}
	if !atomic.CompareAndSwapInt32(&u.tunnelBusy, 0, 1) {
		u.log("이미 전송 중입니다.")
		return
	}

	items := append([]string(nil), u.queue...)
	cancel := u.beginCancel()

	go func() {
		defer atomic.StoreInt32(&u.tunnelBusy, 0)
		var remaining []string
		cancelled := false
		for i, path := range items {
			if isCancelled(cancel) {
				remaining = append(remaining, items[i:]...)
				cancelled = true
				break
			}
			u.log(fmt.Sprintf("대기열 [%d/%d] 시작: %s", i+1, len(items), filepath.Base(filepath.Clean(path))))
			err := t.SendPath(path, cancel, i+1, len(items), func(p Progress) {
				u.updateProgress(u.sendBar, u.sendInfo, p, &u.sendLast)
			})
			if err != nil {
				if errors.Is(err, ErrCancelled) {
					remaining = append(remaining, items[i:]...)
					cancelled = true
					break
				}
				u.log("실패: " + path + " — " + err.Error())
				remaining = append(remaining, path) // 실패 항목은 유지하고 계속
				continue
			}
			u.log("완료: " + path)
		}
		u.mw.Synchronize(func() {
			u.queue = remaining
			u.queueRefresh()
			if len(remaining) == 0 {
				u.sendBar.SetValue(100)
			}
		})
		if cancelled {
			u.log(fmt.Sprintf("대기열 취소 — 남은 항목 %d개", len(remaining)))
		} else if len(remaining) == 0 {
			u.log("대기열 전송 완료")
		} else {
			u.log(fmt.Sprintf("대기열 종료 — 실패/남은 항목 %d개", len(remaining)))
		}
	}()
}

// 터널로 파일/폴더를 즉시 전송한다 (수신 중에도 가능, 전이중).
func (u *transferUI) onTunnelSendFile() {
	u.tunnelMu.Lock()
	t := u.tunnel
	u.tunnelMu.Unlock()

	if t == nil {
		u.log("터널이 아직 연결되지 않았습니다 — 상대편 Transfer 실행을 기다리는 중입니다.")
		return
	}
	path := strings.TrimSpace(u.filePath.Text())
	if path == "" {
		u.log("전송할 파일/폴더를 선택하세요.")
		return
	}
	if !atomic.CompareAndSwapInt32(&u.tunnelBusy, 0, 1) {
		u.log("이미 전송 중입니다.")
		return
	}
	cancel := u.beginCancel()

	go func() {
		defer atomic.StoreInt32(&u.tunnelBusy, 0)
		u.log("터널 전송 시작: " + filepath.Base(filepath.Clean(path)))
		err := t.SendPath(path, cancel, 0, 0, func(p Progress) {
			u.updateProgress(u.sendBar, u.sendInfo, p, &u.sendLast)
		})
		if err != nil {
			if errors.Is(err, ErrCancelled) {
				u.log("전송 취소됨 (부분 파일은 이어받기용으로 보존)")
				return
			}
			u.log("터널 전송 실패: " + err.Error())
			return
		}
		u.mw.Synchronize(func() { u.sendBar.SetValue(100) })
		u.log("터널 전송 완료: " + filepath.Base(filepath.Clean(path)))
	}()
}
