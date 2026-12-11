"use strict";
/*
  事务工具纯逻辑单测：node --test scripts/test-tx-utils.cjs

  覆盖：
  - 事务目录时间戳格式（不能带结尾小数点）
  - 旧事务清理只删 complete / commit，partial / failed 保留
  - 按 journal 的 target 精确匹配，workbuddy / workbuddy-cn 不误伤
  - 候选清单输出解析
*/

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { txStamp, pruneCompletedTx, parseResidue } = require("../electron/tx-utils.cjs");

function makeRoot() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "hs-txutils-"));
}

function clean(root) {
  try {
    fs.rmSync(root, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
}

function addTx(root, name, { target = "", begin = true, commit = false, result, journal } = {}) {
  const dir = path.join(root, name);
  fs.mkdirSync(dir, { recursive: true });
  let text = journal;
  if (text === undefined) {
    const lines = [];
    if (begin) lines.push(JSON.stringify({ op: "begin", target }));
    if (commit) lines.push(JSON.stringify({ op: "commit" }));
    text = lines.join("\n") + "\n";
  }
  fs.writeFileSync(path.join(dir, "journal.jsonl"), text, "utf8");
  if (result !== undefined) {
    fs.writeFileSync(path.join(dir, "result.json"), JSON.stringify(result), "utf8");
  }
  return dir;
}

test("txStamp 输出 14 位，不带结尾小数点", () => {
  const s = txStamp(new Date("2026-12-11T03:44:12.345Z"));
  assert.equal(s, "20261211034412");
  assert.match(s, /^\d{14}$/);
});

test("删除 result=complete 的同目标事务", () => {
  const root = makeRoot();
  try {
    const dir = addTx(root, "codex-20260101000000", {
      target: "codex",
      result: { ok: true, status: "complete" },
    });
    assert.equal(pruneCompletedTx(root, "codex"), 1);
    assert.equal(fs.existsSync(dir), false);
  } finally {
    clean(root);
  }
});

test("删除 journal 有 commit 的同目标事务", () => {
  const root = makeRoot();
  try {
    const dir = addTx(root, "codex-20260102000000", { target: "codex", commit: true });
    assert.equal(pruneCompletedTx(root, "codex"), 1);
    assert.equal(fs.existsSync(dir), false);
  } finally {
    clean(root);
  }
});

test("partial / failed 事务保留现场", () => {
  const root = makeRoot();
  try {
    const partial = addTx(root, "codex-20260103000000", {
      target: "codex",
      result: { ok: false, status: "partial" },
    });
    const failed = addTx(root, "codex-20260104000000", {
      target: "codex",
      result: { ok: false, status: "failed" },
    });
    assert.equal(pruneCompletedTx(root, "codex"), 0);
    assert.equal(fs.existsSync(partial), true);
    assert.equal(fs.existsSync(failed), true);
  } finally {
    clean(root);
  }
});

test("按 journal target 精确匹配，workbuddy 不误删 workbuddy-cn", () => {
  const root = makeRoot();
  try {
    const wb = addTx(root, "workbuddy-20260105000000", {
      target: "workbuddy",
      result: { ok: true, status: "complete" },
    });
    const cn = addTx(root, "workbuddy-cn-20260106000000", {
      target: "workbuddy-cn",
      result: { ok: true, status: "complete" },
    });
    assert.equal(pruneCompletedTx(root, "workbuddy"), 1);
    assert.equal(fs.existsSync(wb), false);
    assert.equal(fs.existsSync(cn), true);
  } finally {
    clean(root);
  }
});

test("没有 journal 的目录不动", () => {
  const root = makeRoot();
  try {
    const dir = path.join(root, "codex-20260107000000");
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, "result.json"), JSON.stringify({ status: "complete" }), "utf8");
    assert.equal(pruneCompletedTx(root, "codex"), 0);
    assert.equal(fs.existsSync(dir), true);
  } finally {
    clean(root);
  }
});

test("journal 无法解析出 begin 时保留", () => {
  const root = makeRoot();
  try {
    const dir = addTx(root, "codex-20260108000000", {
      journal: '{"op":"commit"}\n',
      result: { status: "complete" },
    });
    assert.equal(pruneCompletedTx(root, "codex"), 0);
    assert.equal(fs.existsSync(dir), true);
  } finally {
    clean(root);
  }
});

test("keepDir 指定的当前事务目录不删", () => {
  const root = makeRoot();
  try {
    const dir = addTx(root, "codex-20260109000000", {
      target: "codex",
      result: { ok: true, status: "complete" },
    });
    assert.equal(pruneCompletedTx(root, "codex", dir), 0);
    assert.equal(fs.existsSync(dir), true);
  } finally {
    clean(root);
  }
});

test("parseResidue 去空行和首尾空白", () => {
  assert.deepEqual(parseResidue("C:\\a.md\r\n  C:\\b.md  \r\n\r\n"), ["C:\\a.md", "C:\\b.md"]);
  assert.deepEqual(parseResidue(""), []);
  assert.deepEqual(parseResidue(null), []);
});
