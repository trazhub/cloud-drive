' Starts Cloud Drive without a console window.
' PROFILE picks an independent drive (own settings, account and letter).
' "" = main drive (data\), "r2" = Cloudflare R2 drive (data-r2\).
PROFILE = ""

Set sh = CreateObject("WScript.Shell")
dir = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
extra = ""
If PROFILE <> "" Then extra = extra & " -DriveProfile " & PROFILE
If WScript.Arguments.Count > 0 Then extra = extra & " -AutoStart"
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & dir & "\CloudDrive.ps1""" & extra, 0, False
