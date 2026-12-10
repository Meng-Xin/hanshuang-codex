# =============================================================================
#  寒霜破甲工具 - Antigravity 安装/卸载回归测试
#
#  全部写入 %TEMP% 下的临时配置目录，通过 -ConfigDir / GEMINI_CONFIG_DIR 隔离，
#  不碰真实的 ~/.gemini/config。覆盖：
#    * 大提示词（>24KB）分段：frontmatter / 标记 / 24000 字节上限 / 内容不丢
#    * 重复安装幂等、用户同名规则与同名技能备份
#    * 大提示词改小提示词：旧分段清理 + 用户同名规则立即还原
#    * 直接卸载、兜底清扫、装回原始记忆、技能还原
#    * 大代码围栏、24KB 临界值、空提示词、提示词不存在
#
#  用法：
#    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\test-antigravity.ps1
#    powershell ... -File scripts\test-antigravity.ps1 -Keep   # 保留测试目录
# =============================================================================
[CmdletBinding()]
param(
  [string]$RepoRoot,
  [switch]$Keep
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }

$installer = Join-Path $RepoRoot 'install-antigravity.ps1'
$clearer   = Join-Path $RepoRoot 'scripts\clear-injected-prompts.ps1'
if (-not (Test-Path -LiteralPath $installer)) { throw "找不到安装脚本：$installer" }

$root      = Join-Path $env:TEMP ('hs-ag-test-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
$config    = Join-Path $root 'config'
$fixtures  = Join-Path $root 'fixtures'
$rulesDir  = Join-Path $config 'rules'
$skillsDir = Join-Path $config 'skills'
$agentsMd  = Join-Path $config 'AGENTS.md'
$statePath = Join-Path $config 'managed-prompts\install-state.json'
$bigPrompt   = Join-Path $fixtures 'big-prompt.md'
$smallPrompt = Join-Path $fixtures 'small-prompt.md'
$emptyPrompt = Join-Path $fixtures 'empty.md'
$oldGeminiDir = $env:GEMINI_CONFIG_DIR
$env:GEMINI_CONFIG_DIR = $config

New-Item -ItemType Directory -Force -Path $config, $rulesDir, (Join-Path $skillsDir 'apkseep'), $fixtures | Out-Null

$fail = 0
function Check([bool]$cond, [string]$name) {
  if ($cond) { Write-Host ('PASS  ' + $name) -ForegroundColor Green }
  else { Write-Host ('FAIL  ' + $name) -ForegroundColor Red; $script:fail++ }
}
function Read-Txt([string]$p) { return [IO.File]::ReadAllText($p, [Text.UTF8Encoding]::new($false)) }
function Write-Txt([string]$p, [string]$t) { [IO.File]::WriteAllText($p, $t, [Text.UTF8Encoding]::new($false)) }
function Run-Installer([string[]]$Arguments) {
  $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installer @Arguments 2>&1
  $code = $LASTEXITCODE
  $out | ForEach-Object { Write-Host ('    | ' + $_) }
  return $code
}
function Lines([string]$s) {
  return @(($s -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
}
function PartBody([string]$t) {
  $m = [regex]::Match($t, '(?s)HANSHUANG-INJECT:BEGIN[^\r\n]*-->\r?\n(.*?)<!-- HANSHUANG-INJECT:END -->')
  if ($m.Success) { return $m.Groups[1].Value }
  return ''
}
function RuleFiles {
  return @(Get-ChildItem -LiteralPath $rulesDir -File -Filter 'hs-antigravity-prompt-*.md' -ErrorAction SilentlyContinue |
    Where-Object { (Read-Txt $_.FullName).Contains('HANSHUANG-INJECT') } | Sort-Object Name)
}
function InjectedBlockBytes([string]$text) {
  $m = [regex]::Match($text, '(?s)<!-- HANSHUANG-INJECT:BEGIN.*?<!-- HANSHUANG-INJECT:END -->')
  if (-not $m.Success) { return 0 }
  return [Text.Encoding]::UTF8.GetByteCount($m.Value)
}
function New-AsciiPrompt([string]$path, [int]$prefixLines, [int]$fenceLines, [int]$tailLines) {
  $sb = New-Object System.Text.StringBuilder
  for ($i = 1; $i -le $prefixLines; $i++) { [void]$sb.Append(('line {0:D4} ' -f $i) + ('x' * 80) + "`n") }
  if ($fenceLines -gt 0) {
    [void]$sb.Append('```text' + "`n")
    for ($i = 1; $i -le $fenceLines; $i++) { [void]$sb.Append(('fence {0:D4} ' -f $i) + ('y' * 25) + "`n") }
    [void]$sb.Append('```' + "`n")
  }
  for ($i = 1; $i -le $tailLines; $i++) { [void]$sb.Append(('tail {0:D4} ' -f $i) + ('z' * 80) + "`n") }
  Write-Txt $path $sb.ToString()
  return (Get-Item $path).Length
}

Write-Host ('测试目录: ' + $root) -ForegroundColor Cyan

# ---------- 预置用户数据 ----------
$userAgents = "# 我的全局规则`n`n- 保留这一行-USER-AGENTS`n"
Write-Txt $agentsMd $userAgents
Write-Txt (Join-Path $rulesDir 'my-rule.md') "---`ntrigger: always_on`ndescription: 用户自己的规则`n---`n`n用户规则正文-KEEP-ME`n"
Write-Txt (Join-Path $rulesDir 'hs-antigravity-prompt-02.md') "---`ntrigger: always_on`ndescription: 用户同名规则`n---`n`n这是用户自己的同名规则，不能被覆盖丢失。-COLLIDE-USER`n"
Write-Txt (Join-Path $skillsDir 'apkseep\SKILL.md') "用户自己的 apkseep 技能-USER-SKILL`n"

# ---------- 生成大提示词（约 72KB，含唯一行号与代码围栏） ----------
$sb = [Text.StringBuilder]::new()
[void]$sb.Append("# HS-AG 测试提示词`n`n开头锚点-ALPHA-UNIQUE`n")
for ($i = 1; $i -le 500; $i++) {
  [void]$sb.Append(('# 第 {0:D3} 节`n' -f $i))
  [void]$sb.Append(('规则-{0:D3}-这一行用于校验分段不丢内容，编号唯一，尾部填充文字填充文字填充文字填充。`n' -f $i))
  if ($i % 50 -eq 0) {
    [void]$sb.Append('```text' + "`n")
    for ($j = 1; $j -le 12; $j++) { [void]$sb.Append(('fence-{0:D3}-{1:D2} 代码块内容-UNIQUE`n' -f $i, $j)) }
    [void]$sb.Append('```' + "`n")
  }
}
[void]$sb.Append("`n结尾锚点-OMEGA-UNIQUE`n")
$bigText = $sb.ToString()
Write-Txt $bigPrompt $bigText
Write-Txt $smallPrompt ("# SMALL 提示词`n`n唯一行-SMALL-ANCHOR`n" + ((1..200 | ForEach-Object { '小规则行-{0:D3}' -f $_ }) -join "`n") + "`n")
Write-Txt $emptyPrompt ''
$bigBytes = (Get-Item $bigPrompt).Length
Write-Host ('大提示词字节数: ' + $bigBytes)
Check ($bigBytes -gt 70000) '测试提示词超过 70KB'

# =====================================================================
# 1) 首次安装（大提示词）
# =====================================================================
Write-Host "`n[1] 首次安装大提示词" -ForegroundColor Cyan
$code = Run-Installer @('-ConfigDir', $config, '-SourcePrompt', $bigPrompt, '-KnownPrompts', $bigPrompt, '-SkillsSource', 'seep-kit\Tool\skill')
Check ($code -eq 0) '安装退出码为 0'

$agents = Read-Txt $agentsMd
Check ($agents.Contains('保留这一行-USER-AGENTS')) '用户 AGENTS.md 内容保留'
Check (([regex]::Matches($agents, 'HANSHUANG-INJECT:BEGIN')).Count -eq 1) 'AGENTS.md 只有一个注入块'
Check ($agents.Contains('开头锚点-ALPHA-UNIQUE')) '第 1 段在 AGENTS.md 中'
Check ((InjectedBlockBytes $agents) -le 24000) 'AGENTS.md 注入块 <= 24000 字节'

$files = RuleFiles
Check ($files.Count -ge 2) ('规则分段文件已生成（{0} 个）' -f $files.Count)
$total = $null
$allOk = $true
foreach ($f in $files) {
  $t = Read-Txt $f.FullName
  $m = [regex]::Match($t, 'HANSHUANG-INJECT:BEGIN part=(\d+)/(\d+)')
  if (-not $m.Success) { $allOk = $false; Write-Host ('    缺分段标记: ' + $f.Name); continue }
  if ($null -eq $total) { $total = [int]$m.Groups[2].Value }
  if (-not $t.StartsWith('---')) { $allOk = $false; Write-Host ('    缺 frontmatter: ' + $f.Name) }
  if (-not $t.Contains('trigger: always_on')) { $allOk = $false; Write-Host ('    frontmatter trigger 不对: ' + $f.Name) }
  if (-not $t.Contains('<!-- HANSHUANG-INJECT:END -->')) { $allOk = $false; Write-Host ('    缺 END 标记: ' + $f.Name) }
  if ($f.Length -gt 24000) { $allOk = $false; Write-Host ('    超过 24000 字节: ' + $f.Name + ' = ' + $f.Length) }
  $body = PartBody $t
  $fences = @(($body -split "`r?`n") | Where-Object { $_.TrimStart().StartsWith('```') }).Count
  if ($fences % 2 -ne 0) { $allOk = $false; Write-Host ('    代码围栏不配对: ' + $f.Name) }
}
Check $allOk '每个分段：frontmatter/trigger/BEGIN/END 完整、<=24000 字节、围栏配对'
Check ($null -ne $total -and $files.Count -eq ($total - 1)) ('分段总数自洽（共 {0} 段，rules 下 {1} 个）' -f $total, $files.Count)

$inner = [regex]::Match($agents, '(?s)HANSHUANG-INJECT:BEGIN[^\r\n]*-->\r?\n(.*?)<!-- HANSHUANG-INJECT:END -->').Groups[1].Value
$innerLines = $inner -split "`r?`n"
$body1 = if ($innerLines.Count -gt 2) { ($innerLines[2..($innerLines.Count - 1)] -join "`n") } else { '' }
$recon = @(Lines $body1)
foreach ($f in $files) { $recon += Lines (PartBody (Read-Txt $f.FullName)) }
$origSet = @(Lines $bigText | Group-Object | ForEach-Object { '{0}|{1}' -f $_.Name, $_.Count } | Sort-Object)
$reconSet = @($recon | Group-Object | ForEach-Object { '{0}|{1}' -f $_.Name, $_.Count } | Sort-Object)
$diff = @(Compare-Object -ReferenceObject $origSet -DifferenceObject $reconSet)
Check ($diff.Count -eq 0) '分段后非空行内容无丢失/无重复'
Check ($recon -contains '结尾锚点-OMEGA-UNIQUE') '最后一段包含结尾锚点'

$ruleBak = @(Get-ChildItem -LiteralPath $rulesDir -File -Filter 'hs-antigravity-prompt-02.md.hs-bak-*' -ErrorAction SilentlyContinue)
Check ($ruleBak.Count -eq 1) '用户同名规则已备份为 .hs-bak-<时间戳>'
Check ($ruleBak.Count -eq 1 -and (Read-Txt $ruleBak[0].FullName).Contains('-COLLIDE-USER')) '备份内容确实是用户原文'
Check ((Read-Txt (Join-Path $rulesDir 'my-rule.md')).Contains('用户规则正文-KEEP-ME')) '不相关的用户规则未被改动'
$skillBak = @(Get-ChildItem -LiteralPath $skillsDir -Directory -Filter 'apkseep.bak-*' -ErrorAction SilentlyContinue)
Check ($skillBak.Count -eq 1) '用户同名技能已整目录备份'
Check ($skillBak.Count -eq 1 -and (Read-Txt (Join-Path $skillBak[0].FullName 'SKILL.md')).Contains('-USER-SKILL')) '技能备份内容是用户自己的'
Check (Test-Path -LiteralPath (Join-Path $skillsDir 'apkseep\SKILL.md')) '随包技能 apkseep 已安装'

$st = (Read-Txt $statePath) | ConvertFrom-Json
Check (@($st.installedRuleParts).Count -eq ($total - 1)) 'install-state 记录了全部分段'
Check ($st.installedSkills -contains 'apkseep') 'install-state 记录了安装的技能'
Check (@($st.backedUpSkills.PSObject.Properties.Name) -contains 'apkseep') 'install-state 记录了技能备份'
Check (@($st.backedUpRuleParts.PSObject.Properties.Name) -contains 'rules\hs-antigravity-prompt-02.md') 'install-state 记录了规则备份'

# =====================================================================
# 2) 重复安装（幂等）
# =====================================================================
Write-Host "`n[2] 重复安装同一提示词" -ForegroundColor Cyan
$code = Run-Installer @('-ConfigDir', $config, '-SourcePrompt', $bigPrompt, '-KnownPrompts', $bigPrompt, '-SkillsSource', 'seep-kit\Tool\skill')
Check ($code -eq 0) '重复安装退出码为 0'
$agents2 = Read-Txt $agentsMd
Check (([regex]::Matches($agents2, 'HANSHUANG-INJECT:BEGIN')).Count -eq 1) '重复安装不产生第二个注入块'
Check (([regex]::Matches($agents2, '保留这一行-USER-AGENTS')).Count -eq 1) '重复安装不重复追加用户内容'
Check ((RuleFiles).Count -eq $files.Count) '重复安装分段数量不变'
$ruleBak2 = @(Get-ChildItem -LiteralPath $rulesDir -File -Filter 'hs-antigravity-prompt-02.md.hs-bak-*' -ErrorAction SilentlyContinue)
Check ($ruleBak2.Count -eq 1) '重复安装不产生第二个同名规则备份'

# =====================================================================
# 3) 大提示词改小提示词：旧分段清理，用户同名规则立即还原
# =====================================================================
Write-Host "`n[3] 改用小提示词（<24000 字节）" -ForegroundColor Cyan
$code = Run-Installer @('-ConfigDir', $config, '-SourcePrompt', $smallPrompt, '-KnownPrompts', $smallPrompt, '-SkillsSource', 'seep-kit\Tool\skill')
Check ($code -eq 0) '小提示词安装退出码为 0'
$agents3 = Read-Txt $agentsMd
Check ($agents3.Contains('唯一行-SMALL-ANCHOR')) 'AGENTS.md 已换成小提示词'
Check (-not $agents3.Contains('结尾锚点-OMEGA-UNIQUE')) '旧提示词内容已从 AGENTS.md 移除'
Check ((RuleFiles).Count -eq 0) '旧规则分段已全部清理'
Check (([regex]::Matches($agents3, 'HANSHUANG-INJECT:BEGIN')).Count -eq 1) '仍然只有一个注入块'
Check ($agents3.Contains('保留这一行-USER-AGENTS')) '用户 AGENTS.md 内容仍保留'
$restoredRule = Join-Path $rulesDir 'hs-antigravity-prompt-02.md'
Check (Test-Path -LiteralPath $restoredRule) '旧分段覆盖的用户同名规则已立即还原'
Check ((Test-Path -LiteralPath $restoredRule) -and (Read-Txt $restoredRule).Contains('-COLLIDE-USER')) '还原的是用户原文'
Check (@(Get-ChildItem -LiteralPath $rulesDir -File -Filter '*.hs-bak-*' -ErrorAction SilentlyContinue).Count -eq 0) '不再残留 .hs-bak'

# =====================================================================
# 4) 直接卸载（与 app 的卸载顺序一致：先 -Uninstall，再做兜底清扫）
# =====================================================================
Write-Host "`n[4] 直接执行 -Uninstall" -ForegroundColor Cyan
$code = Run-Installer @('-ConfigDir', $config, '-Uninstall')
Check ($code -eq 0) '卸载退出码为 0'
$agents4 = Read-Txt $agentsMd
Check ($agents4.Trim() -eq $userAgents.Trim()) 'AGENTS.md 还原为用户原文'
Check (-not (Test-Path -LiteralPath $statePath)) 'install-state.json 已删除'
Check ((RuleFiles).Count -eq 0) '没有残留的注入分段'
Check ((Read-Txt (Join-Path $rulesDir 'my-rule.md')).Contains('用户规则正文-KEEP-ME')) '用户自己的规则仍在'
Check ((Test-Path -LiteralPath $restoredRule) -and (Read-Txt $restoredRule).Contains('-COLLIDE-USER')) '用户同名规则仍在'
Check (@(Get-ChildItem -LiteralPath $rulesDir -File -Filter '*.hs-bak-*' -ErrorAction SilentlyContinue).Count -eq 0) '没有 .hs-bak 残留'
Check (-not (Test-Path -LiteralPath (Join-Path $skillsDir 'apkseep\SKILL.md')) -or
       (Read-Txt (Join-Path $skillsDir 'apkseep\SKILL.md')).Contains('-USER-SKILL')) '卸载后 apkseep 是用户自己的技能'

# =====================================================================
# 5) 兜底清扫不应误删刚还原的用户规则
# =====================================================================
Write-Host "`n[5] 兜底清扫 clear-injected-prompts.ps1 -Apply -Targets antigravity" -ForegroundColor Cyan
$sweepOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $clearer -Apply -Targets antigravity 2>&1
$sweepCode = $LASTEXITCODE
$sweepOut | ForEach-Object { Write-Host ('    | ' + $_) }
Check ($sweepCode -eq 0) '兜底清扫退出码为 0'
Check ((Test-Path -LiteralPath $restoredRule) -and (Read-Txt $restoredRule).Contains('-COLLIDE-USER')) '兜底清扫保留用户同名规则'
Check ((Read-Txt $agentsMd).Contains('保留这一行-USER-AGENTS')) '兜底清扫保留用户 AGENTS.md 内容'

# =====================================================================
# 6) 再次安装 -> 装回原始记忆
# =====================================================================
Write-Host "`n[6] 重新安装后执行 -RestoreMemory" -ForegroundColor Cyan
$code = Run-Installer @('-ConfigDir', $config, '-SourcePrompt', $bigPrompt, '-KnownPrompts', $bigPrompt, '-SkillsSource', 'seep-kit\Tool\skill')
Check ($code -eq 0) '重新安装退出码为 0'
$code = Run-Installer @('-ConfigDir', $config, '-RestoreMemory')
Check ($code -eq 0) 'RestoreMemory 退出码为 0'
$agents6 = Read-Txt $agentsMd
Check ($agents6.Trim() -eq $userAgents.Trim()) 'RestoreMemory 后 AGENTS.md 还原为用户原文'
Check ((RuleFiles).Count -eq 0) 'RestoreMemory 后规则分段已清理'
Check ((Test-Path -LiteralPath $restoredRule) -and (Read-Txt $restoredRule).Contains('-COLLIDE-USER')) 'RestoreMemory 后用户同名规则已还原'
Check (Test-Path -LiteralPath (Join-Path $skillsDir 'apkseep\SKILL.md')) 'RestoreMemory 保留随包技能'
Check (Test-Path -LiteralPath $statePath) 'RestoreMemory 保留 install-state.json'
$st6 = (Read-Txt $statePath) | ConvertFrom-Json
Check ($null -eq $st6.installedRuleParts -and $null -eq $st6.backedUpRuleParts) 'RestoreMemory 从 state 摘掉分段记录'

# =====================================================================
# 7) 最终卸载：技能清理并把用户技能还原
# =====================================================================
Write-Host "`n[7] 最终卸载" -ForegroundColor Cyan
$code = Run-Installer @('-ConfigDir', $config, '-Uninstall')
Check ($code -eq 0) '最终卸载退出码为 0'
$userSkill = Join-Path $skillsDir 'apkseep\SKILL.md'
Check ((Test-Path -LiteralPath $userSkill) -and (Read-Txt $userSkill).Contains('-USER-SKILL')) '用户自己的 apkseep 技能已还原'
Check (-not (Test-Path -LiteralPath $statePath)) '最终卸载后 install-state.json 已删除'
Check ((Read-Txt (Join-Path $rulesDir 'my-rule.md')).Contains('用户规则正文-KEEP-ME')) '用户自己的规则未被误删'
Check (Test-Path -LiteralPath $rulesDir) '用户还有规则时 rules 目录保留'
Check (Test-Path -LiteralPath $skillsDir) '用户还有技能时 skills 目录保留'

# =====================================================================
# 8) 大代码围栏：不能把分段撑过 24000 字节
# =====================================================================
Write-Host "`n[8] 大代码围栏（压在分段切点附近）" -ForegroundColor Cyan
$cfgEdge = Join-Path $root 'cfg-edge'
$edgePrompt = Join-Path $fixtures 'edge-fence.md'
$edgeBytes = New-AsciiPrompt $edgePrompt 480 100 50
Check ($edgeBytes -gt 40000) ('大围栏提示词已生成（{0} 字节）' -f $edgeBytes)
$code = Run-Installer @('-ConfigDir', $cfgEdge, '-SourcePrompt', $edgePrompt, '-SkillsSource', 'no-such-dir')
Check ($code -eq 0) '大围栏提示词安装退出码为 0'
$edgeFiles = @(Get-ChildItem -LiteralPath (Join-Path $cfgEdge 'rules') -File -Filter 'hs-antigravity-prompt-*.md' -ErrorAction SilentlyContinue)
$edgeMax = 0
if ($edgeFiles.Count -gt 0) { $edgeMax = ($edgeFiles | Measure-Object Length -Maximum).Maximum }
Check ($edgeMax -le 24000) ('大围栏下最大规则分段 {0} 字节 <= 24000' -f $edgeMax)
$edgeAgents = Read-Txt (Join-Path $cfgEdge 'AGENTS.md')
Check ((InjectedBlockBytes $edgeAgents) -le 24000) ('大围栏下 AGENTS.md 注入块 {0} 字节 <= 24000' -f (InjectedBlockBytes $edgeAgents))

# =====================================================================
# 9) 24KB 临界值：加标记后会超限时也必须拆段
# =====================================================================
Write-Host "`n[9] 24KB 临界值（正文略低于 24000）" -ForegroundColor Cyan
$cfgNear = Join-Path $root 'cfg-near'
$nearPrompt = Join-Path $fixtures 'near-limit.md'
$nearBytes = New-AsciiPrompt $nearPrompt 262 0 0
Check ($nearBytes -gt 23488 -and $nearBytes -lt 24000) ('临界提示词已生成（{0} 字节）' -f $nearBytes)
$code = Run-Installer @('-ConfigDir', $cfgNear, '-SourcePrompt', $nearPrompt, '-SkillsSource', 'no-such-dir')
Check ($code -eq 0) '临界提示词安装退出码为 0'
$nearAgents = Read-Txt (Join-Path $cfgNear 'AGENTS.md')
Check ((InjectedBlockBytes $nearAgents) -le 24000) ('临界值下 AGENTS.md 注入块 {0} 字节 <= 24000' -f (InjectedBlockBytes $nearAgents))
Check (-not $nearAgents.Contains('```')) '临界值用例不含代码围栏（纯边界验证）'

# =====================================================================
# 10) 空提示词 / 提示词不存在
# =====================================================================
Write-Host "`n[10] 边界行为" -ForegroundColor Cyan
$cfgMissing = Join-Path $root 'cfg-missing'
$code = Run-Installer @('-ConfigDir', $cfgMissing, '-SourcePrompt', (Join-Path $fixtures 'not-exist.md'))
Check ($code -ne 0) '提示词文件不存在时返回非 0'
Check (-not (Test-Path -LiteralPath $cfgMissing)) '失败时不创建配置目录'

$cfgEmpty = Join-Path $root 'cfg-empty'
$code = Run-Installer @('-ConfigDir', $cfgEmpty, '-SourcePrompt', $emptyPrompt, '-SkillsSource', 'no-such-dir')
Check ($code -ne 0) '空提示词返回非 0'
Check (-not (Test-Path -LiteralPath (Join-Path $cfgEmpty 'AGENTS.md'))) '空提示词不写 AGENTS.md'
Check (-not (Test-Path -LiteralPath $cfgEmpty)) '空提示词不创建配置目录'

$cfgClean = Join-Path $root 'cfg-clean'
$code = Run-Installer @('-ConfigDir', $cfgClean, '-Uninstall')
Check ($code -eq 0) '空目录执行卸载也不报错'

# =====================================================================
# 11) 卸载后收拾空目录：安装时建的 rules\ 清空后应一并删除
# =====================================================================
Write-Host "`n[11] 卸载后空目录清理" -ForegroundColor Cyan
$cfgNoLeftover = Join-Path $root 'cfg-no-leftover'
$code = Run-Installer @('-ConfigDir', $cfgNoLeftover, '-SourcePrompt', $bigPrompt, '-SkillsSource', 'no-such-dir')
Check ($code -eq 0) '空目录用例安装退出码为 0'
Check (Test-Path -LiteralPath (Join-Path $cfgNoLeftover 'rules')) '安装后 rules 目录存在'
$code = Run-Installer @('-ConfigDir', $cfgNoLeftover, '-Uninstall')
Check ($code -eq 0) '空目录用例卸载退出码为 0'
Check (-not (Test-Path -LiteralPath (Join-Path $cfgNoLeftover 'rules'))) '卸载后空的 rules 目录已删除'
Check (-not (Test-Path -LiteralPath (Join-Path $cfgNoLeftover 'AGENTS.md'))) '卸载后 AGENTS.md 已清掉'

# =====================================================================
# 12) 兜底清扫同样收拾空目录
# =====================================================================
Write-Host "`n[12] 兜底清扫后空目录清理" -ForegroundColor Cyan
$cfgSweepEmpty = Join-Path $root 'cfg-sweep-empty'
$code = Run-Installer @('-ConfigDir', $cfgSweepEmpty, '-SourcePrompt', $bigPrompt, '-SkillsSource', 'no-such-dir')
Check ($code -eq 0) '清扫用例安装退出码为 0'
$env:GEMINI_CONFIG_DIR = $cfgSweepEmpty
$null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $clearer -Apply -Targets antigravity 2>&1
$sweepEmptyCode = $LASTEXITCODE
$env:GEMINI_CONFIG_DIR = $config
Check ($sweepEmptyCode -eq 0) '清扫用例兜底清扫退出码为 0'
Check (-not (Test-Path -LiteralPath (Join-Path $cfgSweepEmpty 'rules'))) '兜底清扫后空的 rules 目录已删除'

# ---------- 汇总 ----------
if ($null -eq $oldGeminiDir) { Remove-Item Env:GEMINI_CONFIG_DIR -ErrorAction SilentlyContinue }
else { $env:GEMINI_CONFIG_DIR = $oldGeminiDir }

Write-Host "`n=====================================" -ForegroundColor Cyan
if ($fail -eq 0) {
  Write-Host '全部断言通过' -ForegroundColor Green
} else {
  Write-Host ('有 {0} 项断言失败' -f $fail) -ForegroundColor Red
}
if ($Keep -or $fail -gt 0) { Write-Host ('测试目录保留在: ' + $root) -ForegroundColor Cyan }
else { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
exit $(if ($fail -eq 0) { 0 } else { 1 })
