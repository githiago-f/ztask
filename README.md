# ztask

A local, git-friendly task manager that coding agents (Claude Code, Gemini CLI, Codex,
DeepSeek-based harnesses, …) use to keep you up to date with **what they plan to do** and
**what they are doing right now**. It is one Zig binary that works as both a CLI and an MCP
server over stdio.

Monday.com is a **read-only** source: a Playwright (TypeScript) scraper reads the
description and updates of the Monday items your tasks are linked to. ztask never writes
to Monday. Monday already offers its own remote MCP server for that.

## How it stores data

All projects share **one global store**: `~/.ztask` (`%USERPROFILE%\.ztask` on Windows), or
the folder given by `--home` / `$ZTASK_HOME`. ztask creates it on first use as its own **git
repository** and commits after every change, e.g. `[notes-mcp] T-3 status: todo -> in_progress`.

```
~/.ztask/
  config.json        accounts / teams / profiles (edited with the CLI, see below)
  state.json         current task per project, last scrape
  tasks/T-1.json     one file per task: fields, project, read-only "monday" section
  log.jsonl          append-only log: create/status/note/plan/scrape… with who did it
  scripts/           Playwright scraper
  snapshots/         raw scraper output        (git-ignored)
  browser-profile/   scraper's browser logins (git-ignored)
```

Every task belongs to a **project**. By default that's the name of the git root folder you
(or the agent) are working in. `--project <name>` or `$ZTASK_PROJECT` sets it explicitly.
Views (`list`, `filter`, `search`, `now`, `history`, `scrape`) show only the current project;
`-A` / `--all-projects` (`all_projects: true` over MCP) shows every project. Each project has its
own current task. `ztask projects` lists them all.

Task ids are global (`T-1`, `T-2`, …). If you sync the store between machines, git merges it
well: the log is re-sorted by time on read, and new ids come from the existing files rather
than a counter.

Moving from the old per-repo layout: run `ztask migrate` (or `ztask migrate <path/to/.ztask>`)
inside the repo. Its tasks and log are imported into the store under that repo's project, and
the old folder is left as is.

## Install

**Linux** (Arch and any other distro, x86_64 or aarch64):

```sh
curl -fsSL https://raw.githubusercontent.com/githiago-f/ztask/main/install.sh | bash
```

- **Arch Linux** (and derivatives with `makepkg`): it downloads the release's `PKGBUILD` and
  installs the `ztask-bin` package with `makepkg -si`. Run it as your normal user; pacman asks for
  sudo. Remove it with `sudo pacman -R ztask-bin`.
- **Other distros**: it downloads the static binary, checks it against `SHA256SUMS.txt`, and
  installs it to `~/.local/bin/ztask` (`/usr/local/bin` as root, or set `PREFIX=/opt/ztask`).

A specific version: `curl -fsSL .../install.sh | bash -s -- v0.1.0`. To read the script before
running it, see [`install.sh`](install.sh).

Prefer doing it by hand on Arch:

```sh
mkdir ztask && cd ztask
curl -fsSLO https://github.com/githiago-f/ztask/releases/latest/download/PKGBUILD
makepkg -si
```

**Windows**: download `ztask-<version>-windows-x86_64.exe` from the
[latest release](https://github.com/githiago-f/ztask/releases/latest), rename it to `ztask.exe`
and put it in a folder on your `PATH`. The `.zip` has the same binary plus the skills and
integration files.

## Quick start

```sh
zig build -Doptimize=ReleaseSafe            # -> zig-out/bin/ztask (or grab a release)
cd your-project                              # project = this repo's name
ztask create "Fix login bug" -p high --monday https://<acct>.monday.com/boards/<id>/pulses/<item>
ztask start 1
ztask note "root cause: refresh token race"
ztask plan "add a regression test"
ztask now                                    # doing now / planned / blocked / recent
```

## Configuration: accounts, teams, profiles

All settings live in `.ztask/config.json`, and you set them from the CLI, never by hand:

```sh
ztask account add acme --url https://acme.monday.com --user "Your Name"   # [--token-env MONDAY_TOKEN_ACME]
ztask team add platform --account acme --boards https://acme.monday.com/boards/123 --members "Ana,Bob"
ztask profile add work --team platform --mode persistent                  # account is taken from the team
ztask profile add personal --account acme --board https://acme.monday.com/boards/7 --mode cdp
ztask profile use work
ztask profile list            # * marks the active profile
ztask --profile personal scrape        # one-off override (or ZTASK_PROFILE=personal)
ztask config                  # resolved profile + the whole file
ztask config set profiles.work.selectors.update ".post-component"   # any key, dotted path
ztask config unset profiles.work.selectors.update
```

- **account**: a Monday account. It has the URL, your name as Monday shows it (used to pick
  "my" items), and the env var that holds an API token.
- **team**: belongs to an account and lists its boards and members.
- **profile**: picks an account, an optional team and an optional board override. It also holds
  browser settings (`persistent` or `cdp`) and CSS selector overrides. Every profile keeps its
  own browser login in `.ztask/browser-profile/<profile>`.

The board a profile uses is its `board_url`, or else the team's first board. Your name is the
profile's `user`, or else the account's. `ztask config set` reads values as JSON when they look
like JSON (`true`, `3`, `["a"]`). Quote them to force a string: `'"true"'`.
`ztask init --board <url> --user <name>` creates an account and a `default` profile in one step.
Configs from older versions are migrated automatically.

## Notifications (ntfy, Telegram, Slack)

Major changes are pushed to every configured notifier: a task's status becoming
`in_progress`, `done`, `blocked` or `cancelled`. Notes, plans and field edits are only
logged, unless the agent sets `notify: true` on an `update_task` note (CLI: `--notify`).
That sends an `attention` event, meant for "you need to do or decide something".

Each service is an adapter (`src/notify.zig`) that turns the same message into its own
HTTP request. Secrets stay in environment variables. The config stores only their names,
and they are read wherever ztask runs, so for the MCP server set them in the MCP client's
`env` block.

```sh
# ntfy: no account; subscribe to the topic in the ntfy app (pick a hard-to-guess name)
ztask notify add phone --type ntfy --url https://ntfy.sh/<topic> [--token-env NTFY_TOKEN]
# Telegram: create a bot with @BotFather, message it once, get chat.id from
# https://api.telegram.org/bot<token>/getUpdates
ztask notify add me --type telegram --token-env ZTASK_TELEGRAM_TOKEN --chat <chat id>
# Slack: create an app with an incoming webhook (step by step: integrations/slack/README.md)
ztask notify add team --type slack --webhook-env ZTASK_SLACK_WEBHOOK --events blocked,attention

ztask notify list            # shows whether each one is ready (secret present)
ztask notify test [<name>]   # sends a test message, reports each result
ztask notify set phone --enabled false
ztask notify rm team
```

`--events` picks from `started,done,blocked,cancelled,attention` (default: all but
`cancelled`). Step-by-step Slack setup: [integrations/slack/README.md](integrations/slack/README.md).
Notifiers are sent to in parallel and time out after 8 s. A failure prints a
warning and never fails the task update.

## Commands and MCP tools

| MCP tool        | CLI                                  | What it does |
|-----------------|--------------------------------------|--------------|
| `list_tasks`    | `list [--all]`                       | open tasks |
| `filter_tasks`  | `filter -s todo,planned -p high --tag x --linked` | filter by fields |
| `search_tasks`  | `search <words>`                     | titles, descriptions, notes, Monday description/updates |
| `get_task`      | `show <task>`                        | details, Monday info, log |
| `now_tasks`     | `now`                                | the "keep me up to date" briefing |
| `create_task`   | `create <title> [-d -s -p --tags --monday]` | new local task |
| `update_task`   | `update <task> [-s --title -d -p --tags --monday --note --plan --notify]`, `start`, `note`, `plan`, `block`, `done` | change fields, log progress |
| `scrape_remote` | `scrape [<task>] [--import]`         | read-only refresh of linked Monday items |
| `draft_update`  | `draft-update <task>`                | text for your next Monday update |
| `task_history`  | `history [<task>] [-n N]`            | log |
| `init_tasks`    | `init`                               | create `.ztask/` |

Statuses: `todo`, `planned`, `in_progress` (sets the current task), `blocked`, `done`, `cancelled`.
A `<task>` can be `T-3`, `3`, a Monday item id, or a unique part of the title. If you leave it out, the current task is used.

## Monday scraping (read-only)

```sh
ztask setup        # npm install in .ztask/scripts + Playwright chromium (needs Node >= 22.18)
ztask scrape       # refresh description + updates for every open linked task
ztask scrape --import   # also create local tasks for board items assigned to you
```

Browser mode (per profile: `ztask profile set <name> --mode ...`):

- `persistent` (default): opens a real browser window that keeps its profile in
  `.ztask/browser-profile`. You log in once.
- `cdp`: attaches to **your** running Chrome/Edge (start it with
  `--remote-debugging-port=9222`) and reuses your Monday session in a new tab.

If the account's token env var (default `$MONDAY_API_TOKEN`) is set, read-only GraphQL queries
replace the browser. This is the most reliable mode.

### What is read: the layout file

Where the scraper looks, and which board columns it keeps, comes from a JSON layout file:
`scripts/selectors/monday.json` (the default, shipped with ztask) with a profile's own file
merged over it. Create yours from the default and point the profile at it in one step:

```sh
ztask profile set work --selectors selectors/work.json   # created in ~/.ztask from the default
```

Edit only what differs on your boards. Your `selectors` replace the default per key and your
`fields` per name; `match_user_in`, `empty_values` and `value_cleanup` replace the default list.

- `selectors`: CSS selectors for rows, cells, updates, the item title, and so on. Each one is a
  comma-separated list, tried in order.
- `fields`: board columns to read from each row, found by column id (`col-identifier-<id>`) or
  column title (`*` is a wildcard). `strip_color` drops the color word of status cells, and `map`
  rewrites values (for example `"Crítico": "critical"`). `status` and `priority` feed the task:
  an imported task takes the Monday priority, and a task without a priority gets it on refresh.
  Every other field (assignee, timeline, your own columns) is kept under `monday.fields` and shown
  by `ztask show`.
- `match_user_in`: the fields searched for your name (whole words, case-insensitive) when
  importing "my" items.

If a scrape returns empty descriptions or updates, run `ztask scrape --debug`. It saves
`snapshots/debug/item.html` and `item.png`, so you can fix the selectors in your layout file.
Inline `profiles.<name>.selectors.<key>` overrides still work and take precedence.

## Agent plugins

Every agent talks to the same binary: `ztask mcp` is an MCP server over stdio (newline-delimited
JSON-RPC 2.0 on stdin/stdout, logs on stderr). The skill (`skills/ztask/SKILL.md`, or
`integrations/AGENTS.md` for agents without skills) tells the model *when* to use it.

**Install the `ztask` binary first** (see [Install](#install)): every plugin below starts
`ztask mcp` from your `PATH`.

### Claude Code

This repo is a Claude Code plugin marketplace. The plugin bundles the MCP server and the skill:

```sh
claude plugin marketplace add githiago-f/ztask
claude plugin install ztask@ztask
```

Or inside a session: `/plugin marketplace add githiago-f/ztask`, then `/plugin install ztask@ztask`.
Update with `claude plugin marketplace update ztask && claude plugin update ztask@ztask`.

Without the plugin: `claude mcp add --scope user ztask -- ztask mcp` and
`ztask install-skill ~/.claude/skills`.

### Codex CLI

This repo is also a Codex plugin marketplace (MCP server + skill):

```sh
codex plugin marketplace add githiago-f/ztask
codex plugin add ztask@ztask
```

Update with `codex plugin marketplace upgrade ztask`. Without the plugin:
`codex mcp add ztask -- ztask mcp` and `ztask install-skill ~/.codex/skills`.

### Gemini CLI

The repo is a Gemini CLI extension (MCP server + `GEMINI.md` context):

```sh
gemini extensions install https://github.com/githiago-f/ztask
```

Update with `gemini extensions update ztask`. Or merge
[`integrations/gemini.settings.json`](integrations/gemini.settings.json) into `~/.gemini/settings.json`.

### opencode

Add the server to `~/.config/opencode/opencode.json` (or a project `opencode.json`):

```json
{
  "$schema": "https://opencode.ai/config.json",
  "mcp": {
    "ztask": { "type": "local", "command": ["ztask", "mcp"], "enabled": true }
  }
}
```

Then install the skill: `ztask install-skill .opencode/skills` in a project. opencode also reads
`.claude/skills` and `.agents/skills`, so a skill installed for Claude Code works here too.

### Cursor (editor and `cursor-agent`)

Add to `~/.cursor/mcp.json` (all projects) or `.cursor/mcp.json` (one project):

```json
{
  "mcpServers": {
    "ztask": { "command": "ztask", "args": ["mcp"] }
  }
}
```

Copy [`integrations/AGENTS.md`](integrations/AGENTS.md) into the project root (or merge it into
your `AGENTS.md`) so the agent knows when to use the tools.

### DeepSeek

DeepSeek models run inside a harness, so set ztask up in that harness: opencode, Cline, Roo
Code, Continue, Goose, or any other MCP client configured with a DeepSeek model. If the harness has
no MCP support, give the model `integrations/AGENTS.md` and let it run the `ztask` CLI through its
shell tool. Every MCP tool has a CLI equivalent.

### Others (Windsurf, Cline, VS Code / Copilot, Zed, …)

Most clients take the same `mcpServers` JSON as Cursor
([`integrations/generic.mcp.json`](integrations/generic.mcp.json)); put it in the client's MCP
config file (Windsurf: `~/.codeium/windsurf/mcp_config.json`). VS Code uses `.vscode/mcp.json`
with a `servers` key: `{"servers": {"ztask": {"type": "stdio", "command": "ztask", "args": ["mcp"]}}}`.
Add `integrations/AGENTS.md` (or the skill) as the agent's context.

Start the server elsewhere than the project folder? Pass `--dir <folder>` or `--project <name>`
(e.g. `"args": ["mcp", "--project", "myapp"]`), or set `ZTASK_PROJECT`. More details:
[integrations/](integrations/README.md).

## Releases

Start a release from GitHub: **Actions > release > Run workflow**, version `1.2.3`, or from a shell:

```sh
gh workflow run release.yml -f version=1.2.3
```

The workflow (`.github/workflows/release.yml`) runs `scripts/set-version.sh`, which writes the
version into `build.zig.zon`, `gemini-extension.json`, `.claude-plugin/plugin.json` and
`.codex-plugin/plugin.json`. It commits that to `main` (so plugin marketplaces see the new version)
and tags `v1.2.3`. Then it cross-compiles Linux (x86_64/aarch64, static musl) and Windows
(x86_64/aarch64) builds with Zig and publishes a GitHub release with the archives, the Windows
`.exe` files, an Arch `PKGBUILD` and SHA256 checksums.

Pushing a `v*` tag yourself also works: it builds from that tag and commits the version bump to
`main` afterwards.

Building from source requires Zig 0.17.1.

## License

MIT. See [LICENSE](LICENSE).
