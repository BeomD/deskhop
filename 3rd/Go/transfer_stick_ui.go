//go:build transfer

package main

// =============================================================================
//  Transfer GUI — '보드 USB 메모리' 목적지의 UI 핸들러
//
//  transfer_dest.go 가 DW 세션(열기/닫기/전송)을 담당하고, 여기서는 그것을
//  기존 터널 UI(대기열/진행률/취소)에 붙인다.
// =============================================================================

import (
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync/atomic"
)

// dest 는 목적지 콤보박스 선택을 돌려준다. (0 = 상대 PC, 1 = 보드 USB)
func (u *transferUI) dest() destKind {
	if u.destCombo != nil && u.destCombo.CurrentIndex() == 1 {
		return destStick
	}
	return destPeerPC
}

// initDest 는 창 생성 직후 콤보박스를 '상대 PC' 로 맞춘다.
// (OnCurrentIndexChanged 가 생성 중에 먼저 불릴 수 있어 초기화 여부를 따로 둔다.)
func (u *transferUI) initDest() {
	// destInit 이 false 인 동안에는 onDestChanged 가 아무 것도 하지 않으므로
	// 창이 뜨기 전에 만들어지는 첫 인덱스 변경은 무시된다.
	u.destCombo.SetCurrentIndex(0)
	u.destInit = true
	u.applyDestUI()
}

// applyDestUI 는 목적지에 따라 버튼 글자와 안내 라벨을 바꾼다.
func (u *transferUI) applyDestUI() {
	if u.destCombo == nil || u.tunnelBtn == nil {
		return
	}
	u.tunnelMu.Lock()
	connected := u.tunnel != nil || u.stick != nil
	u.tunnelMu.Unlock()

	if u.dest() == destStick {
		if connected {
			u.tunnelBtn.SetText("보드 USB 해제")
		} else {
			u.tunnelBtn.SetText("보드 USB 연결")
		}
		if u.waitPeer != nil {
			u.waitPeer.SetVisible(false) // 대기 모드는 터널 전용
		}
		if u.saveDir != nil {
			u.saveDir.SetEnabled(false)
		}
	} else {
		if connected {
			u.tunnelBtn.SetText("CDC 터널 해제")
		} else {
			u.tunnelBtn.SetText("CDC 터널 연결")
		}
		if u.waitPeer != nil {
			u.waitPeer.SetVisible(true)
		}
		if u.saveDir != nil {
			u.saveDir.SetEnabled(true)
		}
	}
}

func (u *transferUI) onDestChanged() {
	if !u.destInit {
		return
	}
	// 연결 상태에서 목적지를 바꾸면 기존 연결을 정리한다(포트가 하나뿐).
	u.tunnelMu.Lock()
	busy := u.tunnel != nil || u.stick != nil || u.connecting != nil
	u.tunnelMu.Unlock()
	if busy {
		u.disconnectTunnel()
	}

	u.applyDestUI()

	if u.dest() == destStick {
		u.log("목적지: 보드 USB 메모리 — 스틱을 보드에 꽂고 [보드 USB 연결]을 누르세요. (수신은 없음)")
		if u.stickInfo != nil {
			u.stickInfo.SetText("디스크: (미연결)")
		}
	} else {
		u.log("목적지: 상대 PC — 반대편 PC 에서도 연결해야 전송됩니다.")
		if u.stickInfo != nil {
			u.stickInfo.SetText("디스크: —")
		}
	}
}

// stickPtr 은 현재 스틱 세션을 돌려준다(없으면 nil).
func (u *transferUI) stickPtr() *stickConn {
	u.tunnelMu.Lock()
	defer u.tunnelMu.Unlock()
	return u.stick
}

func (u *transferUI) closeStickSession() {
	u.tunnelMu.Lock()
	s := u.stick
	u.stick = nil
	u.tunnelMu.Unlock()
	if s != nil {
		s.Close()
	}
}

// onStickConnect 는 [보드 USB 연결]/[보드 USB 해제] 토글.
func (u *transferUI) onStickConnect() {
	if u.stickPtr() != nil {
		u.closeStickSession()
		u.applyDestUI()
		if u.stickInfo != nil {
			u.stickInfo.SetText("디스크: (미연결)")
		}
		u.log("보드 USB 연결을 해제했습니다.")
		return
	}

	port := strings.TrimSpace(u.portCombo.Text())
	if port == "" {
		u.log("COM 포트를 선택하세요. (DeskHop CDC 포트)")
		return
	}
	if !atomic.CompareAndSwapInt32(&u.tunnelBusy, 0, 1) {
		u.log("이미 연결 중이거나 전송 중입니다.")
		return
	}
	u.mw.Synchronize(func() { u.tunnelBtn.SetEnabled(false) })

	go func() {
		defer u.mw.Synchronize(func() { u.tunnelBtn.SetEnabled(true) })
		defer atomic.StoreInt32(&u.tunnelBusy, 0)

		u.log("보드 USB 세션 연결 시도: " + port)

		s, err := openStick(port, u.log)
		if err != nil {
			u.log("보드 USB 연결 실패: " + err.Error())
			u.log("확인: ① 펌웨어가 Writer 지원으로 빌드됐는지(DH_USB_DISK=ON, 기본값) ② 다른 프로그램이 그 포트를 잡고 있지 않은지")
			return
		}

		u.tunnelMu.Lock()
		u.stick = s
		u.tunnelMu.Unlock()

		info, desc := s.refreshStat()

		// walk 의 Synchronize 는 비동기(post)이므로, 위젯을 만지는 일은
		// 전부 여기에 모아 둔다. (applyDestUI 도 UI 스레드에서 돌아야 한다.)
		u.mw.Synchronize(func() {
			if u.stickInfo != nil {
				u.stickInfo.SetText(desc)
			}
			u.sendBar.SetValue(0)
			u.sendInfo.SetText("")
			u.applyDestUI()
		})
		u.log("보드 USB 연결됨: " + port + " — " + desc)
		if !info.Mounted {
			u.log("USB 스틱이 아직 없거나 볼륨이 없습니다. 꽂은 뒤 [디스크 상태]를 눌러 확인하세요.")
		}
	}()
}

// onStickStat 은 디스크 상태를 다시 읽는다(스틱을 꽂거나 뺀 뒤).
func (u *transferUI) onStickStat() {
	s := u.stickPtr()
	if s == nil {
		u.log("먼저 [보드 USB 연결]을 누르세요.")
		return
	}
	info, desc := s.refreshStat()
	_ = info
	if u.stickInfo != nil {
		u.stickInfo.SetText(desc)
	}
	u.log(desc)
}

// onStickEject 는 볼륨을 언마운트해 스틱을 안전하게 뺄 수 있게 한다.
func (u *transferUI) onStickEject() {
	s := u.stickPtr()
	if s == nil {
		u.log("먼저 [보드 USB 연결]을 누르세요.")
		return
	}
	if err := s.cli.Eject(); err != nil {
		u.log("EJECT 실패: " + err.Error())
		return
	}
	u.log("EJECT 완료 — 스틱을 뺄 수 있습니다. (다시 쓰려면 [디스크 상태] 또는 재연결)")
}

// onStickSendFile 은 현재 입력한 파일/폴더 하나를 보드 USB 로 보낸다.
func (u *transferUI) onStickSendFile() {
	s := u.stickPtr()
	if s == nil {
		u.log("먼저 [보드 USB 연결]을 누르세요.")
		return
	}
	p := strings.TrimSpace(u.filePath.Text())
	if p == "" {
		u.log("전송할 파일/폴더를 선택하세요.")
		return
	}
	if !atomic.CompareAndSwapInt32(&u.tunnelBusy, 0, 1) {
		u.log("이미 전송 중입니다.")
		return
	}

	destDir := strings.TrimSpace(u.stickDir.Text())
	cancel := u.beginCancel()

	go func() {
		defer atomic.StoreInt32(&u.tunnelBusy, 0)
		u.log("보드 USB 전송 시작: " + filepath.Base(filepath.Clean(p)))

		err := s.sendPaths([]string{p}, destDir, cancel, 0, 0, func(pr Progress) {
			u.updateProgress(u.sendBar, u.sendInfo, pr, &u.sendLast)
		})
		if err != nil {
			if errors.Is(err, ErrCancelled) {
				u.log("전송 취소됨 (부분 파일은 보존되어 다음에 이어받기 가능)")
				return
			}
			u.log("보드 USB 전송 실패: " + err.Error())
			return
		}
		u.mw.Synchronize(func() { u.sendBar.SetValue(100) })
		u.log("보드 USB 전송 완료: " + filepath.Base(filepath.Clean(p)))
	}()
}

// onStickQueueSend 는 대기열을 보드 USB 로 순서대로 보낸다.
func (u *transferUI) onStickQueueSend() {
	s := u.stickPtr()
	if s == nil {
		u.log("먼저 [보드 USB 연결]을 누르세요.")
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
	destDir := strings.TrimSpace(u.stickDir.Text())
	cancel := u.beginCancel()

	go func() {
		defer atomic.StoreInt32(&u.tunnelBusy, 0)

		var remaining []string
		cancelled := false

		for i, p := range items {
			if isCancelled(cancel) {
				remaining = append(remaining, items[i:]...)
				cancelled = true
				break
			}
			u.log(fmt.Sprintf("대기열 [%d/%d] 시작(보드 USB): %s",
				i+1, len(items), filepath.Base(filepath.Clean(p))))

			err := s.sendPaths([]string{p}, destDir, cancel, i+1, len(items), func(pr Progress) {
				u.updateProgress(u.sendBar, u.sendInfo, pr, &u.sendLast)
			})
			if err != nil {
				if errors.Is(err, ErrCancelled) || isCancelled(cancel) {
					remaining = append(remaining, items[i:]...)
					cancelled = true
					break
				}
				u.log("실패: " + p + " — " + err.Error())
				remaining = append(remaining, p)
				continue
			}
			u.log("완료: " + p)
		}

		u.mw.Synchronize(func() {
			u.queue = remaining
			u.queueRefresh()
			if len(remaining) == 0 {
				u.sendBar.SetValue(100)
			}
		})

		switch {
		case cancelled:
			u.log(fmt.Sprintf("대기열 취소 — 남은 항목 %d개", len(remaining)))
		case len(remaining) == 0:
			u.log("대기열 전송 완료 (보드 USB)")
		default:
			u.log(fmt.Sprintf("대기열 종료 — 실패/남은 항목 %d개", len(remaining)))
		}
	}()
}

// 대기열 전송 버튼이 목적지에 따라 갈리도록 transfer_ui.go 의 onQueueSend 를 감싼다.
func (u *transferUI) dispatchQueueSend() {
	if u.dest() == destStick {
		u.onStickQueueSend()
		return
	}
	u.onQueueSend()
}

