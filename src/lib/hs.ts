/** preload 暴露的 IPC 接口的类型包装。 */

export type InstalledMap = Record<string, string | boolean>;

/** 安装失败后的自动回滚结果（main 进程按事务日志回放后汇总）。 */
export type RollbackInfo = {
  /** complete = 完整回滚；partial = 有被改动的内容被保留；failed/none = 没救回来 */
  status: "complete" | "partial" | "failed" | "none";
  /** 事务目录（失败时保留，里面有未恢复文件的备份） */
  dir: string | null;
  restored: number;
  skipped: number;
  /** 是否叠加跑了卸载 / 兜底清扫 */
  fused: boolean;
  /** 回滚后复检的磁盘注入状态 */
  verified: TargetInspection | null;
};

export type InstallResult = {
  ok: boolean;
  code: number;
  out: string;
  timedOut: boolean;
  installed: InstalledMap;
  error?: string;
  rollback?: RollbackInfo;
  /** 安装成功后的磁盘复检结果（injected=false 时 main 会把 ok 改成 false） */
  verified?: TargetInspection | null;
  preflight?: { errors: string[]; warnings: string[]; txEnabled: boolean };
};

/** 上次安装未完成的事务目录（桌面程序在安装中途退出后残留）。 */
export type StaleTx = {
  /** 事务目录绝对路径 */
  dir: string;
  /** 目录名（含目标与时间戳） */
  tx: string;
  /** 安装目标 id；日志里没写时为空串 */
  target: string;
  /** journal 最后写入时间（ISO）；拿不到时为 null */
  at: string | null;
};

/** 重启 Codex：out 是 PowerShell 的原样输出，失败时 error 里带可读原因。 */
export type RestartResult = { ok: boolean; code?: number; out?: string; error?: string };

export type Skill = { name: string; desc: string; enabled: boolean };

/** memory/ 下正在使用的提示词文件；null = 用户还没填内容。 */
export type MemoryPrompt = { path: string; name: string; chars: number } | null;

/** 随包 Seep 逆向工作台状态。 */
export type SeepState = {
  /** 随包工具链是否完整（resources/seep-kit/setup/install.ps1 存在）。 */
  kit: boolean;
  /** 是否已部署到 ~/.pi/agent（mcp.json 里有 seep 条目）。 */
  installed: boolean;
  /** 随包工作台版本号。 */
  version: string;
};

export type AppState = {
  installed: InstalledMap;
  version: string;
};

/** 单个目标的磁盘检测结果。injected = null 表示无法本地判断（豆包云端记忆）。 */
export type TargetInspection = {
  injected: boolean | null;
  /** 技能目录里是否有可发现的技能（RestoreMemory 会保留技能，单独报告）。 */
  skills: boolean | null;
  /** 判定为注入的文件路径，排查用。 */
  paths: string[];
  note?: string;
};

export type InspectResult = {
  ok: boolean;
  checkedAt?: string;
  /** 本次检测使用的提示词文件名；null = memory/ 里没找到。 */
  prompt?: string | null;
  targets: Record<string, TargetInspection>;
  error?: string;
};

export type LogPayload = { label: string; text: string };
export type StatusPayload = { label: string; state: "running" | "idle" };
export type NotifyPayload = { level: "info" | "warn"; text: string };

export type HsApi = {
  state(): Promise<AppState>;
  /** 磁盘检测：每个目标当前是否真的有注入（不依赖安装记录）。 */
  inspect(): Promise<InspectResult>;
  memory(): Promise<MemoryPrompt>;
  install(targetId: string): Promise<InstallResult>;
  uninstall(targetId: string): Promise<InstallResult>;
  /** 扫描上次安装没走完的事务目录（程序崩溃/被杀后残留）。 */
  staleTx(): Promise<StaleTx[]>;
  /** 一键回滚某个残留事务；complete 时主进程会删掉该目录。 */
  rollbackTx(dir: string): Promise<{ ok: boolean; status?: string; error?: string }>;
  /** 装回原始记忆（仅 WorkBuddy）：还原安装前的记忆档案，保留技能库。 */
  restoreMemory(targetId: string): Promise<InstallResult>;
  restartCodex(): Promise<RestartResult>;
  seepState(): Promise<SeepState>;
  seepInstall(): Promise<InstallResult>;
  seepUninstall(): Promise<InstallResult>;
  seepVerify(): Promise<InstallResult>;
  listSkills(): Promise<Skill[]>;
  saveSkills(disabled: string[]): Promise<{ ok: boolean; error?: string }>;
  openQQ(url: string): Promise<{ ok: boolean }>;
  quit(): Promise<{ ok: boolean }>;
  win(action: "minimize" | "maximize" | "close"): Promise<{ ok: boolean }>;
  onLog(cb: (p: LogPayload) => void): () => void;
  onStatus(cb: (p: StatusPayload) => void): () => void;
  onNotify(cb: (p: NotifyPayload) => void): () => void;
};

declare global {
  interface Window {
    hs: HsApi;
  }
}

export const hs: HsApi = window.hs;
