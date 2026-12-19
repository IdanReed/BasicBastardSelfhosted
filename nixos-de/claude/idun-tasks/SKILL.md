---
name: idun-tasks
description: Add, schedule, reschedule, stash, complete, move or reorder tasks in Idun — idan's self-hosted weekly planner (a Will Be Done fork) at idun.svc.idanreed.com — through its `idun` MCP server. Use when asked to put something on the todo list, planner or Idun, plan a day or week, push a task to another day, or move tasks between projects and sections.
---

# Tasks in Idun

The `idun` MCP server (tools `mcp__idun__*`; load them with ToolSearch when
they are deferred) is the way in. `idun-api` (REST) is only for a position
*inside* a section or a day, which no MCP tool takes.

## The model

- A **space** holds projects (nested in folders); a **project** holds ordered
  **sections**; a section holds **tasks**. One project is the **Inbox**; a
  task created without `sectionId` lands there.
- A task has at most one **date** (`YYYY-MM-DD`, its day's list), an optional
  **time** (`HH:mm`, floating, no time zone), and may also sit in the
  **stash** (the focus list), independent of its date.
- `nature`: `red` must do, `green` nice to do. `durationMinutes` is an
  estimate.

## Request → call

| Request | Call |
|---|---|
| add X | `create_tasks [{title}]` → Inbox |
| add X to a project | `list_projects` → section ID → `create_tasks` with `sectionId` |
| add X on Friday / at 15:00 | `create_tasks` with `date` (+ `time`) |
| add X to my focus list | `create_tasks` with `stash: true` |
| move X to another project or section | `move_tasks` (lands at the end of the section) |
| push X to tomorrow, reschedule | `schedule_tasks {id, date}` |
| unschedule X | `schedule_tasks {id, date: null}` |
| stash / unstash X | `schedule_tasks {id, stash: true\|false}` |
| X is done, rename, set nature or duration | `update_tasks` |
| put X first, last, before or after Y | `idun-api` (below) |
| what's on this week | `get_agenda` (≤ 62 days, plus overdue and stash) |

## Steps

1. **Resolve dates yourself** from today's date: dates are idan's local
   dates, weeks start on Monday, "next week" is the Monday after this one.
2. **Find IDs, never guess them.** `list_projects` once per session for
   project and section IDs; `search` (word-prefix match over titles and
   descriptions) or `get_agenda` for existing tasks. Several plausible
   matches → ask which one.
3. **One call per request.** Write tools take arrays (≤ 100) and are all or
   nothing: put every change of the request into a single call.
4. **Report** from the lines the tool returns: title · date/time · project /
   section.
5. A result reading "The change is saved, but reading it back failed" means
   the write landed — **never repeat it**.

## Exact positions: `idun-api`

`idun-api METHOD PATH [JSON]` — PATH under `/api/v1`, a literal `{space}`
becomes the account's only space. Placement is `{"kind":"first"}`,
`{"kind":"last"}`, or `{"kind":"before"|"after","anchorId":"<sibling task ID>"}`.

```bash
# position within a section (also moves it there)
idun-api POST '/spaces/{space}/tasks/<taskId>/move' \
  '{"projectSectionId":"<sectionId>","placement":{"kind":"first"}}'
# position within a day (time omitted keeps it, null clears it)
idun-api POST '/spaces/{space}/tasks/<taskId>/schedule' \
  '{"date":"2026-12-22","placement":{"kind":"after","anchorId":"<taskId>"}}'
# read the order back
idun-api GET '/spaces/{space}/daily-lists/2026-12-22/items'
idun-api GET '/spaces/{space}/sections/<sectionId>/items'
```

**Create through MCP, not REST**: a REST-created task is not attributed to
the assistant.

## Rules

- **Completed tasks can't be moved** (either API refuses). Moving one means
  reopening it first (`update_tasks` `state: todo`) — only if asked.
- **Scheduling doesn't unstash**: scheduling a stashed task for a day keeps
  it in the stash unless the same change passes `stash: false`.
- **Deleting is on request only.** `delete_tasks` moves to the trash (30
  days, restorable in the app); comment deletes are permanent.
- With several spaces, a tool error lists them — pass `spaceId`.

## When the tools are missing

- `claude mcp list` shows `idun` failing: run `idun-mcp-headers`. It must
  print `{"Authorization":"Bearer …"}` (it reads
  `/run/secrets/idun/mcp-token`); the workspace must be trusted, or Claude
  Code skips the helper; Idun answers only on the tailnet
  (`curl https://idun.svc.idanreed.com/api/health`).
- 401 "This token is not an AI assistant's": the token is a plain API
  token. Mint one under Settings → API tokens and MCP → **AI assistants**.
- `idun` not registered at all: the one-time `claude mcp add-json` command is
  in `nixos-de/modules/home/idun.nix`.
