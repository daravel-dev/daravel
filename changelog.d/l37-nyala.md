### Upgrade notes

- `daravel` no longer depends on `pointycastle`. An application that imports `package:pointycastle` without naming it names it now: `dart pub add pointycastle`.

### Changed

- A server is 1.3 MB smaller, rests on about 1 MB less memory and starts a little sooner: every server had all the algorithms of `pointycastle` in it (Whirlpool, Tiger, RIPEMD, Camellia, ...), for the ES256 tokens of systems without `libcrypto`. Those are signed and verified by a P-256 of Daravel's own now, two to five times as fast as before; on Linux `libcrypto` does it, as before.
- A server looks for the uploads that killed servers left behind ten seconds after it has started, not before it listens. It listed the whole temporary directory of the machine first.
- The memory watch reads the memory limit for the first time five seconds after the start. It read the files of every cgroup around the server between listening and taking the first connection, only to see whether there is a limit.

### Fixed

- `daravel_redis`: `package:daravel_redis/daravel_redis.dart` took the whole command line and the analyzer with it since 1.35.0, some 1 400 libraries that a server has no use for. `dart run`, `dartisan serve --watch` and tests of an application with Redis had to load them; a compiled server did not hold them.
