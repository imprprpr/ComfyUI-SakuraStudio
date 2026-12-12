Option Explicit
Dim fs, shell, folder, python
Set fs = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
folder = fs.GetParentFolderName(WScript.ScriptFullName)
python = fs.BuildPath(fs.GetParentFolderName(folder), "python_embeded\pythonw.exe")
If Not fs.FileExists(python) Then
    MsgBox "Run Install.cmd first, then open Start.vbs in the installed SakuraStudio folder.", 48, "Sakura Studio"
    WScript.Quit 1
End If
shell.CurrentDirectory = folder
shell.Run Chr(34) & python & Chr(34) & " -s " & Chr(34) & fs.BuildPath(folder, "comfyui_client.py") & Chr(34), 0, False
