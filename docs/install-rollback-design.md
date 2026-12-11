# 安装事务性回滚 · 设计稿

状态：草案 v1 · 2026-12-10 · 阶段 0–6 已实现
（`scripts/lib/tx.ps1` + `scripts/rollback-install.ps1` + app 侧 preflight/保险丝/残留事务扫描；
9 个本地目标全部接入，豆包做云端尽力回滚）
关联代码：`electron/main.cjs`（安装编排）、`install-*.ps1`（9 个本地目标 + 豆包）、
`scripts/clear-injected-prompts.ps1`（兜底清扫）、`scripts/status-targets.ps1`（状态检测）、
`scripts/test-targets.ps1`（沙箱回归）

---

## 1. 问题

现在的安装是「边写边改」：AGENTS.md / CLAUDE.md 先改，技能库再拷，`install-state.json`
最后才写。任何一步抛错或被超时杀掉，磁盘就停在半装状态，而 app 只是把错误显示出来。

真实失败模式：

| 失败点 | 后果 | 现有机制为什么兜不住 |
|---|---|---|
| 改完 AGENTS.md、写分段时磁盘满 | AGENTS.md 有块、rules 只写了一半 | 分段按前缀+标记可被兜底清扫删，但整份替换型目标（zcode/dsh）只能靠备份 |
| 把用户同名技能挪成 `.bak-<ts>` 后、拷新技能失败 | 用户技能停在备份名，目标位置半份 | 备份映射只写在 `install-state.json`，state 最后才写 → 卸载时不知道要搬回 |
| 大技能库复制中被超时杀掉 | 技能目录半份文件 | 同上，且 `robocopy /MIR` 已删过目标里的旧内容 |
| WorkBuddy 记忆档案设了只读锁后中断 | 用户的 WorkBuddy 无法回写记忆 | 只读状态没有备份记录，只有卸载逻辑会解锁 |
| WorkBuddy 改完 `settings.json` 的 `skillOverrides` 后中断 | 用户技能开关被改 | 该文件**没有**安装前备份，只有卸载时按键删除 |
| 豆包云端写入后本地步骤失败 | 云端记忆已被覆盖 | 有本地 `agentsmd-backup.md`，但没有统一的自动回滚流程 |
| 安装成功但 `state` 写失败 | 下次卸载找不到该删什么 | 兜底清扫能补一部分，整份替换/记忆开关补不了 |

结论：**备份散落在各脚本、状态最后写、失败没有回放机制**。需要一个统一的事务边界。

---

## 2. 目标 / 非目标

### 目标

1. 安装失败（异常、非零退出、超时、进程被杀）后，磁盘回到「本次安装开始前」的状态。
2. 回滚不删除、不覆盖用户在安装期间新写入的内容；拿不准时保留并报告。
3. 回滚结果可验证、可解释：完整回滚 / 部分回滚（列出未恢复项）/ 回滚失败。
4. 覆盖 9 个本地目标 + 豆包的云端记忆（best effort）。
5. 不要求每个脚本重写主流程：新逻辑以「记录 + 回放」的方式挂到已有备份点上。

### 非目标

- 不做跨目标事务（一次只装一个目标）。
- 不保证应用正在运行时、安装过程之外发生的并发修改也能回滚（例如 IDE 自己往 AGENTS.md
  追加内容）；这类冲突按第 3 节的安全规则「保留并报告」。
- 不追求云端强一致：豆包只能做到「尽量写回旧记忆，失败时保留备份并提示」。

---

## 3. 回滚边界与安全规则

**回滚目标状态** = 事务开始时，被本工具触碰过的每个路径的内容 / 存在性 / 属性。

判定优先级：

1. **只回滚本次事务写过的路径**。用户自己的文件不在日志里，永远不碰。
2. 恢复前校验「当前内容仍是本事务写下的」：
   - 新建文件：当前 sha256 等于日志记录 → 删除；不等 → 说明被用户/应用改过，**保留并报告**。
   - 覆盖文件：当前 sha256 等于「写入后」记录 → 用备份还原；不等 → 保留当前内容，
     把备份留在事务目录并在结果里给路径。
   - 移动的目录：目标位置仍不存在或为空 → 搬回；已有新内容 → 不覆盖，保留备份目录。
3. 删除目录只在为空时执行。
4. 回滚逐项执行，单项失败不中断，最后汇总。

> 这条规则决定了「宁可少撤，不可误删」：partial rollback 是允许的结果，
> 静默丢用户数据不是。

---

## 4. 现状盘点

| 目标 | 写什么 | 已有备份 | 缺口 |
|---|---|---|---|
| codex | `config.toml` 指针、`AGENTS.md` 块、`managed-prompts\*`、`skills\*`、`bundles`、`memories\memory_summary.md` 章节 | AGENTS.md `.backup-<ts>`、config 备份、用户同名技能 `.bak-<ts>`、state 记录映射 | state 最后写；失败后技能备份映射丢失 |
| zcode | `AGENTS.md` 整份替换、`setting.json` 的 `memoryEnabled`、记忆文件、`skills`、可选 `zcode.cjs` patch | AGENTS.md `.backup-<ts>`、cjs `.backup-<ts>`、state | 记忆文件/技能清理依赖 state |
| cursor | 全局 User Rules、项目 `.cursor/rules`、盘符根 `.cursor\rules`、旧版 `.cursorrules` | 同名文件 `.bak`、state 记录写入清单 | state 最后写；崩溃时已写的外部规则靠标记兜底 |
| opencode | `AGENTS.md` 块、`managed-prompts`、`skills` | 主文件备份、技能 `.bak`、state | 同 codex |
| claude | `CLAUDE.md` 块、`managed-prompts`、`skills` | 主文件备份、技能 `.bak`、state | 同 codex |
| workbuddy | 云记忆档案 `memoryBlock` + 只读锁、`MEMORY.md`、`app-config.json`、`settings.json`、`skills`、`.hanshuang-state.json` | 档案/记忆/开关 `.bak-inject` | `settings.json` 无备份；只读属性无记录；state 最后写 |
| dsh | `AGENTS.md`、`shield-protocol.md`、`prompt-inject.md`、`dsh-prompt-inject.json`、`skills`、`skills-disabled` | 主文件备份、技能备份、state | 同 codex |
| antigravity | `AGENTS.md` 块、`rules\hs-antigravity-prompt-NN.md`、`skills`、managed 备份、state | `AGENTS.md.bak`、规则 `.hs-bak-<ts>`、state | 同 codex |
| doubao | 仅云端全局记忆（CDP） | 本地 `agentsmd-backup.md` | 无本地文件事务；云端回滚是单独路径 |

共同点：**备份存在，但没有「这次安装做了哪些操作」的完整记录**，失败后无法逆序回放。

---

## 5. 方案对比

| 方案 | 做法 | 优点 | 缺点 |
|---|---|---|---|
| A. 整体快照 | 安装前把目标 Home 整目录拷一份，失败整体还原 | 简单、绝对彻底 | 技能库/工作区可能很大；拷贝期间应用仍在写；成本和误伤风险高 |
| B. 事务日志（推荐） | 每次写前记录操作与备份，失败逆向回放 | 精确、只备份改动的少量文件、可审计 | 需要给每个脚本接入统一 API |
| C. 失败后跑卸载+清扫 | 非零退出/超时后调用 `install-*.ps1 -Uninstall` + `clear -Apply` | 零脚本改动、复用现有还原逻辑 | state 缺失时覆盖不全（技能搬回、settings.json、zcode 整份替换、豆包）；卸载可能因同一把锁再次失败 |

**推荐：C + B 两层。**

- C 作为第一层保险丝，先上线：能覆盖 80% 的常见失败（AGENTS 块、managed 提示词、技能）。
- B 作为正解，按目标逐步接入：解决 state 缺失导致的「映射丢失」，并提供可验证的完整回滚。
- A 不采用；只在必要时对单个小文件（< 1MB）用「复制备份」，本质上就是 B 的一部分。

---

## 6. 推荐方案详设

### 6.1 总体流程

```
preflight（进程/空间/提示词）
      │
Tx-Begin（创建 %LOCALAPPDATA%\hanshuang-free\tx\<target>-<ts>\）
      │
install 脚本（每次写前 Tx-BeforeModify / 写后 Tx-AfterCreate）
      │
成功 → Tx-Commit（删备份）→ status-targets 校验 → 结束
      │
失败 / 超时 / 被杀
      ↓
rollback-install.ps1 -TxDir <目录>     ← 独立进程，目标无关，可单独重跑
      ↓
status-targets 校验 + 用户文件 hash 比对
      ↓
完整回滚 / 部分回滚（列出未恢复项）/ 回滚失败
```

### 6.2 事务目录与日志

```
%LOCALAPPDATA%\hanshuang-free\tx\<target>-<yyyyMMdd-HHmmss>\
  journal.jsonl        # 追加写，一行一个操作
  files\0001-AGENTS.md # 被覆盖文件的安装前副本
  result.json          # 回滚结果（成功时不写）
  rollback.log         # 回滚过程日志
```

`journal.jsonl` 示例：

```json
{"v":1,"op":"begin","target":"claude","tx":"claude-20261210-220000","at":"..."}
{"op":"backup","path":"C:\\Users\\u\\.claude\\CLAUDE.md","backup":"files\\0001-CLAUDE.md","after_sha256":"..."}
{"op":"create","path":"C:\\Users\\u\\.claude\\managed-prompts\\x.md","sha256":"..."}
{"op":"mkdir","path":"C:\\Users\\u\\.claude\\managed-prompts"}
{"op":"move","from":"C:\\Users\\u\\.claude\\skills\\apkseep","to":"C:\\Users\\u\\.claude\\skills\\apkseep.bak-20261210-220000"}
{"op":"attr","path":"C:\\Users\\u\\.workbuddy\\memory\\x_memory.md","name":"IsReadOnly","old":false,"new":true}
{"op":"json-edit","path":"...\\settings.json","backup":"files\\0002-settings.json","after_sha256":"..."}
{"op":"commit","at":"..."}
```

用 JSONL 而不是单个对象：每次追加一行并 flush，进程被杀时最多丢最后一行，
前面的记录仍可回放；不需要读-改-写整个文件。

写入时机：统一成「意图 → 完成」两条，避免出现「备份了但没改」「改了但没记 hash」的歧义。

```
{"op":"plan","kind":"modify","path":"...","backup":"files\\0001-settings.json","before_sha256":"..."}
{"op":"done","kind":"modify","path":"...","sha256":"..."}
```

回滚只处理定义完整的项；有 `plan` 无 `done` 的按「可能写了一半」处理：文件存在且包含
注入标记（或内容等于本次写入内容）→ 删除/还原；否则保留并报告。

### 6.3 脚本接入 API

新增 `scripts/lib/tx.ps1`（随包进 `resources/scripts/lib/tx.ps1`），各安装脚本头部：

```powershell
. (Join-Path $PSScriptRoot 'scripts\lib\tx.ps1')
Tx-Begin -Target 'claude' -TxDir $env:HS_TX_DIR   # HS_TX_DIR 未设置时为空操作（手工运行保持现状）
```

函数（全部幂等，未启用事务时为空操作）：

| API | 用途 |
|---|---|
| `Tx-Begin` | 创建目录、写 begin 行 |
| `Tx-BeforeModify -Path` | 记录 plan；若文件存在，复制到 `files\`，算原文件 sha256 |
| `Tx-AfterWrite -Path` | 记录 done + 当前 sha256 |
| `Tx-AfterCreate -Path` | 新建文件的 done 记录 |
| `Tx-Mkdir -Path` | 记录本次新建的目录 |
| `Tx-MoveDir -From -To` | 记录目录移动（技能备份用） |
| `Tx-SetAttr -Path -Name -Old -New` | 记录属性变更（WorkBuddy 只读锁） |
| `Tx-JsonEdit -Path` | `BeforeModify` 的语义化别名 |
| `Tx-Commit` | 写 commit、删除 `files\`（备份没用了） |
| `Tx-Rollback` | 脚本内部兜底调用（app 超时杀掉时用独立脚本） |

主流程包裹：

```powershell
try {
    ... # 原有安装逻辑，在每个写操作前后插入 Tx-* 调用
    Tx-Commit
    exit 0
} catch {
    Tx-Rollback          # 幂等；失败项记录到 result.json
    throw
}
```

> 现在各脚本的 `trap` 统一 `exit 1`，改造时把 `trap` 换成 `try/catch`（或让 trap 调用
> `Tx-Rollback`）。脚本退出码保持 1，app 侧不依赖新退出码。

### 6.4 回滚算法（`scripts/rollback-install.ps1`）

目标无关，只认 `journal.jsonl`，因此超时杀掉子进程后 app 仍能独立执行。

```
读 journal.jsonl（按行解析，忽略坏行）
按出现顺序逆序遍历：
  create   → 文件存在且 sha256 匹配 → 删除；否则记 skipped
  mkdir    → 目录为空 → 删除；否则 skipped
  modify   → 当前 sha256 == done.sha256 → 用 files\ 备份覆盖回去；否则 skipped
  move     → to 不存在 / 为空目录 → 搬回 from；否则 skipped
  attr     → 恢复 old 值
  json-edit→ 同 modify
单项失败：记录错误继续
结束后写 result.json：
  { "status": "complete" | "partial" | "failed",
    "restored": [...], "skipped": [{"path":..., "reason":...}], "errors": [...] }
```

`skipped` 的语义是「这里可能被用户改过，或回滚条件不满足，未动」；UI 不把它当失败，
但要提供位置。

### 6.5 `install-state.json` 提前写

- 事务开始时如果 state 已存在，先备份到 `files\`。
- 安装开始后立刻写一份 `{ "txId": "...", "inProgress": true, ... }`（包含目标、开始时间），
  成功结束时再写完整 state 并去掉 `inProgress`。
- 目的：即使没有事务目录（例如用户手工运行脚本、环境变量被清掉），卸载和兜底清扫也能
  看到「上次安装没完成」，而不是完全靠猜。
- 回滚以 journal 为准；state 的提前写只是第二道信息来源。

**实现说明（2026-12-11）：未落地，经评估后不再实施。** 桌面程序安装时必然注入
`HS_TX_DIR`，事务目录就是权威来源；残留扫描已经覆盖「程序中途退出」的场景。
再写一份 `inProgress` state 只会在 journal 与 state 之间制造第二个真相源，
两者不一致时反而要额外判定谁对谁错。手工运行脚本的场景没有 journal，
提前写 state 也还原不出写过哪些路径，价值有限。

### 6.6 App 编排（`electron/main.cjs`）

```
tool:install:
  txId = `${targetId}-${ts}`
  txDir = %LOCALAPPDATA%\hanshuang-free\tx\txId
  res = runPowerShell(installArgs, env: { HS_TX_DIR: txDir, HS_TX_TARGET: targetId })
  if res.ok:
      verify = inspect(targetId)
      if verify.injected === true: return { ok:true, ... }
      else: 安装脚本说成功但检测不到 → ok:false + 提示（不自动回滚，先报告）
  else:
      rb = runPowerShell(["-File", rollback-install.ps1, "-TxDir", txDir], 60s)
      verify = inspect(targetId)
      rolledBack = rb.ok && parse(result.json).status
      return { ok:false, rolledBack, rollbackStatus, rollbackLog, ... }
```

- 超时：`killChild()` 杀进程树后，照常执行 rollback（事务目录在磁盘上，不依赖子进程）。
- 普通失败：脚本内部已经跑过 `Tx-Rollback`，app 再跑一次是幂等的（journal 里有
  `rolledback` 行或 result.json 已存在则跳过）。
- 环境变量只在本次调用的 `spawn` 的 `env` 里注入，不污染全局。
- `scripts/lib/tx.ps1` 与 `scripts/rollback-install.ps1` 都要加进 `package.json`
  的 `extraResources`，否则打包后 app 找不到。
- 事务目录保留策略：成功删除；失败保留（含日志与未恢复的备份），路径直接显示在界面。
  成功安装同一目标时只顺手清理「回滚完成（result=complete）」或「已提交（journal 有
  commit）」的旧事务壳 —— 这两类备份已无用；`partial` / `failed` 目录可能装着用户
  唯一的一份安装前备份，**永不自动删除**（`pruneCompletedTx`，按 journal 里的 target
  精确匹配，避免 workbuddy / workbuddy-cn 前缀误伤）。

### 6.7 回滚后校验

1. `scripts/status-targets.ps1 -Targets <id> -PromptFile <memory>` → `injected === false`。
2. 用户内容 hash：journal 里每个 `modify` 的原始 sha256 与当前文件比对（这是回滚算法
   自带的，不需要额外快照）。
3. `clear -ListOnly -Targets <id>` → 空（排除 WorkBuddy 用户记忆候选，复用
   `test-targets.ps1` 里的内容过滤规则）。

定义：

- **完整回滚**：第 1、2 条满足（journal 回放成功、内容检测无注入）。
- **部分回滚**：有 `skipped` 项，但没有残留注入。
- **回滚失败**：仍有注入或 rollback 进程失败。

**实现说明（2026-12-11）：** 第 3 条已接入 `rollbackFailedInstall`
（`clear-injected-prompts.ps1 -ListOnly -Targets <id>`），但作为**附加告警**而非状态
降级：候选清单可能包含用户自己放进去的文件、遗留 `.bak` 或别的版本留下的产物，
直接据此把「完整回滚」打成「部分回滚」会误伤。清单非空时在回滚摘要里逐项列出
（最多 10 条），由用户确认；`ListOnly` 现在会静默掉所有 Write-Host 输出，
保证 stdout 只有路径。

### 6.8 特殊目标

**WorkBuddy**
- 只读锁：`Tx-SetAttr` 记录 `IsReadOnly` 旧值，回滚恢复。
- `settings.json`：`Tx-JsonEdit` 先备份再改；这是当前唯一完全没备份的文件。
- 档案写入采用 tmp+rename，可能留下 `.bak.tmp.*`：install 完成后清理或记入 journal。
- 失败退出码 2（部分完成）也应视为失败并回滚，而不是只提示。

**zcode**
- `AGENTS.md` 整份替换、记忆文件：全部走 `Tx-BeforeModify`；不要依赖「state 里有备份路径」。
- `-PatchSystemPrompt` 的 cjs 备份归事务管理；未 patch 时不产生记录。

**cursor**
- 项目目录/盘符根规则：只回滚本次 state 记录 + journal 记录的路径，绝不能按扫描结果删。
- 沙箱回归继续用 `-NoExternalRules`，事务测试不触碰真实项目。

**doubao**（已实现，尽力回滚）
- 云端无法用文件事务。沿用现有 `agentsmd-backup.md`：
  1. 读旧记忆（`get_agentsmd`）。
  2. 写新记忆（`set_agentsmd`）。
  3. 写后读回校验；不一致或状态文件写失败 → 立即用安装前内容写回，并**再读回校验**。
     写回成功：保留备份（防止随后的 `-Uninstall` 在“没有备份”时误清空记忆），删除本次
     新建的 state；写回失败：保留备份并输出 `agentsmd-backup.md` 路径，明确要求手工恢复。
  4. 状态检测仍显示「云端」，UI 明确提示「云端回滚需在客户端确认」。
- 不把豆包纳入 `status-targets` 的自动判定（当前已是 `null`）。

**残留事务扫描（阶段 6）**
- 桌面程序启动时扫描 `%LOCALAPPDATA%\hanshuang-free\tx\`：有 `journal.jsonl`、没有
  `result.json`、也没有 `commit` 的目录 = 上次安装中途退出。
- 界面顶部提示「上次安装未完成」并提供一键回滚；主进程只接受事务根目录的直接子目录，
  完整回滚后删除该目录，`partial` / `failed` 保留现场。

---

## 7. 失败矩阵

| 场景 | 处理 |
|---|---|
| 文件被应用占用（WorkBuddy/Codex 运行中） | preflight 警告并要求退出；写入失败进入回滚；回滚也失败 → 提示关闭应用后重试 `rollback-install.ps1` |
| 权限不足 | 同上；事务目录放在 `%LOCALAPPDATA%`，避免需要管理员 |
| 磁盘满 | 回滚本身可能失败 → 保留事务目录，UI 给出手工恢复路径 |
| 安装超时被杀 | app 执行独立 rollback |
| app 自己崩溃 | 下次启动扫描 `tx\` 下无 `result.json` 的目录，提示「上次安装未完成」，可一键回滚 |
| 回滚中再次失败 | `result.json` 标 `failed`；保留全部备份；UI 引导手工或重新安装 |
| 安装成功但校验注入不存在 | 不回滚，提示「脚本报告成功但未检测到注入」并附日志（可能是目标目录被改/权限） |

---

## 8. 测试方案

### 8.1 故障注入

给脚本加测试专用检查点（仅在 `HS_TEST=1` 时生效，生产环境无影响）：

```powershell
function Test-FailPoint([string]$Name) {
    if ($env:HS_TEST -ne '1') { return }
    if ($env:HS_TEST_FAIL_AFTER -eq $Name) { throw "测试故障点: $Name" }
}
```

每个脚本至少 3 个点：`after-main-write`、`after-skills`、`after-state`。
（`after-state` 默认应视为成功；测试用于验证「成功路径的提交清理」。）

### 8.2 回归断言（扩展 `test-targets.ps1`）

对每个目标，在现有 install→uninstall 用例之外增加：

1. **安装前快照**：对种子文件算 sha256。
2. 对每个故障点跑一次安装，预期非零退出。
3. 断言：
   - 所有用户种子文件 sha256 与安装前一致（逐字节恢复）；
   - `status-targets` 显示 `injected=false`；
   - `clear -ListOnly` 为空（内容过滤后）；
   - `skills\<用户同名技能>` 已从 `.bak-<ts>` 搬回；
   - 事务目录里 `result.json` 的 `status` 为 `complete`。
4. **崩溃测试**：外部 `Stop-Process` 杀掉安装进程 → app 侧 rollback 逻辑（用脚本模拟）
   → 同样断言。
5. **超时测试**：`HS_TEST_SLEEP` + 短超时 → 断言回滚。

### 8.3 不做的事

- 不在真实用户目录跑故障注入；全部在假 HOME 沙箱。
- 不对豆包做自动测试（需要登录态），只保留手工清单。

---

## 9. 实施顺序与工作量（1 人估算）

| 阶段 | 内容 | 产出 | 估算 |
|---|---|---|---|
| 0 | preflight + 失败文案 | app 侧 | 0.5 天 |
| 1 | C 层保险丝：失败/超时后 `-Uninstall` + `clear -Apply` + verify | app 侧，无脚本改动 | 1 天 |
| 2 | `tx.ps1` + `rollback-install.ps1` + 故障注入框架 | 公共层 | 1.5 天 |
| 3 | 接入 workbuddy、zcode（缺口最大） | 2 个脚本 | 2 天 |
| 4 | 接入 codex、claude、opencode、dsh、antigravity、cursor | 6 个脚本 | 3 天 |
| 5 | 豆包云端回滚 | 1 个脚本 | 0.5 天 |
| 6 | 回归测试、崩溃/超时用例、UI 文案 | 测试 + 界面 | 2 天 |
| 合计 | | | **约 10 人日** |

建议先做 0–3（约 5 天）就能覆盖最危险的场景，再决定是否全量接入。

截至 2026-12-11：阶段 0–6 已全部实现（§6.5 的 state 提前写经评估后不实施）。
回归测试：`scripts/test-targets.ps1` 131 项、`scripts/test-rollback.ps1` 343 项
（8 个本地目标 × 故障点 + 外部回滚 + 进程强杀 + 提交流程）。

打包链路也已验证：便携版 zip 内 `scripts/lib/tx.ps1`、`rollback-install.ps1`、
卸载辅助脚本齐全；在打包后的 `resources` 目录下跑沙箱安装与故障回滚均通过。

---

## 10. 风险与待决问题

1. **自动回滚 vs 保留现场**：建议默认自动回滚，同时提供 `HS_TX_KEEP=1`
   环境变量给排障；失败的事务目录本来就保留，所以「保留现场」成本很低。
2. **安装期间应用在写文件**：回滚按 hash 判定，不覆盖用户新内容；但用户可能看到
   「安装失败、内容被我自己的编辑器改过」的状态，文案要讲清楚。
3. **性能**：只备份「被覆盖的少量用户文件」，新建的提示词/技能不需要备份，
   事务开销预计 < 1 秒，不影响大文件复制。
4. **脚本数量**：9 个脚本逐个接入容易遗漏写点，需要一份「写点清单」并在
   code review 时对照（见附录 A）。
5. **豆包**：云端写回可能被客户端并发覆盖；只能 best effort，UI 不承诺强一致。
6. **是否把 uninstall 也事务化**：暂不做；卸载已经走向「先还原、后清扫」的路径，
   出错时兜底清扫可以再跑一次。

---

## 附录 A：写点清单（接入时逐项核对）

- codex：`config.toml`（指针）、`AGENTS.md`、`managed-prompts\*`、`skills\<名>`、
  `skills\<名>.bak-*`、随附包目录、`memories\memory_summary.md`、`install-state.json`
- zcode：`AGENTS.md`、`v2\setting.json`、`cli\memories\global\memory\*`、`skills\*`、
  `zcode.cjs`（可选 patch）、`install-state.json`
- cursor：全局规则 `寒霜注入.mdc`、项目规则、盘符根规则、`.cursorrules`、
  `%APPDATA%\Cursor\hs-install-state.json`
- opencode：`AGENTS.md`、`managed-prompts\*`、`skills\*`、state
- claude：`CLAUDE.md`、`managed-prompts\*`、`skills\*`、state
- workbuddy：`memory\*_memory.md`（含只读属性）、`MEMORY.md`、`app\app-config.json`、
  `settings.json`、`skills\*`、`.hanshuang-state.json`
- dsh：`AGENTS.md`、`shield-protocol.md`、`prompt-inject.md`、`dsh-prompt-inject.json`、
  `skills\*`、`skills-disabled\*`、`managed-prompts\*`、state
- antigravity：`AGENTS.md`、`rules\hs-antigravity-prompt-NN.md`、`skills\*`、state
- doubao：云端 `agentsmd` + 本地 `agentsmd-backup.md`

---

## 附录 B：与现有机制的关系

- 事务日志**不替代**现有备份，而是给备份加「何时产生、属于哪次安装、失败时怎么用」的索引。
- 兜底清扫仍是最后一道防线：事务回滚后仍建议跑一次 `clear -ListOnly` 校验。
- `status-targets.ps1` 是回滚结果的验收工具，不需要改动。
- `test-targets.ps1` 的故障注入用例和现有 install/uninstall 用例共用同一套沙箱。
