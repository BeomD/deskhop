' DeskHop clipboard agent - on/off toggle launcher
' -------------------------------------------------
' Double-click this file to toggle the agent:
'   running  -> asks it to shut down
'   stopped  -> starts it hidden
'
' This file is ASCII only (VBScript is read as ANSI).
'
' Usage: wscript DeskHopClip.vbs

Option Explicit

Dim shell, fso, baseDir, scriptPath, cmd

Set shell = CreateObject("WScript.Shell")
Set fso   = CreateObject("Scripting.FileSystemObject")

baseDir    = fso.GetParentFolderName(WScript.ScriptFullName)
scriptPath = fso.BuildPath(baseDir, "DeskHopClipToggle.ps1")

If Not fso.FileExists(scriptPath) Then
    MsgBox "DeskHopClipToggle.ps1 not found next to this launcher:" & vbCrLf & scriptPath, _
           16, "DeskHop Clipboard"
    WScript.Quit 1
End If

cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & scriptPath & """"

' 0 = hidden window, False = do not wait for exit
shell.Run cmd, 0, False
