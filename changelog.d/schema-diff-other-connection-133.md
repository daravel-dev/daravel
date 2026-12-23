### Changed

- Dartisan: `schema:diff` of the default connection names the tables of Horizon, the activity log, the sessions, broadcasting and Pulse that a setting (`HORIZON_STORE_CONNECTION`) puts on another connection, and what to run to compare them there, instead of counting them as missing. With any other `--connection`, such as a URL, a missing table stays a difference (exit 1), and the line says where the setting puts it.
