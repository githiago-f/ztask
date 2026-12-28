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
  checkpoints/       handoffs: CP-1.json, … (see Handoffs below)
  schedules/         scheduled jobs: <name>.json (see Schedules)
  handoffs/          handoffs for managers: H-1.json, …
  run/               this machine's schedule state and job logs (git-ignored)
  scripts/           Playwright scraper
  snapshots/         raw scraper output        (git-ignored)
  browser-profile/   scraper's browser logins (git-ignored)
```

Every task belongs to a **project**. By default that's the name of the git repo you (or the
agent) are working in. Every **worktree** of a repo is the same project: a linked worktree in
`../app-feat` counts as `app`, so there is nothing to set up per worktree. `--project <name>` or `$ZTASK_PROJECT` sets it explicitly.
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

**Update** (Linux, any distro): run the same command again. It installs the latest release over
the old one (on Arch it upgrades the `ztask-bin` package) and stops early if you are already up
to date:

```sh
curl -fsSL https://raw.githubusercontent.com/githiago-f/ztask/main/install.sh | bash
ztask version
```

`FORCE=1` reinstalls the same version: `curl -fsSL .../install.sh | FORCE=1 bash`. Restart your
agent afterwards (or reconnect its MCP server) so it runs the new `ztask mcp`.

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

## Notifications (gopush, ntfy, Telegram, Slack)

Major changes are pushed to every configured notifier: a task's status becoming
`in_progress`, `done`, `blocked` or `cancelled`. Notes, plans and field edits are only
logged, unless the agent sets `notify: true` on an `update_task` note (CLI: `--notify`).
That sends an `attention` event, meant for "you need to do or decide something".

Every notification follows a fixed template, so each kind always looks the same: a title, then
one line per fact with an icon. Agents do not write notifications; the only text an agent
writes that reaches you is a manager handoff and a `--notify` note.

```
T-14 BLOCKED · notes-mcp              guard: FAILED
📋 task: Notifications via Slack       🏁 result: exit 1
📝 reason: need a bot token            📜 script: ./guard.sh --check
📁 repository: notes-mcp               📁 repository: dash
🌳 worktree: /src/notes-mcp-slack      🌳 worktree: /src/dash
🌿 branch: feat/slack                  🌿 branch: main
👤 by: claude-code                     🔁 runs: */15 * * * * · 96×/day · run #12
                                       💬 output: rollback needed
```

**One notification per subject.** With gopush, everything about a task is one notification: a
change takes the place of the one before, silently, and the earlier ones stay folded under it in
the app. Only what needs you makes a sound again: blocked, needs you, a failed job, a reminder,
a digest. A scheduled job, a handoff and an offline computer have one each too. The other services
cannot update a message this way and get a new one each time.

Each service is an adapter (`src/notify.zig`) that turns the same message into its own
HTTP request. Secrets stay in environment variables. The config stores only their names,
and they are read wherever ztask runs, so for the MCP server set them in the MCP client's
`env` block.

```sh
# gopush (self-hosted, end-to-end encrypted, push to the gopush app on your phone): create the
# topic with the gopush CLI first (`gopush --server https://<host> create ztask`); ztask reads
# that device's key and the topic key from the CLI's state file. --ca-file trusts only that CA
# for the server (a home lab's own CA) instead of the system store.
ztask notify add phone --type gopush --server https://192.168.1.10 --topic ztask \
  --identity-file ~/.gopush/topics/ztask.json --ca-file ~/lab-push-ca.pem
# ntfy: no account; subscribe to the topic in the ntfy app (pick a hard-to-guess name)
ztask notify add phone --type ntfy --url https://ntfy.sh/<topic> [--token-env NTFY_TOKEN]
# Telegram: create a bot with @BotFather, message it once, get chat.id from
# https://api.telegram.org/bot<token>/getUpdates
ztask notify add me --type telegram --token-env ZTASK_TELEGRAM_TOKEN --chat <chat id>
# Slack: create an app with an incoming webhook (step by step: integrations/slack/README.md)
ztask notify add team --type slack --webhook-env ZTASK_SLACK_WEBHOOK --events blocked,attention

ztask notify list            # shows whether each one is ready (secret present), sends today
ztask notify show phone      # the stored entry
ztask notify test [<name>]   # sends a test message, reports each result
ztask notify set phone --enabled false
ztask notify set phone --max-per-day 200   # ntfy.sh limits requests a day; 0 = no cap
ztask notify rm team
```

`--events` picks from `started,done,blocked,cancelled,attention,unfinished,schedule,missed,handoff,offline`
(default: all but `cancelled`). A notifier created with an explicit `--events` list does not get
events added later (`unfinished`, `schedule`, `missed`, `handoff`, `offline`) until you add them. Step-by-step Slack setup: [integrations/slack/README.md](integrations/slack/README.md).
Notifiers are sent to in parallel and time out after 8 s. A failure prints a
warning and never fails the task update. With `--max-per-day`, sends past the cap are skipped
(with a warning) until the next UTC day; the counts are per machine, in `run/notify.json`.

### Decisions

When the user decides something, the agent logs it as a note that starts with `Decisão:` or
`Decision:` (`ztask note "Decisão: usar AAAA-MM-DD como template de data"`). ztask stamps it in
local time, `[14:03:22 2026-12-11] Decisão: ...`, and `resume` (`resume_task`) lists every
decision of the task first, oldest first, so whoever continues knows exactly what was decided.

### Unfinished work

ztask tells you when work is left open, two ways:

- **When an agent session ends.** When the MCP client disconnects, ztask looks at the tasks that
  session touched. If any is still `in_progress`, `planned` or `blocked`, it writes an automatic
  checkpoint for the in-progress ones (when there was progress since the last checkpoint) and
  pushes one `unfinished` message listing them, with each task's next step and the command to
  resume it. Turn it down with `ztask config set session_end checkpoint` (checkpoint, no push)
  or `ztask config set session_end off`.
- **On a schedule, or from an agent hook.** `ztask remind` pushes the open `in_progress` and
  `blocked` tasks of the project (`-A` for every project). `--stale 2h` skips tasks with activity
  in the last two hours, `--dry-run` only prints, and `--no-checkpoint` skips the automatic
  checkpoints. Each task is reminded once until it changes again (`--force` overrides), so
  running it often is safe:

  ```sh
  # crontab -e: every hour on weekdays, everything open and quiet for 2 hours
  0 9-19 * * 1-5  ZTASK_TELEGRAM_TOKEN=... ztask -A remind --stale 2h
  ```

## Uncommitted work (git scan)

ztask also finds work you left uncommitted, without any agent involved. It remembers every git
repo it is used in (any CLI command, or an agent's MCP session), so it needs no setup per repo.
To also cover repos you never used it in, list the folders that hold them:

```sh
ztask config set scan_roots '["~/projects"]'   # the folder itself and its direct children
ztask scan                  # git status of every worktree of every known repo
ztask scan --add ../app     # watch that repo from now on
```

For each working tree with uncommitted changes (the main one and every linked worktree), `scan`
keeps one task in the repo's project, titled `Uncommitted changes in app (feat, worktree
app-feat)` and tagged `uncommitted`. It lists the changed files and closes itself once the tree
is clean. Cancel it while the tree is still dirty, and the scan leaves that tree alone until it
is clean again.

### Stale work: one reminder a day

With the schedule timer installed (`ztask schedule install`), ztask scans every 15 minutes. It
sends you **at most one reminder a day** listing everything stale, meaning nothing has happened
to it for 2 hours:

- every uncommitted tree that nobody is working on (no ztask activity in that project lately);
- tasks **you** mark with `--remind daily`. Other tasks are never part of it.

Only you decide that something is worth more noise. A task marked `urgent` is also nagged
every hour while it stays stale. `off` keeps any task out, uncommitted trees included:

```sh
ztask update T-12 --remind daily     # include it in the daily stale reminder
ztask update T-12 --remind urgent    # also nag me every hour while it is stale
ztask update T-12 --remind off       # never remind me about it
ztask update T-12 --remind default   # back to normal (uncommitted trees: daily, others: none)
```

```sh
ztask config set scan_stale 4h      # idle time before something counts as stale (default 2h)
ztask config set remind_every 24h   # time between stale reminders (default 24h)
ztask config set urgent_every 2h    # how often urgent tasks are nagged (default 1h)
ztask config set scan_every 30      # minutes between automatic scans (default 15)
ztask config set scan off           # no automatic scans (ztask scan still works)
```

`ztask scan` prints what is stale and when the next reminder goes out. `--push` sends it right away, `--stale 30m` overrides the idle time and `--dry-run`
only prints. Agents call it as the `scan_repos` tool. The list of known repos and the scan's
state live in `run/scan.json`. They are machine-local, so they are not committed.

## Handoffs (checkpoints)

A checkpoint is a handoff note for the next agent, or for your own next session: where a task
stands, how to take off from there, which files to read first, and the git branch, commit and
uncommitted files at that moment (captured automatically from the folder you work in).

```sh
ztask checkpoint "parser done; error recovery half written in src/parse.zig" \
  --next "finish recover(); run zig build test; then wire it into main" --files src/parse.zig
ztask resume T-3        # latest checkpoint, git state compared to now, what was logged since
ztask checkpoints [T-3] # list them
ztask checkpoints show CP-4 | rm CP-4 | set CP-4 --next "..."
```

`summary` and `next` default to the task's last note and plan. Agents use `checkpoint_task`
before they stop and `resume_task` when they pick work up, so Claude Code can hand a task to
Codex or Gemini and the other way round. `ztask now` and `ztask show` show each task's latest
checkpoint. Checkpoints live in `checkpoints/CP-<n>.json` in the store and are committed like
everything else.

## Schedules (works across WSL restarts)

`ztask schedule` runs jobs at set local times: the pending-task digest (only the titles), or any
shell command. Nothing stays resident. A systemd user timer runs `ztask schedule tick` every
minute and about 20 s after boot, and each tick works out what came due since the job last ran.
When the machine (or WSL) was off, a missed job is **made up once** when it is back, and you
get a `missed` notification listing every run that was lost.

**A command is silent by default.** ztask does not push "done" after each run of a `--run`
job: a script that has something to tell you sends its own message. Ask for pushes with
`--notify-on failure` (only when it fails) or `--notify-on always`. A digest is always pushed,
since that is its point. Runs of silent jobs missed while the machine was off are logged, not
pushed. `schedule list` shows how often each job runs (`96×/day`) and its notify setting.

```sh
ztask schedule add digest --at "daily 09:00" --digest          # pending task titles, every day
ztask schedule add pr --at "mon 09:00" --dir ~/projects/api \
  --run './scripts/open-weekly-pr.sh'                          # e.g. gh pr create ...
ztask schedule add call --at "2026-12-01 14:00" --run 'echo prepare the call'   # one-off
ztask schedule install       # write + enable the systemd user timer (once)
ztask schedule list          # next/last run, time zone, whether the timer is installed
ztask schedule run pr        # run it now, by hand
ztask schedule show pr
ztask schedule set pr --at "tue 09:00" --notify-on failure   # change only what is given
ztask schedule disable|enable|rm pr
```

`--at` takes `HH:MM`, `daily|weekdays|weekends|mon,wed,fri HH:MM`, `YYYY-MM-DD HH:MM` (once),
`@hourly`/`@daily`/`@weekly`/`@monthly`, or a 5-field cron line. Times are local: `config set
timezone <IANA name>` overrides `$TZ` / `/etc/localtime`. `--no-catch-up` only reports a missed
run instead of making it up, and `--once` removes the job after it runs. Commands run with
`sh -c` in `--dir` (default: the current folder). Their output goes to
`<store>/run/logs/<name>.log`, and its last lines are sent with the result. They also get
`ZTASK_SCHEDULE_DUE`, `ZTASK_SCHEDULE_LATE` (`1` when made up) and `ZTASK_SCHEDULE_MISSED`.

The timer runs without your shell environment. Put secrets that notifiers or jobs read from env
vars in `~/.config/ztask/env` (`KEY=value` lines). `install` copies your current `PATH` into
the unit, so rerun it after you install new tools. Logs: `journalctl --user -u ztask-schedule`.
On WSL, systemd must be on (`[boot] systemd=true` in `/etc/wsl.conf`). Without systemd, `install`
prints the crontab lines to use instead. Jobs live in `schedules/` in the store. Tick state is
per machine (`run/`, git-ignored).

## Worker: a box that watches while a computer is off

The schedule timer reminds you only while its computer is on. `ztask worker` covers the rest
from an always-on machine (a home server) that your computers push their stores to. While a
computer is online the worker says nothing, because that computer's own timer does. Once it has
been silent for 15 minutes, the worker sends you:

- **jobs that came due** there, and whether they run when it is back or are skipped. Jobs with
  `--notify-on never` are left out, and so are silent commands that run more than 4 times a day;
- **stale work**, by the same rules as `ztask scan`: one reminder a day, starting `remind_every`
  after the computer was last seen, and `urgent` tasks every `urgent_every`.

```
🔌 work offline · 1 job due · 1 stale
• digest: due Mon 2026-12-14 09:00 → runs when it is back
• app [in_progress] Fix login, untouched for 2d (T-12)

💤 last seen: Sun 2026-12-13 18:02 (26h ago)
```

It only notifies. It never runs a job and never writes to a store it watches.

**On the box**, keep one folder with, per computer, a bare repo `<name>.git` and a checkout of
its `main` in `<name>/` (a `post-receive` hook can do the checkout). The worker has its own store
for its notifiers and state:

```sh
export ZTASK_HOME=~/ztask-worker
ztask notify add phone --type gopush --server https://192.168.1.10 --topic ztask \
  --identity-file ~/.gopush/topics/ztask.json --ca-file ~/lab-push-ca.pem
ztask config set timezone America/Sao_Paulo   # for stores that do not set their own
ztask worker --stores ~/stores --dry-run      # what it sees now; sends nothing
ztask worker --stores ~/stores                # stays running (a service or container), or:
# * * * * * ZTASK_HOME=$HOME/ztask-worker ztask worker --stores $HOME/stores --once
```

**On each computer**, with the schedule timer installed and a git remote in `~/.ztask` that
points to its repo on the box:

```sh
ztask config set heartbeat lab    # the remote's name; `off` stops it
```

Every 5 minutes the timer then pushes the store's commits to `main` there (fast-forward only)
and a timestamp to `refs/ztask/alive`. It needs no more access than the push it already has. A store that never sent a
heartbeat is not watched. `ztask config set offline_after 30m` on the box changes the 15 minutes.
A job that runs longer than that holds up the timer, so its computer looks offline until it ends.

### Changing tasks from the box

A task board on the box (such as [labctl](https://github.com/githiago-f/labctl)'s tasks tab) can
change this computer's tasks without writing to its store: it leaves orders in
`refs/ztask/inbox` of the same repo, and the schedule timer applies them within a minute.

```sh
ztask config set inbox lab    # the remote's name; `off` stops it (the default)
```

An order can create a task or change its title, description, status, priority, or add a note, a
decision or a plan. It cannot run anything, touch schedules or change the configuration. Each is
applied once, logged as `lab`, and answered in the log (`inbox` events: ok, or refused and why).
When the box cannot be reached the timer tries again every 5 minutes. Turn it on only if you
trust whoever can write to that repo.

## Handoffs for managers

A manager handoff is the message you forward to your manager about a task: a proposal, or
where work stands. You or an agent write it, ztask keeps it, and **when you are back at work**
it pushes it to you, ready to copy. "Back" is the first tick after the machine was away for
30 minutes or more, or the first tick of the day from `handoff_at` (default `09:00`) on.

```sh
ztask manager add -t T-12 --to PO \
  --intro 'queria propor uma tarefa que saiu da call "BO 1": criar um contrato validado entre os eventos da fila e o projeto-a' \
  --why 'hoje o projeto aceita qualquer mensagem dos producers sem conferir o formato. ...' \
  --how 'Um schema (zod) para cada tipo de evento; A validação fica na entrada da fila; ...' \
  --outcome 'erros de formato aparecem na hora e com a origem identificada.'
ztask manager list [--all]   # pending (and sent) handoffs
ztask manager show H-1       # the text as PO will read it
ztask manager send [H-1]     # push now instead of waiting
ztask manager set H-1 --to Samuel --outcome "..." [--pending]   # edit; --pending sends it again
```

It is rendered as `<to>, <intro>`, then `Por que importa: …`, then `Como pretendemos fazer:`
with the `--how` steps numbered (separate them with `;` or newlines), then `Resultado esperado:
…`. `--text` stores a message you wrote whole. `config set handoff_labels.why "Why it matters"`
(and `.how`, `.outcome`) changes the labels. Agents use the `manager_handoff` tool.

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
| `checkpoint_task` | `checkpoint [-t <task>] [<summary>] [--next ..] [--files a,b]` | record a handoff |
| `resume_task`   | `resume [<task>]`                    | read the latest handoff and what happened since |
| `list_checkpoints` | `checkpoints [<task>]`, `checkpoints show <CP-n>` | list handoffs, show one (`id`) |
| `update_checkpoint` | `checkpoints set <CP-n> [--summary --next --files]` | correct a checkpoint |
| `remove_checkpoint` | `checkpoints rm <CP-n>`         | delete a checkpoint |
| -               | `remind [--stale 2h] [--force] [--dry-run] [--no-checkpoint]` | push open work to your notifiers |
| `scan_repos`    | `scan [--push] [--stale 2h] [--dry-run] [--add <folder>]` | uncommitted changes in every worktree of known repos: one task each, reminders |
| -               | `scan repos`, `scan forget <folder>` | the watched repos, stop watching one |
| `digest_tasks`  | `digest [--push]`                    | pending task titles now; `--push` sends them |
| `run_schedule`  | `schedule run <name>`                | run a job now (pushed per its notify setting) |
| `send_handoff`  | `manager send [<id>]`                | push a manager handoff now |
| `add_schedule`  | `schedule add <name> --at "<when>" (--digest \| --run "<cmd>") [--dir] [--once] [--no-catch-up] [--notify-on never\|failure\|always]` | run a job at set times, made up after downtime |
| `update_schedule` | `schedule set <name> [--at --run --dir --notify-on --once\|--repeat --catch-up\|--no-catch-up --enabled]` | change a job |
| `list_schedules` | `schedule list`, `schedule show <name>` | jobs, how often they run, notify, next/last run, timer status |
| `remove_schedule` | `schedule rm <name>`               | delete a job |
| -               | `schedule enable\|disable <name>`, `schedule tick [--dry-run]`, `schedule install [--uninstall]` | run by hand, the timer's tick, set up the timer |
| -               | `worker --stores <folder> [--once] [--dry-run]` | on an always-on box: notify about due jobs and stale work of computers that are offline |
| `manager_handoff` | `manager add [-t <task>] --to <name> --intro .. --why .. --how "a; b" --outcome .. [--text ..]` | save a handoff for your manager |
| `list_handoffs` | `manager list [--all]`, `manager show <id>` | pending handoffs, one's text |
| `update_handoff` | `manager set <id> [--to --intro --why --how --outcome --text -t --pending]` | change a handoff |
| `remove_handoff` | `manager rm <id>`                    | delete a handoff |
| -               | `notify add\|set\|show\|list\|rm\|test` | notifiers (CLI only: they hold your config) |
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
