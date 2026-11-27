#!/usr/bin/env node
// allow-comment: run by hooks/build-from-index.sh after versioning, builds and checks passed in the snapshot. Applies exactly what they changed there to the commit index, then refreshes the checkout only where it still held the pre-hook index content and mode.

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const {
	SNAPSHOT_TREE: snapshot,
	SNAPSHOT_GIT_DIR: gitDir,
	SNAPSHOT_TOP: top,
	SNAPSHOT_INDEX: indexFile,
	SNAPSHOT_WORK_INDEX: workIndex,
	SNAPSHOT_ORIGINAL_INDEX: originalIndex,
} = process.env;

function git(args, { workTree, index = workIndex, input } = {}) {
	const env = { ...process.env, GIT_DIR: gitDir, GIT_INDEX_FILE: index, GIT_LITERAL_PATHSPECS: "1" };
	env.GIT_WORK_TREE = workTree;
	return execFileSync("git", ["-c", "core.excludesFile=/dev/null", "-c", "core.quotePath=false", ...args], {
		cwd: workTree,
		env,
		input,
		maxBuffer: 1 << 28,
	});
}

const nulFields = (buffer) => buffer.toString("utf8").split("\0").filter(Boolean);

function parseIndex(buffer) {
	const entries = new Map();
	for (const record of nulFields(buffer)) {
		const tab = record.indexOf("\t");
		const [mode, sha] = record.slice(0, tab).split(" ");
		entries.set(record.slice(tab + 1), { mode, sha });
	}
	return entries;
}

const builtPaths = [
	...new Set([
		...nulFields(git(["diff", "--name-only", "-z", "--no-renames"], { workTree: snapshot })),
		...nulFields(git(["ls-files", "--others", "--exclude-per-directory=.gitignore", "-z"], { workTree: snapshot })),
	]),
];
if (builtPaths.length > 0) {
	git(["add", "-A", "-f", "--pathspec-from-file=-", "--pathspec-file-nul"], { workTree: snapshot, input: builtPaths.join("\0") });
}

const before = parseIndex(fs.readFileSync(originalIndex));
const after = parseIndex(git(["ls-files", "-s", "-z"], { workTree: snapshot }));
const changed = [...new Set([...before.keys(), ...after.keys()])].filter(
	(file) => before.get(file)?.sha !== after.get(file)?.sha || before.get(file)?.mode !== after.get(file)?.mode,
);
if (changed.length === 0) process.exit(0);
const current = parseIndex(git(["ls-files", "-s", "-z"], { workTree: snapshot, index: indexFile }));
const movedMeanwhile = changed.filter(
	(file) => current.get(file)?.sha !== before.get(file)?.sha || current.get(file)?.mode !== before.get(file)?.mode,
);
if (movedMeanwhile.length > 0) {
	console.error("pre-commit: the commit index changed during the build; commit again:");
	for (const file of movedMeanwhile) console.error(`  ${file}`);
	process.exit(1);
}
git(["add", "-A", "-f", "--pathspec-from-file=-", "--pathspec-file-nul"], { workTree: snapshot, index: indexFile, input: changed.join("\0") });

const sharedIndex =
	fs.realpathSync(path.dirname(indexFile)) === fs.realpathSync(gitDir) && ["index", "index.lock"].includes(path.basename(indexFile));
if (!sharedIndex) {
	console.error("pre-commit: staged generated output in the commit index; the checkout and its own index stay untouched:");
	for (const file of changed) console.error(`  ${file}`);
	process.exit(0);
}

function checkoutStillHolds(file, entry) {
	const target = path.join(top, file);
	let stat;
	try {
		stat = fs.lstatSync(target);
	} catch {
		return entry === undefined;
	}
	if (entry === undefined || !stat.isFile()) return false;
	if (((stat.mode & 0o100) !== 0) !== (entry.mode === "100755")) return false;
	const sha = git(["hash-object", "--path", file, "--", target], { workTree: top }).toString().trim();
	return sha === entry.sha;
}

const kept = [];
for (const file of changed) {
	if (!checkoutStillHolds(file, before.get(file))) {
		kept.push(file);
		continue;
	}
	const target = path.join(top, file);
	const entry = after.get(file);
	if (entry === undefined) {
		fs.rmSync(target, { force: true });
		continue;
	}
	try {
		fs.mkdirSync(path.dirname(target), { recursive: true });
		fs.copyFileSync(path.join(snapshot, file), target);
		fs.chmodSync(target, entry.mode === "100755" ? 0o755 : 0o644);
	} catch {
		kept.push(file);
	}
}

if (kept.length > 0) {
	console.error("pre-commit: staged generated output from the index; these checkout files keep their unstaged edits:");
	for (const file of kept) console.error(`  ${file}`);
}
