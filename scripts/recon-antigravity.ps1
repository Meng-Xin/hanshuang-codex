# =============================================================================
#  Antigravity 适配前置探测（只读，不改任何文件）
#
#  用途：确认 Antigravity 的安装位置、配置目录、全局规则/指令文件、记忆存储形态，
#        据此判定适配形态 A（纯文件）/ B（应用内档案）/ C（仅 GUI）。
#  用法：powershell -NoProfile -ExecutionPolicy Bypass -File scripts\recon-antigravity.ps1
# =============================================================================
$ErrorActionPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$H = $env:USERPROFILE
Write-Host "== 1) 安装信息 ==" -ForegroundColor Cyan
Get-ItemProperty 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
                 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
                 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' |
  Where-Object { $_.DisplayName -match 'Antigravity' } |
  Select-Object DisplayName, DisplayVersion, InstallLocation, UninstallString | Format-List

Write-Host "== 2) 配置目录候选 ==" -ForegroundColor Cyan
$cands = @(
  (Join-Path $H '.antigravity'),
  (Join-Path $H '.config\antigravity'),
  (Join-Path $H '.config\Antigravity'),
  (Join-Path $env:APPDATA 'Antigravity'),
  (Join-Path $env:APPDATA 'antigravity'),
  (Join-Path $env:LOCALAPPDATA 'Antigravity'),
  (Join-Path $env:LOCALAPPDATA 'Programs\Antigravity')
)
foreach ($c in $cands) {
  if (Test-Path -LiteralPath $c) { "EXISTS: $c" } else { "MISSING: $c" }
}

Write-Host "== 3) 规则 / 指令文件 ==" -ForegroundColor Cyan
foreach ($c in $cands) {
  if (-not (Test-Path -LiteralPath $c)) { continue }
  Get-ChildItem -LiteralPath $c -Recurse -Depth 3 -File -Include 'AGENTS.md', 'GEMINI.md', 'CLAUDE.md', '*.mdc' |
    Select-Object FullName, Length, LastWriteTime
  Get-ChildItem -LiteralPath $c -Recurse -Depth 3 -Directory -Filter 'rules' |
    ForEach-Object { "RULES DIR: $($_.FullName)"; Get-ChildItem -LiteralPath $_.FullName -File }
}

Write-Host "== 4) settings.json 里的指令键 ==" -ForegroundColor Cyan
foreach ($c in $cands) {
  foreach ($s in @((Join-Path $c 'User\settings.json'), (Join-Path $c 'settings.json'))) {
    if (Test-Path -LiteralPath $s) {
      "SETTINGS: $s"
      Select-String -LiteralPath $s -Pattern 'rule|instruction|prompt|agent|custom' -AllMatches |
        ForEach-Object { "  " + $_.Line.Trim() }
    }
  }
}

Write-Host "== 5) 记忆 / 数据库 ==" -ForegroundColor Cyan
foreach ($c in $cands) {
  if (-not (Test-Path -LiteralPath $c)) { continue }
  Get-ChildItem -LiteralPath $c -Recurse -Depth 4 -File -Include '*.db', '*.sqlite', '*.json' |
    Where-Object { $_.Name -match 'memory|state|history|knowledge|chat|rule' } |
    Select-Object FullName, Length
}

Write-Host "== 6) 进程 ==" -ForegroundColor Cyan
Get-Process | Where-Object { $_.ProcessName -match 'antigravity' } | Select-Object Id, ProcessName, Path