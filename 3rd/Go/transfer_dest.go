//go:build transfer

package main

// =============================================================================
//  Transfer 의 두 번째 목적지 — 보드에 꽂힌 USB 메모리
//
//  예전에는 프로그램이 두 개였다.
//
//      Transfer.exe (-tags transfer) : 상대 PC 로 (DH 터널)
//      Writer.exe   (-tags writer)   : 보드 USB 메모리로 (DW)
//
//  그런데 펌웨어는 처음부터 한 binary 안에 둘 다 들어 있었고, CDC 포트에서
//  첫 두 바이트가 "DH" 인지 "DW" 인지로 갈릴 뿐이었다. 목적지는 프로그램이
//  아니라 사용자가 고르는 것이므로, Transfer 에 목적지 선택을 넣고 이 파일에서
//  그 두 번째 경로를 담당한다.
//
//  두 목적지는 같은 CDC 포트를 쓰고 openCDC() 가 포트를 배타적으로 열기 때문에
//  동시에 연결할 수는 없다. 연결할 때 목적지가 정해진다 — 미러 모드 토글 같은
//  사전 준비는 필요 없다.
// =============================================================================

import (
	"errors"
	"fmt"
	"path"
	"strings"
	"time"

	"KeyTyper/internal/writer"
)

// 목적지 종류.
type destKind int

const (
	destPeerPC destKind = iota // 상대 PC (DH 터널)
	destStick                  // 보드 USB 메모리 (DW)
)

func (d destKind) String() string {
	if d == destStick {
		return "보드 USB 메모리"
	}
	return "상대 PC"
}

// stickConn 은 CDC 포트 하나를 DW 세션으로 붙잡고 있는 상태.
type stickConn struct {
	port *cdcPort
	cli  *writer.Client
	info writer.DiskInfo

	// Resume 은 이미 있는 파일의 앞부분을 검사해 이어받을지 여부다.
	// (보드는 OPEN 단계에서 실제 오프셋과 prefix CRC 를 돌려준다.)
	Resume bool
}

// openStick 은 포트를 열고 HELLO 로 보드가 Writer 를 지원하는지 확인한 뒤
// STAT 으로 스틱 상태를 읽는다. STAT 실패는 치명적이지 않다(스틱을 아직 꽂지
// 않았을 수도 있으므로) — 파일을 보낼 때 다시 확인된다.
func openStick(port string, logf func(string)) (*stickConn, error) {
	p, err := openCDC(port)
	if err != nil {
		return nil, err
	}

	c := writer.New(writerPort{p})
	c.Logf = logf
	c.OpenTimeout = 20 * time.Second // OPEN 은 보드에서 선할당 때문에 느릴 수 있다

	if _, err := c.Hello(); err != nil {
		p.close()
		return nil, err
	}

	s := &stickConn{port: p, cli: c, Resume: true}
	info, err := c.Stat()
	if err != nil {
		logf("STAT 실패(스틱 미장착일 수 있음): " + err.Error())
	} else {
		s.info = info
	}
	return s, nil
}

func (s *stickConn) Close() {
	if s == nil {
		return
	}
	if s.port != nil {
		s.port.close()
	}
}

// refreshStat 은 디스크 상태를 다시 읽어 요약 문자열을 돌려준다.
func (s *stickConn) refreshStat() (writer.DiskInfo, string) {
	info, err := s.cli.Stat()
	if err != nil {
		return info, "디스크: 상태를 읽지 못했습니다 (" + err.Error() + ")"
	}
	s.info = info
	return info, describeDisk(info)
}

func fsTypeName(t byte) string {
	switch t {
	case writer.FSTypeFAT12:
		return "FAT12"
	case writer.FSTypeFAT16:
		return "FAT16"
	case writer.FSTypeFAT32:
		return "FAT32"
	case writer.FSTypeExfat:
		return "exFAT"
	default:
		return "없음"
	}
}

func describeDisk(info writer.DiskInfo) string {
	if !info.Mounted {
		return "디스크: (스틱 없음 / 볼륨 없음)"
	}
	label := info.Label
	if label == "" {
		label = "(라벨 없음)"
	}
	ro := ""
	if !info.Writable {
		ro = " · 쓰기 금지"
	}
	return fmt.Sprintf("디스크: %s %s · 전체 %s · 여유 %s%s",
		label, fsTypeName(info.FSType),
		humanBytes(int64(info.TotalKB)*1024), humanBytes(int64(info.FreeKB)*1024), ro)
}

// collectStickFiles 는 경로 목록(파일/폴더)을 '보낼 파일' 목록으로 펼친다.
//
// 폴더 자체는 보내지 않는다 — 보드는 OPEN 할 때 없는 상위 폴더를 알아서
// 만들어 주므로, 파일의 상대 경로만 있으면 폴더 구조가 그대로 재현된다.
// (터널 쪽은 반대편 PC 의 수신 프로그램이 폴더 항목을 따로 받아야 해서
//  tunnel.go 의 collectEntries 가 디렉터리 항목까지 만든다.)
func collectStickFiles(paths []string) ([]sendEntry, int64, error) {
	var files []sendEntry
	var total int64

	for _, p := range paths {
		entries, err := collectEntries(p)
		if err != nil {
			return nil, 0, err
		}
		for _, e := range entries {
			if e.isDir {
				continue
			}
			files = append(files, e)
			total += e.size
		}
	}
	return files, total, nil
}

// sendPaths 는 파일/폴더들을 보드의 USB 메모리에 순서대로 쓴다.
//
// cancel 이 닫히면 진행 중인 파일을 ABORT 로 끊고 ErrCancelled 를 돌려준다.
// 보드는 ABORT 에서 파일 크기를 실제로 받은 바이트까지 줄여 두므로, 다음
// 시도에서 이어받기(resume)가 그대로 동작한다.
func (s *stickConn) sendPaths(paths []string, destDir string,
	cancel <-chan struct{}, queueIndex, queueTotal int, cb func(Progress)) error {

	files, totalBytes, err := collectStickFiles(paths)
	if err != nil {
		return err
	}
	if len(files) == 0 {
		return errors.New("보낼 파일이 없습니다")
	}

	destDir = strings.Trim(strings.TrimSpace(destDir), "/")

	var completed int64

	for i, e := range files {
		if isCancelled(cancel) {
			_ = s.cli.Abort()
			return ErrCancelled
		}

		dest := e.rel
		if destDir != "" {
			dest = path.Join(destDir, e.rel)
		}

		idx := i + 1
		name := dest

		opts := writer.Options{
			Resume:   s.Resume,
			Chunk:    writer.ChunkSize,
			Cancel:   cancel,
			Attempts: 4,
			Progress: func(pr writer.Progress) {
				if cb == nil {
					return
				}
				done := int64(pr.Resumed) + pr.Sent
				cb(Progress{
					Index:        pr.Index,
					Total:        pr.Batch,
					Name:         name,
					Done:         done,
					EntryBytes:   pr.Total,
					OverallDone:  completed + done,
					OverallTotal: totalBytes,
					Complete:     pr.Complete,
					Resumed:      pr.Resumed > 0,
					QueueIndex:   queueIndex,
					QueueTotal:   queueTotal,
				})
			},
		}

		if _, err := s.cli.PutFile(e.path, dest, opts, idx, len(files)); err != nil {
			if errors.Is(err, writer.ErrCancelled) || isCancelled(cancel) {
				_ = s.cli.Abort()
				return ErrCancelled
			}
			return fmt.Errorf("%s → %s: %w", e.path, dest, err)
		}

		completed += e.size
	}

	if cb != nil {
		cb(Progress{
			Index: len(files), Total: len(files),
			Name: "", Done: totalBytes, EntryBytes: totalBytes,
			OverallDone: completed, OverallTotal: totalBytes,
			Complete:   true,
			QueueIndex: queueIndex, QueueTotal: queueTotal,
		})
	}
	return nil
}
