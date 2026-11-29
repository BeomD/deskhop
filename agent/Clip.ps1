#Requires -Version 5.1
<#
    DeskHop 클립보드 공유 에이전트  (트레이 상주 / GUI 없음)

    두 PC 에 각각 하나씩 띄우면, DeskHop 보드의 UART 링크를 통해
    한쪽 클립보드의 텍스트가 반대편 클립보드로 자동 복사됩니다.

    기존 Transfer.exe(Go)와는 별개의 프로그램이며, 동시에 실행할 수 없습니다.
    COM 포트를 배타 점유하기 때문입니다(자세한 내용은 README.md).

    이 파일 하나로 설치·실행·상태·제거를 모두 한다. PC 마다 이 파일만 있으면 된다.

        powershell -ExecutionPolicy Bypass -File .\Clip.ps1             # 실행 (기본)
        powershell -ExecutionPolicy Bypass -File .\Clip.ps1 -Install    # 시작 메뉴 등록 (PC 당 1회)
        powershell -ExecutionPolicy Bypass -File .\Clip.ps1 -Status     # 실행 중인지 + 최근 로그
        powershell -ExecutionPolicy Bypass -File .\Clip.ps1 -Uninstall  # 종료 + 바로가기 삭제

    끄기: 트레이 아이콘 우클릭 → 종료

    전역 단축키 (기본):
        Ctrl+C   이 PC 에서 복사한 내용을 상대에게 보낸다
        Ctrl+V   상대의 클립보드를 가져와 이 PC 에 붙여넣는다

    Ctrl+C/V 는 '앱 몫' 조합이다. RegisterHotKey 로 가로채면 앱이 키를 못 받으므로,
    이 에이전트는 누른 조합을 그대로 앱에 주입해서 복사/붙여넣기를 유지한다.
    자세한 원리와 한계는 agent/README.md 의 '단축키' 절 참고.
      바꾸려면 -CopyKey / -PasteKey, 끄려면 -NoHotkeys.

    진단:
        .\Clip.ps1 -SelfTest          # 프레이밍/CRC 자체 검사
        .\Clip.ps1 -ProbeHotkeys      # 이 PC 에서 비어 있는 단축키 조합 찾기
        .\Clip.ps1 -NoTray -Verbose   # 콘솔 모드로 동작 확인
#>
[CmdletBinding()]
param(
    # COM 포트를 직접 지정(생략하면 #ROLE 배너로 자동 탐색)
    [string]$Port = '',

    # CDC 라인레이트. CDC 는 가상이지만 usbser.sys 의 페이싱에 영향을 준다.
    [int]$Baud = 921600,

    # 클립보드 동기화 상한(KB). 초과분은 전송하지 않는다(UART 대역 보호).
    [int]$MaxKb = 32,

    # 클립보드 폴링 주기(ms)
    [int]$PollMs = 250,

    # 시작 시점에 이미 복사되어 있던 내용을 상대에게 밀어넣지 않는다.
    # '켜자마자 상대 클립보드가 덮어써지는' 사고를 막기 위한 기본값이다.
    [switch]$SendCurrent,

    # 트레이 없이 콘솔에서만 동작
    [switch]$NoTray,

    # 전역 단축키를 쓰지 않는다
    [switch]$NoHotkeys,

    # 가로챈 조합을 앱에 되돌려 주지 않는다. Ctrl+C/V 같은 조합이면 그 앱에서
    # 복사/붙여넣기가 동작하지 않으므로, 왜 있는지 모르겠으면 켜지 말 것.
    [switch]$NoKeyReplay,

    # 단축키 조합. 기본값은 그냥 Ctrl+C / Ctrl+V 다.
    #
    # 이것들은 원래 '앱이 쓰는' 조합이라 전역으로 가로채면 앱이 키를 못 받는다.
    # 그래서 이 에이전트는 가로챈 조합을 SendInput 으로 되돌려 주고(-NoKeyReplay
    # 로 끌 수 있다), 그 사이에 클립보드를 주고받는다.
    # RegisterHotKey 는 수식키의 좌/우를 구분하지 못한다.
    [string]$CopyKey = 'Ctrl+C',
    [string]$PasteKey = 'Ctrl+V',

    # 프레이밍/CRC 자체 검사만 수행하고 종료
    [switch]$SelfTest,

    # 이 PC 에서 비어 있는 단축키 조합을 훑어보고 종료
    [switch]$ProbeHotkeys,

    # ---- 설치/관리 (에이전트를 띄우지 않고 이것만 하고 끝난다) ----

    # 시작 메뉴 바로가기 설치. 바로가기는 이 파일 자신을 가리킨다.
    [switch]$Install,

    # -Install 과 함께: 바탕화면에도 바로가기
    [switch]$Desktop,

    # -Install 과 함께: 로그온 자동 실행 등록 (기본 아님)
    [switch]$Autostart,

    # 실행 중인 에이전트를 종료하고 바로가기를 모두 삭제
    [switch]$Uninstall,

    # -Uninstall 과 함께: %LOCALAPPDATA%\DeskHopClip 도 삭제
    [switch]$Purge,

    # 실행 여부와 최근 로그만 출력
    [switch]$Status
)

$ErrorActionPreference = 'Stop'

# =============================================================================
#  상수 / 상태
# =============================================================================

# 와이어 프로토콜 (3rd/Go/tunnel.go 와 동일한 프레임)
#   "DH" | type(1) | flags(1) | len(4 LE) | payload | crc32(4 LE)
#   crc32 는 type/flags/len/payload 전체를 덮는다.
$script:TUN_HELLO     = [byte]0x01
$script:TUN_HELLO_ACK = [byte]0x02
$script:TUN_BYE       = [byte]0x03   # 정상 종료 통보(상대 즉시 회색 전환)
$script:TUN_CLIP_TEXT = [byte]0x20   # 이 에이전트가 정의한 타입(Go 앱에는 없음)
$script:TUN_CLIP_REQ  = [byte]0x21   # '지금 클립보드 보내줘' 요청(단축키/수동)

$script:ROLE_UNKNOWN = [byte]0xFF
$script:ROLE_A       = [byte]0
$script:ROLE_B       = [byte]1

$script:AppRoot   = Join-Path $env:LOCALAPPDATA 'DeskHopClip'
$script:LogPath   = Join-Path $script:AppRoot 'agent.log'
$script:PortPath  = Join-Path $script:AppRoot 'lastport.txt'

$script:MaxBytes = $MaxKb * 1024
$script:PollMs   = [Math]::Max(100, $PollMs)

$script:port          = $null      # System.IO.Ports.SerialPort
$script:parser        = $null      # DeskHop.Parser
$script:myRole        = $script:ROLE_UNKNOWN
$script:peerRole      = $script:ROLE_UNKNOWN
$script:myOrigin      = [byte]1    # 에코 루프 방지용 송신자 ID
$script:connected     = $false
$script:syncEnabled   = $true
$script:quit          = $false
$script:reenumerate   = $false
$script:lastText      = $null      # 마지막으로 관찰/적용한 클립보드 텍스트
$script:lastCore      = $null      # 위 값의 꼬리 개행 제거본(비교 전용)
$script:suppressText  = $null      # 원격에서 적용한 텍스트(에코 금지)
$script:lastPeerSeen  = [DateTime]::MinValue
$script:lastHelloAck  = [DateTime]::MinValue
$script:lastBalloon   = [DateTime]::MinValue
$script:icons         = @{}
$script:ni            = $null
$script:statusItem    = $null
$script:syncItem      = $null
$script:hk            = $null      # DeskHop.HotkeyForm (숨김 창. WM_HOTKEY 수신)
$script:hkCopySpec    = $null
$script:hkPasteSpec   = $null
$script:hkEnabled     = $false
$script:hkItem        = $null
$script:hkSuppress    = $false
$script:hkError       = ''
$script:pendingPull   = $false     # 단축키 '가져오기' 로 요청하고 응답을 기다리는 중
$script:pullDeadline  = [DateTime]::MinValue

# 단축키가 키를 가로챈 뒤 앱에 되돌려 주는 동작(-NoKeyReplay 로 끈다)
$script:keyReplay     = -not $NoKeyReplay
$script:copyDue       = [DateTime]::MinValue   # 복사 되돌림 후 '이때 클립보드를 읽는다'
$script:pendingPaste  = $false     # Ctrl+V 를 붙여넣기까지 미뤄 둔 상태
$script:pasteDeadline = [DateTime]::MinValue

$script:HeartbeatMs   = 2000       # HELLO 주기
$script:PeerTimeoutMs = 6000       # 이 시간 동안 피어가 조용하면 끊김으로 간주

# =============================================================================
#  네이티브 헬퍼 (C#) — 프레이밍/CRC 는 핫패스이고 바이트 단위라
#  PowerShell 루프로는 너무 느리다. 정책/UI 는 전부 PowerShell 에 둔다.
# =============================================================================

$script:CSharpSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace DeskHop
{
    public static class Crc32
    {
        static readonly uint[] Table = Build();

        static uint[] Build()
        {
            var t = new uint[256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int k = 0; k < 8; k++)
                    c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
                t[i] = c;
            }
            return t;
        }

        public static uint Compute(byte[] data, int offset, int count)
        {
            uint c = 0xFFFFFFFFu;
            for (int i = 0; i < count; i++)
                c = Table[(c ^ data[offset + i]) & 0xFF] ^ (c >> 8);
            return c ^ 0xFFFFFFFFu;
        }
    }

    public static class Codec
    {
        public const int MaxPayload = 1048576;

        public static byte[] Encode(byte type, byte flags, byte[] payload)
        {
            int len = (payload == null) ? 0 : payload.Length;
            var buf = new byte[8 + len + 4];
            buf[0] = (byte)'D';
            buf[1] = (byte)'H';
            buf[2] = type;
            buf[3] = flags;
            buf[4] = (byte)(len & 0xFF);
            buf[5] = (byte)((len >> 8) & 0xFF);
            buf[6] = (byte)((len >> 16) & 0xFF);
            buf[7] = (byte)((len >> 24) & 0xFF);
            if (len > 0) Buffer.BlockCopy(payload, 0, buf, 8, len);

            uint crc = Crc32.Compute(buf, 2, 6 + len);
            int p = 8 + len;
            buf[p]     = (byte)(crc & 0xFF);
            buf[p + 1] = (byte)((crc >> 8) & 0xFF);
            buf[p + 2] = (byte)((crc >> 16) & 0xFF);
            buf[p + 3] = (byte)((crc >> 24) & 0xFF);
            return buf;
        }
    }

    public sealed class Frame
    {
        public byte Type;
        public byte Flags;
        public byte[] Payload;
    }

    public sealed class Parser
    {
        readonly List<byte> acc = new List<byte>(65536);

        public int Buffered { get { return acc.Count; } }

        public void Append(byte[] b, int count)
        {
            for (int i = 0; i < count; i++) acc.Add(b[i]);
        }

        public void Clear() { acc.Clear(); }

        // 완성된 프레임 하나를 꺼낸다. 없으면 null.
        // 매직이 아닌 바이트(예: "#ROLE:A\n" 배너)는 자동으로 버려진다.
        public Frame TryPop()
        {
            while (true)
            {
                int start = -1;
                for (int i = 0; i + 1 < acc.Count; i++)
                {
                    if (acc[i] == (byte)'D' && acc[i + 1] == (byte)'H') { start = i; break; }
                }
                if (start < 0)
                {
                    int drop = (acc.Count > 0) ? acc.Count - 1 : 0;
                    if (drop > 0) acc.RemoveRange(0, drop);
                    return null;
                }
                if (start > 0) acc.RemoveRange(0, start);
                if (acc.Count < 12) return null;

                int len = acc[4] | (acc[5] << 8) | (acc[6] << 16) | (acc[7] << 24);
                if (len < 0 || len > Codec.MaxPayload) { acc.RemoveRange(0, 1); continue; }

                int total = 8 + len + 4;
                if (acc.Count < total) return null;

                int bodyLen = 6 + len;
                var body = new byte[bodyLen];
                acc.CopyTo(2, body, 0, bodyLen);

                uint want = (uint)(acc[8 + len] | (acc[9 + len] << 8) | (acc[10 + len] << 16) | (acc[11 + len] << 24));
                if (Crc32.Compute(body, 0, bodyLen) != want)
                {
                    acc.RemoveRange(0, 1);
                    continue;
                }

                var f = new Frame();
                f.Type = acc[2];
                f.Flags = acc[3];
                f.Payload = new byte[len];
                if (len > 0) acc.CopyTo(8, f.Payload, 0, len);
                acc.RemoveRange(0, total);
                return f;
            }
        }
    }

    // 전역 단축키(RegisterHotKey)용 숨김 창.
    // RegisterHotKey 는 창 핸들을 요구하고, WM_HOTKEY 는 그 창의 WndProc 으로 온다.
    // 화면에 띄우지 않고 핸들만 만든다(Show 호출 없음).
    public sealed class HotkeyForm : Form
    {
        public const int WM_HOTKEY = 0x0312;

        [DllImport("user32.dll", SetLastError = true)]
        static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

        [DllImport("user32.dll", SetLastError = true)]
        static extern bool UnregisterHotKey(IntPtr hWnd, int id);

        [DllImport("user32.dll", SetLastError = true)]
        static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

        readonly List<int> ids = new List<int>();

        // ---- 키 주입용 구조체 ----
        //
        // SendInput 은 cbSize 를 실제 INPUT 크기와 비교하므로, union 의 가장 큰
        // 멤버(MOUSEINPUT)를 넣어 x86/x64 크기를 자동으로 맞춘다.

        [StructLayout(LayoutKind.Sequential)]
        struct MOUSEINPUT
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct KEYBDINPUT
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Explicit)]
        struct INPUTUNION
        {
            [FieldOffset(0)] public MOUSEINPUT mi;
            [FieldOffset(0)] public KEYBDINPUT ki;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct INPUT
        {
            public uint type;
            public INPUTUNION u;
        }

        const uint INPUT_KEYBOARD   = 1;
        const uint KEYEVENTF_KEYUP  = 0x0002;
        const int  ERROR_ACCESS_DENIED = 5;

        // WM_HOTKEY 가 오면 등록한 id 를 여기에 적어 둔다. PowerShell 이 메시지 루프에서
        // TakePending() 으로 읽어 간다. 같은 스레드에서만 만지므로 잠금이 필요 없다.
        public int Pending;

        public HotkeyForm()
        {
            ShowInTaskbar = false;
            FormBorderStyle = FormBorderStyle.None;
            WindowState = FormWindowState.Minimized;
        }

        public bool Register(int id, uint modifiers, uint vk)
        {
            if (!RegisterHotKey(Handle, id, modifiers, vk)) return false;
            ids.Add(id);
            return true;
        }

        public void UnregisterAll()
        {
            foreach (int id in ids.ToArray())
            {
                try { UnregisterHotKey(Handle, id); } catch { }
            }
            ids.Clear();
        }

        public void Unregister(int id)
        {
            try { UnregisterHotKey(Handle, id); } catch { }
            ids.Remove(id);
        }

        static INPUT KeyInput(byte vk, bool up)
        {
            var e = new INPUT();
            e.type = INPUT_KEYBOARD;
            e.u.ki.wVk = vk;
            e.u.ki.wScan = 0;
            e.u.ki.dwFlags = up ? KEYEVENTF_KEYUP : 0;
            e.u.ki.time = 0;
            e.u.ki.dwExtraInfo = IntPtr.Zero;
            return e;
        }

        // Replay 는 가로챈 조합을 '지금 활성 창' 에 그대로 주입한다.
        //
        //   0 = 성공, 1 = 주입은 했는데 재등록 실패, 2 = 권한이 높은 창이라 차단,
        //   3 = 주입 실패
        //
        // 주입한 키도 자기 단축키를 다시 때린다(RegisterHotKey 는 주입된 입력에도
        // 반응한다). 그래서 주입하는 동안만 등록을 풀었다가 되돌린다. 이 방식이면
        // 재진입 플래그 없이도 루프가 생기지 않는다.
        public int Replay(int id, uint modifiers, uint vk, int settleMs)
        {
            Unregister(id);

            var mods = new List<byte>(4);
            if ((modifiers & 0x0002u) != 0) mods.Add(0x11); // VK_CONTROL
            if ((modifiers & 0x0001u) != 0) mods.Add(0x12); // VK_MENU
            if ((modifiers & 0x0004u) != 0) mods.Add(0x10); // VK_SHIFT
            if ((modifiers & 0x0008u) != 0) mods.Add(0x5B); // VK_LWIN

            var events = new INPUT[mods.Count * 2 + 2];
            int k = 0;
            foreach (byte m in mods) events[k++] = KeyInput(m, false);
            events[k++] = KeyInput((byte)vk, false);
            events[k++] = KeyInput((byte)vk, true);
            for (int i = mods.Count - 1; i >= 0; i--) events[k++] = KeyInput(mods[i], true);

            int code = 0;
            uint sent = SendInput((uint)events.Length, events, Marshal.SizeOf(typeof(INPUT)));
            if (sent != (uint)events.Length)
            {
                code = (Marshal.GetLastWin32Error() == ERROR_ACCESS_DENIED) ? 2 : 3;
            }

            // 입력이 대상 창에 도달할 시간. 이 사이에는 등록이 풀려 있으므로,
            // 사용자가 같은 키를 다시 눌러도 앱으로 그대로 간다(그 한 번은 동기화를
            // 놓칠 뿐이고 키는 정상 동작한다).
            Thread.Sleep(settleMs);

            bool back = false;
            try { back = Register(id, modifiers, vk); } catch { back = false; }
            if (!back) return 1;
            return code;
        }

        public int TakePending()
        {
            int v = Pending;
            Pending = 0;
            return v;
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WM_HOTKEY)
            {
                Pending = m.WParam.ToInt32();
                return;
            }
            base.WndProc(ref m);
        }
    }
}
'@

# HotkeyForm 이 WinForms 를 쓰므로 컴파일 참조에 넣는다.
# (PS 5.1 은 -ReferencedAssemblies 를 주면 기본 참조를 자동으로 넣지 않는다)
$script:CSharpRefs = @('System.dll', 'System.Windows.Forms.dll', 'System.Drawing.dll')

function Initialize-Native {
    if ('DeskHop.Codec' -as [type]) { return }

    if (-not (Test-Path -LiteralPath $script:AppRoot)) {
        try { New-Item -ItemType Directory -Path $script:AppRoot -Force | Out-Null } catch { }
    }

    # 매번 C# 을 컴파일하면 0.4초쯤 걸린다. '필요할 때만 켜는' 사용 방식에서는
    # 그 지연이 매번 눈에 띄므로, 소스 해시를 이름으로 한 DLL 을 써서 두 번째부터는
    # 바로 로드한다. 아래 어느 단계든 실패하면 메모리 컴파일로 되돌아간다.
    $hash = ''
    try {
        $sha    = [System.Security.Cryptography.SHA256]::Create()
        $digest = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($script:CSharpSource))
        $hash   = ([BitConverter]::ToString($digest) -replace '-', '').Substring(0, 12)
        $sha.Dispose()
    } catch { }

    if ($hash -and (Test-Path -LiteralPath $script:AppRoot)) {
        $dll = Join-Path $script:AppRoot ('DeskHopProto_{0}.dll' -f $hash)

        if (Test-Path -LiteralPath $dll) {
            try {
                Add-Type -Path $dll -ErrorAction Stop
                if ('DeskHop.Codec' -as [type]) { return }
            } catch {
                # 순상되었거나 다른 프로그램이 잡고 있다 → 아래에서 다시 만든다
                try { Remove-Item -LiteralPath $dll -Force -ErrorAction SilentlyContinue } catch { }
            }
        }

        # 임시 이름으로 컴파일한 뒤 옮긴다. 절반만 써진 파일이 최종 이름을 갖지 않게 하기 위함.
        $tmp = $dll + '.tmp'
        try {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            Add-Type -TypeDefinition $script:CSharpSource -Language CSharp -OutputAssembly $tmp -ReferencedAssemblies $script:CSharpRefs -ErrorAction Stop
            Move-Item -LiteralPath $tmp -Destination $dll -Force -ErrorAction Stop
            Add-Type -Path $dll -ErrorAction Stop

            if ('DeskHop.Codec' -as [type]) {
                # 예전 소스로 만든 DLL 정리(사용 중이라 지워지지 않으면 그냥 넘어간다)
                try {
                    Get-ChildItem -LiteralPath $script:AppRoot -Filter 'DeskHopProto_*.dll' -ErrorAction SilentlyContinue |
                        Where-Object { $_.FullName -ne $dll } |
                        Remove-Item -Force -ErrorAction SilentlyContinue
                } catch { }
                return
            }
        } catch {
            try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch { }
        }
    }

    # 마지막 수단: 메모리에서 컴파일.
    # 위 단계에서 타입이 이미 올라왔다면 다시 컴파일하면 오류가 난다.
    if ('DeskHop.Codec' -as [type]) { return }
    Add-Type -TypeDefinition $script:CSharpSource -Language CSharp -ReferencedAssemblies $script:CSharpRefs -ErrorAction Stop
}

# =============================================================================
#  로그
# =============================================================================

function Write-Log {
    param([string]$Message)

    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message

    if (-not $NoTray) {
        try {
            if (-not (Test-Path -LiteralPath $script:AppRoot)) {
                New-Item -ItemType Directory -Path $script:AppRoot -Force | Out-Null
            }
            if ((Test-Path -LiteralPath $script:LogPath) -and
                ((Get-Item -LiteralPath $script:LogPath).Length -gt 1MB)) {
                Move-Item -LiteralPath $script:LogPath -Destination ($script:LogPath + '.1') -Force
            }
            Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
        } catch {
            # 로그 실패로 에이전트가 죽으면 안 된다.
        }
    }

    if ($NoTray -or $Verbose) {
        Write-Host $line -ForegroundColor DarkGray
    }
}

function Show-Balloon {
    param(
        [string]$Text,
        [switch]$Force
    )

    if (-not $script:ni) { return }
    $now = Get-Date
    if (-not $Force) {
        if (($now - $script:lastBalloon).TotalMilliseconds -lt 30000) { return }
    }
    $script:lastBalloon = $now
    try {
        $script:ni.BalloonTipTitle = 'DeskHop 클립보드'
        $script:ni.BalloonTipText = $Text
        $script:ni.ShowBalloonTip(3000)
    } catch { }
}

function Get-RoleName {
    param([byte]$Role)
    # switch 의 케이스에 변수를 쓰면 버전에 따라 해석이 달라지므로 if 로 둔다.
    if ($Role -eq $script:ROLE_A) { return 'A' }
    if ($Role -eq $script:ROLE_B) { return 'B' }
    return '?'
}

# =============================================================================
#  프레임 송수신
# =============================================================================

function Send-Frame {
    param(
        [byte]$Type,
        [byte]$Flags = 0,
        [byte[]]$Payload = $null
    )

    if ($null -eq $script:port) { return $false }
    try {
        if (-not $script:port.IsOpen) { return $false }
        $frame = [DeskHop.Codec]::Encode($Type, $Flags, $Payload)
        $script:port.Write($frame, 0, $frame.Length)
        return $true
    } catch {
        Write-Log "송신 실패: $($_.Exception.Message)"
        return $false
    }
}

function Send-Hello {
    [void](Send-Frame -Type $script:TUN_HELLO -Payload ([byte[]]@($script:myRole)))
}

function Send-HelloAck {
    # 피어가 HELLO 를 자주 보내도 ACK 폭주가 되지 않도록 제한한다.
    $now = Get-Date
    if (($now - $script:lastHelloAck).TotalMilliseconds -lt 200) { return }
    $script:lastHelloAck = $now
    [void](Send-Frame -Type $script:TUN_HELLO_ACK -Payload ([byte[]]@($script:myRole)))
}

function Send-ClipText {
    param([string]$Text)

    if (-not $script:connected) {
        Write-Log '피어가 없어 클립보드 전송을 건너뜁니다'
        return
    }

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    if ($bytes.Length -gt $script:MaxBytes) {
        $kb  = [Math]::Ceiling($bytes.Length / 1024)
        $msg = '클립보드가 너무 큽니다 ({0} KB > {1} KB) — 전송 생략' -f $kb, $MaxKb
        Write-Log $msg
        Show-Balloon $msg
        return
    }

    # payload: [origin(1)][len(4 LE)][utf8 text]
    $payload = New-Object byte[] (5 + $bytes.Length)
    $payload[0] = $script:myOrigin
    [Array]::Copy([BitConverter]::GetBytes([uint32]$bytes.Length), 0, $payload, 1, 4)
    if ($bytes.Length -gt 0) {
        [Array]::Copy($bytes, 0, $payload, 5, $bytes.Length)
    }

    if (Send-Frame -Type $script:TUN_CLIP_TEXT -Payload $payload) {
        Write-Log ('클립보드 전송: {0}자 / {1} 바이트' -f $Text.Length, $bytes.Length)
    }
}

# =============================================================================
#  클립보드
# =============================================================================

# Get-Clipboard/Set-Clipboard 는 버전에 따라 끝에 개행을 붙인다.
# 그대로 비교하면 같은 내용도 "달라졌다"고 판정되어 양쪽이 무한히 되쏘게 되므로
# 비교용으로만 꼬리 개행을 제거한 값을 쓴다.
function Get-TextCore {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return $Text.TrimEnd([char[]]@("`r", "`n"))
}

function Set-ClipboardBaseline {
    # 지금 클립보드에 있는 내용을 '이미 본 내용'으로 등록한다.
    # 이렇게 하면 다음 폴링에서 변경으로 판정되지 않아 상대에게 전송되지 않는다.
    try {
        $cur = Get-Clipboard -Raw -ErrorAction Stop
        $script:lastText = $cur
        $script:lastCore = Get-TextCore $cur
    } catch { }
}

function Apply-RemoteText {
    param(
        [string]$Text,
        # 단축키로 요청한 응답은 동기화를 꺼 둔 상태에서도 적용한다.
        [switch]$Force
    )

    if (-not $script:syncEnabled -and -not $Force) { return }

    # 이미 같은 내용이면 클립보드를 건드리지 않는다.
    # 이것이 에코 루프를 결정적으로 끊는 지점이다(개행 특성과 무관).
    $current = $null
    try { $current = Get-Clipboard -Raw -ErrorAction Stop } catch { }
    if ((Get-TextCore $current) -eq (Get-TextCore $Text)) {
        $script:lastCore = Get-TextCore $Text
        return
    }

    try {
        Set-Clipboard -Value $Text -ErrorAction Stop
        # 내가 쓴 내용도 클립보드 변경으로 관측되므로, 폴러가 되쏘지 않게 기억한다.
        $script:suppressText = $Text
        $script:lastText     = $Text
        $script:lastCore     = Get-TextCore $Text
        Write-Log ('원격 클립보드 적용: {0}자' -f $Text.Length)
    } catch {
        Write-Log "Set-Clipboard 실패: $($_.Exception.Message)"
    }
}

function Poll-Clipboard {
    param([switch]$Force)

    # -Force 는 수동 전송(트레이 메뉴/단축키)이라 동기화 스위치와 무관하게 동작한다.
    if (-not $script:syncEnabled -and -not $Force) { return }

    $text = $null
    try {
        # -Raw 로 개행을 보존한 전체 문자열을 얻는다.
        # 텍스트가 아니면(파일/이미지) $null 이 온다 → 동기화 대상 아님.
        $text = Get-Clipboard -Raw -ErrorAction Stop
    } catch {
        return
    }

    if ($null -eq $text) { return }

    $core = Get-TextCore $text

    if (-not $Force) {
        if ($core -eq $script:lastCore) { return }
    }
    $script:lastText = $text
    $script:lastCore = $core

    # 원격에서 적용한 내용의 에코는 되돌려 보내지 않는다.
    if ($core -eq (Get-TextCore $script:suppressText)) { return }

    Send-ClipText -Text $text
}

# =============================================================================
#  프레임 처리
# =============================================================================

function Handle-Frame {
    param($Frame)

    $type = $Frame.Type
    $payload = $Frame.Payload

    if ($type -eq $script:TUN_BYE) {
        # 상대가 정상 종료했다. 6초 타임아웃을 기다리지 않고 바로 반영한다.
        if ($script:connected) {
            $script:connected = $false
            Write-Log '상대가 종료했습니다 — 대기 상태로 전환'
            Update-Tray
        }
        return
    }

    if ($type -eq $script:TUN_HELLO) {
        if ($payload.Length -ge 1) { $script:peerRole = $payload[0] }
        $script:lastPeerSeen = Get-Date
        Send-HelloAck
        if (-not $script:connected) {
            $script:connected = $true
            Write-Log ('피어 연결됨 (상대 역할 {0})' -f (Get-RoleName $script:peerRole))
            Show-Balloon ('연결됨 — 상대 역할 {0}' -f (Get-RoleName $script:peerRole))
            Update-Tray
        }
        return
    }

    if ($type -eq $script:TUN_HELLO_ACK) {
        if ($payload.Length -ge 1) { $script:peerRole = $payload[0] }
        $script:lastPeerSeen = Get-Date
        if (-not $script:connected) {
            $script:connected = $true
            Write-Log ('피어 연결됨 (HELLO_ACK, 상대 역할 {0})' -f (Get-RoleName $script:peerRole))
            Show-Balloon ('연결됨 — 상대 역할 {0}' -f (Get-RoleName $script:peerRole))
            Update-Tray
        }
        return
    }

    if ($type -eq $script:TUN_CLIP_REQ) {
        # 상대가 '지금 클립보드 보내줘' 라고 명시적으로 요청했다(단축키/수동).
        # 내 동기화 스위치와 무관하게 응답한다 — 요청은 상대가 직접 한 것이다.
        if ($payload.Length -ge 1 -and $payload[0] -eq $script:myOrigin) { return }   # 내 요청의 에코

        $text = ''
        try { $text = Get-Clipboard -Raw -ErrorAction Stop } catch { }
        if ($null -eq $text) { $text = '' }
        Write-Log '상대의 클립보드 요청에 응답'
        Send-ClipText -Text $text
        return
    }

    if ($type -eq $script:TUN_CLIP_TEXT) {
        if ($payload.Length -lt 5) { return }
        if ($payload[0] -eq $script:myOrigin) { return }   # 내가 보낸 것의 에코

        $len = [BitConverter]::ToInt32($payload, 1)
        if ($len -lt 0 -or ($len + 5) -gt $payload.Length) {
            Write-Log "CLIP_TEXT 길이 불일치 (len=$len, payload=$($payload.Length))"
            return
        }

        # 단축키 '가져오기' 로 요청한 응답이면 대기 상태를 푼다.
        $pull = $script:pendingPull
        $script:pendingPull = $false

        if ($len -eq 0) {
            if ($pull) { Show-Balloon '상대 클립보드가 비어 있습니다.' }
            if ($pull) { Complete-PendingPaste }
            return
        }

        $text = [System.Text.Encoding]::UTF8.GetString($payload, 5, $len)
        Apply-RemoteText -Text $text -Force:$pull

        # Ctrl+V 로 요청한 응답이면, 클립보드를 바꾼 뒤에 붙여넣기를 주입한다.
        if ($pull) { Complete-PendingPaste }
        return
    }

    Write-Log ('알 수 없는 프레임 타입: 0x{0:X2}' -f $type)
}

function Pump-Frames {
    if ($null -eq $script:parser) { return }
    while ($true) {
        $frame = $script:parser.TryPop()
        if ($null -eq $frame) { break }
        Handle-Frame -Frame $frame
    }
}

# =============================================================================
#  포트 탐색 / 연결
# =============================================================================

function Get-SavedPort {
    try {
        if (Test-Path -LiteralPath $script:PortPath) {
            $v = (Get-Content -LiteralPath $script:PortPath -Raw).Trim()
            if ($v) { return $v }
        }
    } catch { }
    return ''
}

function Save-Port {
    param([string]$Name)
    try {
        if (-not (Test-Path -LiteralPath $script:AppRoot)) {
            New-Item -ItemType Directory -Path $script:AppRoot -Force | Out-Null
        }
        Set-Content -LiteralPath $script:PortPath -Value $Name -Encoding ASCII
    } catch { }
}

# 포트를 열고 펌웨어 배너("#ROLE:A\n")가 보이는지 확인한다.
# 배너는 호스트가 말을 걸기 전까지 50ms 간격으로 최대 8회 재전송되므로
# 잠깐만 읽어도 판별할 수 있다.
function Test-DeskHopPort {
    param(
        [string]$Name,
        [int]$BaudRate,
        [int]$TimeoutMs = 450
    )

    $sp = New-Object System.IO.Ports.SerialPort
    try {
        $sp.PortName       = $Name
        $sp.BaudRate       = $BaudRate
        $sp.Parity         = [System.IO.Ports.Parity]::None
        $sp.DataBits       = 8
        $sp.StopBits       = [System.IO.Ports.StopBits]::One
        $sp.Handshake      = [System.IO.Ports.Handshake]::None
        $sp.DtrEnable      = $true     # 펌웨어가 DTR 로 호스트 연결을 판단한다
        $sp.RtsEnable      = $false
        $sp.ReadTimeout    = 200
        $sp.WriteTimeout   = 5000
        $sp.ReadBufferSize = 65536
        $sp.Open()
    } catch {
        Write-Log "포트 $Name 열기 실패: $($_.Exception.Message)"
        try { $sp.Dispose() } catch { }
        return $null
    }

    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    $sb = ''
    $role = $script:ROLE_UNKNOWN

    while ((Get-Date) -lt $deadline) {
        try { $chunk = $sp.ReadExisting() } catch { $chunk = '' }

        if ($chunk) {
            $sb += $chunk
            if ($sb -match '#ROLE:([AB])') {
                if ($Matches[1] -eq 'A') { $role = $script:ROLE_A }
                else                     { $role = $script:ROLE_B }
                break
            }
            if ($sb.Length -gt 4096) { $sb = $sb.Substring($sb.Length - 512) }
        } else {
            Start-Sleep -Milliseconds 40
        }
    }

    if ($role -eq $script:ROLE_UNKNOWN) {
        try { $sp.Close() } catch { }
        try { $sp.Dispose() } catch { }
        return $null
    }

    try { $sp.DiscardInBuffer() } catch { }
    try { $sp.DiscardOutBuffer() } catch { }

    return @{ SerialPort = $sp; Role = $role }
}

function Close-Port {
    if ($null -ne $script:port) {
        try { if ($script:port.IsOpen) { $script:port.Close() } } catch { }
        try { $script:port.Dispose() } catch { }
        $script:port = $null
    }
    if ($null -ne $script:parser) { $script:parser.Clear() }
    $script:connected = $false
}

function Connect-DeskHop {
    Close-Port

    $candidates = @()
    if ($Port) {
        $candidates = @($Port)
    } else {
        $saved = Get-SavedPort
        $all = @([System.IO.Ports.SerialPort]::GetPortNames())
        if ($saved -and ($all -contains $saved)) { $candidates += $saved }
        $candidates += @($all | Where-Object { $_ -ne $saved })
    }

    if ($candidates.Count -eq 0) {
        Write-Log 'COM 포트가 없습니다 — 보드가 연결되어 있는지 확인하세요'
        return $false
    }

    foreach ($name in $candidates) {
        Write-Log "포트 확인: $name"
        $found = Test-DeskHopPort -Name $name -BaudRate $Baud -TimeoutMs 450
        if ($null -eq $found) { continue }

        $script:port     = $found.SerialPort
        $script:myRole   = $found.Role
        $script:parser   = New-Object DeskHop.Parser
        $script:myOrigin = if ($found.Role -eq $script:ROLE_A) { [byte]1 } else { [byte]2 }

        Save-Port -Name $name
        Write-Log ('연결: {0} (내 역할 {1})' -f $name, (Get-RoleName $found.Role))
        Update-Tray
        return $true
    }

    Write-Log 'DeskHop 보드를 찾지 못했습니다 (배너 없음)'
    return $false
}

# =============================================================================
#  트레이
# =============================================================================

function New-DotIcon {
    param([System.Drawing.Color]$Color)

    $bmp = New-Object System.Drawing.Bitmap 16, 16
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)

    $brush = New-Object System.Drawing.SolidBrush $Color
    $g.FillEllipse($brush, 1, 1, 13, 13)

    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(210, 255, 255, 255)), 1.4
    $g.DrawEllipse($pen, 1, 1, 13, 13)

    $brush.Dispose()
    $pen.Dispose()
    $g.Dispose()

    $handle = $bmp.GetHicon()
    return [System.Drawing.Icon]::FromHandle($handle)
}

function Update-Tray {
    if ($null -eq $script:ni) { return }

    if (-not $script:syncEnabled) {
        $key = 'pause'
        $status = '동기화 꺼짐'
    } elseif ($script:connected) {
        $key = 'ok'
        $status = '연결됨 ({0} ↔ {1})' -f (Get-RoleName $script:myRole), (Get-RoleName $script:peerRole)
    } else {
        $key = 'wait'
        $status = '피어 대기 중'
    }

    try {
        $script:ni.Icon = $script:icons[$key]
        $tip = "DeskHop 클립보드 — $status"
        if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
        $script:ni.Text = $tip
        if ($script:statusItem) { $script:statusItem.Text = "상태: $status" }
    } catch { }
}

function Initialize-Tray {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $script:icons['wait']  = New-DotIcon ([System.Drawing.Color]::FromArgb(140, 140, 140))
    $script:icons['ok']    = New-DotIcon ([System.Drawing.Color]::FromArgb(46, 204, 113))
    $script:icons['pause'] = New-DotIcon ([System.Drawing.Color]::FromArgb(241, 196, 15))
    $script:icons['err']   = New-DotIcon ([System.Drawing.Color]::FromArgb(231, 76, 60))

    $menu = New-Object System.Windows.Forms.ContextMenuStrip

    $script:statusItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $script:statusItem.Text = '상태: 시작 중'
    $script:statusItem.Enabled = $false
    [void]$menu.Items.Add($script:statusItem)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $script:syncItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $script:syncItem.Text = '클립보드 동기화'
    $script:syncItem.CheckOnClick = $true
    $script:syncItem.Checked = $true
    $script:syncItem.add_CheckedChanged({
        $script:syncEnabled = $script:syncItem.Checked
        if ($script:syncEnabled) {
            # 다시 켤 때 현재 클립보드를 밀어넣지 않는다.
            # 필요하면 '지금 클립보드 보내기'로 명시적으로 보낸다.
            Set-ClipboardBaseline
        }
        Write-Log ('클립보드 동기화: ' + $(if ($script:syncEnabled) { '켜짐' } else { '꺼짐' }))
        Update-Tray
    })
    [void]$menu.Items.Add($script:syncItem)

    $sendItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $sendItem.Text = '지금 클립보드 보내기'
    $sendItem.add_Click({
        Poll-Clipboard -Force
        Write-Log '수동 클립보드 전송 요청'
    })
    [void]$menu.Items.Add($sendItem)

    # 단축키 등록/해제. -NoHotkeys 로 시작했으면 폼이 없으므로 항목을 비활성으로 둔다.
    $script:hkItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $script:hkItem.CheckOnClick = $true
    if ($null -ne $script:hk) {
        $script:hkItem.Text = '단축키 사용 ({0} / {1})' -f $script:hkCopySpec.Text, $script:hkPasteSpec.Text
        $script:hkItem.Checked = $script:hkEnabled
        $script:hkItem.add_CheckedChanged({
            if ($script:hkSuppress) { return }
            $script:hkSuppress = $true
            try {
                if (-not (Update-HotkeyRegistration -Enabled $script:hkItem.Checked)) {
                    if ($script:hkItem.Checked) { $script:hkItem.Checked = $false }
                }
            } finally {
                $script:hkSuppress = $false
            }
        })
    } else {
        $script:hkItem.Text = '단축키 (사용 안 함)'
        $script:hkItem.Enabled = $false
    }
    [void]$menu.Items.Add($script:hkItem)

    $redetectItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $redetectItem.Text = '포트 다시 찾기'
    $redetectItem.add_Click({
        $script:reenumerate = $true
    })
    [void]$menu.Items.Add($redetectItem)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $logItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $logItem.Text = '로그 열기'
    $logItem.add_Click({
        try {
            if (Test-Path -LiteralPath $script:LogPath) {
                Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $script:LogPath + '"')
            }
        } catch { }
    })
    [void]$menu.Items.Add($logItem)

    $quitItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $quitItem.Text = '종료'
    $quitItem.add_Click({
        $script:quit = $true
    })
    [void]$menu.Items.Add($quitItem)

    $script:ni = New-Object System.Windows.Forms.NotifyIcon
    $script:ni.Icon = $script:icons['wait']
    $script:ni.Text = 'DeskHop 클립보드'
    $script:ni.ContextMenuStrip = $menu
    $script:ni.Visible = $true
    $script:ni.add_DoubleClick({
        try {
            if (Test-Path -LiteralPath $script:LogPath) {
                Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $script:LogPath + '"')
            }
        } catch { }
    })
}

function Remove-Tray {
    if ($null -ne $script:ni) {
        try {
            $script:ni.Visible = $false
            $script:ni.Dispose()
        } catch { }
        $script:ni = $null
    }
}

# =============================================================================
#  전역 단축키
#
#  RegisterHotKey 는 창 핸들과 메시지 루프를 요구한다. 이 에이전트는 창이 없으므로
#  숨김 폼 하나를 만들어 그 핸들에 등록하고, WM_HOTKEY 는 그 폼의 WndProc 이 받아
#  Pending 에 적어 둔다. 메인 루프가 DoEvents 로 메시지를 펌프한 뒤 읽어 간다.
#
#  단축키가 하는 일은 '명시적 전송'이다. 자동 동기화와 별개로 동작하므로
#  동기화를 꺼 둔 상태에서도 쓸 수 있다.
# =============================================================================

# 'Ctrl+C' / 'Ctrl+Alt+F9' → RegisterHotKey 인자. 수식키는 Ctrl/Alt/Shift/Win 만 지원한다.
function ConvertTo-HotkeySpec {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { throw '단축키 문자열이 비어 있습니다.' }

    $mods = 0
    $key  = $null
    $named = @{
        'SPACE' = 0x20; 'TAB' = 0x09; 'ENTER' = 0x0D; 'BACKSPACE' = 0x08
        'INSERT' = 0x2D; 'DELETE' = 0x2E; 'HOME' = 0x24; 'END' = 0x23
        'PAGEUP' = 0x21; 'PAGEDOWN' = 0x22
        'LEFT' = 0x25; 'UP' = 0x26; 'RIGHT' = 0x27; 'DOWN' = 0x28
    }

    foreach ($raw in ($Text -split '\+')) {
        $part = $raw.Trim()
        if (-not $part) { continue }
        $u = $part.ToUpperInvariant()

        if ($u -eq 'CTRL' -or $u -eq 'CONTROL') { $mods = $mods -bor 0x2; continue }
        if ($u -eq 'ALT') { $mods = $mods -bor 0x1; continue }
        if ($u -eq 'SHIFT') { $mods = $mods -bor 0x4; continue }
        if ($u -eq 'WIN' -or $u -eq 'WINDOWS') { $mods = $mods -bor 0x8; continue }

        if ($null -ne $key) { throw ("주 키가 두 개입니다: {0}" -f $Text) }

        if ($u.Length -eq 1 -and $u -match '^[A-Z0-9]$') {
            $key = [int][char]$u
        } elseif ($u -match '^F([1-9]|1[0-9]|2[0-4])$') {
            $key = 0x70 + ([int]$Matches[1] - 1)
        } elseif ($named.ContainsKey($u)) {
            $key = [int]$named[$u]
        } else {
            throw ("알 수 없는 키입니다: {0}" -f $part)
        }
    }

    if ($null -eq $key) { throw ("주 키가 없습니다: {0}" -f $Text) }
    if ($mods -eq 0) { throw ("수식키(Ctrl/Alt/Shift/Win)가 필요합니다: {0}" -f $Text) }

    # MOD_NOREPEAT(0x4000): 키를 누르고 있어도 한 번만 온다.
    return [pscustomobject]@{
        Modifiers = [uint32]($mods -bor 0x4000)
        Key       = [uint32]$key
        Text      = $Text
    }
}

# 등록/해제. 실패해도 예외를 던지지 않는다(단축키는 부가 기능).
function Update-HotkeyRegistration {
    param([bool]$Enabled)

    if ($null -eq $script:hk) { return $false }

    try { $script:hk.UnregisterAll() } catch { }
    $script:hkEnabled = $false

    if (-not $Enabled) {
        Write-Log '단축키: 해제'
        return $true
    }

    $okCopy  = $false
    $okPaste = $false
    try { $okCopy  = $script:hk.Register(1, [uint32]$script:hkCopySpec.Modifiers, [uint32]$script:hkCopySpec.Key) } catch { }
    try { $okPaste = $script:hk.Register(2, [uint32]$script:hkPasteSpec.Modifiers, [uint32]$script:hkPasteSpec.Key) } catch { }

    if (-not $okCopy) { Write-Log ('단축키 등록 실패: {0} — 다른 프로그램이 쓰고 있을 수 있습니다' -f $script:hkCopySpec.Text) }
    if (-not $okPaste) { Write-Log ('단축키 등록 실패: {0} — 다른 프로그램이 쓰고 있을 수 있습니다' -f $script:hkPasteSpec.Text) }

    $script:hkEnabled = ($okCopy -or $okPaste)
    if ($script:hkEnabled) {
        Write-Log ('단축키: {0} = 보내기, {1} = 가져오기' -f $script:hkCopySpec.Text, $script:hkPasteSpec.Text)
    }
    return $script:hkEnabled
}

function Initialize-Hotkeys {
    try {
        Add-Type -AssemblyName System.Windows.Forms | Out-Null
        Add-Type -AssemblyName System.Drawing | Out-Null

        $script:hkCopySpec  = ConvertTo-HotkeySpec $CopyKey
        $script:hkPasteSpec = ConvertTo-HotkeySpec $PasteKey

        $script:hk = New-Object DeskHop.HotkeyForm
        [void]$script:hk.Handle      # 핸들만 만들고 Show 는 하지 않는다 → 화면에 안 보인다

        if (-not (Update-HotkeyRegistration -Enabled $true)) {
            $script:hkError = ('단축키를 등록하지 못했습니다 ({0} / {1}). 다른 프로그램이 이미 쓰고 있는지 확인하세요.' -f $script:hkCopySpec.Text, $script:hkPasteSpec.Text)
        }
        return $true
    } catch {
        Write-Log ("단축키 초기화 실패: {0}" -f $_.Exception.Message)
        $script:hkError = ('단축키를 쓸 수 없습니다: {0}' -f $_.Exception.Message)
        $script:hk = $null
        return $false
    }
}

# 가로챈 조합을 앱에 돌려준다. 반환값은 HotkeyForm.Replay 의 코드(0 = 성공).
function Send-HotkeyToApp {
    param(
        [pscustomobject]$Spec,
        [int]$Id
    )
    if ($null -eq $script:hk) { return 0 }
    try { return $script:hk.Replay($Id, [uint32]$Spec.Modifiers, [uint32]$Spec.Key, 55) }
    catch { return 3 }
}

# 키를 삼켰는데 앱에 돌려주지 못하면 그 앱에서는 복사/붙여넣기가 죽는다.
# 단축키는 부가 기능이므로, 그런 상황이 확인되면 기능을 포기하고 원래 키 동작을
# 되찾아 준다. 조용히 삼키는 것보다 시끄럽게 포기하는 편이 낫다.
function Disable-HotkeysForSession {
    param([int]$Code)

    $why = switch ($Code) {
        1       { '키를 돌려준 뒤 단축키를 다시 등록하지 못했습니다' }
        2       { '관리자 권한으로 실행된 창에서는 키를 주입할 수 없습니다' }
        default { '키 주입에 실패했습니다' }
    }

    Write-Log ('단축키 자동 해제: ' + $why)
    $script:pendingPaste  = $false
    $script:copyDue       = [DateTime]::MinValue
    $script:pasteDeadline = [DateTime]::MinValue
    try { [void](Update-HotkeyRegistration -Enabled $false) } catch { }
    Show-Balloon ('단축키를 껐습니다 — ' + $why + '. 트레이에서 다시 켤 수 있습니다.') -Force
}

# 미뤄 둔 Ctrl+V 를 실제로 붙여넣는다(클립보드가 갱신된 뒤에 부른다).
function Complete-PendingPaste {
    if (-not $script:pendingPaste) { return }
    $script:pendingPaste = $false
    $rc = Send-HotkeyToApp -Spec $script:hkPasteSpec -Id 2
    if ($rc -ne 0) { Disable-HotkeysForSession -Code $rc }
}

# Ctrl+C — 복사는 앱이 하고, 이 PC 의 클립보드를 상대에게 보낸다.
#
# 가로챈 조합을 앱에 돌려주지 않으면 그 앱에서 복사가 아예 안 된다. 그래서
# 주입 → 클립보드 갱신 대기 → 전송 순서로 처리한다. 곧바로 읽으면 방금 복사한
# 내용이 아니라 '직전' 내용이 나간다.
function Invoke-HotkeyCopy {
    if ($script:keyReplay) {
        $rc = Send-HotkeyToApp -Spec $script:hkCopySpec -Id 1
        if ($rc -ne 0) { Disable-HotkeysForSession -Code $rc; return }
        $script:copyDue = (Get-Date).AddMilliseconds(180)
        return
    }

    Write-Log '단축키: 클립보드 보내기'
    if (-not $script:connected) {
        Show-Balloon '상대가 연결되어 있지 않습니다.'
        return
    }
    Poll-Clipboard -Force
}

# Ctrl+V — 상대의 클립보드를 가져와, 갱신된 내용으로 붙여넣는다.
#
# 붙여넣기는 앱이 하므로, 상대 응답이 도착해 클립보드를 바꾼 뒤에 키를 주입한다.
# 응답이 없으면 pasteDeadline 에서 그냥 주입한다 — Ctrl+V 가 '아무 일도 안 하는
# 키' 가 되면 안 되기 때문이다.
function Invoke-HotkeyPaste {
    Write-Log '단축키: 클립보드 가져오기'

    if (-not $script:connected) {
        Show-Balloon '상대가 연결되어 있지 않습니다.'
        if ($script:keyReplay) {
            $rc = Send-HotkeyToApp -Spec $script:hkPasteSpec -Id 2
            if ($rc -ne 0) { Disable-HotkeysForSession -Code $rc }
        }
        return
    }

    if (Send-Frame -Type $script:TUN_CLIP_REQ -Payload ([byte[]]@($script:myOrigin))) {
        $script:pendingPull  = $true
        $script:pullDeadline = (Get-Date).AddMilliseconds(1500)
        if ($script:keyReplay) {
            $script:pendingPaste  = $true
            $script:pasteDeadline = (Get-Date).AddMilliseconds(600)
        }
    } elseif ($script:keyReplay) {
        $rc = Send-HotkeyToApp -Spec $script:hkPasteSpec -Id 2
        if ($rc -ne 0) { Disable-HotkeysForSession -Code $rc }
    }
}

# =============================================================================
#  자체 검사
# =============================================================================

function Invoke-SelfTest {
    Initialize-Native

    $ok = $true

    # 1) 빈 payload
    $f = [DeskHop.Codec]::Encode([byte]0x02, [byte]0, $null)
    if ($f.Length -ne 12) { Write-Host 'FAIL: 빈 프레임 길이'; $ok = $false }

    # 2) 왕복
    $payload = [System.Text.Encoding]::UTF8.GetBytes('한글 테스트 abc 123')
    $frame = [DeskHop.Codec]::Encode([byte]0x20, [byte]0, $payload)

    $p = New-Object DeskHop.Parser
    $p.Append($frame, $frame.Length)
    $got = $p.TryPop()

    if ($null -eq $got) { Write-Host 'FAIL: 파싱 실패'; $ok = $false }
    else {
        if ($got.Type -ne 0x20) { Write-Host 'FAIL: 타입'; $ok = $false }
        if ($got.Payload.Length -ne $payload.Length) { Write-Host 'FAIL: 길이'; $ok = $false }
        else {
            for ($i = 0; $i -lt $payload.Length; $i++) {
                if ($got.Payload[$i] -ne $payload[$i]) { Write-Host "FAIL: 바이트 $i"; $ok = $false; break }
            }
        }
    }

    # 3) 배너 잡음 + 손상 바이트가 섞여도 프레임을 찾아야 한다
    $p2 = New-Object DeskHop.Parser
    $noise = [System.Text.Encoding]::ASCII.GetBytes("#ROLE:A`n")
    $p2.Append($noise, $noise.Length)
    $bad = [byte[]](0x44, 0x48, 0x20, 0x00, 0xFF, 0xFF, 0xFF, 0xFF)
    $p2.Append($bad, $bad.Length)
    $p2.Append($frame, $frame.Length)
    $got2 = $p2.TryPop()
    if ($null -eq $got2 -or $got2.Type -ne 0x20) { Write-Host 'FAIL: 잡음 내성'; $ok = $false }

    # 4) CRC 불일치 프레임은 버려져야 한다
    $p3 = New-Object DeskHop.Parser
    $broken = [byte[]]$frame.Clone()
    $broken[$broken.Length - 1] = $broken[$broken.Length - 1] -bxor 0xFF
    $p3.Append($broken, $broken.Length)
    if ($null -ne $p3.TryPop()) { Write-Host 'FAIL: CRC 검증'; $ok = $false }

    # 5) 단축키 문자열 파싱 (하드웨어 없이 확인 가능한 부분)
    try {
        $spec = ConvertTo-HotkeySpec 'Ctrl+Shift+C'
        if ($spec.Key -ne 0x43) { Write-Host 'FAIL: 단축키 주 키'; $ok = $false }
        if ($spec.Modifiers -ne 0x4006) { Write-Host 'FAIL: Ctrl+Shift 수식키'; $ok = $false }
        if ((ConvertTo-HotkeySpec 'Ctrl+Alt+C').Modifiers -ne 0x4003) { Write-Host 'FAIL: Ctrl+Alt 수식키'; $ok = $false }
        if ((ConvertTo-HotkeySpec 'Ctrl+Alt+Shift+C').Modifiers -ne 0x4007) { Write-Host 'FAIL: Ctrl+Alt+Shift 수식키'; $ok = $false }
        $plain = ConvertTo-HotkeySpec 'Ctrl+C'
        if ($plain.Modifiers -ne 0x4002) { Write-Host 'FAIL: Ctrl 수식키'; $ok = $false }
        if ($plain.Key -ne 0x43) { Write-Host 'FAIL: Ctrl+C 주 키'; $ok = $false }
        if ((ConvertTo-HotkeySpec 'Win+Alt+V').Modifiers -ne 0x4009) { Write-Host 'FAIL: Win+Alt 수식키'; $ok = $false }
        if ((ConvertTo-HotkeySpec 'Ctrl+Alt+F12').Key -ne 0x7B) { Write-Host 'FAIL: F12'; $ok = $false }
        $threw = $false
        try { [void](ConvertTo-HotkeySpec 'C') } catch { $threw = $true }
        if (-not $threw) { Write-Host 'FAIL: 수식키 없는 단축키를 통과시킴'; $ok = $false }
    } catch {
        Write-Host ('FAIL: 단축키 파싱 예외 — ' + $_.Exception.Message); $ok = $false
    }

    if ($ok) { Write-Host 'SelfTest OK' -ForegroundColor Green; return 0 }
    Write-Host 'SelfTest FAILED' -ForegroundColor Red
    return 1
}

# 후보 조합을 하나씩 실제로 등록해 보고, 이 PC 에서 비어 있는지 확인한다.
#
# 한계를 분명히 해 둔다: 잡아낼 수 있는 건 RegisterHotKey 로 등록된 '전역'
# 단축키뿐이다. 크롬 개발자 도구(Ctrl+Shift+C)나 터미널(Ctrl+Shift+C/V) 처럼
# 그 앱이 포커스를 받았을 때만 도는 단축키는 전역 등록이 아니므로 여기서는
# '비어 있음' 으로 나온다. 즉 이건 전역 선점 여부만 알려 주는 도구다.
function Invoke-ProbeHotkeys {
    Initialize-Native
    Add-Type -AssemblyName System.Windows.Forms | Out-Null

    $candidates = @(
        'Ctrl+C', 'Ctrl+V'
        'Ctrl+Alt+C', 'Ctrl+Alt+V'
        'Ctrl+Alt+Shift+C', 'Ctrl+Alt+Shift+V'
        'Win+Alt+C', 'Win+Alt+V'
        'Ctrl+Alt+F9', 'Ctrl+Alt+F10', 'Ctrl+Alt+F11', 'Ctrl+Alt+F12'
        'Ctrl+Shift+F9', 'Ctrl+Shift+F10'
        'Ctrl+Alt+Insert'
    )

    $form = New-Object DeskHop.HotkeyForm
    [void]$form.Handle

    $rows = New-Object System.Collections.ArrayList
    $id   = 100

    foreach ($text in $candidates) {
        $spec = $null
        try { $spec = ConvertTo-HotkeySpec $text } catch { continue }

        # id 를 바꿔 가며 하나씩 등록하고 바로 푼다. 등록에 성공했다는 것은
        # 다른 프로세스가 그 조합을 갖고 있지 않다는 뜻이다.
        $id++
        $free = $false
        try { $free = $form.Register($id, [uint32]$spec.Modifiers, [uint32]$spec.Key) } catch { $free = $false }
        try { $form.UnregisterAll() } catch { }

        [void]$rows.Add([pscustomobject]@{ Text = $spec.Text; Free = $free })
    }

    try { $form.Dispose() } catch { }

    Write-Host '전역 단축키 후보 검사 (이 PC 기준)' -ForegroundColor Cyan
    Write-Host ''
    foreach ($r in $rows) {
        if ($r.Free) { Write-Host ('  비어 있음   {0}' -f $r.Text) -ForegroundColor Green }
        else         { Write-Host ('  선점됨      {0}' -f $r.Text) -ForegroundColor DarkYellow }
    }

    Write-Host ''
    Write-Host '이 결과를 읽는 법' -ForegroundColor Yellow
    Write-Host '  · "선점됨" 은 다른 프로그램이 RegisterHotKey 로 잡고 있다는 뜻입니다.'
    Write-Host '    확실히 피해야 하는 조합입니다. (에이전트가 켜져 있으면 그 조합도 여기 뜹니다.)'
    Write-Host '  · "비어 있음" 이 곧 안전은 아닙니다. 크롬 개발자 도구·터미널 같은'
    Write-Host '    앱 내부 단축키는 전역 등록이 아니라 여기 걸리지 않습니다.'
    Write-Host '  · 기본값 Ctrl+C/V 는 앱도 쓰는 조합이지만, 이 에이전트가 키를 다시'
    Write-Host '    주입해서 복사/붙여넣기를 유지합니다. 대신 조합을 바꿀 때는'
    Write-Host '    Ctrl+Alt+F9/F10 처럼 앱이 안 쓰는 쪽이 지연 없이 동작합니다.'
    return 0
}

# =============================================================================
#  진입점
# =============================================================================

if ($SelfTest) {
    exit (Invoke-SelfTest)
}

if ($ProbeHotkeys) {
    exit (Invoke-ProbeHotkeys)
}

# =============================================================================
#  설치 / 관리 모드
#  같은 파일이 설치 관리자와 에이전트 본체를 겸한다. PC 마다 복사할 파일이
#  하나로 끝나도록 일부러 그렇게 두었다.
# =============================================================================

function Test-AgentRunning {
    # 에이전트가 잡고 있는 뮤텍스를 잠깐 빌려 본다.
    # WaitOne(0) 이 성공하면 아무도 잡고 있지 않다는 뜻이다.
    $m = $null
    try {
        $m = New-Object System.Threading.Mutex($false, 'Local\DeskHopClipAgent')
        if ($m.WaitOne(0)) {
            [void]$m.ReleaseMutex()
            return $false
        }
        return $true
    } catch {
        return $false
    } finally {
        if ($null -ne $m) { try { $m.Dispose() } catch { } }
    }
}

function Get-AgentProcess {
    # -Uninstall 전용. 명령줄에 이 파일 이름이 들어간 powershell.exe 를 찾되,
    # 지금 -Uninstall 을 돌리고 있는 자기 자신은 제외한다.
    # 이름은 하드코딩하지 않고 이 파일의 실제 이름에서 얻는다(개명에 안전).
    # 개명 전 이름으로 떠 있는 프로세스도 함께 잡는다.
    $leaf = Split-Path -Leaf $PSCommandPath
    $patterns = @('*\' + $leaf + '*', '*\DeskHopClip.ps1*')

    @(
        Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                if ($_.ProcessId -eq $PID -or -not $_.CommandLine) { return $false }
                foreach ($pat in $patterns) {
                    if ($_.CommandLine -like $pat) { return $true }
                }
                return $false
            }
    )
}

function New-AgentShortcut {
    param(
        [string]$Path,
        [string]$Description
    )

    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($Path)
    $lnk.TargetPath       = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $lnk.Arguments        = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '"'
    $lnk.WorkingDirectory = Split-Path -Parent $PSCommandPath
    $lnk.WindowStyle      = 7
    $lnk.Description      = $Description
    $lnk.Save()
}

$shortcutName  = 'DeskHop 클립보드.lnk'
$shortcutDirs  = [ordered]@{
    시작메뉴 = [Environment]::GetFolderPath('Programs')
    바탕화면 = [Environment]::GetFolderPath('Desktop')
    시작프로그램 = [Environment]::GetFolderPath('Startup')
}

if ($Status) {
    if (Test-AgentRunning) {
        Write-Host '상태: 실행 중' -ForegroundColor Green
    } else {
        Write-Host '상태: 꺼져 있음' -ForegroundColor Yellow
    }

    if ($NoHotkeys) {
        Write-Host '단축키: 사용 안 함 (-NoHotkeys)'
    } else {
        try {
            $c = ConvertTo-HotkeySpec $CopyKey
            $p = ConvertTo-HotkeySpec $PasteKey
            Write-Host ('단축키: {0} = 보내기 / {1} = 가져오기' -f $c.Text, $p.Text)
            Write-Host '  (겹치는 조합을 찾으려면 -ProbeHotkeys)' -ForegroundColor DarkGray
        } catch {
            Write-Host ('단축키: 설정 오류 — {0}' -f $_.Exception.Message) -ForegroundColor Yellow
        }
    }

    foreach ($k in $shortcutDirs.Keys) {
        $lnkPath = Join-Path $shortcutDirs[$k] $shortcutName
        if (Test-Path -LiteralPath $lnkPath) { Write-Host "바로가기($k): $lnkPath" }
    }

    if (Test-Path -LiteralPath $script:LogPath) {
        Write-Host ''
        Write-Host '최근 로그' -ForegroundColor Cyan
        Get-Content -LiteralPath $script:LogPath -Tail 10 -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Host "  $_" }
    }

    exit 0
}

if ($Install) {
    if (Test-AgentRunning) {
        Write-Host '이미 실행 중입니다. 바로가기만 갱신합니다.' -ForegroundColor DarkGray
    }

    $smLnk = Join-Path $shortcutDirs['시작메뉴'] $shortcutName
    New-AgentShortcut -Path $smLnk -Description 'DeskHop 클립보드 공유 켜기'
    Write-Host "시작 메뉴 등록: $smLnk" -ForegroundColor Green

    if ($Desktop) {
        $dLnk = Join-Path $shortcutDirs['바탕화면'] $shortcutName
        New-AgentShortcut -Path $dLnk -Description 'DeskHop 클립보드 공유 켜기'
        Write-Host "바탕화면 등록: $dLnk" -ForegroundColor Green
    }

    if ($Autostart) {
        $aLnk = Join-Path $shortcutDirs['시작프로그램'] $shortcutName
        New-AgentShortcut -Path $aLnk -Description 'DeskHop 클립보드 공유 (자동 시작)'
        Write-Host "자동 시작 등록: $aLnk" -ForegroundColor Green
    }

    Write-Host ''
    Write-Host '사용법' -ForegroundColor Cyan
    Write-Host '  · 시작 메뉴에서 "DeskHop" 을 검색해 실행하면 켜집니다.'
    Write-Host '  · 끄기는 트레이 아이콘 우클릭 → 종료.'
    Write-Host '  · 이 파일 하나로 전부 됩니다: -Install / (기본)실행 / -Status / -Uninstall'
    Write-Host '  · 단축키: Ctrl+C = 복사한 내용을 상대에게 보내기, Ctrl+V = 상대 클립보드를 가져와 붙여넣기'
    Write-Host ''
    Write-Host '참고' -ForegroundColor Yellow
    Write-Host '  · 켤 때 이미 복사되어 있던 내용은 상대에게 보내지 않습니다.'
    Write-Host '    그 내용을 보내려면 트레이 → [지금 클립보드 보내기].'
    Write-Host '  · 이 에이전트가 켜져 있는 동안에는 Transfer.exe 가 같은 COM 포트를'
    Write-Host '    열 수 없습니다. 파일 전송 전에 트레이에서 종료해 주세요.'

    exit 0
}

if ($Uninstall) {
    $procs = Get-AgentProcess
    if ($procs.Count -eq 0) {
        Write-Host '실행 중인 에이전트가 없습니다.'
    } else {
        foreach ($proc in $procs) {
            try {
                Stop-Process -Id $proc.ProcessId -Force -ErrorAction Stop
                Write-Host "종료: PID $($proc.ProcessId)" -ForegroundColor Green
            } catch {
                Write-Host "종료 실패: PID $($proc.ProcessId) — $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
    }

    $removed = 0
    foreach ($k in $shortcutDirs.Keys) {
        $lnkPath = Join-Path $shortcutDirs[$k] $shortcutName
        if (Test-Path -LiteralPath $lnkPath) {
            try {
                Remove-Item -LiteralPath $lnkPath -Force -ErrorAction Stop
                Write-Host "삭제: $lnkPath" -ForegroundColor Green
                $removed++
            } catch {
                Write-Host "삭제 실패: $lnkPath — $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
    }

    if ($removed -eq 0) {
        Write-Host '남아 있는 바로가기가 없습니다.'
    }

    if ($Purge -and (Test-Path -LiteralPath $script:AppRoot)) {
        try {
            Remove-Item -LiteralPath $script:AppRoot -Recurse -Force -ErrorAction Stop
            Write-Host "데이터 삭제: $($script:AppRoot)" -ForegroundColor Green
        } catch {
            Write-Host "데이터 삭제 실패(파일이 사용 중일 수 있음): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    Write-Host ''
    Write-Host '제거 완료.' -ForegroundColor Green
    exit 0
}

# WinForms 트레이와 클립보드는 STA 스레드를 요구한다.
# powershell.exe(5.1)는 기본이 STA 이지만 pwsh(7+)는 MTA 라서 명시적으로 막는다.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-Host 'STA 스레드가 필요합니다. powershell.exe(Windows PowerShell 5.1)로 실행하세요.' -ForegroundColor Red
    exit 2
}

Initialize-Native

# 단일 인스턴스 — COM 포트를 배타 점유하므로 중복 실행은 의미가 없다.
$mutex = New-Object System.Threading.Mutex($false, 'Local\DeskHopClipAgent')
if (-not $mutex.WaitOne(0)) {
    Write-Host 'DeskHop 클립보드 에이전트가 이미 실행 중입니다.' -ForegroundColor Yellow
    exit 3
}

try {
    if (-not (Test-Path -LiteralPath $script:AppRoot)) {
        New-Item -ItemType Directory -Path $script:AppRoot -Force | Out-Null
    }

    Write-Log '=== 에이전트 시작 ==='
    Write-Log ("설정: Baud={0} MaxKb={1} PollMs={2} SendCurrent={3}" -f $Baud, $MaxKb, $script:PollMs, [bool]$SendCurrent)

    # 단축키는 트레이 메뉴보다 먼저 준비한다(메뉴가 등록 상태를 표시해야 하므로).
    if (-not $NoHotkeys) { [void](Initialize-Hotkeys) }

    if (-not $NoTray) { Initialize-Tray }

    if ($script:hkError) { Show-Balloon $script:hkError -Force }

    if (-not $NoHotkeys) {
        if ($script:keyReplay) {
            Write-Log '단축키는 가로챈 키를 앱에 다시 주입합니다 (복사/붙여넣기 유지)'
        } else {
            Write-Log '경고: -NoKeyReplay — 가로챈 키를 앱에 돌려주지 않습니다. Ctrl+C/V 조합이면 그 앱에서 복사/붙여넣기가 안 됩니다'
            Show-Balloon '단축키가 Ctrl+C/V 라면 -NoKeyReplay 상태에서 복사/붙여넣기가 동작하지 않습니다.' -Force
        }
    }

    # 켜자마자 상대 클립보드를 덮어쓰지 않도록, 시작 시점 내용은 전송 대상에서 제외한다.
    if (-not $SendCurrent) {
        Set-ClipboardBaseline
        Write-Log '시작 시점 클립보드는 보내지 않습니다 (필요하면 트레이에서 [지금 클립보드 보내기])'
    }

    if (-not (Connect-DeskHop)) {
        Write-Log '초기 연결 실패 — 5초마다 재시도합니다'
        Show-Balloon 'DeskHop 보드를 찾지 못했습니다. Transfer.exe 등이 COM 포트를 잡고 있지 않은지 확인하세요.' -Force
    }

    $nextHeartbeat = Get-Date
    $nextPoll      = (Get-Date).AddMilliseconds($script:PollMs)
    $nextTray      = (Get-Date).AddSeconds(1)
    $nextRetry     = (Get-Date).AddSeconds(5)
    $rxBuffer      = New-Object byte[] 65536

    while (-not $script:quit) {

        # 트레이 메뉴/아이콘 + 단축키(WM_HOTKEY) 메시지 처리.
        # 창이 없으므로 직접 펌프한다.
        if (-not $NoTray -or $null -ne $script:hk) {
            [System.Windows.Forms.Application]::DoEvents()
        }

        $now = Get-Date

        # ---- 단축키 ----
        # WM_HOTKEY 는 위 DoEvents 에서 폼의 WndProc 이 받아 Pending 에 적어 둔다.
        if ($null -ne $script:hk) {
            $hit = $script:hk.TakePending()
            if ($hit -eq 1) { Invoke-HotkeyCopy }
            elseif ($hit -eq 2) { Invoke-HotkeyPaste }
        }

        # ---- 단축키 '보내기': 앱이 클립보드를 갱신할 시간을 준 뒤 전송 ----
        if ($script:copyDue -ne [DateTime]::MinValue -and $now -ge $script:copyDue) {
            $script:copyDue = [DateTime]::MinValue
            if (-not $script:connected) {
                Show-Balloon '상대가 연결되어 있지 않습니다.'
            } else {
                Poll-Clipboard -Force
            }
        }

        # ---- 단축키 '붙여넣기': 응답이 늦으면 로컬 내용으로라도 붙여넣는다 ----
        if ($script:pendingPaste -and $now -gt $script:pasteDeadline) {
            Write-Log '클립보드 응답 지연 — 붙여넣기는 지금 클립보드로 진행'
            Complete-PendingPaste
        }

        # ---- 단축키 '가져오기' 응답 대기 ----
        if ($script:pendingPull -and $now -gt $script:pullDeadline) {
            $script:pendingPull = $false
            Write-Log '클립보드 요청 응답 없음'
            Show-Balloon '상대 응답이 없습니다. 연결 상태를 확인하세요.'
        }

        # ---- 포트 재탐색 요청 ----
        if ($script:reenumerate) {
            $script:reenumerate = $false
            Write-Log '포트 재탐색'
            [void](Connect-DeskHop)
            $nextHeartbeat = $now
            $nextRetry = $now.AddSeconds(5)
        }

        # ---- 시리얼 수신 ----
        if ($null -ne $script:port -and $null -ne $script:parser -and $script:port.IsOpen) {
            try {
                $available = $script:port.BytesToRead
                if ($available -gt 0) {
                    $count = [Math]::Min($available, $rxBuffer.Length)
                    $read = $script:port.Read($rxBuffer, 0, $count)
                    if ($read -gt 0) {
                        $script:parser.Append($rxBuffer, $read)
                    }
                }
            } catch {
                Write-Log "수신 오류: $($_.Exception.Message)"
                Close-Port
                Update-Tray
                $nextRetry = $now.AddSeconds(3)
            }
        }

        Pump-Frames

        # ---- HELLO 하트비트 ----
        if ($now -ge $nextHeartbeat) {
            $nextHeartbeat = $now.AddMilliseconds($script:HeartbeatMs)
            if ($null -ne $script:port -and $script:port.IsOpen) {
                Send-Hello
            }
        }

        # ---- 피어 타임아웃 ----
        if ($script:connected -and $null -ne $script:port -and $script:port.IsOpen) {
            if (($now - $script:lastPeerSeen).TotalMilliseconds -gt $script:PeerTimeoutMs) {
                $script:connected = $false
                Write-Log '피어 응답 없음 — 대기 상태로 전환'
                Update-Tray
            }
        }

        # ---- 클립보드 폴링 ----
        if ($now -ge $nextPoll) {
            $nextPoll = $now.AddMilliseconds($script:PollMs)
            Poll-Clipboard
        }

        # ---- 트레이 상태 갱신 ----
        if ($now -ge $nextTray) {
            $nextTray = $now.AddSeconds(1)
            if (-not $NoTray) { Update-Tray }
        }

        # ---- 미연결 시 재연결 ----
        if ($null -eq $script:port -and $now -ge $nextRetry) {
            $nextRetry = $now.AddSeconds(5)
            Write-Log '재연결 시도'
            [void](Connect-DeskHop)
        }

        Start-Sleep -Milliseconds 20
    }

    # 상대에게 정상 종료를 알린다. 이게 없으면 상대는 6초 뒤에야 회색으로 바뀐다.
    if ($script:connected -and $null -ne $script:port -and $script:port.IsOpen) {
        [void](Send-Frame -Type $script:TUN_BYE -Payload ([byte[]]@($script:myRole)))
        Start-Sleep -Milliseconds 60
    }

    Write-Log '=== 에이전트 종료 ==='
}
finally {
    if ($null -ne $script:hk) {
        try { $script:hk.UnregisterAll() } catch { }
        try { $script:hk.Dispose() } catch { }
        $script:hk = $null
    }
    Remove-Tray
    Close-Port
    try { [void]$mutex.ReleaseMutex() } catch { }
    try { $mutex.Dispose() } catch { }
}
