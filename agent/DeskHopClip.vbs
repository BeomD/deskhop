' DeskHop 클립보드 에이전트 숨김 실행기
' ----------------------------------------
' powershell.exe 를 콘솔 창 없이 띄운다. 이 파일은 ASCII 만 사용한다
' (VBScript 는 ANSI 로 해석되므로 한글을 넣지 않는다).
'
' 사용: wscript DeskHopClip.vbs

Option Explicit

Dim shell, fso, baseDir, scriptPath, cmd

Set shell = CreateObject("WScript.Shell")
Set fso   = CreateObject("Scripting.FileSystemObject")

baseDir    = fso.GetParentFolderName(WScript.ScriptFullName)
scriptPath = fso.BuildPath(baseDir, "DeskHopClipAgent.ps1")

If Not fso.FileExists(scriptPath) Then
    MsgBox "DeskHopClipAgent.ps1 not found next to this launcher:" & vbCrLf & scriptPath, _
           16, "DeskHop Clipboard"
    WScript.Quit 1
End If

cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & scriptPath & """"

' 0 = 창 숨김, False = 종료를 기다리지 않음
shell.Run cmd, 0, False
