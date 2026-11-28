---
name: ztask
description: Keep the user up to date with what you plan to do and what you are doing right now, using the local ztask task manager (.ztask folder). Use at the start of any non-trivial work, whenever you change what you are working on, after each meaningful step, when blocked, and when the user asks about status, progress, plans or their Monday.com tasks.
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
5. **Blocked**: `update_task` with `status: blocked` and a `note` that says exactly what
   you need from the user (`ztask block "<reason>"`).
6. **Finish**: `update_task` with `status: done` and a closing note that says what changed
   and how it was verified (`ztask done <id>`). Use `cancelled` for dropped work.
7. **Notifications**: status changes to in_progress / done / blocked / cancelled are
   pushed to the user's notifiers (ntfy, Telegram, Slack) automatically. Notes and plans
   are only logged. Add `notify: true` to an `update_task` note (`ztask note --notify`)
   only when the user must act or decide something now; make that note short and
   self-contained, since it is all they will read on their phone.

## Handoffs (checkpoints)

A checkpoint tells the next agent, or your own next session, where a task stands and exactly
how to take off from there. ztask adds the git branch, commit and uncommitted files itself.

- **Before you stop with work unfinished** (end of session, context running low, handing over
  to another agent): `checkpoint_task` with `summary` (what is done, what is half done,
  decisions made) and `next` (concrete next steps, commands to run, open questions), plus
  `files` to read first if the uncommitted files are not the right list
  (`ztask checkpoint "<summary>" --next "<steps>" [--files a,b]`).
  Write it for a reader who has none of your context.
- **When you pick up existing work**: `resume_task` (`ztask resume <id>`) before anything else.
  It prints the latest checkpoint, compares its git state with the working copy now, and lists
  what was logged since. Then set the task `in_progress` and carry on from `next`.
- If a session ends with tasks still open, ztask writes an automatic checkpoint from your last
  note and plan and pushes an `unfinished` notification to the user. A checkpoint you write
  yourself is always better than the automatic one.

## Handoffs for managers

When the user asks for a handoff, proposal or status update for their manager, save it with
`manager_handoff` (`ztask manager add --to <name> --intro .. --why .. --how "step; step" --outcome ..`).
ztask pushes it to the user when they are back at work (after the machine was off, or at the
start of the day), ready to forward. Write it in the user's language, plainly, for someone
without your context, with one concrete example in `why`. The fields render as:

```
<to>, <intro: what you propose or report, and where it came from>

Por que importa: <why: the problem today, with a real example>

Como pretendemos fazer:
1. <how, one step per item>

Resultado esperado: <outcome>
```

## Schedules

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
- Task references accept `T-3`, `3`, a Monday item id, or a unique part of the title;
  an empty `task` means the current (in_progress) task.
- If no `.ztask` folder exists, ask the user before calling `init_tasks` (`ztask init`).
- Monday access is configured per account / team / profile with the CLI
  (`ztask account|team|profile ...`, `ztask config`). Do not edit `.ztask/config.json` by hand,
  and only change the configuration when the user asks.
- `get_task` shows a task's full log, checkpoints and Monday updates.
