#!/usr/bin/env node
// allow-comment: load-bearing contract. A Dibs-excluded repository has no lock, so several agents edit one checkout at once and a commit can sweep up another agent's uncommitted work. "prepare" (PreToolUse) stores a file's state before an agent writes it; "confirm" (PostToolUse) records the file as that session's own only when the write changed it, and as mixed when the file already held a change that was not this session's. "precommit", called by git-discipline's pre-commit with a short timeout, refuses a commit in an excluded repository whose index holds a change this session cannot show as its own, matched on blob and mode. It never touches the index and fails open on every fault: no identity, no exclusion, unreadable state, a merge or rebase in progress. "gate" (PreToolUse) only refuses the obvious sweeps early (git add -A, git commit -a); the pre-commit check is what decides.
import { createHash, randomUUID } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, readlinkSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { basename, dirname, isAbsolute, join, relative, resolve } from 'node:path';
import { agentHomeDir, isExcluded, listExcludes } from './dibs-lib.mjs';

const OWN = 'own';
const MIXED = 'mixed';
const ABSENT = 'absent';

function hash(value) {
  return createHash('sha256').update(value).digest('hex').slice(0, 32);
}

function recordDir(kind, session, root) {
  return join(agentHomeDir(), 'dibs', 'excluded-commits', kind, hash(session), hash(root));
}

function readJson(file) {
  try { return JSON.parse(readFileSync(file, 'utf8')); } catch { return null; }
}

function writeAtomic(file, value) {
  mkdirSync(dirname(file), { recursive: true });
  const temp = `${file}.${process.pid}.${randomUUID()}.tmp`;
  writeFileSync(temp, `${JSON.stringify(value)}\n`);
  renameSync(temp, file);
}

function git(root, args) {
  try {
    return execFileSync('git', ['-C', root, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], maxBuffer: 512 * 1024 * 1024 });
  } catch {
    return null;
  }
}

function existingDir(path) {
  let dir = path;
  while (dir && !existsSync(dir) && dir !== '/') dir = dirname(dir);
  if (!existsSync(dir)) return null;
  return statSync(dir).isDirectory() ? dir : dirname(dir);
}

function excludedRoot(path) {
  const dir = existingDir(path);
  if (!dir) return null;
  const top = git(dir, ['rev-parse', '--show-toplevel']);
  if (!top) return null;
  const root = realpathSync(top.trim());
  return isExcluded(root) ? root : null;
}

function isLink(path) {
  try { return lstatSync(path).isSymbolicLink(); } catch { return false; }
}

function relativeTo(root, path) {
  const dir = isLink(path) ? dirname(path) : existingDir(path);
  const real = dir ? join(realpathSync(dir), relative(dir, path)) : path;
  return relative(root, real);
}

function headEntry(root, path) {
  const out = git(root, ['ls-tree', '-z', 'HEAD', '--', path]);
  if (!out) return { mode: null, blob: ABSENT };
  const entry = out.split('\0')[0];
  if (!entry) return { mode: null, blob: ABSENT };
  const [meta] = entry.split('\t');
  const [mode, , blob] = meta.split(' ');
  return { mode, blob };
}

function worktreeEntry(root, path) {
  const full = join(root, path);
  let stats;
  try { stats = lstatSync(full); } catch { return { mode: null, blob: ABSENT }; }
  if (stats.isDirectory()) return null;
  if (stats.isSymbolicLink()) {
    try {
      const out = execFileSync('git', ['-C', root, 'hash-object', '--stdin'], { input: readlinkSync(full, { encoding: 'buffer' }), encoding: 'utf8', stdio: ['pipe', 'pipe', 'ignore'] });
      return { mode: '120000', blob: out.trim() };
    } catch {
      return null;
    }
  }
  const out = git(root, ['hash-object', `--path=${path}`, '--', path]);
  if (!out) return null;
  const recorded = ignoreExecutableBit ? indexMode(root, path) : null;
  const mode = recorded === '100644' || recorded === '100755' ? recorded : (ignoreExecutableBit ? '100644' : (stats.mode & 0o100 ? '100755' : '100644'));
  return { mode, blob: out.trim() };
}

function headCommit(root) {
  const out = git(root, ['rev-parse', '--verify', '--quiet', 'HEAD']);
  return out ? out.trim() : null;
}

let ignoreExecutableBit = false;

function sameEntry(a, b) {
  return Boolean(a && b && a.blob === b.blob && (a.blob === ABSENT || a.mode === b.mode));
}

function indexMode(root, path) {
  const out = git(root, ['ls-files', '-s', '-z', '--', path]);
  const mode = out ? out.split(' ')[0] : '';
  return /^1[0-9]{5}$/.test(mode) ? mode : '100644';
}

function useRepositoryFileMode(root) {
  const out = git(root, ['config', '--bool', '--get', 'core.fileMode']);
  ignoreExecutableBit = out !== null && out.trim() === 'false';
}

function touchedSince(root, commit, cache) {
  const key = commit || '';
  if (!cache.has(key)) {
    let out;
    if (commit) out = git(root, ['log', '--format=', '--name-only', '-z', `${commit}..HEAD`]);
    else out = headCommit(root) ? git(root, ['log', '--format=', '--name-only', '-z', 'HEAD']) : '';
    cache.set(key, out === null ? null : new Set(out.split('\0').map((p) => p.replace(/^\n+/, '')).filter(Boolean)));
  }
  return cache.get(key);
}

function byRoot(absPaths) {
  const grouped = new Map();
  for (const abs of absPaths) {
    if (!isAbsolute(abs)) continue;
    const root = excludedRoot(isLink(abs) ? dirname(abs) : abs);
    if (!root) continue;
    const path = relativeTo(root, abs);
    if (!path || path === '..' || path.startsWith('../') || isAbsolute(path)) continue;
    if (!grouped.has(root)) grouped.set(root, new Set());
    grouped.get(root).add(path);
  }
  return grouped;
}

const UNPAIRED_WINDOW_MS = 2 * 60 * 1000;
const PENDING_TTL_MS = 60 * 60 * 1000;

function overlappingWriter(session, root, path, since) {
  const currentHead = headEntry(root, path);
  const history = new Map();
  const stillCurrent = (entry) => {
    if (!sameEntry(entry.head, currentHead)) return false;
    const touched = touchedSince(root, entry.commit, history);
    return Boolean(touched && !touched.has(path));
  };
  const base = join(agentHomeDir(), 'dibs', 'excluded-commits');
  const mine = hash(session);
  for (const kind of ['pending', 'own']) {
    let sessions = [];
    try { sessions = readdirSync(join(base, kind)); } catch { continue; }
    for (const other of sessions) {
      if (other === mine) continue;
      const dir = join(base, kind, other, hash(root));
      let files = [];
      try { files = readdirSync(dir); } catch { continue; }
      for (const name of files) {
        const entry = readJson(join(dir, name));
        if (!entry || entry.path !== path) continue;
        if (kind === 'pending' && Date.now() - (entry.at || 0) <= PENDING_TTL_MS) return true;
        if (kind === 'own' && ((entry.at || 0) >= since || stillCurrent(entry))) return true;
      }
    }
  }
  return false;
}

function emptyBlob(root) {
  try {
    return execFileSync('git', ['-C', root, 'hash-object', '--stdin'], { input: '', encoding: 'utf8', stdio: ['pipe', 'pipe', 'ignore'] }).trim();
  } catch {
    return null;
  }
}

function contentOfAnotherSession(session, root, blob) {
  if (!blob || blob === ABSENT || blob === emptyBlob(root)) return false;
  const base = join(agentHomeDir(), 'dibs', 'excluded-commits', 'own');
  const mine = hash(session);
  let sessions = [];
  try { sessions = readdirSync(base); } catch { return false; }
  for (const other of sessions) {
    if (other === mine) continue;
    const dir = join(base, other, hash(root));
    let files = [];
    try { files = readdirSync(dir); } catch { continue; }
    for (const name of files) {
      const entry = readJson(join(dir, name));
      if (!entry || !entry.blob || entry.blob.blob !== blob) continue;
      if (!sameEntry(headEntry(root, entry.path), entry.blob)) return true;
    }
  }
  return false;
}

function integrationBaseAt(root, path, base) {
  const unmerged = git(root, ['ls-files', '-u', '-z', '--', path]);
  if (unmerged) return true;
  const expected = integrationExpectations(root, new Set([path]));
  const list = expected ? expected.get(path) : null;
  return Boolean(list && list.some((candidate) => sameEntry(candidate, base)));
}

export function prepare(session, toolId, absPaths) {
  if (!session) return;
  for (const [root, paths] of byRoot(absPaths)) {
    useRepositoryFileMode(root);
    for (const path of paths) {
      const base = worktreeEntry(root, path);
      if (!base) continue;
      writeAtomic(join(recordDir('pending', session, root), `${hash(`${toolId}\0${path}`)}.json`), { root, path, toolId, at: Date.now(), base, head: headEntry(root, path), integrationBase: integrationBaseAt(root, path, base) });
    }
  }
}

export function confirm(session, toolId, absPaths = []) {
  if (!session) return;
  const named = new Map();
  for (const [root, paths] of byRoot(absPaths)) named.set(root, paths);
  const pendingRoot = join(agentHomeDir(), 'dibs', 'excluded-commits', 'pending', hash(session));
  let roots = [];
  try { roots = readdirSync(pendingRoot); } catch { return; }
  const batch = [];
  for (const rootKey of roots) {
    let files = [];
    try { files = readdirSync(join(pendingRoot, rootKey)); } catch { continue; }
    for (const name of files) {
      if (!name.endsWith('.json')) continue;
      const file = join(pendingRoot, rootKey, name);
      const pending = readJson(file);
      if (!pending || !pending.root || !pending.path || Date.now() - (pending.at || 0) > PENDING_TTL_MS) { rmSync(file, { force: true }); continue; }
      const paired = toolId
        ? pending.toolId === toolId
        : !pending.toolId && Date.now() - pending.at < UNPAIRED_WINDOW_MS && named.has(pending.root) && named.get(pending.root).has(pending.path);
      if (paired) batch.push({ file, pending });
    }
  }
  const removedForeignSource = batch.some(({ pending }) => {
    if (pending.base.blob === ABSENT) return false;
    const now = worktreeEntry(pending.root, pending.path);
    if (!now || now.blob !== ABSENT) return false;
    const prior = readJson(join(recordDir('own', session, pending.root), `${hash(pending.path)}.json`));
    const priorTouched = prior ? touchedSince(pending.root, prior.commit, new Map()) : null;
    const wholeOwn = prior && prior.state === OWN && prior.clean && sameEntry(prior.blob, pending.base) && sameEntry(prior.head, pending.head) && priorTouched && !priorTouched.has(pending.path);
    const cleanAtHead = sameEntry(pending.base, pending.head);
    return !(wholeOwn || cleanAtHead) || overlappingWriter(session, pending.root, pending.path, Number.POSITIVE_INFINITY);
  });
  for (const { file, pending } of batch) {
    useRepositoryFileMode(pending.root);
    const measured = worktreeEntry(pending.root, pending.path);
    const regular = (mode) => mode === '100644' || mode === '100755';
    let now = measured;
    if (measured && ignoreExecutableBit && regular(measured.mode)) {
      now = { ...measured, mode: pending.base.blob !== ABSENT && regular(pending.base.mode) ? pending.base.mode : '100644' };
    }
    if (!now || sameEntry(now, pending.base)) { rmSync(file, { force: true }); continue; }
    const ownFile = join(recordDir('own', session, pending.root), `${hash(pending.path)}.json`);
    const prior = readJson(ownFile);
    const head = pending.head;
    const baseWasClean = sameEntry(pending.base, head) || (pending.base.blob === ABSENT && head.blob === ABSENT);
    const priorTouched = prior ? touchedSince(pending.root, prior.commit, new Map()) : null;
    const continuesOwn = prior && prior.state === OWN && sameEntry(prior.blob, pending.base) && sameEntry(prior.head, head) && priorTouched && !priorTouched.has(pending.path);
    const record = { root: pending.root, path: pending.path, state: baseWasClean || continuesOwn ? OWN : MIXED, blob: now, head, commit: headCommit(pending.root), at: Date.now(), integrationBase: Boolean(pending.integrationBase) || Boolean(continuesOwn && prior.integrationBase), clean: false };
    writeAtomic(ownFile, { ...record, state: MIXED });
    const movedIn = contentOfAnotherSession(session, pending.root, now.blob);
    const createdFromForeign = removedForeignSource && now.blob !== ABSENT;
    const clean = !movedIn && !createdFromForeign && !overlappingWriter(session, pending.root, pending.path, pending.at);
    if (clean) writeAtomic(ownFile, { ...record, clean: true });
    rmSync(file, { force: true });
  }
}

function identity() {
  if (process.env.CODEX_THREAD_ID) return `codex:${process.env.CODEX_THREAD_ID}`;
  if (process.env.CLAUDE_CODE_SESSION_ID) return `claude:${process.env.CLAUDE_CODE_SESSION_ID}`;
  return null;
}

function emptyTree(root) {
  try {
    return execFileSync('git', ['-C', root, 'hash-object', '-t', 'tree', '--stdin'], { input: '', encoding: 'utf8', stdio: ['pipe', 'pipe', 'ignore'] }).trim();
  } catch {
    return null;
  }
}

function stagedChanges(root) {
  const base = headCommit(root) ? 'HEAD' : emptyTree(root);
  if (!base) return null;
  const out = git(root, ['diff-index', '--cached', '--no-renames', '-z', base]);
  if (out === null) return null;
  const parts = out.split('\0');
  const changes = [];
  for (let i = 0; i + 1 < parts.length; i += 2) {
    const meta = parts[i].replace(/^:/, '').split(' ');
    const path = parts[i + 1];
    if (!path) continue;
    const entryOf = (mode, blob) => (/^0+$/.test(blob) ? { mode: null, blob: ABSENT } : { mode, blob });
    changes.push({ path, head: entryOf(meta[0], meta[2]), entry: entryOf(meta[1], meta[3]) });
  }
  return changes;
}

function gitAllowingFailure(root, args) {
  try {
    return execFileSync('git', ['-C', root, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], maxBuffer: 512 * 1024 * 1024 });
  } catch (error) {
    return typeof error.stdout === 'string' && error.status === 1 ? error.stdout : null;
  }
}

function treeEntries(root, tree, paths) {
  const entries = new Map();
  for (let start = 0; start < paths.length; start += 500) {
    const out = git(root, ['ls-tree', '-z', tree, '--', ...paths.slice(start, start + 500)]);
    if (out === null) return null;
    for (const line of out.split('\0')) {
      if (!line) continue;
      const [meta, path] = line.split('\t');
      const [mode, , blob] = meta.split(' ');
      entries.set(path, { mode, blob });
    }
  }
  return entries;
}

function integrationExpectations(root, stagedPaths) {
  const ref = (name) => {
    const out = git(root, ['rev-parse', '--verify', '--quiet', name]);
    return out ? out.trim() : null;
  };
  const integrations = [];
  const merge = ref('MERGE_HEAD');
  if (merge) {
    const base = git(root, ['merge-base', 'HEAD', merge]);
    const root0 = base ? base.trim() : emptyTree(root);
    if (!root0) return null;
    integrations.push({ base: root0, theirs: merge });
  }
  const parentOf = (commit) => ref(`${commit}^`) || emptyTree(root);
  for (const name of ['CHERRY_PICK_HEAD', 'REBASE_HEAD']) {
    const commit = ref(name);
    if (!commit) continue;
    const parent = parentOf(commit);
    if (!parent) return null;
    integrations.push({ base: parent, theirs: commit });
  }
  const revert = ref('REVERT_HEAD');
  if (revert) {
    const parent = parentOf(revert);
    if (!parent) return null;
    integrations.push({ base: revert, theirs: parent });
  }
  if (!integrations.length) return new Map();
  const expected = new Map();
  for (const { base, theirs } of integrations) {
    const changed = git(root, ['diff', '--name-only', '--no-renames', '-z', base, theirs]);
    if (changed === null) return null;
    const relevant = changed.split('\0').filter((path) => path && stagedPaths.has(path));
    if (!relevant.length) continue;
    const merged = gitAllowingFailure(root, ['merge-tree', '--write-tree', `--merge-base=${base}`, 'HEAD', theirs]);
    const autoTree = merged ? merged.split('\n')[0].trim() : null;
    const theirsEntries = treeEntries(root, theirs, relevant);
    const autoEntries = autoTree ? treeEntries(root, autoTree, relevant) : new Map();
    if (theirsEntries === null || autoEntries === null) return null;
    for (const path of relevant) {
      const list = expected.get(path) || [];
      for (const entry of [theirsEntries.get(path), autoEntries.get(path)]) list.push(entry || { mode: null, blob: ABSENT });
      expected.set(path, list);
    }
  }
  return expected;
}

export function precommit() {
  if (process.env.DIBS_ALLOW_FOREIGN_COMMIT === '1') return [];
  const id = identity();
  if (!id) return [];
  const top = git(process.cwd(), ['rev-parse', '--show-toplevel']);
  if (!top) return [];
  return checkIndex(realpathSync(top.trim()), id);
}

function checkIndex(root, id) {
  if (!isExcluded(root)) return [];
  useRepositoryFileMode(root);
  const changes = stagedChanges(root);
  if (!changes) return [];
  const integrated = integrationExpectations(root, new Set(changes.map((change) => change.path)));
  if (integrated === null) return [];
  const foreign = [];
  const mixed = [];
  let truncated = false;
  const since = new Map();
  const records = new Map();
  const ownDir = recordDir('own', id, root);
  let names = [];
  try { names = readdirSync(ownDir); } catch { names = []; }
  for (const name of names) {
    if (!name.endsWith('.json')) continue;
    const record = readJson(join(ownDir, name));
    if (record && typeof record.path === 'string') records.set(record.path, record);
  }
  for (const { path, head, entry } of changes) {
    const expected = integrated.get(path);
    if (expected && expected.some((candidate) => sameEntry(candidate, entry))) continue;
    if (foreign.length + mixed.length > 20) { truncated = true; break; }
    const record = records.get(path);
    const touched = record ? touchedSince(root, record.commit, since) : null;
    const valid = record && sameEntry(record.blob, entry) && sameEntry(record.head, head) && touched && !touched.has(path);
    if (!valid) { foreign.push(path); continue; }
    const ownIntegration = expected && record.integrationBase && record.clean;
    if (record.state !== OWN && !ownIntegration) mixed.push(path);
    else if (record.state === OWN && !record.clean) mixed.push(path);
  }
  const listed = (paths) => (paths.length > 20 || truncated ? `${paths.slice(0, 20).join(', ')} and more` : paths.join(', '));
  const problems = [];
  if (foreign.length) problems.push(`This session cannot show these staged changes as its own: ${listed(foreign)}. Another agent may have written them, or they changed after this session's last edit.`);
  if (mixed.length) problems.push(`These files also hold changes from before this session's edits: ${listed(mixed)}.`);
  if (!problems.length) return [];
  problems.push(`The index was left as it is. Commit only files that are wholly yours with 'git commit --only -- <paths>'. When you read the diff and deliberately take over the listed content, rerun the commit with DIBS_ALLOW_FOREIGN_COMMIT=1.`);
  return problems;
}

function expandHome(path) {
  if (path === '~') return process.env.HOME || path;
  if (path.startsWith('~/')) return join(process.env.HOME || '~', path.slice(2));
  return path;
}

const SUBSHELL_OPEN = Symbol('subshell-open');
const SUBSHELL_CLOSE = Symbol('subshell-close');

function joinContinuations(command) {
  const out = [];
  let carry = '';
  for (const line of command.split('\n')) {
    const backslashes = line.match(/\\+$/);
    if (backslashes && backslashes[0].length % 2 === 1) { carry += line.slice(0, -1); continue; }
    out.push(carry + line);
    carry = '';
  }
  if (carry) out.push(carry);
  return out;
}

function heredocOpeners(line, stack) {
  const delimiters = [];
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    const context = stack[stack.length - 1];
    if (context === 'single') { if (c === "'") stack.pop(); continue; }
    if (c === '\\') { i++; continue; }
    if (context === 'double') {
      if (c === '"') stack.pop();
      else if (c === '$' && line[i + 1] === '(') { stack.push('subst'); i++; }
      continue;
    }
    if (c === '#' && (i === 0 || /[\s;&|(]/.test(line[i - 1]))) break;
    if (c === "'") { stack.push('single'); continue; }
    if (c === '"') { stack.push('double'); continue; }
    if (context === 'subst' && c === ')') { stack.pop(); continue; }
    if (c === '$' && line[i + 1] === '(') { stack.push('subst'); i++; continue; }
    if (c === '<' && line[i + 1] === '<' && line[i + 2] !== '<' && line[i - 1] !== '<') {
      const opener = line.slice(i + 2).match(/^-?\s*\\?(['"]?)([A-Za-z_][A-Za-z0-9_]*)\1/);
      if (opener) { delimiters.push(opener[2]); i += 1 + opener[0].length; }
    }
  }
  return delimiters;
}

function stripHeredocs(lines) {
  const kept = [];
  const after = new Map();
  const queue = [];
  const stack = ['normal'];
  let openerIndex = -1;
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index];
    if (queue.length) {
      if (line.replace(/^\t+/, '') === queue[0]) {
        queue.shift();
        if (!queue.length) {
          const next = lines[index + 1];
          if (next !== undefined && /^\s*#/.test(next)) after.set(openerIndex, claimsIn(next));
        }
      }
      continue;
    }
    kept.push(line);
    const delimiters = heredocOpeners(line, stack);
    if (delimiters.length) { queue.push(...delimiters); openerIndex = kept.length - 1; }
  }
  return { kept, after };
}

function substitutionEnd(text, start) {
  let depth = 1;
  let quote = null;
  for (let i = start; i < text.length; i++) {
    const c = text[i];
    if (quote) { if (c === quote) quote = null; else if (c === '\\' && quote === '"') i++; continue; }
    if (c === '\\') { i++; continue; }
    if (c === "'" || c === '"') { quote = c; continue; }
    if (c === '$' && text[i + 1] === '(') { depth++; i++; continue; }
    if (c === '(') { depth++; continue; }
    if (c === ')' && --depth === 0) return i;
  }
  return -1;
}

function parseCommands(command, nested = false) {
  const { kept, after } = nested ? { kept: command.split('\n'), after: new Map() } : stripHeredocs(joinContinuations(command));
  const text = kept.join('\n');
  let substitutions = [];
  const logical = [];
  let commands = [];
  let tokens = [];
  let token = '';
  let has = false;
  let quote = null;
  let redirect = false;
  let comment = '';
  let line = 0;
  let firstLine = 0;
  const push = () => {
    if (has) { if (redirect) redirect = false; else tokens.push(token); }
    token = '';
    has = false;
  };
  const end = () => {
    push();
    if (tokens.length || substitutions.length) {
      tokens.substitutions = substitutions;
      commands.push(tokens);
    }
    tokens = [];
    substitutions = [];
  };
  const finish = () => {
    end();
    const claimed = claimsIn(comment);
    for (let l = firstLine; l <= line; l++) for (const path of after.get(l) || []) claimed.add(path);
    if (commands.length) logical.push({ commands, claimed });
    commands = [];
    comment = '';
  };
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (c === '$' && text[i + 1] === '(' && quote !== "'") {
      const close = substitutionEnd(text, i + 2);
      if (close !== -1) {
        substitutions.push(text.slice(i + 2, close));
        token += text.slice(i, close + 1);
        has = true;
        line += (text.slice(i, close + 1).match(/\n/g) || []).length;
        i = close;
        continue;
      }
    }
    if (quote) {
      if (c === '\n') line++;
      if (c === quote) quote = null;
      else if (c === '\\' && quote === '"' && i + 1 < text.length) token += text[++i];
      else token += c;
      continue;
    }
    if (c === '\n') { finish(); line++; firstLine = line; continue; }
    if (c === "'" || c === '"') { quote = c; has = true; continue; }
    if (c === '\\' && i + 1 < text.length) { token += text[++i]; has = true; continue; }
    if (c === '#' && !has) {
      const stop = text.indexOf('\n', i);
      comment += text.slice(i, stop === -1 ? text.length : stop);
      i = (stop === -1 ? text.length : stop) - 1;
      continue;
    }
    if (c === ';' || c === '|' || c === '&') { end(); continue; }
    if (c === '(' || c === ')') { end(); commands.push([c === '(' ? SUBSHELL_OPEN : SUBSHELL_CLOSE]); continue; }
    if ((c === '{' || c === '}') && !has && (i + 1 >= text.length || /\s/.test(text[i + 1]))) { end(); continue; }
    if (c === '<' || c === '>') {
      if (/^[0-9]+$/.test(token)) { token = ''; has = false; } else push();
      while (text[i + 1] === c || text[i + 1] === '&' || text[i + 1] === '-') i++;
      redirect = true;
      continue;
    }
    if (/\s/.test(c)) { push(); continue; }
    token += c;
    has = true;
  }
  finish();
  return logical;
}

function claimsIn(comment) {
  const claimed = new Set();
  const match = comment.match(/#\s*own-changes:\s*([^#]*)/);
  if (!match) return claimed;
  for (const raw of match[1].match(/"[^"]*"|'[^']*'|\S+/g) || []) {
    const path = raw.replace(/^(["'])(.*)\1$/, '$2').replace(/^\.\//, '');
    if (path) claimed.add(path);
  }
  return claimed;
}

const KEYWORDS = new Set(['if', 'then', 'elif', 'else', 'do', 'while', 'until', '!']);
const BRANCH_KEYWORDS = new Set(['then', 'elif', 'else', 'do']);
const WRAPPERS = new Set(['command', 'builtin', 'exec', 'time', 'nice', 'nohup', 'sudo', 'env', 'xargs']);
const WRAPPER_VALUE_FLAGS = { xargs: ['-I', '-J', '-L', '-n', '-P', '-R', '-S', '-s', '-d', '-E', '-a'], nice: ['-n'], env: ['-u', '-S'], sudo: ['-u', '-g', '-C', '-h', '-p', '-U'], time: ['-o', '-f'], exec: ['-a'] };
const UNKNOWN = Symbol('unknown');

function resolveTarget(base, raw) {
  if (raw === undefined) return UNKNOWN;
  const expanded = raw.replace(/\$\{HOME\}|\$HOME(?![A-Za-z0-9_])/g, process.env.HOME || '$HOME');
  if (/[$`]/.test(expanded)) return UNKNOWN;
  const target = expandHome(expanded);
  if (isAbsolute(target)) return target;
  return base && base !== UNKNOWN ? resolve(base, target) : UNKNOWN;
}

const BLOCK_OPEN = new Set(['if', 'while', 'until', 'for', 'case', 'select']);
const BLOCK_CLOSE = new Set(['fi', 'done', 'esac']);

function gitCalls(command, cwd, nested = false) {
  const calls = [];
  let dir = cwd || UNKNOWN;
  let blocks = 0;
  const scopes = [];
  for (const { commands, claimed } of parseCommands(command, nested)) {
    for (const argv of commands) {
      if (argv[0] === SUBSHELL_OPEN) { scopes.push(dir); continue; }
      if (argv[0] === SUBSHELL_CLOSE) { if (scopes.length) dir = scopes.pop(); continue; }
      for (const inner of argv.substitutions || []) calls.push(...gitCalls(inner, dir, true));
      if (BLOCK_OPEN.has(argv[0])) blocks++;
      if (BLOCK_CLOSE.has(argv[0]) && blocks > 0) blocks--;
      let i = 0;
      let gitDir = null;
      let dirOverride = null;
      let workTree = null;
      let literal = process.env.GIT_LITERAL_PATHSPECS === '1';
      let wrapper = null;
      let conditional = false;
      let viaXargs = false;
      while (i < argv.length) {
        const word = argv[i];
        if (KEYWORDS.has(word)) { if (BRANCH_KEYWORDS.has(word)) conditional = true; i++; continue; }
        if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(word)) {
          const [name, ...value] = word.split('=');
          if (name === 'GIT_LITERAL_PATHSPECS') literal = value.join('=') === '1';
          if (name === 'GIT_DIR') gitDir = value.join('=');
          else if (name === 'GIT_WORK_TREE') workTree = value.join('=');
          i++;
          continue;
        }
        if (WRAPPERS.has(word)) { wrapper = word; if (word === 'xargs') viaXargs = true; i++; continue; }
        if (wrapper === 'env' && (word === '-C' || word.startsWith('--chdir'))) {
          const value = word.includes('=') ? word.split('=').slice(1).join('=') : argv[i + 1];
          dirOverride = resolveTarget(dirOverride || dir, value);
          i += word.includes('=') ? 1 : 2;
          continue;
        }
        if (wrapper && word.startsWith('-')) { i += (WRAPPER_VALUE_FLAGS[wrapper] || []).includes(word) ? 2 : 1; continue; }
        break;
      }
      if (argv[i] && ['bash', 'sh', 'zsh', 'dash', 'ksh'].includes(basename(argv[i]))) {
        let k = i + 1;
        while (k < argv.length && argv[k].startsWith('-') && !/^-[a-zA-Z]*c[a-zA-Z]*$/.test(argv[k])) k++;
        if (k < argv.length && /^-[a-zA-Z]*c[a-zA-Z]*$/.test(argv[k]) && argv[k + 1] !== undefined) calls.push(...gitCalls(argv[k + 1], dirOverride || dir));
        continue;
      }
      if (argv[i] === 'cd') {
        let k = i + 1;
        while (k < argv.length && /^-[LPe@]+$/.test(argv[k])) k++;
        if (argv[k] === '--') k++;
        const target = argv[k] === undefined ? (process.env.HOME || UNKNOWN) : resolveTarget(dir, argv[k]);
        dir = conditional || blocks > 0 || target === UNKNOWN || !existsSync(target) ? UNKNOWN : target;
        continue;
      }
      if (!argv[i] || basename(argv[i]) !== 'git') continue;
      i++;
      let callDir = dirOverride || dir;
      while (i < argv.length && argv[i].startsWith('-')) {
        const option = argv[i];
        if (option === '-C') { callDir = resolveTarget(callDir, argv[i + 1]); i += 2; continue; }
        const long = option.match(/^--(git-dir|work-tree)(?:=(.*))?$/);
        if (long) {
          const value = long[2] !== undefined ? long[2] : argv[i + 1];
          if (long[1] === 'git-dir') gitDir = value; else workTree = value;
          i += long[2] !== undefined ? 1 : 2;
          continue;
        }
        if (option === '-c' || option === '--namespace') { i += 2; continue; }
        if (option === '--literal-pathspecs') literal = true;
        i++;
      }
      if (workTree !== null) callDir = resolveTarget(callDir, workTree);
      else if (gitDir !== null) {
        const resolved = resolveTarget(callDir, gitDir);
        callDir = resolved !== UNKNOWN && basename(resolved) === '.git' ? dirname(resolved) : UNKNOWN;
      }
      const sub = argv[i];
      if (['rebase', 'cherry-pick', 'revert'].includes(sub) && argv.slice(i + 1).includes('--continue')) {
        calls.push({ sub: 'continue', args: [], dir: callDir, claimed: new Set(claimed), viaXargs, literal });
      }
      if (sub === 'add' || sub === 'stage' || sub === 'commit') {
        calls.push({ sub: sub === 'stage' ? 'add' : sub, args: argv.slice(i + 1), dir: callDir, claimed: new Set(claimed), viaXargs, literal });
      }
    }
  }
  return calls;
}

function integrating(root) {
  return ['MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply'].some((name) => {
    const out = git(root, ['rev-parse', '--path-format=absolute', '--git-path', name]);
    return out && existsSync(out.trim());
  });
}

const COMMIT_VALUE_FLAGS = new Set(['-m', '-F', '-C', '-c', '-t', '--message', '--file', '--author', '--date', '--fixup', '--squash', '--reuse-message', '--reedit-message', '--template', '--cleanup', '--trailer']);
const ATTACHED_ONLY_FLAGS = new Set(['-S', '-u']);
const ADD_VALUE_FLAGS = new Set(['--chmod']);

function parseArgs(args, valueFlags) {
  const flags = [];
  const paths = [];
  let afterDashes = false;
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (afterDashes) { paths.push(arg); continue; }
    if (arg === '--') { afterDashes = true; continue; }
    if (arg.startsWith('--')) {
      const name = arg.split('=')[0];
      flags.push(name);
      if (valueFlags.has(name) && !arg.includes('=')) i++;
      continue;
    }
    if (arg.startsWith('-') && arg.length > 1) {
      const letters = arg.slice(1);
      for (let k = 0; k < letters.length; k++) {
        const flag = `-${letters[k]}`;
        flags.push(flag);
        if (ATTACHED_ONLY_FLAGS.has(flag)) break;
        if (valueFlags.has(flag)) { if (k === letters.length - 1) i++; break; }
      }
      continue;
    }
    paths.push(arg);
  }
  return { flags, paths };
}

function effective(flags, name) {
  let value = false;
  for (const flag of flags) {
    if (flag === `--${name}`) value = true;
    else if (flag === `--no-${name}`) value = false;
  }
  return value;
}

function isBroadPath(path, dir, literal = false) {
  const magic = path.match(/^:\(([^)]*)\)(.*)$/);
  if (magic && magic[1].split(',').includes('literal') && !magic[1].split(',').includes('glob')) return isBroadPath(magic[2], dir, true);
  if (path === '.' || (!literal && (path.startsWith(':') || /[*?[]/.test(path)))) return true;
  try { return lstatSync(resolve(dir, path)).isDirectory(); } catch { return false; }
}

function broadReason(sub, flags, paths, dir, literal = false) {
  if (sub === 'add') {
    const flag = flags.find((f) => ['-A', '-u', '--all', '--update', '--no-ignore-removal'].includes(f));
    if (flag && !paths.length) return `git add ${flag}`;
  } else {
    const flag = flags.find((f) => ['-a', '--all'].includes(f));
    if (flag) return `git commit ${flag}`;
  }
  const broad = paths.find((p) => isBroadPath(p, dir, literal));
  return broad ? `git ${sub} ${broad}` : null;
}


export function gate(command, cwd, session = '') {
  const problems = [];
  for (const call of gitCalls(command, cwd)) {
    if (call.dir === UNKNOWN || !existsSync(call.dir)) continue;
    const root = excludedRoot(call.dir);
    if (!root) continue;
    if (call.sub === 'continue') {
      if (session && !/DIBS_ALLOW_FOREIGN_COMMIT=1/.test(command)) problems.push(...checkIndex(root, session));
      continue;
    }
    const { flags, paths } = parseArgs(call.args, call.sub === 'add' ? ADD_VALUE_FLAGS : COMMIT_VALUE_FLAGS);
    const addDryRun = call.sub === 'add' && flags.includes('-n') && !flags.includes('--no-dry-run');
    const commitPreview = call.sub === 'commit' && flags.some((f) => ['--short', '--porcelain', '--long'].includes(f));
    if (effective(flags, 'dry-run') || addDryRun || commitPreview) continue;
    if (call.sub === 'commit' && integrating(root)) continue;
    const broad = broadReason(call.sub, flags, paths, call.dir, call.literal);
    if (broad) problems.push(`'${broad}' takes every change in ${root}, including other agents' uncommitted work. Name each file you changed yourself, or commit them with 'git commit --only -- <paths>'.`);
  }
  return problems;
}

export const REFUSAL_END = '[dibs/excluded-commit:end]';

export function refusal(problems) {
  if (!problems.length) return '';
  return `[dibs/excluded-commit] This repository is excluded from Dibs, so other agents may have uncommitted work in the same checkout. ${problems.join(' ')}\n${REFUSAL_END}\n`;
}

function main() {
  const [verb, session, toolId, ...rest] = process.argv.slice(2);
  if (verb === 'prepare') { prepare(session, toolId || '', rest); return; }
  if (verb === 'confirm') { confirm(session, toolId || '', rest); return; }
  const report = (problems) => {
    const text = refusal(problems);
    if (!text) return;
    process.stdout.write(text);
    process.exitCode = 2;
  };
  if (verb === 'gate') report(gate(readFileSync(0, 'utf8'), toolId || '', session || ''));
  if (verb === 'precommit') report(precommit());
}

if (process.argv[1] && basename(process.argv[1]) === 'excluded-commit.mjs') {
  try { main(); } catch { process.exitCode = 0; }
}
