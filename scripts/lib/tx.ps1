# =============================================================================
#  安装事务日志（公共层）
#
#  用途：安装脚本落盘前先记账，失败 / 超时 / 进程被杀后由
#  scripts\rollback-install.ps1 逆序回放，把磁盘还原到「本次安装开始前」。
#
#  启用方式：桌面程序在 spawn 安装脚本时注入环境变量
#      HS_TX_DIR    = %LOCALAPPDATA%\hanshuang-free\tx\<target>-<时间戳>
#      HS_TX_TARGET = 目标 id（写进日志，便于排查）
#  手工运行脚本时没有这两个变量，所有 Tx-* 都是空操作，行为与改造前一致。
#
#  记账原则：
#    * plan → done 两条。plan 里带「安装前备份 + 安装前 sha256」，done 里带写入后 sha256。
#    * 写入顺序是「写临时文件 → 记 done → rename」，所以 plan 没有 done 时，
#      目标文件一定还是安装前的内容（rename 没发生），回滚跳过它不会漏。
#    * 回滚只认本日志里出现过的路径：用户自己的文件不在日志里，永远不会被碰。
#    * 没有 plan 的写入不记账 —— 宁可少撤，不可误删。
#
#  与 rollback-install.ps1 的分工：本文件负责「记录」，回滚逻辑只在
#  rollback-install.ps1 里实现一份；Tx-Rollback 用子进程调用它，
#  因为回滚脚本会 exit，不能与安装脚本共用进程。
# =============================================================================

$script:TxActive = $false
$script:TxDir = ''
$script:TxFiles = ''
$script:TxJournal = ''
$script:TxTarget = ''
$script:TxNextId = 0
$script:TxOpen = @{}
$script:TxTrees = @{}
$script:TxUtf8 = New-Object System.Text.UTF8Encoding($false)

function Tx-Append([hashtable]$Entry) {
    if (-not $script:TxActive) { return }
    try {
        $line = ($Entry | ConvertTo-Json -Compress -Depth 8)
        [System.IO.File]::AppendAllText($script:TxJournal, $line + "`n", $script:TxUtf8)
    } catch { }
}

function Tx-Hash([string]$Path) {
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $fs = [System.IO.File]::OpenRead($Path)
        try { $bytes = $sha.ComputeHash($fs) } finally { $fs.Dispose(); $sha.Dispose() }
        return (([System.BitConverter]::ToString($bytes)) -replace '-', '').ToLowerInvariant()
    } catch { return '' }
}

function Tx-FullPath([string]$Path) {
    return [System.IO.Path]::GetFullPath($Path)
}

# 开始事务。HS_TX_DIR 未设置时返回，不创建任何东西。
function Tx-Begin {
    param([string]$Target = '')
    $dir = $env:HS_TX_DIR
    $script:TxActive = $false
    if ([string]::IsNullOrWhiteSpace($dir)) { return }
    try {
        $dir = Tx-FullPath $dir
        $files = Join-Path $dir 'files'
        New-Item -ItemType Directory -Force -Path $files | Out-Null
        $journal = Join-Path $dir 'journal.jsonl'
        # 复用了同一目录（重试）时把旧日志挪开，绝不能把两次事务混在一起回放
        if (Test-Path -LiteralPath $journal) {
            $old = Join-Path $dir ('journal.{0}.old' -f (Get-Date -Format 'HHmmss'))
            Move-Item -LiteralPath $journal -Destination $old -Force -ErrorAction SilentlyContinue
        }
        $script:TxDir = $dir
        $script:TxFiles = $files
        $script:TxJournal = $journal
        $script:TxTarget = if ($Target) { $Target } elseif ($env:HS_TX_TARGET) { $env:HS_TX_TARGET } else { '' }
        $script:TxNextId = 0
        $script:TxOpen = @{}
        $script:TxTrees = @{}
        $script:TxActive = $true
        Tx-Append @{
            v      = 1
            op     = 'begin'
            target = $script:TxTarget
            tx     = (Split-Path -Leaf $dir)
            at     = (Get-Date).ToString('o')
        }
    } catch {
        $script:TxActive = $false
    }
}

# 写前记账：文件已存在 → 备份 + 记 modify；不存在 → 记 create（无备份）。
function Tx-BeforeWrite {
    param([string]$Path)
    if (-not $script:TxActive) { return }
    try {
        $full = Tx-FullPath $Path
        $exists = Test-Path -LiteralPath $full -PathType Leaf
        $script:TxNextId++
        $id = $script:TxNextId
        $plan = [ordered]@{
            op   = 'plan'
            id   = $id
            path = $full
            at   = (Get-Date).ToString('o')
        }
        if ($exists) {
            $plan.kind = 'modify'
            $leaf = Split-Path -Leaf $full
            $bakRel = 'files\{0:D4}-{1}' -f $id, $leaf
            $bak = Join-Path $script:TxDir $bakRel
            Copy-Item -LiteralPath $full -Destination $bak -Force
            $plan.backup = $bakRel
            $plan.before_sha256 = (Tx-Hash $full)
            $item = Get-Item -LiteralPath $full -ErrorAction SilentlyContinue
            if ($item) { $plan.before_readonly = [bool]$item.IsReadOnly }
        } else {
            $plan.kind = 'create'
            $plan.before_sha256 = ''
        }
        $script:TxOpen[$full.ToLowerInvariant()] = $id
        Tx-Append $plan
    } catch { }
}

# 写后记账。没有对应 plan 的写入不记账（可能是脚本/应用自己写的，回滚不该碰）。
function Tx-AfterWrite {
    param([string]$Path, [string]$Sha256)
    if (-not $script:TxActive) { return }
    try {
        $full = Tx-FullPath $Path
        $key = $full.ToLowerInvariant()
        if (-not $script:TxOpen.ContainsKey($key)) { return }
        $id = $script:TxOpen[$key]
        $script:TxOpen.Remove($key)
        $sha = if ($Sha256) { $Sha256 } else { Tx-Hash $full }
        Tx-Append @{
            op     = 'done'
            id     = $id
            path   = $full
            sha256 = $sha
            at     = (Get-Date).ToString('o')
        }
    } catch { }
}

# 新建文件（没有安装前版本）。文件内容写完后调用。
function Tx-AfterCreate {
    param([string]$Path)
    if (-not $script:TxActive) { return }
    try {
        $full = Tx-FullPath $Path
        $script:TxNextId++
        Tx-Append @{
            op     = 'create'
            id     = $script:TxNextId
            path   = $full
            sha256 = (Tx-Hash $full)
            at     = (Get-Date).ToString('o')
        }
    } catch { }
}

# 新建目录（调用方无需先判断是否存在）。
function Tx-Mkdir {
    param([string]$Path)
    $full = Tx-FullPath $Path
    if (Test-Path -LiteralPath $full) { return }
    New-Item -ItemType Directory -Force -Path $full | Out-Null
    if (-not $script:TxActive) { return }
    Tx-Append @{ op = 'mkdir'; path = $full; at = (Get-Date).ToString('o') }
}

# 移动文件 / 目录（技能同名备份、改名留证用）。动作本身也由这里做，保证 plan 先落盘。
function Tx-MoveDir {
    param([string]$From, [string]$To)
    $f = Tx-FullPath $From
    $t = Tx-FullPath $To
    $id = 0
    if ($script:TxActive) {
        $script:TxNextId++
        $id = $script:TxNextId
        Tx-Append @{
            op   = 'plan'
            id   = $id
            kind = 'move'
            path = $f
            from = $f
            to   = $t
            at   = (Get-Date).ToString('o')
        }
    }
    Move-Item -LiteralPath $f -Destination $t -Force
    if ($script:TxActive -and $id -gt 0) {
        Tx-Append @{ op = 'done'; id = $id; kind = 'move'; path = $f; sha256 = ''; at = (Get-Date).ToString('o') }
    }
}

# 移动文件（规则分段/技能同名文件的改名备份）。语义与 Tx-MoveDir 相同。
function Tx-Move {
    param([string]$From, [string]$To)
    Tx-MoveDir -From $From -To $To
}

# 属性变更（WorkBuddy 记忆档案的只读锁）。
function Tx-SetAttr {
    param([string]$Path, [string]$Name = 'IsReadOnly', [bool]$Value)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $old = $false
    try { $item = Get-Item -LiteralPath $Path -Force; $old = [bool]$item.IsReadOnly } catch { return }
    if ($old -eq $Value) { return }
    Set-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -ErrorAction Stop
    if (-not $script:TxActive) { return }
    Tx-Append @{
        op   = 'attr'
        path = (Tx-FullPath $Path)
        name = $Name
        old  = $old
        new  = $Value
        at   = (Get-Date).ToString('o')
    }
}

# 原子写文本：临时文件 → 记 done → rename。事务未启用时保持原有的 tmp+rename 行为。
function Tx-WriteText {
    param([string]$Path, [string]$Text, [System.Text.Encoding]$Encoding)
    if (-not $Encoding) { $Encoding = $script:TxUtf8 }
    $full = Tx-FullPath $Path
    $parent = Split-Path -Parent $full
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    if (-not $script:TxActive) {
        $tmp = $full + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $Text, $Encoding)
        Move-Item -LiteralPath $tmp -Destination $full -Force
        return
    }
    Tx-BeforeWrite -Path $full
    $tmpTx = $full + '.hs-tx-tmp'
    [System.IO.File]::WriteAllText($tmpTx, $Text, $Encoding)
    Tx-AfterWrite -Path $full -Sha256 (Tx-Hash $tmpTx)
    if (Test-Path -LiteralPath $full) {
        try { (Get-Item -LiteralPath $full -Force).IsReadOnly = $false } catch { }
    }
    Move-Item -LiteralPath $tmpTx -Destination $full -Force
}

# 原子复制文件（整份替换型注入，如 zcode 的 AGENTS.md）。
function Tx-CopyFile {
    param([string]$Path, [string]$Source)
    $full = Tx-FullPath $Path
    $parent = Split-Path -Parent $full
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    if (-not $script:TxActive) {
        Copy-Item -LiteralPath $Source -Destination $full -Force
        return
    }
    Tx-BeforeWrite -Path $full
    $tmpTx = $full + '.hs-tx-tmp'
    Copy-Item -LiteralPath $Source -Destination $tmpTx -Force
    Tx-AfterWrite -Path $full -Sha256 (Tx-Hash $tmpTx)
    if (Test-Path -LiteralPath $full) {
        try { (Get-Item -LiteralPath $full -Force).IsReadOnly = $false } catch { }
    }
    Move-Item -LiteralPath $tmpTx -Destination $full -Force
}

# 新建目录树（技能目录）：复制前 Tx-TreePlan，复制后 Tx-TreeDone。
# 只允许用在「安装前不存在」的目录上；调用方自己判断，本函数会再确认一次。
function Tx-TreePlan {
    param([string]$Path)
    if (-not $script:TxActive) { return }
    $full = Tx-FullPath $Path
    if (Test-Path -LiteralPath $full) { return }
    $script:TxNextId++
    $id = $script:TxNextId
    $script:TxTrees[$full.ToLowerInvariant()] = $id
    Tx-Append @{
        op   = 'plan'
        id   = $id
        kind = 'tree-create'
        path = $full
        at   = (Get-Date).ToString('o')
    }
}

function Tx-TreeDone {
    param([string]$Path)
    if (-not $script:TxActive) { return }
    $full = Tx-FullPath $Path
    $key = $full.ToLowerInvariant()
    if (-not $script:TxTrees.ContainsKey($key)) { return }
    $id = $script:TxTrees[$key]
    $script:TxTrees.Remove($key)
    $files = @()
    if (Test-Path -LiteralPath $full) {
        $root = $full.TrimEnd('\')
        foreach ($f in @(Get-ChildItem -LiteralPath $full -Recurse -File -Force -ErrorAction SilentlyContinue)) {
            $files += [ordered]@{
                rel    = $f.FullName.Substring($root.Length).TrimStart('\')
                sha256 = (Tx-Hash $f.FullName)
            }
        }
    }
    Tx-Append @{
        op   = 'done'
        id   = $id
        kind = 'tree-create'
        path = $full
        files = $files
        at   = (Get-Date).ToString('o')
    }
}

# 提交：写 commit、删掉备份。事务目录本身留给桌面程序清理（失败时也要保留）。
function Tx-Commit {
    if (-not $script:TxActive) { return }
    Tx-Append @{ op = 'commit'; at = (Get-Date).ToString('o') }
    try { Remove-Item -LiteralPath $script:TxFiles -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    $script:TxActive = $false
    $script:TxOpen = @{}
    $script:TxTrees = @{}
}

# 脚本内部兜底回滚（子进程执行，避免回滚脚本的 exit 带走安装脚本）。
# HS_TX_NO_INLINE=1 供测试模拟「进程被强杀、没机会内联回滚」。
function Tx-Rollback {
    if (-not $script:TxActive) { return }
    $dir = $script:TxDir
    $script:TxActive = $false
    if ($env:HS_TX_NO_INLINE -eq '1') { return }
    $rb = Join-Path (Split-Path -Parent $PSScriptRoot) 'rollback-install.ps1'
    if (-not (Test-Path -LiteralPath $rb)) { return }
    try {
        & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $rb -TxDir $dir | Out-Host
    } catch { }
}

# 故障注入：只在 HS_TEST=1 时生效，生产环境是空函数。
function Test-FailPoint {
    param([string]$Name)
    if ($env:HS_TEST -ne '1') { return }
    # 测试用触达标记：让外部测试知道「进程已经停在故障点上」，可以安全地强杀
    if ($env:HS_TEST_TOUCH) {
        try { [System.IO.File]::WriteAllText($env:HS_TEST_TOUCH, $Name, $script:TxUtf8) } catch { }
    }
    if ($env:HS_TEST_FAIL_AFTER -eq $Name) { throw ("测试故障点: " + $Name) }
    # 故意停住，供「超时被杀」用例强杀进程
    if ($env:HS_TEST_SLEEP_AT -eq $Name -and $env:HS_TEST_SLEEP) {
        Start-Sleep -Seconds ([int]$env:HS_TEST_SLEEP)
    }
}
