### Changed

- `dartisan new` always writes `AGENTS.md`, with the Daravel conventions for AI coding agents; `--mcp` additionally registers the project's MCP server (`.mcp.json`). An `AGENTS.md` that is there already (`--force`) keeps its text and gets the Daravel section. `agentGuidelines(server: null)` gives the section of a project without a server.
