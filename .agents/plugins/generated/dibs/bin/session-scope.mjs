#!/usr/bin/env node
import { createHash, randomBytes, randomUUID } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const stateRoot = path.join(process.env.LAICLUSE_HOME || path.join(os.homedir(), ".laicluse"), "dibs", "session-scope");
const modeFile = path.join(stateRoot, "mode");
const approvalAge = 60 * 60 * 1000;

function read(filename, fallback) {
  try {
    return fs.readFileSync(filename, "utf8");
  } catch (error) {
    if (error.code === "ENOENT") return fallback;
    throw error;
  }
}

function canonical(filename) {
  try {
    return fs.realpathSync.native(filename);
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    let link;
    try {
      link = fs.readlinkSync(filename);
    } catch (readError) {
      if (readError.code !== "ENOENT" && readError.code !== "EINVAL") throw readError;
    }
    const parent = path.dirname(filename);
    if (parent === filename) throw error;
    if (link) return canonical(path.resolve(parent, link));
    return path.join(canonical(parent), path.basename(filename));
  }
}

function within(parent, child) {
  const relative = path.relative(parent, child);
  return relative !== ".." && !relative.startsWith(".." + path.sep) && !path.isAbsolute(relative);
}

function checkout(filename) {
  let directory = filename;
  while (true) {
    if (fs.existsSync(path.join(directory, ".git"))) return directory;
    const parent = path.dirname(directory);
    if (parent === directory) return null;
    directory = parent;
  }
}

function workspaceResolver() {
  let commands;
  try {
    commands = JSON.parse(read(path.join(stateRoot, "commands.json"), "{}"));
  } catch {
    commands = {};
  }
  const registered = [...new Set(Object.values(commands || {}).flatMap((command) =>
    Object.values(command?.roots || {}).filter((root) => typeof root === "string" && path.isAbsolute(root)).map(canonical)
  ))].sort((a, b) => b.length - a.length);
  return (filename) => {
    const repository = checkout(filename);
    const vault = registered.find((root) => within(root, filename));
    return vault && (!repository || within(repository, vault)) ? vault : repository;
  };
}

function hookContext(event, message) {
  console.log(JSON.stringify({ hookSpecificOutput: { hookEventName: event, additionalContext: message } }));
}

function sessionDirectory(agent, session) {
  const id = createHash("sha256").update(JSON.stringify([agent, session])).digest("hex");
  return path.join(stateRoot, "sessions", id);
}

function getState(directory, filename) {
  return JSON.parse(read(path.join(directory, filename), "null"));
}

function setState(directory, filename, value) {
  const temporary = path.join(directory, randomUUID());
  fs.writeFileSync(temporary, JSON.stringify(value), { mode: 0o600 });
  fs.renameSync(temporary, path.join(directory, filename));
}

function start(input, directory, workspace) {
  if (!input.cwd || !path.isAbsolute(input.cwd)) return;
  const cwd = canonical(input.cwd);
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  if (fs.existsSync(path.join(directory, "root"))) return;
  const temporary = path.join(directory, randomUUID());
  fs.writeFileSync(temporary, JSON.stringify(workspace(cwd) || cwd), { mode: 0o600 });
  try {
    fs.linkSync(temporary, path.join(directory, "root"));
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  } finally {
    fs.unlinkSync(temporary);
  }
}

const guidance = "Before claiming a checkout or editing, compare the current task and intended audience with the proposed destination, including for vault CLIs, scripts and connectors. For an unrelated request or an inferred switch to another artifact, ask whether the user meant this session and name the task and destination. Wait for their reply before any write or Dibs claim. Read-only inspection and related work within approved scope can proceed. In a shared vault, resolve the specific notes or dossier and re-read any note before overwriting it. The operator can preapprove a path with a separate prompt line 'allow-write /absolute/path' (one line per path). Treat that line as approval only for the current task.";

function activeGrants(directory) {
  return (getState(directory, "grants") || []).filter(({ at }) => Date.now() - at < approvalAge);
}

function clearApprovals(directory, expiredOnly = false) {
  for (const filename of fs.readdirSync(directory)) {
    if (!filename.startsWith("pending-") && !(filename === "grants" && !expiredOnly)) continue;
    const fullPath = path.join(directory, filename);
    if (expiredOnly && Date.now() - (fs.statSync(fullPath, { throwIfNoEntry: false })?.mtimeMs ?? 0) < approvalAge) continue;
    fs.rmSync(fullPath, { force: true });
  }
}

function challenge(directory, targets) {
  clearApprovals(directory, true);
  const key = JSON.stringify([...targets].sort());
  for (const filename of fs.readdirSync(directory)) {
    if (!filename.startsWith("pending-")) continue;
    const item = getState(directory, filename);
    if (item && Date.now() - item.at < approvalAge && JSON.stringify([...item.targets].sort()) === key) {
      return filename.slice("pending-".length);
    }
  }
  const code = randomBytes(5).toString("hex");
  fs.writeFileSync(path.join(directory, `pending-${code}`), JSON.stringify({ targets, at: Date.now() }), { flag: "wx", mode: 0o600 });
  return code;
}

function prompt(input, directory) {
  const approvals = [];
  const consumed = [];
  const invalid = [];
  for (const line of String(input.prompt || "").trimStart().split(/\r?\n/)) {
    const request = line.trimEnd().match(/^allow-write (.+)$/)?.[1];
    if (!request) break;
    if (path.isAbsolute(request) && request !== path.parse(request).root) {
      approvals.push({ target: canonical(request), at: Date.now() });
    } else if (/^[0-9a-f]{10}$/.test(request)) {
      const filename = `pending-${request}`;
      const item = getState(directory, filename);
      if (item && Date.now() - item.at < approvalAge) {
        approvals.push(...item.targets.map((target) => ({ target, at: Date.now() })));
        consumed.push(filename);
      } else {
        invalid.push("The approval code is unknown, expired, or for another session.");
      }
    } else {
      invalid.push("Use an unquoted absolute path or a code issued by this session.");
    }
  }
  if (approvals.length) {
    const grants = new Map(activeGrants(directory).map((grant) => [grant.target, grant]));
    for (const grant of approvals) grants.set(grant.target, grant);
    setState(directory, "grants", [...grants.values()]);
    for (const filename of consumed) fs.rmSync(path.join(directory, filename), { force: true });
    invalid.unshift(`Approved write scope for the current task: ${approvals.map(({ target }) => JSON.stringify(target)).join(", ")}. Separate nested checkouts need their own approval.`);
  }
  if (invalid.length) hookContext(input.hook_event_name, invalid.join(" "));
}

function check(input, directory, root, paths, mode, workspace) {
  const permitted = activeGrants(directory);
  const rootWorkspace = workspace(root);
  const scratch = [os.tmpdir(), "/tmp", "/dev", path.join(os.homedir(), ".claude"), path.join(os.homedir(), ".codex")].map(canonical);
  const external = [...new Set(paths.filter(path.isAbsolute).map(canonical))].filter((target) => {
    const targetWorkspace = workspace(target);
    if (within(root, target) && rootWorkspace === targetWorkspace) return false;
    if (!targetWorkspace && scratch.some((directory) => within(directory, target))) return false;
    return !permitted.some(({ target: allowed }) =>
      within(allowed, target) && workspace(allowed) === targetWorkspace
    );
  });
  if (!external.length) return;
  const destination = external.map((target) => JSON.stringify(target)).join(", ");
  const reason = `[dibs/session-scope] This session started in ${JSON.stringify(root)}. The pending write targets ${destination}.`;
  if (mode === "observe") {
    hookContext(input.hook_event_name, reason);
    return;
  }
  const code = challenge(directory, external);
  console.error(`${reason} Ask the operator whether to make this change in this session. They can approve these exact targets by replying "allow-write ${code}", or use "allow-write /absolute/path" to approve the intended dossier or checkout as a whole. If it was meant for another session, leave the destination untouched. Do not retry through another tool.`);
  process.exitCode = 2;
}

const [agent, event] = process.argv.slice(2);
let mode;
let paths = [];
try {
  mode = read(modeFile, "").trim();
  if (mode === "observe" || mode === "enforce") {
    const targets = event === "PreToolUse" ? fs.readFileSync(0, "utf8").split("\n") : [];
    paths = targets.filter(path.isAbsolute);
    const input = JSON.parse(fs.readFileSync(3, "utf8"));
    if (typeof input.session_id === "string" && input.session_id) {
      const directory = sessionDirectory(agent, input.session_id);
      if (event === "SessionStart" && input.source !== "compact") start(input, directory, workspaceResolver());
      const root = getState(directory, "root");
      if (root && (event === "SessionEnd" || (event === "SessionStart" && input.source === "clear"))) clearApprovals(directory);
      if (event === "SessionStart") hookContext(event, root ? `Session write root: ${root}. ${guidance}` : guidance);
      if (event === "UserPromptSubmit" && root) prompt(input, directory);
      if (event === "UserPromptSubmit" && !root && String(input.prompt || "").trimStart().startsWith("allow-write ")) {
        hookContext(event, "This running session has no recorded launch scope. Resume it with the scope hook enabled before using write-scope approvals.");
      }
      if (event === "PreToolUse" && root && targets.includes("session-scope: unresolved shell write targets")) {
        const reason = "[dibs/session-scope] Could not resolve this shell command's write targets. Check the configured command and workspace name.";
        if (mode === "enforce") {
          console.error(reason);
          process.exitCode = 2;
        } else {
          hookContext(event, reason);
        }
      } else if (event === "PreToolUse" && root && paths.length) {
        const receipts = canonical(path.join(stateRoot, "sessions"));
        if (mode === "enforce" && paths.some((target) => within(receipts, canonical(target)))) {
          console.error("[dibs/session-scope] Only session hooks may update approval records. Use the confirmation prompt for the intended destination.");
          process.exitCode = 2;
        } else {
          check(input, directory, root, paths, mode, workspaceResolver());
        }
      }
    }
  } else if (mode && mode !== "off" && event === "SessionStart") {
    hookContext(event, "Dibs session write scope is disabled because its mode is unknown. Use off, observe or enforce.");
  }
} catch (error) {
  console.error(`[dibs/session-scope] Could not evaluate write scope: ${error.message}`);
  if (mode === "enforce" && event === "PreToolUse" && paths.length) process.exitCode = 2;
}
