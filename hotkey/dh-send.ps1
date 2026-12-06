#Requires -Version 5.1
<#
.SYNOPSIS
    선택한 파일을 DeskHop 터널로 상대 PC 의 다운로드 폴더에 보낸다.

.DESCRIPTION
    탐색기에서 파일을 클릭한 뒤 단축키만 누르면 동작한다. 상주 프로세스 없음.
    (시작 메뉴 바로가기의 "바로 가기 키"를 Windows 가 대신 잡아준다 — install-sender.ps1)

    파일을 고르는 순서
      1) 인자로 받은 경로 (탐색기에서 바로가기 위로 드래그&드롭 가능)
      2) 지금 앞에 있는 탐색기 창의 선택 항목
      3) 클립보드에 복사된 파일(CF_HDROP)

.EXAMPLE
    dh-send.ps1
        탐색기에서 선택한 파일을 보낸다.

.EXAMPLE
    dh-send.ps1 -Path C:\temp\a.zip -Quiet
        파일을 직접 지정, 조용히.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$Path,

    [string]$Port,                    # 생략 시 자동 탐색 (MI_00)
    [string]$Exe,                     # Transfer.exe 경로
    [int]$MI = 0,                     # CDC 인터페이스 인덱스 (터널 = 0)
    [switch]$Quiet,                   # 로그만 남기고 창/메시지 없음
    [switch]$NoWait                   # 전송 완료를 기다리지 않음 (대용량)
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dh-common.ps1')

# --------------------------------------------------------------------------
#  탐색기 선택 항목 읽기
# --------------------------------------------------------------------------
if (-not ('Dh.Win' -as [type])) {
    Add-Type -Namespace Dh -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern System.IntPtr GetForegroundWindow();
'@ -ErrorAction SilentlyContinue
}

function Get-ExplorerSelection {
    $fg = [IntPtr]::Zero
    try { $fg = [Dh.Win]::GetForegroundWindow() } catch { }

    $shell = $null
    try { $shell = New-Object -ComObject Shell.Application } catch { return $null }

    $fallback = $null
    foreach ($w in @($shell.Windows())) {
        $h = [IntPtr]::Zero
        try { $h = [IntPtr]$w.HWND } catch { continue }
        $items = @()
        try { $items = @($w.Document.SelectedItems() | ForEach-Object { $_.Path }) } catch { }
        if ($items.Count -eq 0) { continue }
        if ($h -ne [IntPtr]::Zero -and $h -eq $fg) { return $items }   # 앞에 있는 창 우선
        if (-not $fallback) { $fallback = $items }
    }
    return $fallback
}

function Get-ClipboardFiles {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $list = [System.Windows.Forms.Clipboard]::GetFileDropList()
        if ($list -and $list.Count -gt 0) { return @($list) }
    } catch { }
    return $null
}

# --------------------------------------------------------------------------
#  본체
# --------------------------------------------------------------------------
try {
    $files = @()
    if ($Path) {
        $files = @($Path | ForEach-Object { $_.Trim('"').Trim() } | Where-Object { $_ })
    }
    if ($files.Count -eq 0) { $files = @(Get-ExplorerSelection) }
    if ($files.Count -eq 0) { $files = @(Get-ClipboardFiles) }

    # 존재하는 것만 남긴다 (드래그&드롭 시 붙는 따옴표/후행 공백 방어)
    $files = @($files | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
    if ($files.Count -eq 0) {
        throw '보낼 파일이 없습니다. 탐색기에서 파일을 선택한 뒤 단축키를 누르세요.'
    }

    $exe = Resolve-TransferExe -Exe $Exe -Hint $PSScriptRoot
    $com = Resolve-DhPort -Port $Port -MI $MI

    Write-DhLog ("보내기 시작: {0}개 -> {1}  [{2}]" -f $files.Count, $com, ($files -join ' | ')) -Echo:(-not $Quiet)

    $cliArgs = @('tunnel', 'send', $com) + $files
    if ($NoWait) {
        # Start-Process 는 인자를 알아서 인용하지 않는다 — 직접 감싼다.
        $argLine = (@('tunnel', 'send', $com) + ($files | ForEach-Object { '"{0}"' -f $_ })) -join ' '
        Start-Process -FilePath $exe -ArgumentList $argLine -WindowStyle Hidden | Out-Null
        Write-DhLog '전송을 백그라운드로 시작했습니다.'
        exit 0
    }

    & $exe @cliArgs 2>&1 | ForEach-Object { Write-DhLog ([string]$_) }
    if ($LASTEXITCODE -ne 0) { throw "Transfer 가 코드 $LASTEXITCODE 로 종료했습니다." }

    Write-DhLog '보내기 완료'
    exit 0
}
catch {
    Write-DhLog ('오류: ' + $_.Exception.Message)
    if (-not $Quiet) { Show-DhError $_.Exception.Message }
    exit 1
}
