### Changed

- The HTTP kernel avoids copying empty route parameters and defaults. When the binding middleware would run first and there are no parameters to resolve, the kernel skips that step even if other routes use bindings.
