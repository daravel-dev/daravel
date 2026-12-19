### Fixed

- Deployment guide: the embedded queue worker runs one job at a time from the queues `SERVER_EMBED_QUEUES` lists, first queue first (the default queue alone when unset), and a job sent to another queue waits without a warning; embedded Horizon with supervisors that name those queues and allow more than one process, or `queue:work` processes, run jobs side by side (#453, #493).
- dartisan guide: on Windows, register a CLI built once with `dart build cli` for `mcp:serve`, since `dart run` can take longer to start than MCP clients wait (#455).
