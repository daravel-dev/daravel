/// Docker writes these constants before running dart build cli.
const buildInfo = (
  revision: String.fromEnvironment('DARAVEL_REVISION'),
  builtAt: String.fromEnvironment('DARAVEL_BUILT_AT'),
);
