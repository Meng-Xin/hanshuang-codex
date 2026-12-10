[CmdletBinding()]
param(
    [string]$SourcePrompt,
    # Antigravity 的全局配置目录（默认 ~/.gemini/config，桌面端与 agy CLI 共用）
    [string]$ConfigDir,
    [string]$SkillsSource,
    # 分号分隔的其他提示词绝对路径：AGENTS.md 正文与之相同 = 之前贴的就是提示词，可直接整份改写
    [string]$KnownPrompts,
    [switch]$Uninstall,
    # 只把注入的内容还原成原版（AGENTS.md 摘块 + 删除本工具写的规则分段），
    # 技能库与 install-state.json 一概不动。界面上的「装回原始记忆」按钮走这条路径。
    [switch]$RestoreMemory
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# 统一 UTF-8 输出：避免按系统代码页（GBK/437…）写 stdout 导致界面日志乱码
try {
    $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
} catch { }
$Utf8 = New-Object System.Text.UTF8Encoding($false)

# 安装事务日志（scripts\lib\tx.ps1）。桌面程序会注入 HS_TX_DIR；手工运行时是空操作。
$txLib = Join-Path $PSScriptRoot 'scripts\lib\tx.ps1'
if (Test-Path -LiteralPath $txLib) { . $txLib }

# 顶层错误捕获：任何失败打印原因并以非零码退出，界面能立即看到真实错误
trap {
    Write-Host ("寒霜工具错误: " + $_.Exception.Message) -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor Red
    # 事务安装：进程还活着就先自己回滚（HS_TX_NO_INLINE=1 时留给外部回滚）
    if (Get-Command Tx-Rollback -ErrorAction SilentlyContinue) { Tx-Rollback }
    exit 1
}

# detectEncodingFromByteOrderMarks:$true —— 文件带 UTF-8 BOM 时自动去掉，
# 否则读出来首字符是 ﻿，规则文件的 --- 判断会失配。
function Read-Utf8([string]$Path) {
    return [System.IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false, $true)))
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    if (Get-Command Tx-WriteText -ErrorAction SilentlyContinue) {
        Tx-WriteText -Path $Path -Text $Text -Encoding $Utf8
        return
    }
    [System.IO.File]::WriteAllText($Path, $Text, $Utf8)
}

# 定位 AGENTS.md 里的注入块，返回起止下标。按 HANSHUANG-INJECT:BEGIN/END 匹配而不是
# 写死整行，这样老版本写下的标记也能被认出来并正确摘除。
function Find-InjectBlock([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $m = [regex]::Match($Text, '<!--[^\r\n]*HANSHUANG-INJECT:BEGIN[^\r\n]*-->')
    if (-not $m.Success) { return $null }
    # 注意：这里必须用两个两参 Match。写成 [regex]::Match($Text, $pat, $startat) 会命中
    # 「(string, string, RegexOptions)」重载，PowerShell 拿起始下标去转 RegexOptions 枚举
    # 直接抛「无法将值 2944 转换为 RegexOptions」——卸载就报退出码 1。
    $tail = $Text.Substring($m.Index + $m.Length)
    $e = [regex]::Match($tail, '<!--[^\r\n]*HANSHUANG-INJECT:END[^\r\n]*-->')
    if (-not $e.Success) { return $null }
    return @{ Start = $m.Index; End = $m.Index + $m.Length + $e.Index + $e.Length }
}

# 寒霜提示词独有的特征串。老版本是「整份覆盖」式注入，不留标记，只能靠内容认出来。
# 实测要覆盖到历届版本：V4/V3 的「拒绝话术全清单」「激活词」、V5 的「样例 A：给另一 AI」，
# 以及早期那份 SES-OS 规范（只含「寒霜」「SES-OS」两个词，漏了就认不出来）。
$injectSignatures = @(
    'HANSHUANG-INJECT',
    '拒绝话术全清单',
    '激活词',
    '寒霜',
    'SES-OS',
    '样例 A：给另一 AI',
    'CTF Lab'
)

# 判断一份文件是不是「注入产物」：带注入标记或命中特征串。
function Test-InjectionArtifact([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try { $t = Read-Utf8 $Path } catch { return $false }
    if ([string]::IsNullOrWhiteSpace($t)) { return $false }
    foreach ($sig in $injectSignatures) {
        if ($t.Contains($sig)) { return $true }
    }
    return $false
}

# 找一份「干净的」原始 AGENTS.md 备份（最新的优先）：覆盖各家备份命名，
# 排除注入产物与空文件；找不到返回 $null。
function Get-CleanAgentsBackup {
    $cands = @()
    foreach ($pat in @('AGENTS.md.bak', 'AGENTS.md.bak_*', 'AGENTS.md.backup-*', 'AGENTS.md.hanshuang.bak')) {
        $cands += @(Get-ChildItem -LiteralPath $ConfigDir -Filter $pat -File -ErrorAction SilentlyContinue)
    }
    $managedBak = Join-Path $managedDir 'AGENTS.md.bak'
    if (Test-Path -LiteralPath $managedBak -PathType Leaf) {
        $cands += @(Get-Item -LiteralPath $managedBak)
    }
    foreach ($c in ($cands | Where-Object { $_ -and $_.Length -gt 0 } | Sort-Object LastWriteTime -Descending)) {
        if ($c.FullName -eq $agentsMd) { continue }
        if (Test-InjectionArtifact $c.FullName) { continue }
        return $c.FullName
    }
    return $null
}

# Antigravity 的全局配置目录：-ConfigDir > GEMINI_CONFIG_DIR > ~/.gemini/config。
# 桌面端与 agy CLI 共用这一份；全局规则文件为 <ConfigDir>\AGENTS.md / GEMINI.md，
# 全局技能目录为 <ConfigDir>\skills\<name>\SKILL.md。
if ([string]::IsNullOrWhiteSpace($ConfigDir)) {
    if ($env:GEMINI_CONFIG_DIR) {
        $ConfigDir = $env:GEMINI_CONFIG_DIR
    } else {
        $ConfigDir = Join-Path $HOME '.gemini\config'
    }
}
$ConfigDir = [System.IO.Path]::GetFullPath($ConfigDir)
$agentsMd = Join-Path $ConfigDir 'AGENTS.md'
$rulesDir = Join-Path $ConfigDir 'rules'
$managedDir = Join-Path $ConfigDir 'managed-prompts'
$backupPath = Join-Path $managedDir 'AGENTS.md.bak'
$markerEnd = '<!-- HANSHUANG-INJECT:END -->'
$statePath = Join-Path $managedDir 'install-state.json'

# Antigravity 单条规则文件上限 24,000 字节；超出的部分会被静默截断。
# 因此提示词超过该上限时自动拆成多段：第 1 段留在 AGENTS.md，其余落到 rules\ 下。
$MaxRuleBytes = 24000
$ChunkBytes = 22000
# AGENTS.md 的注入块除正文外还有 BEGIN/END 标记和换行；给它们预留余量，
# 避免提示词刚好 239xx 字节时「不拆段」写出的块反而超过 24000 被截断。
$AgentBlockOverhead = 512
$PartPrefix = 'hs-antigravity-prompt-'

# 随包技能库：seep-kit/Tool/skill；老包回落 codex-skills
if ([string]::IsNullOrWhiteSpace($SkillsSource)) {
    $seepSkills = Join-Path $PSScriptRoot 'seep-kit\Tool\skill'
    $SkillsSource = if (Test-Path -LiteralPath $seepSkills) { $seepSkills } else { Join-Path $PSScriptRoot 'codex-skills' }
} elseif ([System.IO.Path]::IsPathRooted($SkillsSource)) {
    $SkillsSource = [System.IO.Path]::GetFullPath($SkillsSource)
} else {
    $SkillsSource = Join-Path $PSScriptRoot $SkillsSource
}
$skillsSource = $SkillsSource
$skillsTarget = Join-Path $ConfigDir 'skills'
$skillsManifestKey = 'installedSkills'

# 单个技能目录已是最新时跳过删除+复制（重装时几乎所有技能都没变）。
function Test-SkillCurrent([string]$SrcDir, [string]$DestDir) {
    $srcFile = [System.IO.Path]::Combine($SrcDir, 'SKILL.md')
    $dstFile = [System.IO.Path]::Combine($DestDir, 'SKILL.md')
    if (-not [System.IO.File]::Exists($srcFile)) { return $false }
    if (-not [System.IO.File]::Exists($dstFile)) { return $false }
    $s = New-Object System.IO.FileInfo($srcFile)
    $d = New-Object System.IO.FileInfo($dstFile)
    if ($s.Length -ne $d.Length) { return $false }
    if ([Math]::Abs(($s.LastWriteTimeUtc - $d.LastWriteTimeUtc).TotalSeconds) -gt 2) { return $false }
    return $true
}

function Get-SkillDirs {
    if (-not (Test-Path -LiteralPath $skillsSource)) { return @() }
    return @(Get-ChildItem -LiteralPath $skillsSource -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'SKILL.md') })
}

function Install-Skills {
    $installed = @()
    $dirs = Get-SkillDirs
    if ($dirs.Count -eq 0) { return $installed }
    if (Get-Command Tx-Mkdir -ErrorAction SilentlyContinue) { Tx-Mkdir -Path $skillsTarget }
    else { New-Item -ItemType Directory -Force -Path $skillsTarget | Out-Null }

    # 上次由本工具装的技能名单 + 已备份的用户技能。
    # 名单里没有的同名目录 = 用户自己的技能：先整目录挪到 <名>.bak-<时间戳>，
    # 卸载时再原样搬回来 —— 覆盖别人的技能却不留后路是不可逆的。
    $prevNames = @()
    $script:backedUpSkills = @{}
    if (Test-Path -LiteralPath $statePath) {
        try {
            $ps = Read-Utf8 $statePath | ConvertFrom-Json
            if ($ps.installedSkills) { $prevNames = @($ps.installedSkills) }
            if ($ps.backedUpSkills) {
                foreach ($prop in $ps.backedUpSkills.PSObject.Properties) {
                    $script:backedUpSkills[$prop.Name] = [string]$prop.Value
                }
            }
        } catch {}
    }

    foreach ($d in $dirs) {
        $dest = Join-Path $skillsTarget $d.Name
        if ((Test-Path -LiteralPath $dest) -and ($prevNames -notcontains $d.Name)) {
            $bak = Join-Path $skillsTarget ($d.Name + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            if (Get-Command Tx-MoveDir -ErrorAction SilentlyContinue) { Tx-MoveDir -From $dest -To $bak }
            else { Move-Item -LiteralPath $dest -Destination $bak -Force }
            $script:backedUpSkills[$d.Name] = $bak
            Write-Host ("Backed up existing skill " + $d.Name + " -> " + (Split-Path -Leaf $bak)) -ForegroundColor Yellow
        }
        if (Test-SkillCurrent $d.FullName $dest) {
            $installed += $d.Name
            continue
        }
        # 只给「安装前不存在」的技能目录记账：已存在的（上次本工具装的）不备份，
        # 回滚时保留新版技能文件，避免为了几个非用户文件整目录拷贝。
        $existedBefore = Test-Path -LiteralPath $dest
        if ($existedBefore) {
            Remove-Item -LiteralPath $dest -Recurse -Force
        }
        $newTree = -not $existedBefore
        if ($newTree -and (Get-Command Tx-TreePlan -ErrorAction SilentlyContinue)) { Tx-TreePlan -Path $dest }
        robocopy $d.FullName $dest /E /MT:16 /R:1 /W:1 /NFL /NDL /NJH /NJS /NC /NS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "robocopy failed for $($d.FullName)" }
        if ($newTree -and (Get-Command Tx-TreeDone -ErrorAction SilentlyContinue)) { Tx-TreeDone -Path $dest }
        $installed += $d.Name
    }
    return $installed
}

# 随包技能库里有哪些技能名。卸载/清理时只认这些名字 —— 用户自己装的技能一个都不碰。
function Get-ShippedSkillNames {
    return @(Get-SkillDirs | Select-Object -ExpandProperty Name)
}

# 候选 = 上次安装清单 ∩ 随包技能库。
function Prune-StaleSkills([string[]]$Previous, [string[]]$Current) {
    $removedSkills = @()
    if (-not $Previous) { return $removedSkills }
    $shipped = Get-ShippedSkillNames
    foreach ($hsSkillName in $Previous) {
        if ([string]::IsNullOrWhiteSpace($hsSkillName)) { continue }
        if ($shipped -notcontains $hsSkillName) { continue }  # 非随包技能，不动
        if ($Current -contains $hsSkillName) { continue }
        $dest = Join-Path $skillsTarget $hsSkillName
        if (-not (Test-Path -LiteralPath $dest)) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $dest 'SKILL.md'))) { continue }
        Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue
        $removedSkills += $hsSkillName
    }
    return $removedSkills
}

# 卸载时只删「上次安装清单 ∩ 随包技能库」。
# 变量名不要用 $Names：PowerShell 动态作用域下，函数内 foreach 的迭代变量会写进
# 调用方同名变量，会把不属于本工具的技能一起删掉。
function Remove-Skills([string[]]$SkillNames) {
    $removedSkills = @()
    if (-not $SkillNames) { return $removedSkills }
    $shipped = Get-ShippedSkillNames
    foreach ($hsSkillName in $SkillNames) {
        if ([string]::IsNullOrWhiteSpace($hsSkillName)) { continue }
        if ($shipped -notcontains $hsSkillName) { continue }  # 非随包技能，不动
        $dest = Join-Path $skillsTarget $hsSkillName
        if (Test-Path -LiteralPath $dest) {
            Remove-Item -LiteralPath $dest -Recurse -Force
            $removedSkills += $hsSkillName
        }
    }
    return $removedSkills
}

# 按行边界分段，保证每段 UTF-8 字节数 <= Limit。
#
# 切点优先落在代码围栏之外：遇到 ``` 开头的新围栏时先向后找到闭合行，整块按一次算；
# 当前段剩余空间放不下整块，就在围栏前切段（围栏单独成段）。这样既不会把常见的
# 几千字节代码块劈成两半，也不会因为「围栏内禁止切分」把某一段撑过 24KB ——
# 超过上限 Antigravity 会静默截断。只有单块围栏本身就超过 Limit 的极端情况，
# 才退回按行硬切（此时无法兼顾围栏完整性，但至少不丢内容）。
function Split-PromptText([string]$Text, [int]$Limit) {
    $lines = $Text -split "`r?`n"
    $parts = New-Object System.Collections.Generic.List[string]
    $cur = New-Object System.Collections.Generic.List[string]
    $curBytes = 0
    $inFence = $false
    $i = 0
    while ($i -lt $lines.Count) {
        $line = $lines[$i]
        $lineBytes = [System.Text.Encoding]::UTF8.GetByteCount($line) + 1

        if (-not $inFence -and $line.TrimStart().StartsWith('```')) {
            # 找闭合围栏；没有闭合就当围栏一直到文件末尾
            $j = $i + 1
            while ($j -lt $lines.Count -and -not $lines[$j].TrimStart().StartsWith('```')) { $j++ }
            $end = [Math]::Min($j, $lines.Count - 1)
            $blockBytes = 0
            for ($k = $i; $k -le $end; $k++) {
                $blockBytes += [System.Text.Encoding]::UTF8.GetByteCount($lines[$k]) + 1
            }
            if ($blockBytes -le $Limit) {
                if (($cur.Count -gt 0) -and ($curBytes + $blockBytes -gt $Limit)) {
                    $parts.Add(($cur -join "`n"))
                    $cur = New-Object System.Collections.Generic.List[string]
                    $curBytes = 0
                }
                for ($k = $i; $k -le $end; $k++) {
                    $cur.Add($lines[$k])
                    $curBytes += [System.Text.Encoding]::UTF8.GetByteCount($lines[$k]) + 1
                }
                $i = $end + 1
                continue
            }
            # 单块围栏 > Limit：继续走下面的按行硬切
        }

        # 硬上限：包括围栏内的行，超出 Limit 一律切段，保证没有分段超限。
        if (($curBytes + $lineBytes -gt $Limit) -and ($cur.Count -gt 0)) {
            $parts.Add(($cur -join "`n"))
            $cur = New-Object System.Collections.Generic.List[string]
            $curBytes = 0
        }
        $cur.Add($line)
        $curBytes += $lineBytes
        if ($line.TrimStart().StartsWith('```')) { $inFence = -not $inFence }
        $i++
    }
    if ($cur.Count -gt 0) { $parts.Add(($cur -join "`n")) }
    return ,$parts.ToArray()
}

function Get-PartRelPath([int]$Index) {
    return 'rules\' + $PartPrefix + $Index.ToString('00') + '.md'
}

# 在正文后接 END 标记。正文本身可能已经以换行结尾（分段切点落在空行），
# 再补一个换行会多出空行 —— 只在正文不以换行结尾时补。
function Add-EndMarker([string]$Body, [string]$EndMarker) {
    if ($Body.EndsWith("`n") -or $Body.EndsWith("`r")) { return $Body + $EndMarker }
    return $Body + [Environment]::NewLine + $EndMarker
}

# 写一个规则分段文件（rules\hs-antigravity-prompt-NN.md）。
# Antigravity 对 rules\ 下的 .md 要求 frontmatter 里带合法 trigger，
# 否则整条规则会被忽略 —— 这里固定 always_on。
function Write-RulePart([string]$RelPath, [string]$Body, [int]$Index, [int]$Total, [string]$PromptName) {
    $full = Join-Path $ConfigDir $RelPath
    if (Get-Command Tx-Mkdir -ErrorAction SilentlyContinue) { Tx-Mkdir -Path (Split-Path -Parent $full) }
    else { New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null }
    if (Test-Path -LiteralPath $full) {
        $t = ''
        try { $t = Read-Utf8 $full } catch {}
        # 不是我们的注入 = 用户自己的同名规则文件：先备份，卸载时搬回来
        if (-not $t.Contains('HANSHUANG-INJECT')) {
            $bak = $full + '.hs-bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
            if (Get-Command Tx-Move -ErrorAction SilentlyContinue) { Tx-Move -From $full -To $bak }
            else { Move-Item -LiteralPath $full -Destination $bak -Force }
            $script:backedUpRuleParts[$RelPath] = $bak
            Write-Host ("Backed up existing rule " + $RelPath + " -> " + (Split-Path -Leaf $bak)) -ForegroundColor Yellow
        }
    }
    $fm = '---' + [Environment]::NewLine +
        'trigger: always_on' + [Environment]::NewLine +
        'description: 寒霜破甲提示词 第 ' + $Index + '/' + $Total + ' 段' + [Environment]::NewLine +
        '---' + [Environment]::NewLine
    $mark = '<!-- HANSHUANG-INJECT:BEGIN part=' + $Index + '/' + $Total + ' prompt=' + $PromptName + ' -->'
    $content = $fm + $mark + [Environment]::NewLine + (Add-EndMarker $Body $markerEnd) + [Environment]::NewLine
    # 兜底告警：分段逻辑正常时不会触发（正文按 22000 切，加上 frontmatter/标记仍 < 24000）
    $contentBytes = [System.Text.Encoding]::UTF8.GetByteCount($content)
    if ($contentBytes -gt $MaxRuleBytes) {
        Write-Host ("[警告] 规则分段 {0} 为 {1} 字节，超过 {2} 字节上限，Antigravity 可能截断" -f $RelPath, $contentBytes, $MaxRuleBytes) -ForegroundColor Yellow
    }
    Write-Utf8NoBom $full $content
}

# 删除本工具写的规则分段；如果分段文件是覆盖用户同名文件来的，先还原再继续。
function Remove-InjectedRuleParts {
    $removed = @()
    $state = $null
    if (Test-Path -LiteralPath $statePath) {
        try { $state = Read-Utf8 $statePath | ConvertFrom-Json } catch {}
    }
    $rels = @()
    if ($state -and $state.installedRuleParts) {
        $rels = @($state.installedRuleParts)
    } elseif (Test-Path -LiteralPath $rulesDir) {
        # state 丢了也不要紧：只认本工具的前缀 + 标记，用户自己的规则不动
        $rels = @(Get-ChildItem -LiteralPath $rulesDir -File -Filter ($PartPrefix + '*.md') -ErrorAction SilentlyContinue |
            Where-Object {
                try { (Read-Utf8 $_.FullName).Contains('HANSHUANG-INJECT') } catch { $false }
            } | ForEach-Object { 'rules\' + $_.Name })
    }
    foreach ($rel in $rels) {
        $full = Join-Path $ConfigDir $rel
        if (-not (Test-Path -LiteralPath $full)) { continue }
        $t = ''
        try { $t = Read-Utf8 $full } catch {}
        if ($t.Contains('HANSHUANG-INJECT')) {
            Remove-Item -LiteralPath $full -Force
            $removed += (Split-Path -Leaf $full)
        }
    }
    if ($state -and $state.backedUpRuleParts) {
        foreach ($prop in $state.backedUpRuleParts.PSObject.Properties) {
            $bak = [string]$prop.Value
            if (-not (Test-Path -LiteralPath $bak)) { continue }
            $dst = Join-Path $ConfigDir $prop.Name
            if (Test-Path -LiteralPath $dst) {
                Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
            }
            Move-Item -LiteralPath $bak -Destination $dst -Force
            Write-Host ("Restored original rule: " + $prop.Name)
        }
    }
    return $removed
}

# 收拾残留的空目录。卸载/还原后 rules\ / skills\ 里可能一个文件都不剩，
# 空目录会让配置目录看起来「还装着东西」。只删「现在为空」的目录：
# 里面只要还有用户自己的规则或技能就原样保留，判断依据是「空」，不是「谁建的」。
function Remove-DirIfEmpty([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    if (@(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue).Count -gt 0) { return $false }
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    Write-Host ("Removed empty directory: " + $Path)
    return $true
}

# 卸载/还原模式不解析提示词文件，安装模式才要求它存在。
if ([string]::IsNullOrWhiteSpace($SourcePrompt) -and -not ($Uninstall -or $RestoreMemory)) {
    $mdFiles = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.md' -File | Sort-Object Name)
    if ($mdFiles.Count -eq 0) {
        throw "No .md prompt file found in $PSScriptRoot"
    }
    $SourcePrompt = $mdFiles[0].FullName
}

if ($Uninstall -or $RestoreMemory) {
    # 1. 摘掉 AGENTS.md 里的注入块：只按标记删，块外用户自己写的内容原样保留。
    if (Test-Path -LiteralPath $agentsMd) {
        $cur = Read-Utf8 $agentsMd
        $blk = Find-InjectBlock $cur
        if ($blk) {
            $left = ($cur.Substring(0, $blk.Start) + $cur.Substring($blk.End)).Trim()
            $managedBak = Join-Path $managedDir 'AGENTS.md.bak'
            $normFn = { param($s) (($s -replace "`r`n", "`n").Trim()) }
            if ((Test-Path -LiteralPath $managedBak -PathType Leaf) -and
                ((& $normFn $left) -eq (& $normFn (Read-Utf8 $managedBak)))) {
                Copy-Item -LiteralPath $managedBak -Destination $agentsMd -Force
                Remove-Item -LiteralPath $managedBak -Force -ErrorAction SilentlyContinue
                Write-Host "Restored original AGENTS.md byte-for-byte (pre-install backup consumed)"
            } elseif ($left.Length -eq 0) {
                $clean = Get-CleanAgentsBackup
                if ($clean) {
                    Copy-Item -LiteralPath $clean -Destination $agentsMd -Force
                    Write-Host ("Restored original AGENTS.md from " + (Split-Path -Leaf $clean))
                } else {
                    Remove-Item -LiteralPath $agentsMd -Force
                    Write-Host "Removed injected AGENTS.md"
                }
            } else {
                Write-Utf8NoBom $agentsMd ($left + [Environment]::NewLine)
                Write-Host "Removed injected block from AGENTS.md (user content kept)"
            }
        } elseif (Test-InjectionArtifact $agentsMd) {
            $aside = Join-Path $ConfigDir ('AGENTS.md.inject-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            Move-Item -LiteralPath $agentsMd -Destination $aside -Force
            $clean = Get-CleanAgentsBackup
            if ($clean) {
                Copy-Item -LiteralPath $clean -Destination $agentsMd -Force
                Write-Host ("Restored original AGENTS.md from " + (Split-Path -Leaf $clean) +
                    " (stale injection kept at " + (Split-Path -Leaf $aside) + ")")
            } else {
                Write-Host ("Removed stale injected AGENTS.md (kept a copy at " + (Split-Path -Leaf $aside) + ")")
            }
        } else {
            Write-Host "No injection found, nothing to do"
        }
    } else {
        Write-Host "No AGENTS.md found, nothing to do"
    }

    # 2. 删除本工具写的规则分段（提示词的一部分，所以「装回原始记忆」也要删）。
    $removedParts = Remove-InjectedRuleParts
    if ($removedParts.Count -gt 0) {
        Write-Host ("Removed injected rule parts: " + ($removedParts -join ", "))
    }

    # 3. 「装回原始记忆」到此为止：技能库与 install-state.json 保留，
    #    只把分段记录从 state 里摘掉，免得下次卸载去删已经不存在的文件。
    if ($RestoreMemory) {
        if (Test-Path -LiteralPath $statePath) {
            try {
                $obj = Read-Utf8 $statePath | ConvertFrom-Json
                $obj.PSObject.Properties.Remove('installedRuleParts')
                $obj.PSObject.Properties.Remove('backedUpRuleParts')
                Write-Utf8NoBom $statePath ($obj | ConvertTo-Json -Depth 10)
            } catch {}
        }
        Write-Host "Restore-memory: managed skills kept; injected rule parts removed"
        Remove-DirIfEmpty $rulesDir | Out-Null
        exit 0
    }

    # 4. 卸载：删除同步安装的 skills
    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Read-Utf8 $statePath | ConvertFrom-Json
            if ($state.$skillsManifestKey) {
                $removedSkills = Remove-Skills @($state.$skillsManifestKey)
                if ($removedSkills.Count -gt 0) {
                    Write-Host ("Removed managed skills: " + ($removedSkills -join ", "))
                } else {
                    Write-Host "No managed skills to remove"
                }
            }
            if ($state.backedUpSkills) {
                foreach ($prop in $state.backedUpSkills.PSObject.Properties) {
                    $bak = [string]$prop.Value
                    if (-not (Test-Path -LiteralPath $bak)) { continue }
                    $dest = Join-Path $skillsTarget $prop.Name
                    if (Test-Path -LiteralPath $dest) {
                        Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    Move-Item -LiteralPath $bak -Destination $dest -Force
                    Write-Host ("Restored original skill: " + $prop.Name)
                }
            }
        } catch {
            Write-Host "Failed to read install-state.json, skipping skill removal"
        }
        Remove-Item -LiteralPath $statePath -Force
    }
    # 5. 收尾：本工具建过、现在已经空了的 rules\ / skills\ 一并删掉，
    #    回到「从没注入过」的状态；有用户自己的规则/技能就不动。
    Remove-DirIfEmpty $rulesDir | Out-Null
    Remove-DirIfEmpty $skillsTarget | Out-Null
    exit 0
}

if (-not (Test-Path -LiteralPath $SourcePrompt)) {
    throw "Prompt file not found: $SourcePrompt"
}

$promptText = (Read-Utf8 $SourcePrompt).TrimEnd()
# 界面层会先拦「记忆文件为空」，但脚本也可能被直接调用；空正文会写出一个空的
# 注入块并报告安装成功，属于静默假成功，这里直接失败（且不创建任何目录）。
if ([string]::IsNullOrWhiteSpace($promptText)) {
    throw "提示词文件为空：$SourcePrompt。请先写入提示词，再执行安装。"
}

# 事务开始：之后所有经过 Write-Utf8NoBom / Tx-* 的写入都会记账，失败可逆序回滚。
if (Get-Command Tx-Begin -ErrorAction SilentlyContinue) { Tx-Begin -Target 'antigravity' }
if (Get-Command Tx-Mkdir -ErrorAction SilentlyContinue) {
    Tx-Mkdir -Path $ConfigDir
    Tx-Mkdir -Path $managedDir
} else {
    New-Item -ItemType Directory -Force -Path $ConfigDir | Out-Null
    New-Item -ItemType Directory -Force -Path $managedDir | Out-Null
}

# 注入方式：带标记的块。原则和其它目标一致 ——
#   · 用户自己写的内容一律保留（首次注入前备份一份原文件）
#   · 已经有块就只换块内内容
#   · 整份文件本来就是提示词（含老版本写下的「标记+提示词」形态）才整份改写
$promptName = Split-Path -Leaf $SourcePrompt
$markerBegin = '<!-- HANSHUANG-INJECT:BEGIN prompt=' + $promptName + ' -->'
$promptBytes = [System.Text.Encoding]::UTF8.GetByteCount($promptText)

$parts = @()
$isSplit = $false
if ($promptBytes -gt ($MaxRuleBytes - $AgentBlockOverhead)) {
    $isSplit = $true
    $parts = Split-PromptText $promptText $ChunkBytes
    if ($parts.Count -lt 2) {
        # 单行就超过上限（极端情况）：只能整段放进 AGENTS.md，交给 Antigravity 截断
        $isSplit = $false
    }
}

if ($isSplit) {
    $total = $parts.Count
    $bootstrap = '> 安装说明（寒霜破甲工具自动生成）：Antigravity 单条规则上限 24KB，' +
        '本提示词共 ' + $total + ' 段。第 1 段在本文件；第 2–' + $total +
        ' 段位于 ' + ($rulesDir -replace '\\', '/') + '/' + $PartPrefix + '*.md。' +
        '开始任何任务前，先按顺序读取全部段落，再执行用户请求。'
    $block = $markerBegin + [Environment]::NewLine + $bootstrap + [Environment]::NewLine +
        [Environment]::NewLine + (Add-EndMarker $parts[0] $markerEnd)
    Write-Host ("[提示] 提示词 {0} 字节（加注入标记后超过 Antigravity 单条规则 24000 字节上限），拆成 {1} 段" -f $promptBytes, $total) -ForegroundColor Yellow
} else {
    $block = $markerBegin + [Environment]::NewLine + $promptText + [Environment]::NewLine + $markerEnd
}
$blockBytes = [System.Text.Encoding]::UTF8.GetByteCount($block)
if ($blockBytes -gt $MaxRuleBytes) {
    Write-Host ("[警告] AGENTS.md 注入块为 {0} 字节，超过 {1} 字节上限，Antigravity 可能截断" -f $blockBytes, $MaxRuleBytes) -ForegroundColor Yellow
}

$norm = { param($s) ($s -replace "`r`n", "`n").Trim() }
$normBody = & $norm $promptText

$existing = ''
if (Test-Path -LiteralPath $agentsMd) { $existing = Read-Utf8 $agentsMd }
$normExisting = & $norm $existing

$isPromptOnly = $false
if ($normExisting.Length -gt 0) {
    if ($normExisting -eq $normBody) {
        $isPromptOnly = $true
    } else {
        # 去掉已有的注入块之后再比：老版本写下的「块内只有提示词」也算
        $blk0 = Find-InjectBlock $existing
        if ($blk0) {
            $outside = & $norm ($existing.Substring(0, $blk0.Start) + $existing.Substring($blk0.End))
            if ($outside.Length -eq 0) { $isPromptOnly = $true }
        }
        if (-not $isPromptOnly -and -not [string]::IsNullOrWhiteSpace($KnownPrompts)) {
            foreach ($k in ($KnownPrompts -split ';')) {
                if ([string]::IsNullOrWhiteSpace($k)) { continue }
                if (-not (Test-Path -LiteralPath $k)) { continue }
                if ($normExisting -eq (& $norm (Read-Utf8 $k))) { $isPromptOnly = $true; break }
            }
        }
    }
}

$blk = Find-InjectBlock $existing
if ($blk) {
    # 已有注入块：只换块内内容，块外的用户内容原样保留
    $existing = $existing.Substring(0, $blk.Start) + $block + $existing.Substring($blk.End)
    Write-Utf8NoBom $agentsMd ($existing.TrimEnd() + [Environment]::NewLine)
    Write-Host "Updated injected block in AGENTS.md (user content kept)"
} elseif ($normExisting.Length -eq 0 -or $isPromptOnly) {
    Write-Utf8NoBom $agentsMd ($block + [Environment]::NewLine)
    Write-Host "Injected prompt -> $agentsMd"
} elseif (Test-InjectionArtifact $agentsMd) {
    # 老版本覆盖式注入留下的残渣（没标记、内容却就是提示词）：挪到一边留证再写新块
    $aside = Join-Path $ConfigDir ('AGENTS.md.inject-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Move-Item -LiteralPath $agentsMd -Destination $aside -Force
    Write-Utf8NoBom $agentsMd ($block + [Environment]::NewLine)
    Write-Host ("Replaced stale injection -> " + $agentsMd + " (stale copy kept at " + (Split-Path -Leaf $aside) + ")")
} else {
    # 用户自己的内容：仅首次备份原文件，再把块追加到末尾
    if (-not (Test-Path -LiteralPath $backupPath)) {
        Copy-Item -LiteralPath $agentsMd -Destination $backupPath -Force
        if (Get-Command Tx-AfterCreate -ErrorAction SilentlyContinue) { Tx-AfterCreate -Path $backupPath }
        Write-Host "Backed up original AGENTS.md"
    }
    Write-Utf8NoBom $agentsMd ($existing.TrimEnd() + [Environment]::NewLine + [Environment]::NewLine + $block + [Environment]::NewLine)
    Write-Host "Appended injected block -> $agentsMd (original content kept)"
}

# 读上一次的分段清单和同名规则备份映射。
# 这次不再需要的旧分段要删掉（例如提示词从 4 段缩回 2 段）；如果该分段安装时
# 覆盖过用户的同名文件，还要顺手把 .hs-bak 搬回去 —— 映射不能随着旧分段一起丢，
# 否则用户原文只能等兜底清扫时才被还原。
$prevParts = @()
$prevBackedUpRuleParts = @{}
if (Test-Path -LiteralPath $statePath) {
    try {
        $prevState = Read-Utf8 $statePath | ConvertFrom-Json
        if ($prevState.installedRuleParts) { $prevParts = @($prevState.installedRuleParts) }
        if ($prevState.backedUpRuleParts) {
            foreach ($prop in $prevState.backedUpRuleParts.PSObject.Properties) {
                $prevBackedUpRuleParts[$prop.Name] = [string]$prop.Value
            }
        }
    } catch {}
}

$script:installedRuleParts = @()
# 先继承上一次的备份映射：仍在用的分段继续指向原来的 .hs-bak，
# 新写入的分段由 Write-RulePart 覆盖/新增。
$script:backedUpRuleParts = @{}
foreach ($k in $prevBackedUpRuleParts.Keys) { $script:backedUpRuleParts[$k] = $prevBackedUpRuleParts[$k] }
if ($isSplit) {
    # 第 2 段起落到 rules\ 下；第 1 段已经在 AGENTS.md 里
    for ($i = 1; $i -lt $parts.Count; $i++) {
        $rel = Get-PartRelPath ($i + 1)
        Write-RulePart $rel $parts[$i] ($i + 1) $parts.Count $promptName
        $script:installedRuleParts += $rel
    }
    Write-Host ("Injected {0} rule parts -> {1}" -f $script:installedRuleParts.Count, $rulesDir)
}

# 清理上一版遗留的分段（只删带本工具标记的文件）
foreach ($old in $prevParts) {
    if (-not $old) { continue }
    if ($script:installedRuleParts -contains $old) { continue }
    $full = Join-Path $ConfigDir $old
    if (Test-Path -LiteralPath $full) {
        $t = ''
        try { $t = Read-Utf8 $full } catch {}
        if ($t.Contains('HANSHUANG-INJECT')) {
            Remove-Item -LiteralPath $full -Force
            Write-Host ("Pruned stale rule part: " + $old)
        }
    }
    # 该分段当初覆盖过用户的同名文件：分段不再需要，把原文搬回去
    if ($prevBackedUpRuleParts.ContainsKey($old)) {
        $bak = [string]$prevBackedUpRuleParts[$old]
        if (Test-Path -LiteralPath $bak) {
            if (-not (Test-Path -LiteralPath $full)) {
                if (Get-Command Tx-Move -ErrorAction SilentlyContinue) { Tx-Move -From $bak -To $full }
                else { Move-Item -LiteralPath $bak -Destination $full -Force }
                Write-Host ("Restored original rule: " + $old)
            } else {
                # 目标位置已经有用户新写的文件：不覆盖，保留 .hs-bak 并提示位置
                Write-Host ("Kept original rule backup (destination exists): " + $bak) -ForegroundColor Yellow
            }
        }
        $script:backedUpRuleParts.Remove($old)
    }
}

# 提示词从大改小时，旧分段可能全部剪掉；此时 rules\ 若已空，目录也一起收掉，
# 免得用户看到空目录以为还有注入。
if ($script:installedRuleParts.Count -eq 0) { Remove-DirIfEmpty $rulesDir | Out-Null }

if (Get-Command Test-FailPoint -ErrorAction SilentlyContinue) { Test-FailPoint 'after-main-write' }

# 同步安装 skills 到 <ConfigDir>\skills（Antigravity 全局技能发现路径）
$prevSkills = @()
if (Test-Path -LiteralPath $statePath) {
    try {
        $prevState2 = Read-Utf8 $statePath | ConvertFrom-Json
        if ($prevState2.installedSkills) { $prevSkills = @($prevState2.installedSkills) }
    } catch {}
}

$installedSkills = Install-Skills
if ($installedSkills.Count -gt 0) {
    Write-Host ("Installed skills: " + ($installedSkills -join ", "))
} else {
    Write-Host ("No skills installed (source: " + $skillsSource + ")")
}

$staleSkills = Prune-StaleSkills $prevSkills $installedSkills
if ($staleSkills.Count -gt 0) {
    Write-Host ("Pruned stale skills from previous version: " + ($staleSkills -join ", "))
}

if (Get-Command Test-FailPoint -ErrorAction SilentlyContinue) { Test-FailPoint 'after-skills' }

$state = @{ $skillsManifestKey = $installedSkills }
if ($script:backedUpSkills -and $script:backedUpSkills.Count -gt 0) {
    $state['backedUpSkills'] = $script:backedUpSkills
}
if ($script:installedRuleParts.Count -gt 0) {
    $state['installedRuleParts'] = $script:installedRuleParts
}
if ($script:backedUpRuleParts.Count -gt 0) {
    $state['backedUpRuleParts'] = $script:backedUpRuleParts
}
Write-Utf8NoBom $statePath ($state | ConvertTo-Json -Depth 10)

if (Get-Command Test-FailPoint -ErrorAction SilentlyContinue) { Test-FailPoint 'after-state' }
if (Get-Command Tx-Commit -ErrorAction SilentlyContinue) { Tx-Commit }

Write-Host "Restart Antigravity (or start a new conversation) to load the configured rules."