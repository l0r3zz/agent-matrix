# Open Brain client prototypes

`install.sh` copies these files into `clients/rendered/` and fills `__BRAIN_URL__` and `__MCP_ACCESS_KEY__`. Paste a rendered file into the client. The installer does not edit `~/.cursor/mcp.json` or `~/.config/devin/mcp_config.json`.

- `agent-zero.mcp.json` is the object stored in Agent Zero's `mcp_servers` string. It matches the provisioner: stdio `supergateway`, access key on the query string.
- `agent-zero.http.json` is the URL plus `x-brain-key` header form.
- `codex.mcp.toml` is a fragment for `~/.codex/config.toml`. The commented block is the stdio fallback.
- `claude.mcp.json` is for Claude Code (`.mcp.json`) and Claude Desktop.

Claude Code can also add the server from the rendered URL:

```bash
claude mcp add --transport http open-brain "__BRAIN_URL__" -H "x-brain-key: __MCP_ACCESS_KEY__"
```

Use the values from `clients/rendered/`, not the placeholders in this directory.
