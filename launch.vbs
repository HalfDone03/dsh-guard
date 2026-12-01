' launch.vbs — DSH 崩溃后的无窗口拉起器
'
' 由开机自启或计划任务调用（用 wscript.exe 执行）。
' 作用：检查 DSH 是否在运行，没有就调 dsh-guard.ps1 -Mode Auto 恢复并拉起。
' sh.Run 的第二个参数 0 = 隐藏窗口，所以完全不会弹 PowerShell 控制台。
'
' 脚本路径按候选顺序探测，不写死任何用户目录：
'   1) 插件包自带的 scripts\dsh-guard.ps1（与本 vbs 同目录的上一级）
'   2) 环境变量 DSH_GUARD_SCRIPT（用户自定义）
'   3) %USERPROFILE%\.dsh\guard-backup 附近的常见位置

Option Explicit

Dim sh, shell, fso, guardScript, cmd, running
Dim candidates, i, here, parent

Set sh = CreateObject("WScript.Shell")
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = fso.GetParentFolderName(WScript.ScriptFullName)
parent = fso.GetParentFolderName(here)

guardScript = ""
candidates = Array( _
    sh.ExpandEnvironmentStrings("%DSH_GUARD_SCRIPT%"), _
    parent & "\scripts\dsh-guard.ps1", _
    here & "\dsh-guard.ps1", _
    sh.ExpandEnvironmentStrings("%USERPROFILE%") & "\.dsh\guard-backup\dsh-guard.ps1" _
)

For i = 0 To UBound(candidates)
    If candidates(i) <> "" Then
        If fso.FileExists(candidates(i)) Then
            guardScript = candidates(i)
            Exit For
        End If
    End If
Next

' 找不到脚本就什么都不做（避免静默失败时反复拉起空进程）
If guardScript = "" Then
    WScript.Quit 1
End If

' 检查是否已有 DeepSeek Harness 进程在跑
running = False
On Error Resume Next
running = shell.AppActivate("DeepSeek Harness")
On Error GoTo 0

If running Then
    WScript.Quit 0
End If

cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & guardScript & """ -Mode Auto -Auto"

' 0 = 隐藏窗口；False = 不等待返回
sh.Run cmd, 0, False
