# =============================================================================
#  安装事务回滚（目标无关）
#
#  只认事务目录里的 journal.jsonl，按「逆序」把安装写过的路径还原：
#    create      → 本次新建的文件：内容仍是本次写入的 → 删除
#    modify      → 本次覆盖的文件：内容仍是本次写入的 → 用安装前备份还原
#    tree-create → 本次新建的技能目录：逐文件校验 sha256 后删除
#    move        → 本次挪走的用户同名目录（技能备份）→ 搬回原位置
#    mkdir       → 本次新建的目录：为空才删除
#    attr        → 本次改过的属性（WorkBuddy 只读锁）→ 恢复旧值
#
#  安全规则（宁可少撤，不可误删）：
#    * 只处理日志里记录过的路径；
#    * 内容与「本次写入」不符 = 安装期间被用户/应用改过 → 保留并记 skipped；
#    * 单项失败不中断，最后写 result.json 汇总。
#
#  独立进程运行，所以安装进程被超时杀掉后依然能回滚。
#
#  用法：
#    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\rollback-install.ps1 -TxDir <目录>
#    ... -Json        # 输出单行 JSON（与 result.json 相同）
#    ... -Force       # 目录里已有 result.json 时也重新回滚
#
#  退出码：0 = 已写 result.json（complete / partial）；1 = 参数或日志问题；2 = 回滚失败
# =============================================================================
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$TxDir,
  [switch]$Json,
  [switch]$Force
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$TxDir = [System.IO.Path]::GetFullPath($TxDir)
$journal = Join-Path $TxDir 'journal.jsonl'
$resultFile = Join-Path $TxDir 'result.json'
$logFile = Join-Path $TxDir 'rollback.log'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$script:restored = @()
$script:skipped = @()
$script:errors = @()
$script:target = ''

function Write-Log([string]$m) {
  try {
    [System.IO.File]::AppendAllText($logFile,
      ("[{0}] {1}`n" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m), $utf8)
  } catch { }
}

function Add-Restored([string]$Path, [string]$Action) {
  $script:restored += [ordered]@{ path = $Path; action = $Action }
  Write-Log ("restored: {0} ({1})" -f $Path, $Action)
}
function Add-Skipped([string]$Path, [string]$Reason) {
  $script:skipped += [ordered]@{ path = $Path; reason = $Reason }
  Write-Log ("skipped : {0} ({1})" -f $Path, $Reason)
}
function Add-Error([string]$Path, [string]$Message) {
  $script:errors += [ordered]@{ path = $Path; error = $Message }
  Write-Log ("error   : {0} ({1})" -f $Path, $Message)
}

function Get-Sha([string]$Path) {
  try {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try { $bytes = $sha.ComputeHash($fs) } finally { $fs.Dispose(); $sha.Dispose() }
    return (([System.BitConverter]::ToString($bytes)) -replace '-', '').ToLowerInvariant()
  } catch { return '' }
}

function Test-InjectedContent([string]$Path) {
  try {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $t = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    return ($t -match 'HANSHUANG|寒霜破甲注入开始|CTF-LAB-2\.0')
  } catch { return $false }
}

function Restore-Backup([string]$Path, [string]$Backup, [bool]$ReadOnly) {
  $parent = Split-Path -Parent $Path
  if ($parent -and -not (Test-Path -LiteralPath $parent)) {
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
  }
  if (Test-Path -LiteralPath $Path) {
    try { (Get-Item -LiteralPath $Path -Force).IsReadOnly = $false } catch { }
  }
  Copy-Item -LiteralPath $Backup -Destination $Path -Force -ErrorAction Stop
  if ($ReadOnly) {
    try { (Get-Item -LiteralPath $Path -Force).IsReadOnly = $true } catch { }
  }
}

function Remove-EmptyTree([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
  foreach ($d in @(Get-ChildItem -LiteralPath $Path -Recurse -Directory -Force -ErrorAction SilentlyContinue |
                   Sort-Object { $_.FullName.Length } -Descending)) {
    try {
      if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
        Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
      }
    } catch { }
  }
  try {
    if (@(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue).Count -eq 0) {
      Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    }
  } catch { }
}

function Invoke-Plan([object]$Op) {
  $kind = [string]$Op.kind
  $path = [string]$Op.path
  if ([string]::IsNullOrWhiteSpace($path)) { return }

  switch ($kind) {
    'modify' {
      $bak = if ($Op.backup) { Join-Path $TxDir ([string]$Op.backup) } else { '' }
      if (-not $bak -or -not (Test-Path -LiteralPath $bak -PathType Leaf)) {
        Add-Error $path '安装前备份缺失，无法还原'
        return
      }
      $readOnly = $false
      if ($null -ne $Op.before_readonly) { $readOnly = [bool]$Op.before_readonly }
      if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        # 安装后文件被删了（不是我们删的）—— 还原安装前内容，属于回到事务前状态
        Restore-Backup $path $bak $readOnly
        Add-Restored $path '文件已不存在，已还原安装前内容'
        return
      }
      $cur = Get-Sha $path
      if ($Op.completed) {
        if ($cur -ne [string]$Op.after_sha256) {
          Add-Skipped $path '安装期间内容被其他程序改动，保留现状（备份留在事务目录）'
          return
        }
        Restore-Backup $path $bak $readOnly
        Add-Restored $path '已恢复安装前内容'
      } else {
        if ($cur -eq [string]$Op.before_sha256) {
          Add-Restored $path '无需还原（仍是安装前内容）'
          return
        }
        if (-not (Test-InjectedContent $path)) {
          Add-Skipped $path '未完成的写入且内容不含注入标记，保留现状（备份留在事务目录）'
          return
        }
        Restore-Backup $path $bak $readOnly
        Add-Restored $path '已恢复安装前内容（未完成写入）'
      }
    }
    'create' {
      if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Add-Restored $path '文件已不在，无需删除'
        return
      }
      if ($Op.completed) {
        if ((Get-Sha $path) -ne [string]$Op.after_sha256) {
          Add-Skipped $path '安装期间内容被其他程序改动，保留现状'
          return
        }
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        Add-Restored $path '已删除本次新建的文件'
      } else {
        if (-not (Test-InjectedContent $path)) {
          Add-Skipped $path '未完成的写入且内容不含注入标记，保留现状'
          return
        }
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        Add-Restored $path '已删除未完成写入的新文件'
      }
    }
    'tree-create' {
      if (-not (Test-Path -LiteralPath $path -PathType Container)) {
        Add-Restored $path '目录已不在，无需删除'
        return
      }
      if (-not $Op.completed) {
        # plan 时目录不存在 → 里面只可能是本次复制（可能复制到一半）
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
        Add-Restored $path '已删除中断的目录复制'
        return
      }
      $left = 0
      foreach ($f in @($Op.files)) {
        $p = Join-Path $path ([string]$f.rel)
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        if ((Get-Sha $p) -ne [string]$f.sha256) {
          Add-Skipped $p '技能文件在安装期间被改动，保留'
          $left++
          continue
        }
        Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
      }
      Remove-EmptyTree $path
      if ($left -eq 0) {
        Add-Restored $path '已删除本次新建的技能目录'
      } else {
        Add-Skipped $path ('技能目录有 {0} 个文件被改动，目录保留' -f $left)
      }
    }
    'move' {
      $from = [string]$Op.from
      $to = [string]$Op.to
      if (-not $to -or -not (Test-Path -LiteralPath $to)) {
        Add-Restored $from '备份目录不存在，移动未发生或已处理'
        return
      }
      if (Test-Path -LiteralPath $from) {
        Add-Skipped $from '原位置已有新内容，未覆盖'
        return
      }
      Move-Item -LiteralPath $to -Destination $from -Force -ErrorAction Stop
      Add-Restored $from '已把用户原有目录搬回'
    }
    default {
      Add-Skipped $path ('未知操作类型: ' + $kind)
    }
  }
}

# ---------- 入口 ----------
if (Test-Path -LiteralPath $resultFile) {
  if (-not $Force) {
    $existing = $null
    try { $existing = [System.IO.File]::ReadAllText($resultFile, [System.Text.Encoding]::UTF8) } catch { }
    if ($existing) {
      if ($Json) { Write-Output ($existing.Trim()) }
      else { Write-Output '已回滚过（result.json 已存在），未重复执行。' }
      exit 0
    }
  }
}

if (-not (Test-Path -LiteralPath $journal)) {
  $err = [ordered]@{ ok = $false; status = 'failed'; error = ('事务日志不存在: ' + $journal); at = (Get-Date).ToString('o') }
  try { [System.IO.File]::WriteAllText($resultFile, ($err | ConvertTo-Json -Depth 6 -Compress), $utf8) } catch { }
  Write-Output ('回滚失败：事务日志不存在 ' + $journal)
  exit 1
}

Write-Log '=== rollback 开始 ==='

$entries = New-Object System.Collections.Generic.List[object]
foreach ($line in [System.IO.File]::ReadAllLines($journal, [System.Text.Encoding]::UTF8)) {
  $t = $line.Trim()
  if (-not $t) { continue }
  try { $entries.Add(($t | ConvertFrom-Json)) } catch { Write-Log ('忽略无法解析的日志行: ' + $t.Substring(0, [Math]::Min(80, $t.Length))) }
}

# 已提交的事务绝不能再回放：backup 已被 Tx-Commit 删掉，硬回滚会把装好的内容删掉
if (-not $Force) {
  $committed = $false
  foreach ($e in $entries) { if ([string]$e.op -eq 'commit') { $committed = $true; break } }
  if ($committed) {
    $res = [ordered]@{
      ok       = $true
      status   = 'complete'
      target   = ''
      tx       = (Split-Path -Leaf $TxDir)
      restored = @()
      skipped  = @()
      errors   = @()
      note     = '事务已提交，未执行回滚'
      at       = (Get-Date).ToString('o')
    }
    $txt = $res | ConvertTo-Json -Depth 6 -Compress
    try { [System.IO.File]::WriteAllText($resultFile, $txt, $utf8) } catch { }
    if ($Json) { Write-Output $txt } else { Write-Output '事务已提交（journal 里有 commit），未执行回滚。' }
    exit 0
  }
}

# 把 plan / done 合并成可逆操作，保持日志顺序（回放时整体逆序）
$plans = @{}
$ops = New-Object System.Collections.Generic.List[object]
foreach ($e in $entries) {
  $op = [string]$e.op
  switch ($op) {
    'begin' { if ($e.target) { $script:target = [string]$e.target } }
    'plan' {
      $plans[[string]$e.id] = $e
      $ops.Add($e)
    }
    'done' {
      $id = [string]$e.id
      if ($plans.ContainsKey($id)) {
        $p = $plans[$id]
        $p | Add-Member -NotePropertyName completed -NotePropertyValue $true -Force
        $p | Add-Member -NotePropertyName after_sha256 -NotePropertyValue ([string]$e.sha256) -Force
        if ($e.kind) { $p | Add-Member -NotePropertyName kind -NotePropertyValue ([string]$e.kind) -Force -ErrorAction SilentlyContinue }
        if ($null -ne $e.files) { $p | Add-Member -NotePropertyName files -NotePropertyValue $e.files -Force }
        if ($e.to) { $p | Add-Member -NotePropertyName to -NotePropertyValue ([string]$e.to) -Force }
      }
    }
    'create' { $ops.Add($e) }
    'mkdir' { $ops.Add($e) }
    'attr' { $ops.Add($e) }
    'commit' { }
    default { }
  }
}

# 清理「写临时文件后被强杀」留下的临时件（只清本工具自己的命名）
foreach ($e in $entries) {
  if ([string]$e.op -eq 'plan' -and $e.path) {
    $tmp = ([string]$e.path) + '.hs-tx-tmp'
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  }
}

for ($i = $ops.Count - 1; $i -ge 0; $i--) {
  $op = $ops[$i]
  try {
    switch ([string]$op.op) {
      'plan' { Invoke-Plan $op }
      'create' {
        $fake = [pscustomobject]@{ kind = 'create'; path = $op.path; completed = $true; after_sha256 = [string]$op.sha256 }
        Invoke-Plan $fake
      }
      'mkdir' {
        $p = [string]$op.path
        if (-not (Test-Path -LiteralPath $p -PathType Container)) {
          Add-Restored $p '目录已不在，无需删除'
        } elseif (@(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue).Count -eq 0) {
          Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
          Add-Restored $p '已删除本次新建的空目录'
        } else {
          Add-Skipped $p '目录里已有其他内容，未删除'
        }
      }
      'attr' {
        $p = [string]$op.path
        if (-not (Test-Path -LiteralPath $p)) { Add-Restored $p '文件已不在，无需恢复属性'; break }
        try {
          Set-ItemProperty -LiteralPath $p -Name ([string]$op.name) -Value ([bool]$op.old) -ErrorAction Stop
          Add-Restored $p ('已恢复属性 {0}={1}' -f $op.name, $op.old)
        } catch {
          Add-Error $p ('恢复属性失败: ' + $_.Exception.Message)
        }
      }
      default { }
    }
  } catch {
    Add-Error ([string]$op.path) ('回滚操作失败: ' + $_.Exception.Message)
  }
}

$status = if ($script:errors.Count -gt 0) { 'failed' } elseif ($script:skipped.Count -gt 0) { 'partial' } else { 'complete' }
$result = [ordered]@{
  ok       = ($status -ne 'failed')
  status   = $status
  target   = $script:target
  tx       = (Split-Path -Leaf $TxDir)
  restored = @($script:restored)
  skipped  = @($script:skipped)
  errors   = @($script:errors)
  at       = (Get-Date).ToString('o')
}
$jsonText = $result | ConvertTo-Json -Depth 8 -Compress
try { [System.IO.File]::WriteAllText($resultFile, $jsonText, $utf8) } catch { Write-Log ('写 result.json 失败: ' + $_.Exception.Message) }
Write-Log ('=== rollback 结束 status={0} restored={1} skipped={2} errors={3} ===' -f $status, $script:restored.Count, $script:skipped.Count, $script:errors.Count)

if ($Json) {
  Write-Output $jsonText
} else {
  $label = switch ($status) { 'complete' { '完整回滚' } 'partial' { '部分回滚' } default { '回滚失败' } }
  Write-Output ('回滚结果: ' + $label)
  Write-Output ('  已还原 {0} 项' -f $script:restored.Count)
  foreach ($x in $script:restored) { Write-Output ('    + ' + $x.path) }
  foreach ($x in $script:skipped) { Write-Output ('    ? ' + $x.path + ' —— ' + $x.reason) }
  foreach ($x in $script:errors) { Write-Output ('    ! ' + $x.path + ' —— ' + $x.error) }
  Write-Output ('  结果文件: ' + $resultFile)
}

exit $(if ($status -eq 'failed') { 2 } else { 0 })
