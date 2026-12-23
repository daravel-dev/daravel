### Upgrade notes

- Breaking: `dartisan mcp:app` keeps to `MCP_MAX_BODY`, `MCP_MAX_BATCH` and `MCP_MAX_JSON_DEPTH`, as the HTTP endpoint does. Until now a line could hold 4 MiB whatever `MCP_MAX_BODY` said, and a batch or the nesting of its JSON had no limit. A client that sends more than 16 messages in a batch, or JSON deeper than 64 levels, now gets error `-32600`: raise the setting. `McpStdioRunner` takes them as `maxLineBytes`, `maxBatchSize` and `maxJsonDepth`.
