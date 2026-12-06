//go:build transfer

package main

// =============================================================================
//  Transfer CLI — '보드 USB 메모리' 목적지
//
//      Transfer.exe stick --port COM7 [--dir backup] [--resume=false] <경로...>
//
//  터널쪽 CLI 는 tunnel.go 의 runTunnelCLI(= "Transfer tunnel send ...") 가
//  담당한다. 여기 것은 GUI 없이 스틱으로 바로 보내는 용도다(예약 작업/스크립트).
// =============================================================================

import (
	"flag"
	"fmt"
	"os"
	"strings"
	"time"
)

func runStickCLI(args []string) int {
	fs := flag.NewFlagSet("stick", flag.ContinueOnError)
	port := fs.String("port", "", "DeskHop CDC 포트 (예: COM7). 생략하면 마지막 COM 포트를 씀")
	dir := fs.String("dir", "", "보드 메모리 안 저장 경로 (비우면 루트)")
	resume := fs.Bool("resume", true, "이미 있는 파일의 앞부분을 검사해 이어받기")
	quiet := fs.Bool("quiet", false, "진행률 출력 생략")
	fs.Usage = func() {
		fmt.Fprintf(os.Stderr, "사용법: Transfer.exe stick --port COM7 [--dir backup] <파일|폴더...>\n\n")
		fs.PrintDefaults()
	}

	if err := fs.Parse(args); err != nil {
		return 2
	}

	paths := fs.Args()
	if len(paths) == 0 {
		fs.Usage()
		return 2
	}

	p := strings.TrimSpace(*port)
	if p == "" {
		ports := listComPorts()
		if len(ports) == 0 {
			fmt.Fprintln(os.Stderr, "COM 포트를 찾지 못했습니다. --port 로 지정하세요.")
			return 1
		}
		best := ports[0]
		bestNum := -1
		for _, c := range ports {
			if n := comNumber(c); n > bestNum {
				bestNum, best = n, c
			}
		}
		p = best
		fmt.Fprintf(os.Stderr, "포트 자동 선택: %s\n", p)
	}

	logf := func(s string) {
		if !*quiet {
			fmt.Fprintln(os.Stderr, s)
		}
	}

	conn, err := openStick(p, logf)
	if err != nil {
		fmt.Fprintln(os.Stderr, "연결 실패: "+err.Error())
		return 1
	}
	defer conn.Close()
	conn.Resume = *resume

	_, desc := conn.refreshStat()
	fmt.Fprintln(os.Stderr, desc)

	cancel := make(chan struct{})
	start := time.Now()
	lastPrint := time.Time{}

	err = conn.sendPaths(paths, *dir, cancel, 0, 0, func(pr Progress) {
		if *quiet {
			return
		}
		if !pr.Complete && time.Since(lastPrint) < 500*time.Millisecond {
			return
		}
		lastPrint = time.Now()
		rate := ""
		if el := time.Since(start).Seconds(); el > 0.5 {
			rate = fmt.Sprintf("  %.2f MB/s", float64(pr.OverallDone)/1024/1024/el)
		}
		fmt.Fprintf(os.Stderr, "\r[%d/%d] %s  %s / %s%s   ",
			pr.Index, pr.Total, pr.Name,
			humanBytes(pr.OverallDone), humanBytes(pr.OverallTotal), rate)
	})
	fmt.Fprintln(os.Stderr)

	if err != nil {
		if err == ErrCancelled {
			fmt.Fprintln(os.Stderr, "취소되었습니다.")
			return 130
		}
		fmt.Fprintln(os.Stderr, "전송 실패: "+err.Error())
		return 1
	}

	fmt.Fprintf(os.Stderr, "완료 (%.1f초)\n", time.Since(start).Seconds())
	return 0
}
