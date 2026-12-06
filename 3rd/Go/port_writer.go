package main

// -----------------------------------------------------------------------------
//  포트 어댑터 (Writer / Transfer 두 빌드가 함께 씀)
//
//  KeyTyper.go 의 cdcPort 는 메서드가 소문자(write/read/close)라서
//  internal/writer 의 Port 인터페이스(Write/Read)를 만족하지 않는다. 얇은
//  래퍼로 연결한다.
//
//  빌드 태그가 없으므로 KeyTyper.exe / Transfer.exe / Writer.exe 모두에 들어간다.
//  (예전에는 writer_ui.go 안에 있었는데, Transfer 에도 '보드 USB 메모리' 목적지를
//   넣으면서 두 빌드가 같이 쓰게 되어 여기로 옮겼다.)
// -----------------------------------------------------------------------------

type writerPort struct {
	p *cdcPort
}

func (w writerPort) Write(b []byte) error {
	if len(b) == 0 {
		return nil
	}
	return w.p.write(b)
}

func (w writerPort) Read(b []byte) (int, error) {
	if len(b) == 0 {
		return 0, nil
	}
	return w.p.read(b)
}
