### Fixed

- Several applications booted in one isolate (tests, tools): the shutdown of one no longer leaves the others without a root container. The root, which facades fall back to outside an application's own zones (`run`, requests, jobs, boot), is the application booted last of those still running; when it shuts down, the root is again the one booted before it. `Container.setRoot` still replaces every root (#889).
