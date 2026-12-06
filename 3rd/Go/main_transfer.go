package main

// =============================================================================
//  Transfer — DeskHop CDC 파일 전송 GUI + CLI
//
//  DeskHop 의 CDC 포트는 이 프로그램 하나가 전부 쓴다. 키 주입(KeyTyper)과 보드
//  USB 메모리 기록(Writer)은 펌웨어 쪽과 함께 제거됐고, 남은 것은 PC ↔ PC 파일
//  전송(CDC 터널)과 그 헤드리스 CLI 뿐이다.
//
//      go build -ldflags "-H=windowsgui" -o Transfer.exe .
// =============================================================================

import (
	"os"

	. "github.com/lxn/walk/declarative"
)

func main() {
	// 헤드리스 CLI:
	//   Transfer tunnel send|recv ...   상대 PC 로/에서
	if len(os.Args) >= 2 {
		switch os.Args[1] {
		case "tunnel":
			attachParentConsole()
			os.Exit(runTunnelCLI(os.Args[2:]))
		}
	}
	hideStrayConsole()
	runTransfer()
}

func runTransfer() {
	u := &transferUI{}

	err := MainWindow{
		AssignTo: &u.mw,
		Title:    "Transfer — DeskHop CDC 파일 전송",
		Size:     Size{920, 660},
		MinSize:  Size{720, 480},
		Layout:   VBox{},
		Children: []Widget{
			Label{Text: "COM 포트 (DeskHop CDC 포트를 선택하세요):"},
			Composite{
				Layout: HBox{},
				Children: []Widget{
					ComboBox{AssignTo: &u.portCombo, Editable: true, Model: []string{}, MinSize: Size{140, 0}},
					PushButton{AssignTo: &u.refreshBtn, Text: "포트 새로고침", OnClicked: u.refreshPorts},
					PushButton{AssignTo: &u.tunnelBtn, Text: "CDC 터널 연결", OnClicked: u.onTunnelConnect},
					CheckBox{AssignTo: &u.waitPeer, Text: "연결 대기 (상대편을 기다림)", OnClicked: u.onWaitPeerToggle},
					Label{AssignTo: &u.tunnelRole, Text: "역할: (미연결)"},
				},
			},

			Label{Text: "보낼 파일 / 폴더:"},
			Composite{
				Layout: HBox{},
				Children: []Widget{
					LineEdit{AssignTo: &u.filePath, MinSize: Size{260, 0}},
					PushButton{Text: "파일 선택", OnClicked: u.onPickFile},
					PushButton{Text: "폴더 선택", OnClicked: u.onPickSendFolder},
					PushButton{Text: "전송", OnClicked: u.onTunnelSendFile},
				},
			},

			Label{Text: "대기열 (여러 파일/폴더를 순서대로 전송):"},
			Composite{
				Layout: HBox{},
				Children: []Widget{
					PushButton{Text: "대기열에 추가", OnClicked: u.onQueueAdd},
					PushButton{Text: "선택 제거", OnClicked: u.onQueueRemove},
					PushButton{Text: "대기열 비우기", OnClicked: u.onQueueClear},
					PushButton{Text: "대기열 전송 시작", OnClicked: u.onQueueSend},
					PushButton{Text: "전송 취소", OnClicked: u.onQueueCancel},
					Label{AssignTo: &u.queueInfo, Text: "대기열 0개"},
				},
			},
			ListBox{AssignTo: &u.queueList, MinSize: Size{0, 90}},

			Composite{
				Layout: HBox{},
				Children: []Widget{
					Label{Text: "전송 진행:"},
					ProgressBar{AssignTo: &u.sendBar, MaxValue: 100, MinSize: Size{240, 0}},
					Label{AssignTo: &u.sendInfo, MinSize: Size{420, 0}},
				},
			},
			Composite{
				Layout: HBox{},
				Children: []Widget{
					Label{Text: "수신 진행:"},
					ProgressBar{AssignTo: &u.recvBar, MaxValue: 100, MinSize: Size{240, 0}},
					Label{AssignTo: &u.recvInfo, MinSize: Size{420, 0}},
				},
			},

			Composite{
				Layout: HBox{},
				Children: []Widget{
					Label{Text: "저장 폴더 (수신 자동 저장):"},
					LineEdit{AssignTo: &u.saveDir, MinSize: Size{260, 0}},
					PushButton{Text: "폴더 선택", OnClicked: u.onPickSaveDir},
				},
			},

			Label{Text: "상태 로그:"},
			TextEdit{AssignTo: &u.result, ReadOnly: true, VScroll: true, MinSize: Size{0, 170}},
		},
	}.Create()
	if err != nil {
		panic(err)
	}

	u.refreshPorts()
	u.queueRefresh()
	u.saveDir.SetText(defaultSaveDir())

	u.mw.Run()
}
