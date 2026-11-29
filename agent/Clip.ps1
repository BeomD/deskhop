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

    진단:
        .\Clip.ps1 -SelfTest          # 프레이밍/CRC 자체 검사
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

    # 프레이밍/CRC 자체 검사만 수행하고 종료
    [switch]$SelfTest,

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

$script:HeartbeatMs   = 2000       # HELLO 주기
$script:PeerTimeoutMs = 6000       # 이 시간 동안 피어가 조용하면 끊김으로 간주

# =============================================================================
#  네이티브 헬퍼 (C#) — 프레이밍/CRC 는 핫패스이고 바이트 단위라
#  PowerShell 루프로는 너무 느리다. 정책/UI 는 전부 PowerShell 에 둔다.
# =============================================================================

$script:CSharpSource = @'
using System;
using System.Collections.Generic;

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
}
'@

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
            Add-Type -TypeDefinition $script:CSharpSource -Language CSharp -OutputAssembly $tmp -ErrorAction Stop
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
    Add-Type -TypeDefinition $script:CSharpSource -Language CSharp -ErrorAction Stop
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
    param([string]$Text)

    if (-not $script:syncEnabled) { return }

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

    if (-not $script:syncEnabled) { return }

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

    if ($type -eq $script:TUN_CLIP_TEXT) {
        if ($payload.Length -lt 5) { return }
        if ($payload[0] -eq $script:myOrigin) { return }   # 내가 보낸 것의 에코

        $len = [BitConverter]::ToInt32($payload, 1)
        if ($len -lt 0 -or ($len + 5) -gt $payload.Length) {
            Write-Log "CLIP_TEXT 길이 불일치 (len=$len, payload=$($payload.Length))"
            return
        }
        if ($len -eq 0) { return }

        $text = [System.Text.Encoding]::UTF8.GetString($payload, 5, $len)
        Apply-RemoteText -Text $text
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

    if ($ok) { Write-Host 'SelfTest OK' -ForegroundColor Green; return 0 }
    Write-Host 'SelfTest FAILED' -ForegroundColor Red
    return 1
}

# =============================================================================
#  진입점
# =============================================================================

if ($SelfTest) {
    exit (Invoke-SelfTest)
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

    if (-not $NoTray) { Initialize-Tray }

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

        # 트레이 메뉴/아이콘 메시지 처리 (창이 없으므로 직접 펌프한다)
        if (-not $NoTray) {
            [System.Windows.Forms.Application]::DoEvents()
        }

        $now = Get-Date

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
    Remove-Tray
    Close-Port
    try { [void]$mutex.ReleaseMutex() } catch { }
    try { $mutex.Dispose() } catch { }
}
