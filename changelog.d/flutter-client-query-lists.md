### Upgrade notes

- A Flutter client that `dartisan client:flutter` writes again sends a boolean in a query as `1` or `0`, as `http_build_query` does and as it did beside a file. It sent `true` or `false`, which `in:0,1` refuses. The `boolean` rule and `request.boolean` read both; a handler that compares the text itself (`request.query['active'] == 'true'`) has to follow.

### Fixed

- Flutter client: a list or a map in a query, or beside a file, is sent as PHP's `http_build_query` writes it, `ids[0]=1&ids[1]=2`, so a GET route or an upload with an `array` rule can be called. It was sent as the text `[1, 2]`, and the server answered 422. An empty one is not sent, as in PHP; inside a list, one with items after it arrives as null, so that these keep their places.
- Flutter client: a whole `double` in a query, or beside a file, has no point, `2` for `2.0`, as in PHP and as on the web already, so `in:1,2` takes it.
