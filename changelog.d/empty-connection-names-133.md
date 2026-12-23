### Fixed

- `PULSE_DB_CONNECTION=`, `HORIZON_STORE_CONNECTION=`, `SESSION_CONNECTION=`, `REVERB_SCALING_CONNECTION=`, `QUEUE_SIGNAL_STORE=` and `HORIZON_NAME=` without a value are the same as no setting: the default connection, store or name. They named a connection or store called nothing, and the application stopped or failed on it.
