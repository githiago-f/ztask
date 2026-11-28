# Slack notifications for ztask

ztask posts to Slack through an **incoming webhook**: a secret URL that lets anything
holding it post into one channel. No bot user, OAuth flow or scopes are involved.

What gets posted (see the main README for the rules):

```
⛔ T-14 BLOCKED · notes-mcp
Notifications via Slack, Telegram and ntfy
need a bot token
- claude-code
```

- **Major changes**: a task becomes `in_progress`, `done`, `blocked` or `cancelled`.
- **attention**: the agent set `notify: true` because you need to do or decide something.

## 1. Create the Slack app

1. Open <https://api.slack.com/apps>, click **Create New App**, then **From scratch**.
2. Name it (for example `ztask`), pick your workspace, and click **Create App**.
3. In the left menu, go to **Features → Incoming Webhooks** and turn
   **Activate Incoming Webhooks** on.
4. Click **Add New Webhook** (older UI: **Add New Webhook to Workspace**), choose where to post,
   and click **Allow**. You can pick a channel, a private channel or your own DM.
5. Copy the **Webhook URL**. It looks like `https://hooks.slack.com/services/T…/B…/…`.

> If your workspace restricts apps, step 4 becomes a request that a workspace admin has
> to approve first.

Check the webhook before involving ztask:

```sh
curl -X POST -H 'Content-Type: application/json' \
  -d '{"text":"hello from ztask setup"}' "$ZTASK_SLACK_WEBHOOK"   # prints: ok
```

## 2. Keep the URL in an environment variable

The webhook URL is a secret, because anyone with it can post to your channel. ztask stores
only the **name** of the variable in `~/.ztask/config.json`, never the URL itself.

```sh
# ~/.bashrc, ~/.zshrc, or your secret manager
export ZTASK_SLACK_WEBHOOK='https://hooks.slack.com/services/T…/B…/…'
```

Open a new shell (or `source ~/.bashrc`) so the variable is set.

## 3. Register the notifier

```sh
ztask notify add team --type slack --webhook-env ZTASK_SLACK_WEBHOOK
ztask notify list     # team  type=slack  events=started,done,blocked,attention  ready
ztask notify test team
```

Only want the interruptions? Limit the events:

```sh
ztask notify set team --events blocked,attention
```

Events: `started`, `done`, `blocked`, `cancelled`, `attention`. The default is all but `cancelled`.
Turn it off temporarily with `ztask notify set team --enabled false`.

Several channels work too: add one notifier per webhook, each with its own variable
(`--webhook-env ZTASK_SLACK_WEBHOOK_TEAM`, ...).

## 4. Make the variable visible to the MCP server

The CLI reads the variable from your shell. The MCP server reads it from the environment of
the agent that starts it. Pick one of these:

- **Start the agent from a shell that has the variable.** Claude Code, Gemini CLI and Codex
  pass their environment on to `ztask mcp`.
- **Claude Code, user scope:**
  ```sh
  claude mcp add --scope user ztask -e ZTASK_SLACK_WEBHOOK="$ZTASK_SLACK_WEBHOOK" -- ztask mcp
  ```
  This saves the value in your user Claude config, which is not in the repo.
- **Project `.mcp.json`** (committed): reference the variable instead of pasting the URL.
  Claude Code expands `${VAR}`:
  ```json
  {
    "mcpServers": {
      "ztask": {
        "type": "stdio",
        "command": "ztask",
        "args": ["mcp"],
        "env": { "ZTASK_SLACK_WEBHOOK": "${ZTASK_SLACK_WEBHOOK}" }
      }
    }
  }
  ```

Restart the agent (or run `/mcp` → reconnect in Claude Code) after changing this.

## Troubleshooting

ztask never fails a task update because Slack is down. It prints
`warning: notifier team failed: <reason>` instead.

| Reason | Meaning / fix |
|---|---|
| `MissingSecret` (`NOT READY` in `notify list`) | The variable is not set where ztask runs. Check the shell, or step 4 for the MCP server. |
| `HttpNotFound` | The webhook was revoked, the app was removed, or the channel was deleted. Create a new webhook. |
| `HttpForbidden` | The webhook is no longer valid, or an admin blocked the app. |
| `HttpUnexpectedStatus` | Usually the channel was archived (HTTP 410). Point a new webhook at a live channel. |
| `HttpBadRequest` | Slack rejected the payload. Please report it, with the task title if you can. |
| `Timeout` | No answer within 8 s (network, proxy). The task update itself was saved. |
| `--webhook-env takes the NAME …` | You passed the URL itself. Pass the variable name and keep the URL in the variable. |

**Leaked URL?** In the app's **Incoming Webhooks** page, remove the webhook and add a new one,
then update the variable. The ztask config doesn't change.
