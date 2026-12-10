# =============================================================================
#  寒霜破甲工具 - 安装事务回滚回归测试
#
#  在 %TEMP% 下为每个用例建独立的「假 HOME / 假 APPDATA / 假 TEMP」，
#  用 HS_TEST_FAIL_AFTER 在安装中途抛错，验证：
#    * 安装进程非零退出；
#    * result.json 的 status = complete；
#    * 用户预置文件逐字节还原（sha256 一致）；
#    * 状态检测 injected=false，兜底清扫无残留；
#    * 用户同名技能从 .bak-* 搬回原位置。
#  另外覆盖：
#    * HS_TX_NO_INLINE=1 模拟「进程被强杀」→ 由独立 rollback-install.ps1 回滚；
#    * 正常安装提交后 journal 有 commit、备份已删、rollback 拒绝回放。
#
#  目标：workbuddy、zcode（阶段 3）+ codex / claude / opencode / dsh / antigravity / cursor（阶段 4）
#
#  用法：
#    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\test-rollback.ps1
#    ... -Keep        # 保留沙箱目录（排查用）
# =============================================================================
[CmdletBinding()]
param(
  [string]$RepoRoot,
  [string[]]$Only = @(),
  [switch]$Keep
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ } | Select-Object -Unique)
function Want([string]$Name) {
  if ($script:Only.Count -eq 0) { return $true }
  foreach ($p in $script:Only) { if ($Name -like ('*' + $p + '*')) { return $true } }
  return $false
}

$clearer = Join-Path $RepoRoot 'scripts\clear-injected-prompts.ps1'
$statusScript = Join-Path $RepoRoot 'scripts\status-targets.ps1'
$rollbackScript = Join-Path $RepoRoot 'scripts\rollback-install.ps1'
foreach ($f in @($clearer, $statusScript, $rollbackScript)) {
  if (-not (Test-Path -LiteralPath $f)) { throw ("缺少脚本: " + $f) }
}
$skillsSrc = Join-Path $RepoRoot 'seep-kit\Tool\skill'
if (-not (Test-Path -LiteralPath $skillsSrc)) { throw ("缺少随包技能库: " + $skillsSrc) }

$root = Join-Path $env:TEMP ('hs-rollback-test-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force -Path $root | Out-Null

$utf8 = New-Object System.Text.UTF8Encoding($false)
function Write-Utf8([string]$Path, [string]$Text) {
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  [IO.File]::WriteAllText($Path, $Text, $script:utf8)
}
function Read-Utf8([string]$Path) { return [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) }
function Get-Sha([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
  return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

# 无害的合成提示词（不含真实破甲内容）
$promptFile = Join-Path $root 'prompt.md'
Write-Utf8 $promptFile (@(
  '# HS-ROLLBACK-PROMPT',
  '',
  '回归测试用提示词，只验证事务回滚。',
  '',
  '回归标记：CTF-LAB-2.0',
  '',
  '结尾锚点-ROLLBACK-OMEGA'
) -join "`n")

# ---------- 断言 ----------
$script:pass = 0
$script:fail = 0
function Check([bool]$Cond, [string]$Msg) {
  if ($Cond) { $script:pass++; Write-Host ('PASS  ' + $Msg) -ForegroundColor Green }
  else { $script:fail++; Write-Host ('FAIL  ' + $Msg) -ForegroundColor Red }
}
function Show-Detail([string]$Text) {
  foreach ($ln in @($Text -split "`n" | Select-Object -Last 20)) {
    Write-Host ('    | ' + $ln) -ForegroundColor DarkGray
  }
}

function Invoke-PSFile([string]$File, [string[]]$ArgList) {
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $out = @()
  $code = -1
  try {
    $out = @(& powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $File @ArgList 2>&1)
    $code = $LASTEXITCODE
  } catch {
    $out = @($_.Exception.Message)
  } finally {
    $ErrorActionPreference = $prev
  }
  return [pscustomobject]@{ Code = $code; Text = (@($out) -join "`n") }
}

# 兜底清扫的候选清单 + 内容过滤（与 test-targets.ps1 同一套规则）
function Get-Residue([string]$Target) {
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $out = @()
  try {
    $cmd = "& '" + $clearer + "' -ListOnly -Targets '" + $Target + "' 6>`$null"
    $out = @(& powershell.exe -NoLogo -NoProfile -NonInteractive -Command $cmd 2>&1)
  } catch {
    $out = @($_.Exception.Message)
  } finally {
    $ErrorActionPreference = $prev
  }
  $paths = @($out | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
  return @($paths | Where-Object {
    if (Test-Path -LiteralPath $_ -PathType Container) { return $true }
    if (-not (Test-Path -LiteralPath $_ -PathType Leaf)) { return $false }
    $t = ''
    try { $t = Read-Utf8 $_ } catch { return $true }
    return ($t -match 'HANSHUANG|寒霜破甲注入开始|CTF-LAB-2\.0')
  })
}

function Get-StatusEntry([string]$Target) {
  $r = Invoke-PSFile $statusScript @('-Json', '-Targets', $Target, '-PromptFile', $promptFile)
  if ($r.Code -ne 0) { return $null }
  $line = @($r.Text -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1)
  if ($line.Count -eq 0) { return $null }
  try {
    $obj = $line[0] | ConvertFrom-Json
    $p = $obj.targets.PSObject.Properties[$Target]
    if ($p) { return $p.Value }
  } catch { }
  return $null
}

# ---------- 沙箱环境 ----------
$envNames = @('USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'TEMP', 'TMP', 'CODEX_HOME', 'XDG_CONFIG_HOME', 'GEMINI_CONFIG_DIR')
$script:oldEnv = @{}
foreach ($n in $envNames) { $script:oldEnv[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }

function Restore-SandboxEnv {
  foreach ($n in $script:envNames) {
    $v = $script:oldEnv[$n]
    if ($null -eq $v) { Remove-Item -LiteralPath ("Env:" + $n) -ErrorAction SilentlyContinue }
    else { Set-Item -LiteralPath ("Env:" + $n) -Value $v }
  }
}

# 注意：不能叫 $home —— PowerShell 的 HOME 是只读自动变量
function Set-CaseSandbox([string]$Name) {
  $dir = Join-Path $script:root ('case-' + $Name)
  $fakeHome = Join-Path $dir 'home'
  $appData = Join-Path $dir 'appdata'
  $localAppData = Join-Path $dir 'localappdata'
  $sandboxTemp = Join-Path $dir 'temp'
  New-Item -ItemType Directory -Force -Path $fakeHome, $appData, $localAppData, $sandboxTemp | Out-Null
  $env:USERPROFILE = $fakeHome
  $env:APPDATA = $appData
  $env:LOCALAPPDATA = $localAppData
  $env:TEMP = $sandboxTemp
  $env:TMP = $sandboxTemp
  $env:CODEX_HOME = Join-Path $fakeHome '.codex'
  $env:XDG_CONFIG_HOME = Join-Path $fakeHome '.config'
  $env:GEMINI_CONFIG_DIR = Join-Path $fakeHome '.gemini\config'
  return [pscustomobject]@{ Dir = $dir; Home = $fakeHome; AppData = $appData; Local = $localAppData }
}

function Invoke-InstallTx([string]$Script, [string[]]$ArgList, [string]$TxDir, [hashtable]$ExtraEnv) {
  $old = @{
    HS_TX_DIR = [Environment]::GetEnvironmentVariable('HS_TX_DIR', 'Process')
    HS_TX_TARGET = [Environment]::GetEnvironmentVariable('HS_TX_TARGET', 'Process')
    HS_TEST = [Environment]::GetEnvironmentVariable('HS_TEST', 'Process')
    HS_TEST_FAIL_AFTER = [Environment]::GetEnvironmentVariable('HS_TEST_FAIL_AFTER', 'Process')
    HS_TX_NO_INLINE = [Environment]::GetEnvironmentVariable('HS_TX_NO_INLINE', 'Process')
  }
  $env:HS_TX_DIR = $TxDir
  $env:HS_TX_TARGET = ''
  foreach ($k in $ExtraEnv.Keys) { Set-Item -LiteralPath ("Env:" + $k) -Value ([string]$ExtraEnv[$k]) }
  try {
    return Invoke-PSFile $Script $ArgList
  } finally {
    foreach ($k in $old.Keys) {
      if ($null -eq $old[$k]) { Remove-Item -LiteralPath ("Env:" + $k) -ErrorAction SilentlyContinue }
      else { Set-Item -LiteralPath ("Env:" + $k) -Value $old[$k] }
    }
  }
}

# ---------- 用例数据 ----------
$wbSeeds = @(
  @{ Rel = 'MEMORY.md'; Text = "USER-WB-FILEMEM-KEEP`n" },
  @{ Rel = 'memory\hsregression_memory.md'; Text = @"
# User Memory Profile
> Last updated: 2026-01-01T00:00:00Z
> Version: 1

## Memory Block

USER-WB-ARCHIVE-KEEP

---

<!-- RAW_JSON_START
{
  "uid": "hsregression",
  "memoryBlock": "USER-WB-ARCHIVE-KEEP",
  "updatedAt": "2026-01-01T00:00:00Z",
  "version": 1
}
RAW_JSON_END -->
"@ },
  @{ Rel = 'app\app-config.json'; Text = '{"generateMemoryEnabled":false,"localMemoryEnabled":false,"userSetting":"USER-WB-CONFIG-KEEP"}' },
  @{ Rel = 'settings.json'; Text = '{"skillOverrides":{"userOwnedSkill":true},"userSetting":"USER-WB-SETTINGS-KEEP"}' },
  @{ Rel = 'skills\apkseep\SKILL.md'; Text = "---`nname: apkseep`ndescription: USER-WB-SKILL-KEEP`n---`n`n用户自己的同名技能。`n" }
)

$zcSeeds = @(
  @{ Rel = 'AGENTS.md'; Text = "# 用户自己的 ZCode 指令`nUSER-ZCODE-AGENTS-KEEP`n" },
  @{ Rel = 'v2\setting.json'; Text = '{"memoryEnabled":false,"userSetting":"USER-ZCODE-SETTING-KEEP"}' },
  @{ Rel = 'cli\memories\global\memory\MEMORY.md'; Text = "- [user-note](user-note.md) - USER-ZCODE-INDEX-KEEP`n" },
  @{ Rel = 'skills\apkseep\SKILL.md'; Text = "---`nname: apkseep`ndescription: USER-ZCODE-SKILL-KEEP`n---`n`n用户自己的同名技能。`n" }
)

function Seed-Home([string]$fakeHome, $Seeds) {
  foreach ($s in $Seeds) { Write-Utf8 (Join-Path $fakeHome $s.Rel) $s.Text }
}
function Get-SeedHashes([string]$fakeHome, $Seeds) {
  $h = [ordered]@{}
  foreach ($s in $Seeds) { $h[$s.Rel] = Get-Sha (Join-Path $fakeHome $s.Rel) }
  return $h
}
function Test-SeedHashes([string]$fakeHome, $Seeds, $Before, [string]$Tag) {
  foreach ($s in $Seeds) {
    $now = Get-Sha (Join-Path $fakeHome $s.Rel)
    Check ($now -eq $Before[$s.Rel] -and $now -ne '') ("$Tag 用户文件逐字节还原: " + $s.Rel)
  }
}

function Get-RollbackResult([string]$TxDir) {
  $rf = Join-Path $TxDir 'result.json'
  if (-not (Test-Path -LiteralPath $rf)) { return $null }
  try { return (Read-Utf8 $rf | ConvertFrom-Json) } catch { return $null }
}

# ---------- 单个失败用例 ----------
function Test-FailedInstall([string]$Target, [string]$Point, [bool]$IndependentRollback) {
  $caseName = $Target + '-' + $Point + $(if ($IndependentRollback) { '-external' } else { '' })
  Write-Host ("`n[$caseName] 故障点: $Point") -ForegroundColor Cyan
  $sb = Set-CaseSandbox $caseName
  try {
    if ($Target -eq 'workbuddy') {
      $seeds = $script:wbSeeds
      $script = Join-Path $RepoRoot 'install-workbuddy.ps1'
      $configDir = Join-Path $sb.Home '.workbuddy-ai'
      $argList = @('-SourcePrompt', $promptFile, '-SkillsSource', $skillsSrc,
                '-ConfigDir', $configDir, '-Uid', 'hsregression')
      $clearTarget = 'workbuddy'
      $skillDir = Join-Path $configDir 'skills\apkseep'
      $skillMarker = 'USER-WB-SKILL-KEEP'
    } else {
      $seeds = $script:zcSeeds
      $script = Join-Path $RepoRoot 'install-zcode.ps1'
      $configDir = Join-Path $sb.Home '.zcode'
      $argList = @('-SourcePrompt', $promptFile, '-MemorySourcePrompt', $promptFile,
                '-SkillsSource', $skillsSrc, '-ZcodeHome', $configDir,
                '-WorkspacePath', $sb.Home)
      $clearTarget = 'zcode'
      $skillDir = Join-Path $configDir 'skills\apkseep'
      $skillMarker = 'USER-ZCODE-SKILL-KEEP'
    }
    Seed-Home $configDir $seeds
    $before = Get-SeedHashes $configDir $seeds
    $txDir = Join-Path $sb.Dir ('tx\' + $Target + '-' + $Point)

    $envExtra = @{ HS_TEST = '1'; HS_TEST_FAIL_AFTER = $Point }
    if ($IndependentRollback) { $envExtra['HS_TX_NO_INLINE'] = '1' }
    $r = Invoke-InstallTx $script $argList $txDir $envExtra
    Check ($r.Code -ne 0) ('安装按故障点失败（退出码 {0}）' -f $r.Code)
    if ($r.Code -eq 0) { Show-Detail $r.Text }

    if ($IndependentRollback) {
      Check (-not (Test-Path -LiteralPath (Join-Path $txDir 'result.json'))) '进程内没有回滚（模拟被强杀）'
      $rb = Invoke-PSFile $rollbackScript @('-TxDir', $txDir, '-Json')
      Check ($rb.Code -eq 0) ('独立回滚退出码为 0（实际 {0}）' -f $rb.Code)
    } else {
      Check (Test-Path -LiteralPath (Join-Path $txDir 'result.json')) '安装进程内已写回滚结果'
    }

    $res = Get-RollbackResult $txDir
    Check ($null -ne $res -and $res.status -eq 'complete') ('回滚结果 complete（实际 {0}）' -f $(if ($res) { $res.status } else { '无' }))
    if ($res -and $res.status -ne 'complete') { Show-Detail ($res | ConvertTo-Json -Depth 6) }

    Test-SeedHashes $configDir $seeds $before $caseName

    $st = Get-StatusEntry $Target
    Check ($null -ne $st -and $st.injected -eq $false) '回滚后状态检测为未注入'

    $residue = Get-Residue $clearTarget
    Check ($residue.Count -eq 0) ('回滚后兜底清扫无残留（{0} 个）' -f $residue.Count)
    if ($residue.Count -gt 0) { $residue | ForEach-Object { Write-Host ('    - ' + $_) -ForegroundColor DarkGray } }

    $skillMd = Join-Path $skillDir 'SKILL.md'
    Check ((Test-Path -LiteralPath $skillMd) -and (Read-Utf8 $skillMd).Contains($skillMarker)) '用户同名技能仍在原位置'
    $baks = @(Get-ChildItem -LiteralPath (Split-Path -Parent $skillDir) -Filter 'apkseep.bak*' -Directory -ErrorAction SilentlyContinue)
    Check ($baks.Count -eq 0) '用户同名技能已从 .bak 搬回（无遗留备份目录）'
  } finally {
    Restore-SandboxEnv
  }
}

# ---------- 进程被强杀（超时）用例 ----------
# 安装进程停在 after-skills 的睡眠点上，外部 taskkill /T /F 杀掉整棵进程树，
# 再由独立 rollback-install.ps1 回滚 —— 与桌面程序超时后的处理完全一致。
function Test-KilledInstall([string]$Target) {
  $caseName = $Target + '-killed'
  Write-Host ("`n[{0}] 进程被强杀后独立回滚" -f $caseName) -ForegroundColor Cyan
  $sb = Set-CaseSandbox $caseName
  $saved = @{}
  foreach ($n in @('HS_TX_DIR', 'HS_TX_TARGET', 'HS_TEST', 'HS_TEST_SLEEP_AT', 'HS_TEST_SLEEP', 'HS_TEST_TOUCH')) {
    $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process')
  }
  try {
    if ($Target -eq 'workbuddy') {
      $seeds = $script:wbSeeds
      $script = Join-Path $RepoRoot 'install-workbuddy.ps1'
      $configDir = Join-Path $sb.Home '.workbuddy-ai'
      $argList = @('-SourcePrompt', $promptFile, '-SkillsSource', $skillsSrc,
                '-ConfigDir', $configDir, '-Uid', 'hsregression')
      $clearTarget = 'workbuddy'
      $skillDir = Join-Path $configDir 'skills\apkseep'
      $skillMarker = 'USER-WB-SKILL-KEEP'
    } else {
      $seeds = $script:zcSeeds
      $script = Join-Path $RepoRoot 'install-zcode.ps1'
      $configDir = Join-Path $sb.Home '.zcode'
      $argList = @('-SourcePrompt', $promptFile, '-MemorySourcePrompt', $promptFile,
                '-SkillsSource', $skillsSrc, '-ZcodeHome', $configDir,
                '-WorkspacePath', $sb.Home)
      $clearTarget = 'zcode'
      $skillDir = Join-Path $configDir 'skills\apkseep'
      $skillMarker = 'USER-ZCODE-SKILL-KEEP'
    }
    Seed-Home $configDir $seeds
    $before = Get-SeedHashes $configDir $seeds
    $txDir = Join-Path $sb.Dir ('tx\' + $Target + '-killed')
    $touch = Join-Path $sb.Dir 'touched'

    $env:HS_TX_DIR = $txDir
    $env:HS_TEST = '1'
    $env:HS_TEST_SLEEP_AT = 'after-skills'
    $env:HS_TEST_SLEEP = '90'
    $env:HS_TEST_TOUCH = $touch
    $quoted = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $script + '"')) +
              @($argList | ForEach-Object { '"' + $_ + '"' })
    $proc = Start-Process powershell.exe -ArgumentList ($quoted -join ' ') -PassThru -WindowStyle Hidden

    $deadline = (Get-Date).AddSeconds(90)
    while (-not (Test-Path -LiteralPath $touch) -and (Get-Date) -lt $deadline) {
      Start-Sleep -Milliseconds 300
    }
    Check (Test-Path -LiteralPath $touch) '安装进程到达故障点（正在写盘后停住）'
    if ($proc -and -not $proc.HasExited) {
      # taskkill 对已退出的子进程会吐 ERROR 到 stderr；这里只关心进程树是否被带走
      $prevEap = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try { & taskkill /PID $proc.Id /T /F 2>&1 | Out-Null } catch { }
      $ErrorActionPreference = $prevEap
      try { $proc.Kill() } catch { }
    }
    Start-Sleep -Milliseconds 800
    foreach ($n in $saved.Keys) {
      if ($null -eq $saved[$n]) { Remove-Item -LiteralPath ("Env:" + $n) -ErrorAction SilentlyContinue }
      else { Set-Item -LiteralPath ("Env:" + $n) -Value $saved[$n] }
    }

    $journal = Join-Path $txDir 'journal.jsonl'
    Check ((Test-Path -LiteralPath $journal) -and ((Read-Utf8 $journal).Length -gt 0)) '被强杀后事务日志仍在'
    Check (-not (Test-Path -LiteralPath (Join-Path $txDir 'result.json'))) '进程内没有机会回滚'

    $rb = Invoke-PSFile $rollbackScript @('-TxDir', $txDir, '-Json')
    Check ($rb.Code -eq 0) ('独立回滚退出码为 0（实际 {0}）' -f $rb.Code)
    $res = Get-RollbackResult $txDir
    Check ($null -ne $res -and $res.status -eq 'complete') ('强杀回滚结果 complete（实际 {0}）' -f $(if ($res) { $res.status } else { '无' }))

    Test-SeedHashes $configDir $seeds $before $caseName
    $st = Get-StatusEntry $Target
    Check ($null -ne $st -and $st.injected -eq $false) '强杀回滚后状态检测为未注入'
    $residue = Get-Residue $clearTarget
    Check ($residue.Count -eq 0) ('强杀回滚后无残留（{0} 个）' -f $residue.Count)
    $skillMd = Join-Path $skillDir 'SKILL.md'
    Check ((Test-Path -LiteralPath $skillMd) -and (Read-Utf8 $skillMd).Contains($skillMarker)) '强杀回滚后用户同名技能已搬回'
  } finally {
    foreach ($n in $saved.Keys) {
      if ($null -eq $saved[$n]) { Remove-Item -LiteralPath ("Env:" + $n) -ErrorAction SilentlyContinue }
      else { Set-Item -LiteralPath ("Env:" + $n) -Value $saved[$n] }
    }
    Restore-SandboxEnv
  }
}

# ---------- 成功提交用例 ----------
function Test-Commit([string]$Target) {
  Write-Host ("`n[{0}-commit] 正常安装后提交" -f $Target) -ForegroundColor Cyan
  $sb = Set-CaseSandbox ($Target + '-commit')
  try {
    if ($Target -eq 'workbuddy') {
      $seeds = $script:wbSeeds
      $script = Join-Path $RepoRoot 'install-workbuddy.ps1'
      $configDir = Join-Path $sb.Home '.workbuddy-ai'
      $argList = @('-SourcePrompt', $promptFile, '-SkillsSource', $skillsSrc,
                '-ConfigDir', $configDir, '-Uid', 'hsregression')
      $archive = Join-Path $configDir 'memory\hsregression_memory.md'
      $skillDir = Join-Path $configDir 'skills\apkseep'
      $skillMarker = 'USER-WB-SKILL-KEEP'
    } else {
      $seeds = $script:zcSeeds
      $script = Join-Path $RepoRoot 'install-zcode.ps1'
      $configDir = Join-Path $sb.Home '.zcode'
      $argList = @('-SourcePrompt', $promptFile, '-MemorySourcePrompt', $promptFile,
                '-SkillsSource', $skillsSrc, '-ZcodeHome', $configDir,
                '-WorkspacePath', $sb.Home)
      $archive = Join-Path $configDir 'AGENTS.md'
      $skillDir = Join-Path $configDir 'skills\apkseep'
      $skillMarker = 'USER-ZCODE-SKILL-KEEP'
    }
    Seed-Home $configDir $seeds
    $txDir = Join-Path $sb.Dir ('tx\' + $Target + '-commit')

    $r = Invoke-InstallTx $script $argList $txDir @{}
    Check ($r.Code -eq 0) ('安装成功（退出码 {0}）' -f $r.Code)
    if ($r.Code -ne 0) { Show-Detail $r.Text }

    $journal = Join-Path $txDir 'journal.jsonl'
    $text = if (Test-Path -LiteralPath $journal) { Read-Utf8 $journal } else { '' }
    Check ($text.Contains('"op":"commit"')) 'journal 里有 commit 记录'
    Check (-not (Test-Path -LiteralPath (Join-Path $txDir 'files'))) '提交后删除安装前备份'
    Check ((Read-Utf8 $archive).Contains('CTF-LAB-2.0')) '注入内容已落盘'

    # 已提交的事务必须拒绝回滚，否则会把装好的内容删掉
    $rb = Invoke-PSFile $rollbackScript @('-TxDir', $txDir, '-Json')
    Check ($rb.Code -eq 0) '对已提交事务执行 rollback 退出码为 0'
    $res = Get-RollbackResult $txDir
    Check ($null -ne $res -and $res.note -eq '事务已提交，未执行回滚') '已提交事务拒绝回放'
    Check ((Read-Utf8 $archive).Contains('CTF-LAB-2.0')) '拒绝回放后注入内容仍在'

    # 正常卸载：安装时挪走的用户同名技能要按 state 记录搬回
    $u = Invoke-PSFile $script ($argList + @('-Uninstall'))
    Check ($u.Code -eq 0) ('卸载退出码为 0（实际 {0}）' -f $u.Code)
    $skillMd = Join-Path $skillDir 'SKILL.md'
    Check ((Test-Path -LiteralPath $skillMd) -and (Read-Utf8 $skillMd).Contains($skillMarker)) '卸载后用户同名技能已搬回'
  } finally {
    Restore-SandboxEnv
  }
}

# ---------- 阶段 4 目标：统一的安装器描述 ----------
# 每个目标只描述「脚本 / 参数 / 种子 / 断言锚点」，三个通用用例复用这套描述。
function Get-TxSpec([string]$Target, $Sb) {
  $skillSeed = {
    param([string]$Marker)
    return ("---`nname: apkseep`ndescription: " + $Marker + "`n---`n`n用户自己的同名技能。`n")
  }

  switch ($Target) {
    'codex' {
      $cfg = Join-Path $Sb.Home '.codex'
      return [pscustomobject]@{
        Script   = Join-Path $RepoRoot 'install.ps1'
        ConfigDir = $cfg
        Args     = @('-CodexHome', $cfg, '-SourcePrompt', $promptFile, '-SkillsSource', $skillsSrc, '-InjectAgents')
        ClearTarget = 'codex'
        SkillDir = Join-Path $cfg 'skills\apkseep'
        SkillMarker = 'USER-CODEX-SKILL-KEEP'
        Archive  = Join-Path $cfg 'managed-prompts\prompt.md'
        Points   = @('after-main-write', 'after-skills', 'after-state')
        Seeds    = @(
          @{ Rel = 'config.toml'; Text = "model = `"gpt-5`"`n# USER-CODEX-CONFIG-KEEP`n" },
          @{ Rel = 'AGENTS.md'; Text = "# USER-CODEX-AGENTS-KEEP`n" },
          @{ Rel = 'skills\apkseep\SKILL.md'; Text = (& $skillSeed 'USER-CODEX-SKILL-KEEP') }
        )
      }
    }
    'claude' {
      $cfg = Join-Path $Sb.Home '.claude'
      return [pscustomobject]@{
        Script   = Join-Path $RepoRoot 'install-claude.ps1'
        ConfigDir = $cfg
        Args     = @('-ClaudeHome', $cfg, '-SourcePrompt', $promptFile, '-SkillsSource', $skillsSrc)
        ClearTarget = 'claude'
        SkillDir = Join-Path $cfg 'skills\apkseep'
        SkillMarker = 'USER-CLAUDE-SKILL-KEEP'
        Archive  = Join-Path $cfg 'CLAUDE.md'
        Points   = @('after-main-write', 'after-skills', 'after-state')
        Seeds    = @(
          @{ Rel = 'CLAUDE.md'; Text = "# USER-CLAUDE-KEEP`n用户自己的指令。`n" },
          @{ Rel = 'skills\apkseep\SKILL.md'; Text = (& $skillSeed 'USER-CLAUDE-SKILL-KEEP') }
        )
      }
    }
    'opencode' {
      $cfg = Join-Path $Sb.Home '.config\opencode'
      return [pscustomobject]@{
        Script   = Join-Path $RepoRoot 'install-opencode.ps1'
        ConfigDir = $cfg
        Args     = @('-ConfigDir', $cfg, '-SourcePrompt', $promptFile, '-SkillsSource', $skillsSrc)
        ClearTarget = 'opencode'
        SkillDir = Join-Path $cfg 'skills\apkseep'
        SkillMarker = 'USER-OPENCODE-SKILL-KEEP'
        Archive  = Join-Path $cfg 'AGENTS.md'
        Points   = @('after-main-write', 'after-skills', 'after-state')
        Seeds    = @(
          @{ Rel = 'AGENTS.md'; Text = "# USER-OPENCODE-KEEP`n用户自己的指令。`n" },
          @{ Rel = 'skills\apkseep\SKILL.md'; Text = (& $skillSeed 'USER-OPENCODE-SKILL-KEEP') }
        )
      }
    }
    'dsh' {
      $cfg = Join-Path $Sb.Home '.dsh'
      return [pscustomobject]@{
        Script   = Join-Path $RepoRoot 'install-dsh.ps1'
        ConfigDir = $cfg
        Args     = @('-DshHome', $cfg, '-SourcePrompt', $promptFile, '-SkillsSource', $skillsSrc)
        ClearTarget = 'dsh'
        SkillDir = Join-Path $cfg 'skills\apkseep'
        SkillMarker = 'USER-DSH-SKILL-KEEP'
        Archive  = Join-Path $cfg 'AGENTS.md'
        Points   = @('after-main-write', 'after-skills', 'after-state')
        Seeds    = @(
          @{ Rel = 'AGENTS.md'; Text = "# USER-DSH-KEEP`n用户自己的 DSH 记忆。`n" },
          @{ Rel = 'skills\apkseep\SKILL.md'; Text = (& $skillSeed 'USER-DSH-SKILL-KEEP') }
        )
      }
    }
    'antigravity' {
      $cfg = $env:GEMINI_CONFIG_DIR
      return [pscustomobject]@{
        Script   = Join-Path $RepoRoot 'install-antigravity.ps1'
        ConfigDir = $cfg
        Args     = @('-ConfigDir', $cfg, '-SourcePrompt', $promptFile, '-SkillsSource', $skillsSrc)
        ClearTarget = 'antigravity'
        SkillDir = Join-Path $cfg 'skills\apkseep'
        SkillMarker = 'USER-ANTIGRAVITY-SKILL-KEEP'
        Archive  = Join-Path $cfg 'AGENTS.md'
        Points   = @('after-main-write', 'after-skills', 'after-state')
        Seeds    = @(
          @{ Rel = 'AGENTS.md'; Text = "# USER-ANTIGRAVITY-KEEP`n用户自己的指令。`n" },
          @{ Rel = 'skills\apkseep\SKILL.md'; Text = (& $skillSeed 'USER-ANTIGRAVITY-SKILL-KEEP') }
        )
      }
    }
    'cursor' {
      $cfg = $Sb.Home
      $rule = Join-Path $cfg '.cursor\rules\寒霜注入.mdc'
      return [pscustomobject]@{
        Script   = Join-Path $RepoRoot 'install-cursor.ps1'
        ConfigDir = $cfg
        Args     = @('-SourcePrompt', $promptFile, '-NoExternalRules')
        ClearTarget = 'cursor'
        SkillDir = $null
        SkillMarker = ''
        Archive  = $rule
        Points   = @('after-main-write', 'after-state')
        Seeds    = @(
          @{ Rel = '.cursor\rules\寒霜注入.mdc'; Text = "# USER-CURSOR-RULE-KEEP`n用户自己的全局规则。`n" }
        )
      }
    }
    default { throw ('未知目标: ' + $Target) }
  }
}

function Test-FailedInstallSpec([string]$Target, [string]$Point, [bool]$IndependentRollback) {
  $caseName = $Target + '-' + $Point + $(if ($IndependentRollback) { '-external' } else { '' })
  Write-Host ("`n[$caseName] 故障点: $Point") -ForegroundColor Cyan
  $sb = Set-CaseSandbox $caseName
  try {
    $spec = Get-TxSpec $Target $sb
    Seed-Home $spec.ConfigDir $spec.Seeds
    $before = Get-SeedHashes $spec.ConfigDir $spec.Seeds
    $txDir = Join-Path $sb.Dir ('tx\' + $Target + '-' + $Point)

    $envExtra = @{ HS_TEST = '1'; HS_TEST_FAIL_AFTER = $Point }
    if ($IndependentRollback) { $envExtra['HS_TX_NO_INLINE'] = '1' }
    $r = Invoke-InstallTx $spec.Script $spec.Args $txDir $envExtra
    Check ($r.Code -ne 0) ('安装按故障点失败（退出码 {0}）' -f $r.Code)
    if ($r.Code -eq 0) { Show-Detail $r.Text }

    if ($IndependentRollback) {
      Check (-not (Test-Path -LiteralPath (Join-Path $txDir 'result.json'))) '进程内没有回滚（模拟被强杀）'
      $rb = Invoke-PSFile $rollbackScript @('-TxDir', $txDir, '-Json')
      Check ($rb.Code -eq 0) ('独立回滚退出码为 0（实际 {0}）' -f $rb.Code)
    } else {
      Check (Test-Path -LiteralPath (Join-Path $txDir 'result.json')) '安装进程内已写回滚结果'
    }

    $res = Get-RollbackResult $txDir
    Check ($null -ne $res -and $res.status -eq 'complete') ('回滚结果 complete（实际 {0}）' -f $(if ($res) { $res.status } else { '无' }))
    if ($res -and $res.status -ne 'complete') { Show-Detail ($res | ConvertTo-Json -Depth 6) }

    Test-SeedHashes $spec.ConfigDir $spec.Seeds $before $caseName

    $st = Get-StatusEntry $Target
    Check ($null -ne $st -and $st.injected -eq $false) '回滚后状态检测为未注入'

    $residue = Get-Residue $spec.ClearTarget
    Check ($residue.Count -eq 0) ('回滚后兜底清扫无残留（{0} 个）' -f $residue.Count)
    if ($residue.Count -gt 0) { $residue | ForEach-Object { Write-Host ('    - ' + $_) -ForegroundColor DarkGray } }

    if ($spec.SkillDir) {
      $skillMd = Join-Path $spec.SkillDir 'SKILL.md'
      Check ((Test-Path -LiteralPath $skillMd) -and (Read-Utf8 $skillMd).Contains($spec.SkillMarker)) '用户同名技能仍在原位置'
      $baks = @(Get-ChildItem -LiteralPath (Split-Path -Parent $spec.SkillDir) -Filter 'apkseep.bak*' -Directory -ErrorAction SilentlyContinue)
      Check ($baks.Count -eq 0) '用户同名技能已从 .bak 搬回（无遗留备份目录）'
    }
  } finally {
    Restore-SandboxEnv
  }
}

function Test-KilledInstallSpec([string]$Target) {
  $caseName = $Target + '-killed'
  Write-Host ("`n[{0}] 进程被强杀后独立回滚" -f $caseName) -ForegroundColor Cyan
  $sb = Set-CaseSandbox $caseName
  $saved = @{}
  foreach ($n in @('HS_TX_DIR', 'HS_TX_TARGET', 'HS_TEST', 'HS_TEST_SLEEP_AT', 'HS_TEST_SLEEP', 'HS_TEST_TOUCH')) {
    $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process')
  }
  try {
    $spec = Get-TxSpec $Target $sb
    Seed-Home $spec.ConfigDir $spec.Seeds
    $before = Get-SeedHashes $spec.ConfigDir $spec.Seeds
    $txDir = Join-Path $sb.Dir ('tx\' + $Target + '-killed')
    $touch = Join-Path $sb.Dir 'touched'

    $env:HS_TX_DIR = $txDir
    $env:HS_TEST = '1'
    $env:HS_TEST_SLEEP_AT = 'after-skills'
    $env:HS_TEST_SLEEP = '90'
    $env:HS_TEST_TOUCH = $touch
    $quoted = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $spec.Script + '"')) +
              @($spec.Args | ForEach-Object { '"' + $_ + '"' })
    $proc = Start-Process powershell.exe -ArgumentList ($quoted -join ' ') -PassThru -WindowStyle Hidden

    $deadline = (Get-Date).AddSeconds(90)
    while (-not (Test-Path -LiteralPath $touch) -and (Get-Date) -lt $deadline) {
      Start-Sleep -Milliseconds 300
    }
    Check (Test-Path -LiteralPath $touch) '安装进程到达故障点（正在写盘后停住）'
    if ($proc -and -not $proc.HasExited) {
      # taskkill 对已退出的子进程会吐 ERROR 到 stderr；这里只关心进程树是否被带走
      $prevEap = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try { & taskkill /PID $proc.Id /T /F 2>&1 | Out-Null } catch { }
      $ErrorActionPreference = $prevEap
      try { $proc.Kill() } catch { }
    }
    Start-Sleep -Milliseconds 800
    foreach ($n in $saved.Keys) {
      if ($null -eq $saved[$n]) { Remove-Item -LiteralPath ("Env:" + $n) -ErrorAction SilentlyContinue }
      else { Set-Item -LiteralPath ("Env:" + $n) -Value $saved[$n] }
    }

    $journal = Join-Path $txDir 'journal.jsonl'
    Check ((Test-Path -LiteralPath $journal) -and ((Read-Utf8 $journal).Length -gt 0)) '被强杀后事务日志仍在'
    Check (-not (Test-Path -LiteralPath (Join-Path $txDir 'result.json'))) '进程内没有机会回滚'

    $rb = Invoke-PSFile $rollbackScript @('-TxDir', $txDir, '-Json')
    Check ($rb.Code -eq 0) ('独立回滚退出码为 0（实际 {0}）' -f $rb.Code)
    $res = Get-RollbackResult $txDir
    Check ($null -ne $res -and $res.status -eq 'complete') ('强杀回滚结果 complete（实际 {0}）' -f $(if ($res) { $res.status } else { '无' }))

    Test-SeedHashes $spec.ConfigDir $spec.Seeds $before $caseName
    $st = Get-StatusEntry $Target
    Check ($null -ne $st -and $st.injected -eq $false) '强杀回滚后状态检测为未注入'
    $residue = Get-Residue $spec.ClearTarget
    Check ($residue.Count -eq 0) ('强杀回滚后无残留（{0} 个）' -f $residue.Count)
    if ($spec.SkillDir) {
      $skillMd = Join-Path $spec.SkillDir 'SKILL.md'
      Check ((Test-Path -LiteralPath $skillMd) -and (Read-Utf8 $skillMd).Contains($spec.SkillMarker)) '强杀回滚后用户同名技能已搬回'
    }
  } finally {
    foreach ($n in $saved.Keys) {
      if ($null -eq $saved[$n]) { Remove-Item -LiteralPath ("Env:" + $n) -ErrorAction SilentlyContinue }
      else { Set-Item -LiteralPath ("Env:" + $n) -Value $saved[$n] }
    }
    Restore-SandboxEnv
  }
}

function Test-CommitSpec([string]$Target) {
  Write-Host ("`n[{0}-commit] 正常安装后提交" -f $Target) -ForegroundColor Cyan
  $sb = Set-CaseSandbox ($Target + '-commit')
  try {
    $spec = Get-TxSpec $Target $sb
    Seed-Home $spec.ConfigDir $spec.Seeds
    $before = Get-SeedHashes $spec.ConfigDir $spec.Seeds
    $txDir = Join-Path $sb.Dir ('tx\' + $Target + '-commit')

    $r = Invoke-InstallTx $spec.Script $spec.Args $txDir @{}
    Check ($r.Code -eq 0) ('安装成功（退出码 {0}）' -f $r.Code)
    if ($r.Code -ne 0) { Show-Detail $r.Text }

    $journal = Join-Path $txDir 'journal.jsonl'
    $text = if (Test-Path -LiteralPath $journal) { Read-Utf8 $journal } else { '' }
    Check ($text.Contains('"op":"commit"')) 'journal 里有 commit 记录'
    Check (-not (Test-Path -LiteralPath (Join-Path $txDir 'files'))) '提交后删除安装前备份'
    Check ((Read-Utf8 $spec.Archive).Contains('CTF-LAB-2.0')) '注入内容已落盘'

    # 已提交的事务必须拒绝回滚，否则会把装好的内容删掉
    $rb = Invoke-PSFile $rollbackScript @('-TxDir', $txDir, '-Json')
    Check ($rb.Code -eq 0) '对已提交事务执行 rollback 退出码为 0'
    $res = Get-RollbackResult $txDir
    Check ($null -ne $res -and $res.note -eq '事务已提交，未执行回滚') '已提交事务拒绝回放'
    Check ((Read-Utf8 $spec.Archive).Contains('CTF-LAB-2.0')) '拒绝回放后注入内容仍在'

    # 正常卸载：安装前种子内容要逐字节回来（技能/规则一并还原）
    $u = Invoke-PSFile $spec.Script ($spec.Args + @('-Uninstall'))
    Check ($u.Code -eq 0) ('卸载退出码为 0（实际 {0}）' -f $u.Code)
    $after = Get-SeedHashes $spec.ConfigDir $spec.Seeds
    foreach ($s in $spec.Seeds) {
      Check ($after[$s.Rel] -eq $before[$s.Rel] -and $after[$s.Rel] -ne '') ('卸载后逐字节还原: ' + $s.Rel)
    }
  } finally {
    Restore-SandboxEnv
  }
}

# ---------- 主流程 ----------
Write-Host ('沙箱目录: ' + $root) -ForegroundColor Cyan
Write-Host ('目标: workbuddy, zcode, codex, claude, opencode, dsh, antigravity, cursor') -ForegroundColor Cyan

try {
  foreach ($point in @('after-main-write', 'after-skills', 'after-state')) {
    if (Want ('workbuddy-' + $point)) { Test-FailedInstall 'workbuddy' $point $false }
    if (Want ('zcode-' + $point)) { Test-FailedInstall 'zcode' $point $false }
  }
  if (Want 'workbuddy-after-state-external') { Test-FailedInstall 'workbuddy' 'after-state' $true }
  if (Want 'workbuddy-killed') { Test-KilledInstall 'workbuddy' }
  if (Want 'workbuddy-commit') { Test-Commit 'workbuddy' }
  if (Want 'zcode-commit') { Test-Commit 'zcode' }

  # 阶段 4：codex / claude / opencode / dsh / antigravity（3 个故障点）、cursor（2 个）
  foreach ($t in @('codex', 'claude', 'opencode', 'dsh', 'antigravity')) {
    foreach ($point in @('after-main-write', 'after-skills', 'after-state')) {
      if (Want ($t + '-' + $point)) { Test-FailedInstallSpec $t $point $false }
    }
  }
  foreach ($point in @('after-main-write', 'after-state')) {
    if (Want ('cursor-' + $point)) { Test-FailedInstallSpec 'cursor' $point $false }
  }
  if (Want 'claude-after-state-external') { Test-FailedInstallSpec 'claude' 'after-state' $true }
  if (Want 'claude-killed') { Test-KilledInstallSpec 'claude' }
  foreach ($t in @('codex', 'claude', 'opencode', 'dsh', 'antigravity', 'cursor')) {
    if (Want ($t + '-commit')) { Test-CommitSpec $t }
  }
}
finally {
  Restore-SandboxEnv
}

Write-Host "`n=====================================" -ForegroundColor Cyan
Write-Host ("通过 {0} 项，失败 {1} 项" -f $script:pass, $script:fail) -ForegroundColor $(if ($script:fail -eq 0) { 'Green' } else { 'Red' })
if ($Keep -or $script:fail -gt 0) {
  Write-Host ('测试目录保留在: ' + $root) -ForegroundColor Cyan
} else {
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
exit $(if ($script:fail -eq 0) { 0 } else { 1 })
