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
   an existing task before creating a new one.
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
- `get_task` shows a task's full log and Monday updates; read it before resuming old work.
