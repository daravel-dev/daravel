### Added

- Validation: `integer:strict`, `numeric:strict`, `alpha:ascii`, `alpha_num:ascii`, `alpha_dash:ascii`, `url:https,...` and `uuid:4` (`uuid:0`, `uuid:max`) do what they do in Laravel; as objects, `Rules.integer(strict: true)`, `Rules.numeric(strict: true)`, `Rules.alpha(ascii: true)`, `Rules.alphaNum(ascii: true)`, `Rules.alphaDash(ascii: true)`, `Rules.url(protocols: ['https'])` and `Rules.uuid(version: 4)`, and the same on a chain.
- `dartisan lint`: `invalid_validation_rule` reports a parameter that a rule does not know and ignores (`alpha:asci`, `image:svg`, `uuid:v4`).

### Changed

- Validation: `uuid` takes every UUID that Laravel's `Str::isUuid` takes: the nil UUID, the one of ones and GUIDs of Microsoft's old variant, not only the versions 1 to 8 of RFC 9562.

### Upgrade notes

- The parameters of `integer:strict`, `numeric:strict`, `alpha:ascii`, `alpha_num:ascii`, `alpha_dash:ascii`, `url:https` and `uuid:4` were ignored; they count now, so a value that they exclude is refused (`http://…` under `url:https`, `'5'` under `integer:strict`), and `url:ftp` takes `ftp` and no longer `http`.
- `uuid` lets the nil UUID and old GUIDs through. Where an id of version 4 is meant, write `uuid:4`.

### Fixed

- Validation: the parameters of `integer`, `numeric`, `alpha`, `alpha_num`, `alpha_dash`, `url` and `uuid` were dropped without a word.
