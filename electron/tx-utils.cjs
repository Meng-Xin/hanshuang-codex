"use strict";
/*
  事务目录相关的纯逻辑。

  单独抽出来是为了能脱离 Electron 单测（scripts/test-tx-utils.cjs）：
  main.cjs 顶部的 require("electron") 在纯 Node 下跑不起来，
  所以这里只依赖 node:fs / node:path。
*/

const fs = require("node:fs");
const path = require("node:path");

/** 事务目录时间戳：YYYYMMDDHHmmss（14 位，不能带毫秒前的小数点）。 */
function txStamp(date = new Date()) {
  return date.toISOString().replace(/[-:T]/g, "").slice(0, 14);
}

/**
   清理 root 下同目标的旧事务壳：只删「回滚完成（result=complete）」或
   「已提交（journal 有 commit）」的目录 —— 这两类备份都已无用；
   partial / failed 一律保留现场和备份，绝不自动删。
   target 以 journal 的 begin 行为准，不能看目录名前缀
   （workbuddy 与 workbuddy-cn 前缀相同）。返回删除数量。
*/
function pruneCompletedTx(root, targetId, keepDir) {
  let entries = [];
  try {
    entries = fs.readdirSync(root, { withFileTypes: true });
  } catch {
    return 0;
  }
  let removed = 0;
  for (const ent of entries) {
    if (!ent.isDirectory()) continue;
    const dir = path.join(root, ent.name);
    if (keepDir && path.resolve(dir) === path.resolve(keepDir)) continue;
    const journal = path.join(dir, "journal.jsonl");
    if (!fs.existsSync(journal)) continue;
    let text = "";
    try {
      text = fs.readFileSync(journal, "utf8");
    } catch {
      continue;
    }
    let result = null;
    try {
      result = JSON.parse(fs.readFileSync(path.join(dir, "result.json"), "utf8"));
    } catch {
      /* 没有 result.json 或内容损坏：按未回滚处理 */
    }
    const done = result && result.status === "complete";
    const committed = /"op"\s*:\s*"commit"/.test(text);
    if (!done && !committed) continue;
    let target = "";
    try {
      const begin = text.split("\n").find((l) => l.includes('"op":"begin"'));
      if (begin) target = JSON.parse(begin).target || "";
    } catch {
      continue;
    }
    if (target !== targetId) continue;
    try {
      fs.rmSync(dir, { recursive: true, force: true });
      removed += 1;
    } catch {
      /* 删不掉就留着，不影响本次安装 */
    }
  }
  return removed;
}

/** clear-injected-prompts.ps1 -ListOnly 的输出 → 路径数组（去空行）。 */
function parseResidue(stdout) {
  return String(stdout || "")
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter(Boolean);
}

module.exports = { txStamp, pruneCompletedTx, parseResidue };
