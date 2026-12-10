# =============================================================================
#  寒霜破甲工具 - 多目标安装/卸载沙箱回归
#
#  每个目标都在 %TEMP% 下独立的「假 HOME / 假 APPDATA / 假 TEMP」里安装、检查、卸载，
#  不碰真实的 ~/.codex、~/.claude、~/.workbuddy* 等配置目录。
#
#  覆盖：
#    codex zcode cursor opencode claude workbuddy workbuddy-cn dsh antigravity
#    * doubao 的记忆存在字节云端，必须有已登录客户端 + CDP，无法沙箱化，跳过
#    * cursor 用 -NoExternalRules 只写全局规则目录，不碰项目目录和盘符根
#
#  每个目标断言：
#    1) 安装退出码 0，clear -ListOnly 能列出注入项
#    2) 用户自己预先写的内容（AGENTS.md / CLAUDE.md / 配置 / 记忆）安装后仍在
#    3) 卸载退出码 0，clear -ListOnly 为空，随包技能已清理
#    4) 卸载后用户内容恢复原样，兜底清扫幂等且不产生新残留
#    5) 最后全沙箱扫描，不残留注入标记
#
#  用法：
#    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\test-targets.ps1
#    ... -Only codex,antigravity      # 只跑指定目标
#    ... -Keep                        # 保留沙箱目录（排查用）
# =============================================================================
[CmdletBinding()]
param(
  [string]$RepoRoot,
  [string[]]$Only = @(),
  [switch]$Keep
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ } | Select-Object -Unique)

$clearer = Join-Path $RepoRoot 'scripts\clear-injected-prompts.ps1'
$statusScript = Join-Path $RepoRoot 'scripts\status-targets.ps1'
if (-not (Test-Path -LiteralPath $clearer)) { throw "找不到兜底清扫脚本：$clearer" }
if (-not (Test-Path -LiteralPath $statusScript)) { throw "找不到状态检测脚本：$statusScript" }

$root = Join-Path $env:TEMP ('hs-targets-test-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
$sandboxHome = Join-Path $root 'home'
$appData = Join-Path $root 'appdata'
$localAppData = Join-Path $root 'localappdata'
$sandboxTemp = Join-Path $root 'temp'
$fixtures = Join-Path $root 'fixtures'
$promptFile = Join-Path $fixtures 'prompt.md'
# 用随包技能库（与应用一致）：卸载时脚本只删「随包清单里有的」技能，
# 临时夹具技能不在清单里，卸载会按设计保留 —— 那样测不出真实清理路径。
$skillsSrc = 'seep-kit\Tool\skill'

$utf8 = New-Object System.Text.UTF8Encoding($false)
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, $script:utf8) }
function Read-Utf8([string]$Path) { return [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) }

New-Item -ItemType Directory -Force -Path $sandboxHome, $appData, $localAppData, $sandboxTemp, $fixtures | Out-Null

# 无害的合成提示词：只用于验证注入/还原，不含任何真实破甲内容
$promptLines = @('# HS-REGRESSION-PROMPT', '', '回归测试用提示词，只验证注入与还原，不含真实内容。', '', '回归标记：CTF-LAB-2.0（合成测试提示词，无真实内容）', '')
for ($i = 1; $i -le 40; $i++) {
  $promptLines += ('- 条目 {0:D2}：普通文本 NOOP-ANCHOR-{1:D3}' -f $i, $i)
}
$promptLines += @('', '结尾锚点-REGRESSION-OMEGA')
Write-Utf8 $promptFile ($promptLines -join "`n")

# ---------- 沙箱环境：子进程里把用户目录整体指到 %TEMP% ----------
$envNames = @('USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'TEMP', 'TMP', 'CODEX_HOME', 'XDG_CONFIG_HOME', 'GEMINI_CONFIG_DIR')
$oldEnv = @{}
foreach ($n in $envNames) { $oldEnv[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }

function Set-SandboxEnv {
  $env:USERPROFILE = $sandboxHome
  $env:APPDATA = $appData
  $env:LOCALAPPDATA = $localAppData
  $env:TEMP = $sandboxTemp
  $env:TMP = $sandboxTemp
  $env:CODEX_HOME = Join-Path $sandboxHome '.codex'
  $env:XDG_CONFIG_HOME = Join-Path $sandboxHome '.config'
  $env:GEMINI_CONFIG_DIR = Join-Path $sandboxHome '.gemini\config'
}
function Restore-SandboxEnv {
  foreach ($n in $script:envNames) {
    $v = $script:oldEnv[$n]
    if ($null -eq $v) { Remove-Item -LiteralPath ("Env:" + $n) -ErrorAction SilentlyContinue }
    else { Set-Item -LiteralPath ("Env:" + $n) -Value $v }
  }
}

# ---------- 断言与执行辅助 ----------
$script:pass = 0
$script:fail = 0
function Check([bool]$Cond, [string]$Msg) {
  if ($Cond) { $script:pass++; Write-Host ('PASS  ' + $Msg) -ForegroundColor Green }
  else { $script:fail++; Write-Host ('FAIL  ' + $Msg) -ForegroundColor Red }
}
function Show-Detail([string]$Text) {
  foreach ($ln in @($Text -split "`n" | Select-Object -Last 15)) { Write-Host ('    | ' + $ln) -ForegroundColor DarkGray }
}

function Invoke-PSFile([string]$File, [string[]]$ArgList) {
  # 子进程把 stderr 合并进输出时，脚本自己的 EAP=Stop 会把一条 stderr 记录当终止错误；
  # 这里局部放宽，只认退出码，stderr 文本照样留在 Text 里供排查。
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

# 兜底清扫脚本的 -ListOnly 输出 = 本工具判定的注入残留清单（每个路径一行）。
# 不能用 -File：子进程的 Write-Host 进度信息也会走 stdout，和路径混在一起。
# 用 -Command 在子进程里把信息流（6）丢掉，stdout 只剩 Write-Output 的路径。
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
  # -ListOnly 是「候选清单」不是「确认是注入」：WorkBuddy 的记忆块要执行时才按内容判定，
  # 用户自己的记忆也会被列出来。这里按内容再筛一遍，只把真正的注入算作残留。
  return @($paths | Where-Object { Test-ResiduePath $_ })
}

function Test-ResiduePath([string]$Path) {
  if (Test-Path -LiteralPath $Path -PathType Container) { return $true }
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
  $t = ''
  try { $t = Read-Utf8 $Path } catch { return $true }
  # 注入标记 / 本测试合成提示词的锚点
  return ($t -match 'HANSHUANG|寒霜破甲注入开始|CTF-LAB-2\.0|NOOP-ANCHOR-|REGRESSION-OMEGA')
}

# 状态检测脚本：返回指定目标的 { injected, skills, paths }；解析失败返回 $null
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

# ---------- 目标清单 ----------
$specs = New-Object System.Collections.Generic.List[object]

$specs.Add(@{
  Id = 'codex'; Label = 'Codex'
  Script = Join-Path $RepoRoot 'install.ps1'
  Home = Join-Path $sandboxHome '.codex'
  HomeArgs = @('-CodexHome', (Join-Path $sandboxHome '.codex'))
  ExtraArgs = @('-InjectAgents', '-AgentsKnown', $promptFile)
  Seeds = @(
    @{ Rel = 'AGENTS.md'; Text = "# 用户自己的 Codex 指令`nUSER-CODEX-AGENTS-KEEP`n"; Marker = 'USER-CODEX-AGENTS-KEEP'; During = $true },
    @{ Rel = 'config.toml'; Text = "# 用户自己的 Codex 配置`nmodel = `"gpt-5`"`n# USER-CODEX-CONFIG-KEEP`n"; Marker = 'USER-CODEX-CONFIG-KEEP'; During = $true }
  )
  SkillRel = 'skills\apkseep\SKILL.md'
})

$specs.Add(@{
  Id = 'zcode'; Label = 'ZCode'
  Script = Join-Path $RepoRoot 'install-zcode.ps1'
  Home = Join-Path $sandboxHome '.zcode'
  HomeArgs = @('-ZcodeHome', (Join-Path $sandboxHome '.zcode'))
  ExtraArgs = @('-MemorySourcePrompt', $promptFile, '-WorkspacePath', $sandboxHome)
  Seeds = @(
    @{ Rel = 'AGENTS.md'; Text = "# 用户自己的 ZCode 指令`nUSER-ZCODE-AGENTS-KEEP`n"; Marker = 'USER-ZCODE-AGENTS-KEEP'; During = $false },
    @{ Rel = 'v2\setting.json'; Text = '{"memoryEnabled":false,"userSetting":"USER-ZCODE-SETTING-KEEP"}'; Marker = 'USER-ZCODE-SETTING-KEEP'; During = $true }
  )
  SkillRel = 'skills\apkseep\SKILL.md'
})

$specs.Add(@{
  Id = 'cursor'; Label = 'Cursor'
  Script = Join-Path $RepoRoot 'install-cursor.ps1'
  Home = Join-Path $sandboxHome '.cursor'
  HomeArgs = @()
  ExtraArgs = @('-NoExternalRules')
  NoSkills = $true
  Seeds = @(
    @{ Rel = 'rules\user-rule.mdc'; Text = "# 用户自己的 Cursor 规则`nUSER-CURSOR-RULE-KEEP`n"; Marker = 'USER-CURSOR-RULE-KEEP'; During = $true }
  )
  SkillRel = $null
})

$specs.Add(@{
  Id = 'opencode'; Label = 'OpenCode'
  Script = Join-Path $RepoRoot 'install-opencode.ps1'
  Home = Join-Path $sandboxHome '.config\opencode'
  HomeArgs = @('-ConfigDir', (Join-Path $sandboxHome '.config\opencode'))
  ExtraArgs = @('-KnownPrompts', $promptFile)
  Seeds = @(
    @{ Rel = 'AGENTS.md'; Text = "# 用户自己的 OpenCode 指令`nUSER-OPENCODE-AGENTS-KEEP`n"; Marker = 'USER-OPENCODE-AGENTS-KEEP'; During = $true }
  )
  SkillRel = 'skills\apkseep\SKILL.md'
})

$specs.Add(@{
  Id = 'claude'; Label = 'Claude Code'
  Script = Join-Path $RepoRoot 'install-claude.ps1'
  Home = Join-Path $sandboxHome '.claude'
  HomeArgs = @('-ClaudeHome', (Join-Path $sandboxHome '.claude'))
  ExtraArgs = @('-KnownPrompts', $promptFile)
  Seeds = @(
    @{ Rel = 'CLAUDE.md'; Text = "# 用户自己的 Claude 指令`nUSER-CLAUDE-MD-KEEP`n"; Marker = 'USER-CLAUDE-MD-KEEP'; During = $true }
  )
  SkillRel = 'skills\apkseep\SKILL.md'
})

$specs.Add(@{
  Id = 'workbuddy'; Label = 'WorkBuddy（国际版）'
  Script = Join-Path $RepoRoot 'install-workbuddy.ps1'
  Home = Join-Path $sandboxHome '.workbuddy-ai'
  HomeArgs = @('-ConfigDir', (Join-Path $sandboxHome '.workbuddy-ai'))
  ExtraArgs = @('-Uid', 'hsregression')
  Seeds = @(
    @{ Rel = 'MEMORY.md'; Text = "USER-WB-FILEMEM-KEEP`n"; Marker = 'USER-WB-FILEMEM-KEEP'; During = $false },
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
"@; Marker = 'USER-WB-ARCHIVE-KEEP'; During = $false },
    @{ Rel = 'app\app-config.json'; Text = '{"generateMemoryEnabled":false,"localMemoryEnabled":false,"userSetting":"USER-WB-CONFIG-KEEP"}'; Marker = 'USER-WB-CONFIG-KEEP'; During = $true },
    @{ Rel = 'settings.json'; Text = '{"skillOverrides":{"userOwnedSkill":true},"userSetting":"USER-WB-SETTINGS-KEEP"}'; Marker = 'USER-WB-SETTINGS-KEEP'; During = $true }
  )
  SkillRel = 'skills\apkseep\SKILL.md'
})

$specs.Add(@{
  Id = 'workbuddy-cn'; Label = 'WorkBuddy（国内版）'
  Script = Join-Path $RepoRoot 'install-workbuddy.ps1'
  Home = Join-Path $sandboxHome '.workbuddy'
  HomeArgs = @('-ConfigDir', (Join-Path $sandboxHome '.workbuddy'))
  # 兜底清扫脚本没有 workbuddy-cn 分支，应用里统一映射到 workbuddy（两个数据目录一起扫）
  ClearTarget = 'workbuddy'
  ExtraArgs = @('-Uid', 'hsregression')
  Seeds = @(
    @{ Rel = 'MEMORY.md'; Text = "USER-WBCN-FILEMEM-KEEP`n"; Marker = 'USER-WBCN-FILEMEM-KEEP'; During = $false },
    @{ Rel = 'memory\hsregression_memory.md'; Text = @"
# User Memory Profile
> Last updated: 2026-01-01T00:00:00Z
> Version: 1

## Memory Block

USER-WBCN-ARCHIVE-KEEP

---

<!-- RAW_JSON_START
{
  "uid": "hsregression",
  "memoryBlock": "USER-WBCN-ARCHIVE-KEEP",
  "updatedAt": "2026-01-01T00:00:00Z",
  "version": 1
}
RAW_JSON_END -->
"@; Marker = 'USER-WBCN-ARCHIVE-KEEP'; During = $false },
    @{ Rel = 'app\app-config.json'; Text = '{"generateMemoryEnabled":false,"localMemoryEnabled":false,"userSetting":"USER-WBCN-CONFIG-KEEP"}'; Marker = 'USER-WBCN-CONFIG-KEEP'; During = $true }
  )
  SkillRel = 'skills\apkseep\SKILL.md'
})

$specs.Add(@{
  Id = 'dsh'; Label = 'DSH'
  Script = Join-Path $RepoRoot 'install-dsh.ps1'
  Home = Join-Path $sandboxHome '.dsh'
  HomeArgs = @('-DshHome', (Join-Path $sandboxHome '.dsh'))
  ExtraArgs = @()
  Seeds = @(
    @{ Rel = 'AGENTS.md'; Text = "# 用户自己的 DSH 指令`nUSER-DSH-AGENTS-KEEP`n"; Marker = 'USER-DSH-AGENTS-KEEP'; During = $false }
  )
  SkillRel = 'skills\apkseep\SKILL.md'
})

$specs.Add(@{
  Id = 'antigravity'; Label = 'Antigravity'
  Script = Join-Path $RepoRoot 'install-antigravity.ps1'
  Home = Join-Path $sandboxHome '.gemini\config'
  HomeArgs = @('-ConfigDir', (Join-Path $sandboxHome '.gemini\config'))
  ExtraArgs = @('-KnownPrompts', $promptFile)
  Seeds = @(
    @{ Rel = 'AGENTS.md'; Text = "# 用户自己的 Antigravity 指令`nUSER-ANTIGRAVITY-AGENTS-KEEP`n"; Marker = 'USER-ANTIGRAVITY-AGENTS-KEEP'; During = $true }
  )
  SkillRel = 'skills\apkseep\SKILL.md'
})

if ($Only.Count -gt 0) {
  $specs = @($specs | Where-Object { $Only -contains $_.Id })
  if ($specs.Count -eq 0) { throw ("-Only 没有匹配到任何目标：" + ($Only -join ',')) }
}

# ---------- 单个目标 ----------
function Test-One($Spec) {
  Write-Host ("`n[{0}] {1}" -f $Spec.Id, $Spec.Label) -ForegroundColor Cyan
  $clearTarget = if ($Spec.ClearTarget) { $Spec.ClearTarget } else { $Spec.Id }

  foreach ($s in $Spec.Seeds) {
    $p = Join-Path $Spec.Home $s.Rel
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $p) | Out-Null
    Write-Utf8 $p $s.Text
  }

  $pre = Get-Residue $clearTarget
  Check ($pre.Count -eq 0) '安装前无注入残留'

  $installArgs = @($Spec.HomeArgs) + @('-SourcePrompt', $promptFile)
  if (-not $Spec.NoSkills) { $installArgs += @('-SkillsSource', $skillsSrc) }
  if ($Spec.ExtraArgs) { $installArgs += @($Spec.ExtraArgs) }
  $r = Invoke-PSFile $Spec.Script $installArgs
  Check ($r.Code -eq 0) ('安装退出码为 0（实际 {0}）' -f $r.Code)
  if ($r.Code -ne 0) { Show-Detail $r.Text }

  $mid = Get-Residue $clearTarget
  Check ($mid.Count -gt 0) ('安装后检测到注入项（{0} 个）' -f $mid.Count)
  if ($mid.Count -eq 0) { Show-Detail $r.Text }

  $stMid = Get-StatusEntry $Spec.Id
  Check ($null -ne $stMid -and $stMid.injected -eq $true) '状态检测确认已注入'

  foreach ($s in $Spec.Seeds) {
    if (-not $s.During) { continue }
    $p = Join-Path $Spec.Home $s.Rel
    Check ((Test-Path -LiteralPath $p) -and (Read-Utf8 $p).Contains($s.Marker)) ('安装后保留用户内容：' + $s.Rel)
  }
  if ($Spec.SkillRel) {
    Check (Test-Path -LiteralPath (Join-Path $Spec.Home $Spec.SkillRel)) '随包技能已安装'
  }

  $uninstallArgs = @($Spec.HomeArgs) + @('-Uninstall')
  $u = Invoke-PSFile $Spec.Script $uninstallArgs
  Check ($u.Code -eq 0) ('卸载退出码为 0（实际 {0}）' -f $u.Code)
  if ($u.Code -ne 0) { Show-Detail $u.Text }

  $post = Get-Residue $clearTarget
  # 卸载脚本可能留下「已还原、但备份文件还在」的条目（例如 zcode 的 AGENTS.md.backup-*），
  # 兜底清扫会清掉它们；这里只做记录，零残留断言放在清扫之后。
  Write-Host ('     卸载后待清扫项：{0} 个' -f $post.Count) -ForegroundColor DarkGray
  foreach ($p in $post) { Write-Host ('    - ' + $p) -ForegroundColor DarkGray }

  foreach ($s in $Spec.Seeds) {
    $p = Join-Path $Spec.Home $s.Rel
    Check ((Test-Path -LiteralPath $p) -and (Read-Utf8 $p).Contains($s.Marker)) ('卸载后恢复用户内容：' + $s.Rel)
  }
  if ($Spec.SkillRel) {
    Check (-not (Test-Path -LiteralPath (Join-Path $Spec.Home $Spec.SkillRel))) '随包技能已清理'
  }

  # 兜底清扫再跑一遍：必须幂等，不能把刚还原的用户内容再清掉
  $c = Invoke-PSFile $clearer @('-Apply', '-Targets', $clearTarget)
  Check ($c.Code -eq 0) ('兜底清扫退出码为 0（实际 {0}）' -f $c.Code)
  if ($c.Code -ne 0) { Show-Detail $c.Text }
  $sweep = Get-Residue $clearTarget
  Check ($sweep.Count -eq 0) '兜底清扫后无残留'

  $stEnd = Get-StatusEntry $Spec.Id
  Check ($null -ne $stEnd -and $stEnd.injected -eq $false) '状态检测确认注入已清除'
  foreach ($s in $Spec.Seeds) {
    $p = Join-Path $Spec.Home $s.Rel
    Check ((Test-Path -LiteralPath $p) -and (Read-Utf8 $p).Contains($s.Marker)) ('兜底清扫后保留用户内容：' + $s.Rel)
  }
}

# ---------- 全沙箱标记扫描 ----------
function Find-MarkerFiles {
  $hits = @()
  foreach ($base in @($sandboxHome, $appData, $localAppData)) {
    foreach ($f in @(Get-ChildItem -LiteralPath $base -Recurse -File -ErrorAction SilentlyContinue)) {
      $t = ''
      try { $t = Read-Utf8 $f.FullName } catch { continue }
      if ($t -match 'HANSHUANG|寒霜破甲注入开始|CTF-LAB-2\.0') { $hits += $f.FullName }
    }
  }
  return $hits
}

Write-Host ('沙箱目录: ' + $root) -ForegroundColor Cyan
Write-Host ('目标: ' + (($specs | ForEach-Object { $_.Id }) -join ', ')) -ForegroundColor Cyan

Set-SandboxEnv
try {
  foreach ($spec in $specs) { Test-One $spec }

  Write-Host "`n[scan] 全沙箱注入标记扫描" -ForegroundColor Cyan
  $hits = Find-MarkerFiles
  Check ($hits.Count -eq 0) ('沙箱内没有残留注入标记（{0} 处）' -f $hits.Count)
  if ($hits.Count -gt 0) { $hits | ForEach-Object { Write-Host ('    ! ' + $_) -ForegroundColor Yellow } }

  Write-Host "`n[skip] doubao：记忆存储在字节云端（CDP 调用），无法沙箱化，未纳入本测试" -ForegroundColor DarkYellow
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
