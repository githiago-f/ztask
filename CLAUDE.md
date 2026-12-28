# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

Requires Zig 0.17.1 (the code uses the 0.17 `std.Io` API: `Io.Dir`, `Io.Writer.Allocating`, `std.process.spawn/run(…, io, …)`).

```sh
zig build                          # -> zig-out/bin/ztask
zig build test                     # all unit tests (test blocks in src/*.zig, pulled in by the `test {}` block in main.zig)
zig build -Doptimize=ReleaseSafe -Dversion=1.2.3
cd scraper && npm install && npx tsc --noEmit   # typecheck the Playwright scraper (CI does this)
```

`build.zig` has no test-filter option; `zig build test` runs everything and is fast.
CI (`.github/workflows/ci.yml`) also runs a CLI + MCP smoke test. Do the same by hand against a throwaway store so you don't touch `~/.ztask`:

```sh
ZTASK_HOME=$(mktemp -d) ./zig-out/bin/ztask create "x" -s in_progress
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | ZTASK_HOME=... ./zig-out/bin/ztask mcp
```

To test notifiers without real services, point an ntfy notifier at a local HTTP server
(`ztask notify add t --type ntfy --url http://127.0.0.1:<port>/topic`) and inspect the POST bodies.

`zig fmt --check src/` reports existing formatting differences. CI does not enforce it, so don't reformat whole files in unrelated changes.

## Architecture

One binary serves as both the CLI and an MCP server over stdio. **Every operation lives in `src/commands.zig`** as `fn(app: *App, w: *Io.Writer, …) Error!void` and writes plain text to `w`. The two front ends are thin adapters over these functions:

- `src/main.zig`: argument parsing (`Args`). An option that takes a value **must be listed in `Args.with_value`**, or it is parsed as a boolean flag. `dispatch()` maps commands and aliases to `cmd.*`. The `usage` string is the help text.
- `src/mcp.zig`: newline-delimited JSON-RPC. `tools_json` is a hand-written JSON string (newlines are stripped at comptime), and `dispatchTool()` maps tool names to the same `cmd.*` functions. A new feature usually needs a matching CLI command and MCP tool, plus a row in the README table.

Errors: `cmd.fail(w, …)` writes `error: …` to `w` and returns `error.Reported`. The CLI then prints the buffer to stderr and exits 1, and MCP returns it with `isError: true`. **Stdout is the MCP channel**: child processes (git, npm, node) must send their stdout to stderr (see `runChild` / `runGit`).

**Store** (`src/store.zig`): one global, git-backed folder (`$ZTASK_HOME` or `~/.ztask`, created by `ensureHome`). It holds `tasks/T-n.json`, `checkpoints/CP-n.json`, an append-only `log.jsonl`, `state.json` (current task per project, `reminded` timestamps) and `config.json`. All writes go to a temp file that is then renamed. Ids come from the highest existing file number, not a counter, and the log is re-sorted by `ts` on read (a stable sort). Both choices let stores synced between machines merge cleanly in git. The arena is per command: everything returned by `Store` lives in it.

**App lifecycle**: `App.open` → command → `app.commit()`. Every `app.log(...)` records a change, and `commit()` turns them into one git commit in the store, `[project] T-3 status: …`. Commit failures only warn. `app.touched` collects task ids. The MCP server accumulates them per session, and on stdin EOF `Server.sessionEnd` runs `cmd.remind` on them: it writes an auto checkpoint and sends the `unfinished` notification. The config key `session_end` (`notify|checkpoint|off`) controls this.

**Projects**: every task has a `project` (`--project`, `$ZTASK_PROJECT`, or the git root folder name of `--dir`/cwd). Views filter with `app.inScope`; `all_projects` / `-A` widens them. `app.dir` is the caller's working folder and is used to capture git state for checkpoints.

**Config** (`src/config.zig`, CLI in `src/cfgcmd.zig`): a JSON `Value` with `accounts`, `teams`, `profiles` and `notifiers`. A profile is resolved into a flat `config.Effective`. v1 configs are migrated on load. Users edit it only through the CLI (`ztask account|team|profile|notify|config set`).

**Notifications** (`src/notify.zig`): status changes map to `Event`s (`Event.fromStatus`); `attention` comes from `notify: true` and `unfinished` from remind or session end. Each service (ntfy/telegram/slack) is an `Adapter` variant that only builds an HTTP `Request` from a `Message`; adding a service = a new variant + its `request`. `dispatch` sends to all notifiers concurrently with an 8 s timeout and never fails the command. Secrets are never stored: the config holds env-var names (`*_env`), which are resolved at send time.

**Worker** (`src/worker.zig`): `ztask worker --stores <dir>` runs on an always-on box that other computers push their stores to (`<name>.git` + checkout `<name>/`). While a computer is offline it sends `offline` notifications about due jobs and stale tasks; it never runs jobs or writes to the watched stores. Online = `refs/ztask/alive` (pushed with `main` by `worker.beat` every 5 minutes from the tick when config `heartbeat` names a git remote) or `main` changed, timed by the worker's clock. State: `run/worker.json` in the worker's own store. It is resident, so each pass gets its own arena.

**Inbox** (`src/inbox.zig`): with config `inbox` naming a git remote, the tick applies orders a task board left in `refs/ztask/inbox` (a JSON blob) through `cmd.update` / `cmd.create`, as `templates.by_board` ("lab"), then pushes. The computer stays its store's only writer, so histories never conflict. The `inbox` log events are both the applied-once record and the board's answer: keep their format in step with labctl's `tasks_orders.go`.

**Threads**: `Message.thread` names what a notification is about and `alert` whether an update makes a sound; templates set both, only the gopush adapter uses them (inside the ciphertext, suffixed with the device id because computers share a topic and each has its own T-1).

**Monday is read-only.** `scraper/monday-scrape.ts` (Playwright, run with Node ≥ 22.18 type stripping) is embedded in the binary through anonymous imports in `build.zig` (`src/assets.zig`) and written to `<store>/scripts/`. `scrape` writes a request file, runs the scraper, and `ingest` applies the snapshot to each task's `monday` section. The selectors and board fields come from `scraper/selectors/monday.json`, with a profile's layout merged over it. Never add code that writes to Monday.

## Agent-facing docs

Tool behaviour is described in several places. When tools or the agent loop change, update all of them: `skills/ztask/SKILL.md` (embedded as `assets.skill_md`, shipped by the plugins), `integrations/AGENTS.md`, `GEMINI.md` (these three share the same body), the `instructions` string and tool descriptions in `src/mcp.zig`, and `README.md`.

## Releases

The version lives in `build.zig.zon`, `gemini-extension.json`, `.claude-plugin/plugin.json` and `.codex-plugin/plugin.json`. Use `scripts/set-version.sh <ver>`; don't edit them by hand. The `release.yml` workflow (`gh workflow run release.yml -f version=1.2.3`) runs it, commits to `main`, tags, cross-compiles and publishes the release (with an Arch `PKGBUILD`).
