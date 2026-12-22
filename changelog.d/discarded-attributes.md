### Changed

- Attributes that mass assignment drops are reported in the log, as a warning that names the model, the attributes and the way out, once per model and attribute. Only in debug mode (`APP_DEBUG=true`) and with `APP_ENV=testing`; what is written does not change, and `Model.preventSilentlyDiscardingAttributes = true` still throws instead.
