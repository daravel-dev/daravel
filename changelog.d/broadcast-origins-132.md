### Fixed

- `REVERB_ALLOWED_ORIGINS` and an application's `allowed_origins` match in any case (`App.Example.com`), and with a port (`app.example.com:8443`), which then has to be the origin's. The config check accepts both forms, and no browser matched them.
