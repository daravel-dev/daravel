### Fixed
- A server told to stop while it still boots, whose start does not end within `SHUTDOWN_TIMEOUT`, exits with 0 also when the log fails to close; a log handler that uses a facade (such as one that writes to the database) made it exit with 255. What such a handler still holds is written, and an error of the log goes to stderr
