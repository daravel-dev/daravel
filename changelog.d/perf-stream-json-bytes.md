### Changed

- `Response.streamJson`, `QueryBuilder.streamJson` and `jsonArrayBytes` write each item directly as UTF-8 instead of building an intermediate JSON string. With non-ASCII text, a chunk may end earlier because `flushBytes` now counts bytes. The joined response and the `phpCompatible` path stay the same.
