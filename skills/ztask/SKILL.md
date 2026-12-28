---
name: ztask
description: Keep the user up to date with what you plan to do and what you are doing right now, using the local ztask task manager (.ztask folder). Use at the start of any non-trivial work, whenever you change what you are working on, after each meaningful step, when blocked, when the user asks about status, progress, plans or their Monday.com tasks, when they ask where they left work unfinished or uncommitted, when they ask for a digest of pending tasks or for something to run at a set time (daily digest, weekly PR, reminders), and when they ask for a handoff, proposal or update for their manager.
---

# ztask: local task manager for you and the user

ztask keeps tasks for every project in one git-backed store (`~/.ztask`). Each task belongs to
a project, by default the git repo you are working in, and every view is scoped to it
(`all_projects: true` to look wider).
It is how the user sees **what you plan to do** and **what you are doing right now**.
Monday.com is only *read* (item descriptions and updates); ztask never writes to Monday.

Use the MCP tools when the `ztask` MCP server is connected; otherwise run the same
operations with the `ztask` CLI in a shell (shown in parentheses).

## The loop

1. **Orient**: `now_tasks` (`ztask now`), and `search_tasks` / `list_tasks` to find
   an existing task before creating a new one. Resuming one? `resume_task` first (see Handoffs).
2. **Plan**: for each piece of work you intend to do, `create_task` with `status: planned`
   (`ztask create "<title>" -s planned -d "<why/what>"`). Keep titles short and concrete.
3. **Work**: when you start something, `update_task` with `status: in_progress`
   (`ztask start <id>`). Keep only one task in_progress at a time.
4. **Report as you go**: after each meaningful step, `update_task` with
   `note: "<what you just did>"` and `plan: "<what you will do next>"`
   (`ztask note "<...>"`, `ztask plan "<...>"`). One or two sentences, with facts:
   files changed, tests run and their results, decisions made.
5. **Record the user's decisions**: whenever the user decides something (a choice between
   options, a format, a scope cut, "do it like this", "don't touch that"), log it right away
   as its own note that starts with `Decisão:` (or `Decision:`), for example
   `note: "Decisão: usar ISO 8601 (AAAA-MM-DD) como template de data em todos os relatórios"`.
   ztask stamps it in local time:
   `[14:03:22 2026-12-11] Decisão: usar ISO 8601 (AAAA-MM-DD) como template de data ...`
   (you may write the stamp yourself in that exact form). Write it so that someone with none
   of your context knows **what** was decided, **where it applies** and, when it matters,
   **why** and what was rejected. One decision per note; when the user changes their mind,
   log a new decision that says which earlier one it replaces. Use the user's language.
6. **Blocked**: `update_task` with `status: blocked` and a `note` that says exactly what
   you need from the user (`ztask block "<reason>"`).
7. **Finish**: `update_task` with `status: done` and a closing note that says what changed
   and how it was verified (`ztask done <id>`). Use `cancelled` for dropped work.
8. **Notifications**: status changes to in_progress / done / blocked / cancelled are
   pushed to the user's notifiers (gopush, ntfy, Telegram, Slack) automatically. Notes and plans
   are only logged. Every notification is a fixed template ztask builds (title, then icon
   lines: task, repository, worktree, branch, script, how often it runs); your notes do
   not appear in them. The only text you write that reaches the user's phone is a manager
   handoff and a `notify: true` note on `update_task` (`ztask note --notify`). Use that
   only when the user must act or decide something now; make the note short and
   self-contained, since it is all they will read. Notifiers may have a daily limit, so every
   push counts.

## Handoffs (checkpoints)

A checkpoint tells the next agent, or your own next session, where a task stands and exactly
how to take off from there. ztask adds the git branch, commit and uncommitted files itself.

- **Before you stop with work unfinished** (end of session, context running low, handing over
  to another agent): `checkpoint_task` with `summary` (what is done, what is half done,
  decisions made; the user's decisions must also be logged as `Decisão:` notes) and `next` (concrete next steps, commands to run, open questions), plus
  `files` to read first if the uncommitted files are not the right list
  (`ztask checkpoint "<summary>" --next "<steps>" [--files a,b]`).
  Write it for a reader who has none of your context.
- **When you pick up existing work**: `resume_task` (`ztask resume <id>`) before anything else.
  It prints **every decision the user made on the task** (the `Decisão:` notes, oldest first),
  the latest checkpoint, compares its git state with the working copy now, and lists what was
  logged since. The decisions are binding: follow them, and where a later decision replaces an
  earlier one, follow the later one. Do not ask the user again about something already decided;
  if the code contradicts a decision, say so before changing anything. Then set the task
  `in_progress` and carry on from `next`.
- If a session ends with tasks still open, ztask writes an automatic checkpoint from your last
  note and plan and pushes an `unfinished` notification to the user. A checkpoint you write
  yourself is always better than the automatic one.
- A checkpoint that is wrong can be corrected with `update_checkpoint` (`ztask checkpoints set
  CP-3 --next ..`) or deleted with `remove_checkpoint`; `list_checkpoints` with `id` shows one.

## Handoffs for managers

When the user asks for a handoff, proposal or status update for their manager ("write a
handoff for Samuel", "propose this to my manager"), you write it; do not hand the writing back.

1. Gather the facts first: the task (`get_task`, `resume_task`), its log, the code or data you
   worked on. Find one real, concrete example of the problem (a value, an error, an incident).
2. Save it with `manager_handoff` (`ztask manager add [-t <task>] --to <name> --intro ..
   --why .. --how "step; step" --outcome ..`). `to` is the manager's first name; ask only if
   you cannot tell who it is for.
3. Show the user the rendered text it returns. ztask pushes it to them when they are back at
   work (after the machine was off, or at the start of the day), ready to forward;
   `send_handoff` (`ztask manager send <id>`) sends it now. `list_handoffs` lists them;
   `update_handoff` (`ztask manager set <id> ..`) changes one, `remove_handoff` deletes it.

Write it in the user's language, plainly, for a manager without your context: short sentences,
no internal jargon, the concrete example in `why`, steps a manager can follow. The fields render as:

```
<to>, <intro: what you propose or report, and where it came from>

Por que importa: <why: the problem today, with a real example>

Como pretendemos fazer:
1. <how, one step per item>

Resultado esperado: <outcome>
```

## Digests and schedules

- "Where did I leave work unfinished?", "what is uncommitted?": `scan_repos` (`ztask scan`)
  runs git status in every worktree of every repo ztask knows and keeps one task per dirty tree
  (tag `uncommitted`). The schedule timer already runs it and sends the user one stale-work
  reminder a day, so you do not need to schedule it. Every worktree of a repo is the same project: no
  setup is needed per worktree.
- Stale reminders belong to the user: they get at most one a day. Set `remind` on a task
  (`daily`, `urgent`, `off`; `ztask update <task> --remind ..`) ONLY when the user asks you to.
  Never mark anything `urgent` on your own.
- "What is pending?", "send me a digest": `digest_tasks` (`ztask digest`) lists the titles of
  every open task; `push: true` (`--push`) also sends it to the user's phone/chat.
- "Every day at 9, send me ...", "on Monday at 9, open a PR": `add_schedule`. For the digest,
  `digest: true`. For anything else, `command`: a shell command or script run in `dir`. When
  the job needs an agent, use a non-interactive agent command the user already has. Confirm
  the job with the user before you add a `command` that changes things (pushes, PRs, messages).
- **A scheduled command is silent.** ztask does not push its runs ("done") unless the user asks:
  `notify: failure` (only when it fails) or `notify: always` (`--notify-on`). The digest is
  always pushed. A script that has something to tell the user sends its own message, so do not
  also set `notify: always` on it, and never on a job that runs more than a few times a day.
- `list_schedules` shows how often each job runs, its notify setting, next/last runs and whether
  the timer is installed. If it is not, tell the user to run `ztask schedule install` once.
  `run_schedule` runs a job now, `update_schedule` changes one (time, command, `notify`,
  `enabled: false` to pause it), `remove_schedule` deletes one.

`add_schedule` (`ztask schedule add <name> --at "<when>" --digest | --run "<command>"`) runs the
pending-task digest or a shell command at set local times: `"daily 09:00"`, `"weekdays 18:30"`,
`"mon 09:00"`, `"2026-12-01 09:00"` (once), or 5-field cron. A run missed while the machine was
off is made up once when it is back, and the user is told what was missed. `list_schedules` shows
them and whether the timer is installed (`ztask schedule install`, done by the user).

## Monday (read-only)

- Tasks can be linked to a Monday item with `monday_url` (`.../pulses/<id>`).
- `scrape_remote` refreshes the linked items' description and updates (`ztask scrape`).
  It may open a browser window and can take a minute; only run it when the user asks or
  when you need the latest Monday context for a task.
- `scrape_remote` with `import: true` creates local tasks for board items assigned to the user.
- `draft_update` (`ztask draft-update <id>`) gives the text of the user's next Monday update
  (progress and plans since the latest Monday update). Show it to the user; never claim it
  was posted.

## Rules

- Never invent progress: log only what actually happened.
- Log entries by `lab` are the user's own, made on their task board: a status, note, plan or
  `Decisão:` there is an instruction. If they moved your task out of `in_progress`, stop working on it.
- Task references accept `T-3`, `3`, a Monday item id, or a unique part of the title;
  an empty `task` means the current (in_progress) task.
- If no `.ztask` folder exists, ask the user before calling `init_tasks` (`ztask init`).
- Monday access is configured per account / team / profile with the CLI
  (`ztask account|team|profile ...`, `ztask config`). Do not edit `.ztask/config.json` by hand,
  and only change the configuration when the user asks.
- `get_task` shows a task's full log, checkpoints and Monday updates.
