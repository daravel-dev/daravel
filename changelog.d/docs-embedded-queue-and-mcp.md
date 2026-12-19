### Fixed

- Deployment guide: the embedded queue worker runs one job at a time from the queues `SERVER_EMBED_QUEUES` lists, first queue first (`QUEUE_DEFAULT` alone when it is not set), and on the database and Redis queues a job sent to another queue waits without a warning; embedded Horizon with plans that name those queues and run more than one worker, or `queue:work` processes, run several jobs at once (#453, #493).
- dartisan guide: on Windows, register a CLI built once with `dart build cli` for `mcp:serve`, since `dart run` can take longer to start than MCP clients wait (#455).
