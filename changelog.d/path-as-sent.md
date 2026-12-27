### Changed

- A request is served under the path that its client wrote, on every engine, as in Laravel. A target with a segment `.` or `..`, also one written `%2e`, is answered with 400 now, like one with a `\`: clients resolve those before they send them. Slashes at the end of a path make no difference, as before.

### Upgrade notes

- Breaking: a path with an empty segment before its end (`//posts`, `/api//posts`) is a 404, as in Laravel, unless a route takes the rest of a path (`{path*}`, or a constraint such as `.*`); it reached the route of `/posts`. A client that joins a base URL which ends in `/` with a path that starts with one has to leave one out.
