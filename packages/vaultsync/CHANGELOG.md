# vaultsync changelog

The post-update broadcast shows the topmost section once per machine whenever the installed `version` in `.claude-plugin/plugin.json` changes. Keep entries short; categories are Breaking, Added, Changed, Fixed.

## [v2.0.41]

### Fixed

- Machine-local home path failures identify the affected files and line numbers in staged content and outgoing changes, including filenames with spaces or Unicode. Source content stays out of the diagnostic.
- Git configurations with forced diff colors no longer let added home paths bypass the gate. Inspection fixes prefixes and blank-line context and disables external diff and textconv.

## [v2.0.40]

### Added

- Linux installations can run Vaultsync as a systemd user service. The existing macOS LaunchAgent and install output remain compatible.

### Fixed

- A sync cycle rebases onto the upstream it fetched instead of running `git pull --rebase`, and its fetch no longer writes `FETCH_HEAD`. Another `git fetch` in the same checkout could rewrite `FETCH_HEAD` mid-cycle and block the sync with "Cannot rebase onto multiple branches".

### Changed

- The skill names `vaultsync now` as the way to publish when a next step needs the change on the remote, and forbids waiting on it with a `git fetch` or `git pull` loop.

## [v2.0.36]

Linux installations can run Vaultsync as a systemd user service. The existing macOS LaunchAgent and install output remain compatible.

## [v2.0.33]

### Fixed

- Background Claude requests skip local settings, MCP configuration, and nonessential network traffic so commit-message generation does not refresh plugin marketplaces or trigger SSH unlock prompts.

## [v2.0.32]

### Fixed

- Default-branch registration declares local trunk authoring when unset, so automatic sync commits coexist with feature-by-default authoring guards. Explicit conflicting policies remain unchanged and receive a configuration error.

## [v2.0.30]

### Fixed

- Generated HTML updates no longer receive a fabricated `Visual:` trailer that the current commit hook rejects. Supplied visual evidence is preserved; generated viewers use the repository’s generated-file policy.

## [v2.0.29]

### Added

- **`vaultsync uninstall [path]`** stops managing a checkout, also when the checkout is already gone from disk.
- **`vaultsync llm-claude`** is a bundled LLM command that answers the vaultsync contract through the `claude` CLI. Registered through the stable launcher, its path survives runtime upgrades and no longer depends on a hand-placed script with a hardcoded interpreter.

### Fixed

- **A running daemon no longer recreates a removed registration.** Only `install` creates registrations; a cycle that finishes after the file was deleted leaves it deleted.
- **A vanished checkout shows as `missing`** with an uninstall hint, instead of a blocked cycle failing on `spawnSync git ENOENT`.
- **Daemon logs rotate** above 5 MB when the daemon starts, keeping one previous generation.

## [v2.0.28]

### Fixed

- **The daemon stops when asked.** Between cycles it now sleeps without blocking the event loop, so SIGTERM and SIGINT release the lease and exit within a second. Before, the signal waited forever, LaunchAgent restarts timed out, and an old runtime kept running after an upgrade.
- **An orphaned daemon stops itself.** When the launcher that started it disappears, the daemon releases its lease and exits, so launchd can start a fresh one instead of losing track of a running process.

## [v2.0.27]

### Fixed

- **A resolver that cannot start now names its own cause.** When the configured LLM command exits before reading its input, status reports the command's exit code and stderr (for example `bad interpreter`) with a recovery hint, instead of a bare `spawnSync /bin/sh EPIPE`. A resolver that exits successfully without reading its whole input is treated as a failure. Commit-message, conflict, probe and verifier-repair failures each carry their own phase.
- **Status separates warnings from blocks.** A cycle that committed with the fallback message shows `warning during <phase>` and the additive `failureSeverity` field; `blocked during` is reserved for cycles that stopped.
- **`doctor` probes the registered resolver.** On a managed vault, `vaultsync doctor <vault>` now tests the registered LLM command when no `--llm-command` or `VAULTSYNC_LLM_COMMAND` is given.

## [v2.0.26]

### Fixed

- Conflicts in files explicitly marked `linguist-generated` are resolved through the configured pre-sync generator after rebasing, rather than sending generated output to the Markdown conflict resolver. Missing generators block the cycle and retain local state.

## [v2.0.25]

### Fixed

- Authoring instructions now respect excluded directories: concurrent vault edits need no exclusive claim or release before the normal debounce cycle.

## [v2.0.24]

### Fixed

- **Repeated session startup no longer re-registers an unchanged macOS background item.** Runtime publication preserves byte-identical launcher and pointer files, avoiding needless filesystem identity changes that made macOS show the Vaultsync background-activity notification again.

## [v2.0.23]

### Fixed

- **Commit-message generation survives huge generated files.** The diff handed to the LLM command now drops the hunks of any file above 64 KB and keeps the whole prompt under 256 KB, replacing omitted hunks with a byte count. A regenerated 1.5 MB Studio export no longer pushes the request over the model's token limit and forces the fallback message.

## [v2.0.22]

### Fixed

- **Published runtimes finish deferred LaunchAgent reconciliation.** If runtime publication completed before the LaunchAgent restart, the next startup detects the missing version marker and still removes stale daemons before recording the reconciled release.

## [v2.0.21]

### Fixed

- **Locked SSH agents no longer interrupt background work.** Automatic cycles keep local changes durable but defer fetch, rebase, and push until the remote's configured SSH agent advertises identities; explicit `vaultsync now` calls still attempt the remote immediately.
- **Only one long-lived daemon owns the machine runtime.** A machine-level lease rejects duplicate loops, and LaunchAgent reconciliation terminates stale stable or versioned Vaultsync daemons before starting the current release.

## [v2.0.18]

### Added

- **One checkout can run multiple independent validators.** Named, idempotently managed validators all run in each validation pass and expose separate results without changing the checkout's physical-root identity.

### Changed

- **Automatic repair authority is explicit per named validator.** A validator can be read-only or authorize bounded repairs from only its own absolute or checkout-relative diagnostics, optionally extended to the current change set; symlinks and checkout escapes remain outside repair authority.
- **Concurrent validator owners preserve each other's configuration.** Named-entry updates serialize against daemon state writes, and replaced validators no longer inherit stale outcomes from an earlier command.
- **Legacy verification remains migration-free.** Existing `verifyCommand` and `vaultsync install --verify` registrations keep their historical behavior and can coexist with named validators.

## [v2.0.17]

### Fixed

- **CLI, daemon, and callback entrypoints survive plugin cache updates.** Plugin startup atomically publishes a complete immutable runtime behind one stable machine launcher, and older parallel sessions cannot downgrade the active version.
- **The macOS LaunchAgent no longer pins a versioned plugin cache or Node installation.** Existing daemons restart through the stable launcher after a newer runtime is published.

## [v2.0.16]

### Fixed

- **Failed generators roll back their Git-visible writes.** A partially writing `pre-sync` command restores the exact pre-hook worktree and index, so failed output cannot enter history or recreate a generated-file conflict during recovery.
- **Commit narrative comparison follows complete Git trailer syntax.** Provider-specific trailers with multiline or compact values no longer hide repeated WHY prose from the change-specific fallback.

## [v2.0.15]

### Fixed

- **Failed generated output is repaired before a retry can checkpoint it.** A partially writing `pre-sync` command can no longer place its failed output in remote history on the next successful cycle.
- **Commit narrative comparison follows Git trailer semantics.** Provider-specific verification and review trailers no longer hide repeated WHY prose from the change-specific fallback.

## [v2.0.14]

### Fixed

- **Repeated generated commit narratives fall back to change-specific reasoning.** Consecutive sync commits no longer fail `duplicate-why` when the configured commit-message provider repeats recent prose.

## [v2.0.13]

### Fixed

- **Tracked generators run only after remote integration.** Two peers can refresh the same derived file without making the generator create an avoidable rebase conflict, and a remote commit integrated during pull is always reflected before verification and push.

## [v2.0.12]

### Added

- **Tracked generators can run as a fail-closed pre-sync phase.** `vaultsync install --pre-sync '<command>'` registers a synchronous preparation command whose failure blocks publication with explicit `pre-sync` status.

## [v2.0.10]

### Fixed

- **Commit-message provider failures remain the primary sync diagnosis.** Structured status now preserves safely redacted generator stderr, secondary commit failures, the last successful sync, staged and unpushed work, and a reliable recovery action; staged changes retry without Git repair.
- **Fallback commit reasoning is specific to each staged change set.** Consecutive syncs no longer reuse a fixed WHY when commit-message generation is unavailable.

## [v2.0.9]

### Fixed

- **Shared vaults reject machine-local home paths before commit or push.** Portable commands and user-level configuration now stay separate from Git-visible vault content, while corrective commits can remove an existing leaked path.

## [v2.0.8]

### Fixed

- **Generated HTML viewers no longer block managed vault syncs.** Commit-message normalization records a changed HTML artifact as `Visual:` evidence when the configured LLM did not supply its own visual trailer, keeping Tilt viewer updates compatible with git-discipline.

## [v2.0.4]

### Added

- **Managed-checkout status is now a CLI contract.** `vaultsync managed [path] --json` reports whether a path belongs to a vaultsync-managed checkout, so other tools can integrate without depending on vaultsync's storage layout.
