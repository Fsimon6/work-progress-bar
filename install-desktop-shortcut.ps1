<#
    在桌面创建「上班进度条」快捷方式。
    运行一次即可：powershell -ExecutionPolicy Bypass -File install-desktop-shortcut.ps1
    加 -Startup 可同时设为开机自启。
#>
param([switch]$Startup)

$ErrorActionPreference = 'Stop'
$AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script = Join-Path $AppDir 'WorkProgress.ps1'
$Desktop = [Environment]::GetFolderPath('Desktop')
$LnkPath = Join-Path $Desktop '上班进度条.lnk'

$shell = New-Object -ComObject WScript.Shell
$lnk = $shell.CreateShortcut($LnkPath)
$lnk.TargetPath = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
$lnk.Arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $Script + '"'
$lnk.WorkingDirectory = $AppDir
$lnk.IconLocation = "$env:WINDIR\System32\shell32.dll,177"
$lnk.Description = '桌面上班进度条：今天进度 / 下班倒计时 / 今日已赚'
$lnk.Save()

Write-Host ("桌面快捷方式：{0}" -f $LnkPath)

if ($Startup) {
    $startupDir = [Environment]::GetFolderPath('Startup')
    $copy = Join-Path $startupDir '上班进度条.lnk'
    Copy-Item -LiteralPath $LnkPath -Destination $copy -Force
    Write-Host ("开机自启：{0}" -f $copy)
}
