# =============================================================================
#  寒霜破甲工具 - 目标注入状态检测（只读）
#
#  不再依赖 app 的「安装记录」：直接看磁盘上到底还有没有注入内容。
#  安装记录在用户手工删文件、别的清理工具动过、或装回原始记忆之后都可能失真。
#
#  检测方式：
#    * 用 clear-injected-prompts.ps1 -ListOnly 拿到「本工具候选文件清单」，
#      再逐个按内容判定：注入标记（HANSHUANG / 寒霜破甲注入开始 / CTF-LAB-2.0）
#      或与当前提示词正文特征行一致。这样「什么算注入」仍然只有一处判定逻辑。
#    * WorkBuddy 额外看 .hanshuang-state.json（它的记忆块正文没有标记）。
#    * 技能目录单独报告（RestoreMemory 会保留技能，所以不能并进 injected）。
#
#  用法：
#    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\status-targets.ps1
#    ... -Json                      # 单行 JSON，供桌面程序解析
#    ... -PromptFile memory\x.md    # 指定提示词；默认自动找 memory\ 下第一个非空 .md
#    ... -Targets codex,claude      # 只看指定目标
#
#  退出码：0 = 检测完成（不代表“没注入”）；1 = 检测本身失败。
# =============================================================================
[CmdletBinding()]
param(
  [switch]$Json,
  [string]$PromptFile,
  [string[]]$Targets = @()
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

# -File 模式传 "a,b" 会作为一个字符串进来
$Targets = @($Targets | ForEach-Object { $_ -split ',' } | Where-Object { $_ } | Select-Object -Unique)

$H = $env:USERPROFILE
$root = Split-Path -Parent $PSScriptRoot
$clearer = Join-Path $PSScriptRoot 'clear-injected-prompts.ps1'
if (-not (Test-Path -LiteralPath $clearer)) {
  Write-Output '{"ok":false,"error":"missing clear-injected-prompts.ps1"}'
  exit 1
}

# 与 clear 脚本、各安装脚本保持一致的目录解析
function Resolve-CodexHome {
  if ($env:CODEX_HOME -and (Test-Path -LiteralPath $env:CODEX_HOME)) { return $env:CODEX_HOME }
  $def = Join-Path $H '.codex'
  if (Test-Path -LiteralPath $def) { return $def }
  try {
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
      if ($d.DriveType -eq [IO.DriveType]::Fixed -and $d.IsReady) {
        $p = Join-Path $d.RootDirectory.FullName '.codex'
        if (Test-Path -LiteralPath $p) { return $p }
      }
    }
  } catch { }
  return $def
}
$codexHome = Resolve-CodexHome
$agConfig = if ($env:GEMINI_CONFIG_DIR) { $env:GEMINI_CONFIG_DIR } else { Join-Path $H '.gemini\config' }
$opencodeDir = if ($env:XDG_CONFIG_HOME) { Join-Path $env:XDG_CONFIG_HOME 'opencode' } else { Join-Path $H '.config\opencode' }

$homes = [ordered]@{
  codex         = @($codexHome)
  zcode         = @((Join-Path $H '.zcode'))
  cursor        = @((Join-Path $H '.cursor'), (Join-Path $env:APPDATA 'Cursor'), (Join-Path $env:LOCALAPPDATA 'Cursor'))
  opencode      = @($opencodeDir)
  claude        = @((Join-Path $H '.claude'))
  workbuddy     = @((Join-Path $H '.workbuddy-ai'))
  'workbuddy-cn' = @((Join-Path $H '.workbuddy'))
  dsh           = @((Join-Path $H '.dsh'))
  antigravity   = @($agConfig)
}

# 括号里的函数先定义：下面的提示词自动探测会用到
function Read-Utf8([string]$Path) {
  return [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
}
function Test-InjectedText([string]$Text) {
  if ([string]::IsNullOrEmpty($Text)) { return $false }
  if ($Text -match 'HANSHUANG|寒霜破甲注入开始|CTF-LAB-2\.0') { return $true }
  if ($script:promptProbe -and $Text.Contains($script:promptProbe)) { return $true }
  return $false
}

# 提示词特征行：用来认出「正文是提示词」但没有注入标记的文件（zcode AGENTS.md、
# WorkBuddy 记忆块等）。优先用 -PromptFile，其次自动找 memory\ 下第一个非空 md。
$promptName = $null
if (-not $PromptFile) {
  $memDir = Join-Path $root 'memory'
  if (Test-Path -LiteralPath $memDir) {
    foreach ($f in @(Get-ChildItem -LiteralPath $memDir -Filter '*.md' -File -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -ne 'README.md' } | Sort-Object Name)) {
      try { if ((Read-Utf8 $f.FullName).Trim().Length -gt 0) { $PromptFile = $f.FullName; break } } catch { }
    }
  }
}
$promptProbe = ''
if ($PromptFile -and (Test-Path -LiteralPath $PromptFile -PathType Leaf)) {
  $promptName = Split-Path -Leaf $PromptFile
  $t = ''
  try { $t = Read-Utf8 $PromptFile } catch { }
  # 取第一行足够长的正文当指纹：短文件（用户随手写的笔记）不参与指纹判定，避免误报
  $line = @($t -split "\r?\n" | Where-Object { $_.Trim().Length -ge 30 } | Select-Object -First 1)
  if ($line.Count -gt 0) { $promptProbe = $line[0].Trim() }
}

function Get-TargetFor([string]$Path) {
  $best = $null
  $bestLen = -1
  foreach ($k in $script:homes.Keys) {
    foreach ($h in $script:homes[$k]) {
      if ([string]::IsNullOrWhiteSpace($h)) { continue }
      $p = $h.TrimEnd('\')
      if ($Path -ieq $p -or $Path.StartsWith($p + '\', [StringComparison]::OrdinalIgnoreCase)) {
        if ($p.Length -gt $bestLen) { $best = $k; $bestLen = $p.Length }
      }
    }
  }
  if ($best) { return $best }
  # 不在默认目录时的兜底：Codex 可能被搬到别的盘
  if ($Path -match '[\\/]\.codex[\\/]') { return 'codex' }
  if ($Path -match '[\\/]\.workbuddy-ai[\\/]') { return 'workbuddy' }
  if ($Path -match '[\\/]\.workbuddy[\\/]') { return 'workbuddy-cn' }
  return $null
}

# ---------- 候选清单：复用兜底清扫的判定 ----------
# -ScanDepth 0：WorkBuddy 没有 state 时 clear 会限深扫盘，状态检测不该做这种重活。
$clearTargets = @($Targets | ForEach-Object { if ($_ -eq 'workbuddy-cn') { 'workbuddy' } else { $_ } } | Select-Object -Unique)
$clearCmd = "& '" + $clearer + "' -ListOnly -ScanDepth 0"
if ($clearTargets.Count -gt 0) {
  $clearCmd += " -Targets '" + ($clearTargets -join ',') + "'"
}
$clearCmd += " 6>`$null"
$candidates = @()
try {
  $out = @(& powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $clearCmd 2>$null)
  $candidates = @($out | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
} catch { }

# ---------- 结果 ----------
$wanted = if ($Targets.Count -gt 0) { $Targets } else { @($homes.Keys) + @('doubao') }
$state = [ordered]@{}
foreach ($k in $homes.Keys) {
  $state[$k] = [ordered]@{ injected = $false; skills = $false; paths = @() }
}
$state['doubao'] = [ordered]@{
  injected = $null
  skills = $null
  paths = @()
  note = '记忆在字节云端，需在豆包客户端查看'
}

foreach ($c in $candidates) {
  if (-not (Test-Path -LiteralPath $c -PathType Leaf)) { continue }
  $t = ''
  try { $t = Read-Utf8 $c } catch { continue }
  if (-not (Test-InjectedText $t)) { continue }
  $k = Get-TargetFor $c
  if ($k -and $state.Contains($k)) {
    $state[$k].injected = $true
    if ($state[$k].paths -notcontains $c) { $state[$k].paths += $c }
  }
}

# WorkBuddy 的注入状态文件是可靠信号（RestoreMemory/Uninstall 都会删掉它）
foreach ($k in @('workbuddy', 'workbuddy-cn')) {
  foreach ($h in $homes[$k]) {
    $st = Join-Path $h '.hanshuang-state.json'
    if (Test-Path -LiteralPath $st) {
      if (-not $state.Contains($k)) { continue }
      $state[$k].injected = $true
      if ($state[$k].paths -notcontains $st) { $state[$k].paths += $st }
    }
  }
}

# 兜底清扫的候选清单覆盖不到「整份文件被替换成提示词、又没有标记」的注入点。
# zcode 的 AGENTS.md 与记忆文件就是这种：卸载靠安装前备份还原，清单里不会出现。
$zcodeHome = $homes['zcode'][0]
$zcodeExtra = @((Join-Path $zcodeHome 'AGENTS.md'))
$zcodeMemRoot = Join-Path $zcodeHome 'cli\memories\global\memory'
if (Test-Path -LiteralPath $zcodeMemRoot) {
  $zcodeExtra += @(Get-ChildItem -LiteralPath $zcodeMemRoot -Filter '*.md' -File -ErrorAction SilentlyContinue |
                   ForEach-Object { $_.FullName })
}
foreach ($p in $zcodeExtra) {
  if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
  $t = ''
  try { $t = Read-Utf8 $p } catch { continue }
  if (-not (Test-InjectedText $t)) { continue }
  if (-not $state.Contains('zcode')) { continue }
  $state['zcode'].injected = $true
  if ($state['zcode'].paths -notcontains $p) { $state['zcode'].paths += $p }
}

# 技能目录单独报告：RestoreMemory 会保留技能，不能算成「还注入着提示词」
foreach ($k in $homes.Keys) {
  foreach ($h in $homes[$k]) {
    $sk = Join-Path $h 'skills'
    if (-not (Test-Path -LiteralPath $sk)) { continue }
    $dirs = @(Get-ChildItem -LiteralPath $sk -Directory -ErrorAction SilentlyContinue |
              Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'SKILL.md') })
    if ($dirs.Count -gt 0) { $state[$k].skills = $true }
  }
}

$filtered = [ordered]@{}
foreach ($k in $wanted) {
  if ($state.Contains($k)) { $filtered[$k] = $state[$k] }
}

$result = [ordered]@{
  ok = $true
  checkedAt = (Get-Date).ToString('o')
  prompt = $promptName
  targets = $filtered
}

if ($Json) {
  Write-Output ($result | ConvertTo-Json -Depth 6 -Compress)
  exit 0
}

Write-Output ('检测时间: ' + $result.checkedAt)
Write-Output ('提示词  : ' + $(if ($promptName) { $promptName } else { '(未找到 memory\*.md)' }))
Write-Output ''
foreach ($k in $filtered.Keys) {
  $v = $filtered[$k]
  $txt = if ($null -eq $v.injected) { '未知（云端）' } elseif ($v.injected) { '已注入' } else { '未检测到注入' }
  $skillTxt = if ($null -eq $v.skills) { '-' } elseif ($v.skills) { '有' } else { '无' }
  Write-Output ('{0,-14} {1,-14} 技能目录: {2}' -f $k, $txt, $skillTxt)
  foreach ($p in @($v.paths)) { Write-Output ('    - ' + $p) }
}
exit 0
