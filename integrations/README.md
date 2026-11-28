# Hooking ztask into agent harnesses

Every harness talks to the same binary: `ztask mcp` speaks MCP (JSON-RPC 2.0, one message
per line) on stdin/stdout. Logs go to stderr. All projects share the store in `~/.ztask`
(`ZTASK_HOME` overrides it). The project comes from the git root of the server's working
directory. Pass `--dir <folder>` or `--project <name>` (or set `ZTASK_PROJECT`) when the harness
starts servers somewhere else. Tools also accept `project` / `all_projects` on each call.

The skill (`skills/ztask/SKILL.md`) tells the model *when* to use the tools. Install it with
`ztask install-skill <skills-dir>`.

## Claude Code

As a plugin (MCP server + skill): `claude plugin marketplace add githiago-f/ztask && claude plugin install ztask@ztask`.
Manually:

```sh
claude mcp add --scope user ztask -- ztask mcp    # once, for every project
ztask install-skill .claude/skills                # project skill
```
`.mcp.json` equivalent: see `claude.mcp.json`.

## Gemini CLI

As an extension (bundles the MCP server and GEMINI.md context):
```sh
gemini extensions install https://github.com/githiago-f/ztask     # or: gemini extensions link .
```
Or add `gemini.settings.json` to `~/.gemini/settings.json` / `.gemini/settings.json`.

## Codex CLI

As a plugin (MCP server + skill): `codex plugin marketplace add githiago-f/ztask && codex plugin add ztask@ztask`.
Manually: Append `codex.config.toml` to `~/.codex/config.toml`, and copy `integrations/AGENTS.md` into your
project (or merge it into your existing AGENTS.md). Codex also loads skills from
`~/.codex/skills`: `ztask install-skill ~/.codex/skills`.

## DeepSeek and other harnesses

Any MCP client that can start a stdio server works. Use the generic `mcpServers` JSON in
`generic.mcp.json`. Give the model `integrations/AGENTS.md` as its system/context file if the harness
has no skills. If your DeepSeek setup has no MCP support, the model can run the `ztask` CLI
through its shell tool. Every MCP tool has a CLI equivalent, and the skill lists them.
