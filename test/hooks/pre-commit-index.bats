#!/usr/bin/env bats

setup() {
	REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
	CLONE="$BATS_TEST_TMPDIR/clone"
	git clone -q --no-hardlinks "$REPO_ROOT" "$CLONE"
	git -C "$CLONE" config user.name "Hook Test"
	git -C "$CLONE" config user.email "hook@example.invalid"
	git -C "$CLONE" config init.defaultBranch "$(git -C "$CLONE" symbolic-ref --short HEAD)"
	cp "$REPO_ROOT/hooks/pre-commit" "$REPO_ROOT/hooks/build-from-index.sh" "$REPO_ROOT/hooks/stage-generated-delta.mjs" "$CLONE/hooks/"
	stage_a_whywhy_change
}

stage_a_whywhy_change() {
	skill=$(git -C "$CLONE" ls-files 'packages/whywhy/skills/*/SKILL.md' | head -1)
	printf '\nIndex snapshot probe.\n' >> "$CLONE/$skill"
	git -C "$CLONE" add "$skill"
}

run_hook() {
	(cd "$CLONE" && GIT_CONFIG_GLOBAL=/dev/null PLUGIN_VERSIONS_GIT_CMD="git commit -m probe" hooks/pre-commit)
}

indexed_site_version() {
	git -C "$CLONE" show :docs/site-data.json | node -e '
		let input = "";
		process.stdin.on("data", (chunk) => { input += chunk; });
		process.stdin.on("end", () => {
			const plugin = JSON.parse(input).plugins.find((entry) => entry.name === process.argv[1]);
			console.log(plugin ? plugin.version : "");
		});
	' "$1"
}

@test "an unstaged plugin version from another session stays out of the staged site data" {
	foreign_manifest="$CLONE/packages/drydry/.claude-plugin/plugin.json"
	committed_version=$(indexed_site_version drydry)
	node -e '
		const fs = require("fs");
		const manifest = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
		manifest.version = "9.9.9";
		fs.writeFileSync(process.argv[1], JSON.stringify(manifest, null, 2) + "\n");
	' "$foreign_manifest"

	run run_hook
	[ "$status" -eq 0 ]
	[ "$(indexed_site_version drydry)" = "$committed_version" ]
	grep -F '"9.9.9"' "$foreign_manifest"
}

@test "the staged plugin's new version reaches the staged site data" {
	before=$(indexed_site_version whywhy)

	run run_hook
	[ "$status" -eq 0 ]
	after=$(indexed_site_version whywhy)
	[ -n "$after" ]
	[ "$after" != "$before" ]
}

@test "an unstaged deletion of the pages builder does not skip the page build" {
	before=$(indexed_site_version whywhy)
	rm "$CLONE/bin/build-pages"

	run run_hook
	[ "$status" -eq 0 ]
	[ "$(indexed_site_version whywhy)" != "$before" ]
	[ ! -e "$CLONE/bin/build-pages" ]
}

@test "an unstaged description in the staged plugin's own manifest stays out of the commit" {
	manifest="$CLONE/packages/whywhy/.claude-plugin/plugin.json"
	node -e '
		const fs = require("fs");
		const manifest = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
		manifest.description = "Foreign unstaged description.";
		fs.writeFileSync(process.argv[1], JSON.stringify(manifest, null, 2) + "\n");
	' "$manifest"

	run run_hook
	[ "$status" -eq 0 ]
	[ -z "$(git -C "$CLONE" show :packages/whywhy/.claude-plugin/plugin.json | grep -F "Foreign unstaged description.")" ]
	[ -z "$(git -C "$CLONE" show :.claude-plugin/marketplace.json | grep -F "Foreign unstaged description.")" ]
	[ -z "$(git -C "$CLONE" show :docs/site-data.json | grep -F "Foreign unstaged description.")" ]
	grep -F "Foreign unstaged description." "$manifest"
}
