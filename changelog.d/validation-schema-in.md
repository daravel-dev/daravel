### Fixed

- The JSON schema of rules (`rulesToJsonSchema`, the OpenAPI document, the tools of `daravel_mcp`): the values of `in` are of the type of the field, so `integer|in:1,2` gives `[1, 2]` and no longer the texts `["1", "2"]`, which no integer is. The values of `array|in:…` are of the type of the elements (`tags.*`), and where the elements have an `in` of their own, those in both; it was the second list alone.
