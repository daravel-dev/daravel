### Upgrade notes

- `daravel_mcp`: `dartisan mcp:app --user=<id>` ends with exit code 1 when nobody has that id, where it served a guest. A client configuration with such an id has to name a user who exists, or leave `--user` out.
- `daravel_teorion`: `.withDefault([from, to])` on `Filter.range` and `Filter.dateRange` takes effect, where it was accepted and did nothing: a listing that declares one is filtered by it when the request names neither end. A default that is no list of two still does nothing there.

### Fixed

- `daravel_mcp`: `dartisan mcp:app --user=<id>` with an id nobody has said nothing and served every message as a guest. It names the id and ends; and a message that comes after the user has been deleted is answered with an error, not as a guest's.

- `daravel_teorion`: `Filter.range()` takes its `.alias('v')` (`v_min`, `v_max`; the declared name is read still) and its `.withDefault([100, null])`, and `Filter.dateRange()` its default. They were accepted and did nothing, so such a listing came unfiltered.
