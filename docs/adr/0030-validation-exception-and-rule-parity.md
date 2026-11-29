# ADR-030: Validation exception type and rule parity

- **Status:** accepted 2026-11-25; revised 2026-11-25: `boolean:strict` now follows Laravel (section 2), and the plain `boolean` deviation stands; revised 2026-11-30: a value taken from the request is shown in a validation message up to 255 characters (section 4).
- **Context:** Daravel and Laravel are meant to run side by side, and an application that validates the same payload in both expects the same answer. Two things decide how closely that holds: what type a failed validation is thrown as, and how each rule reads its input. This record fixes the first for the whole 1.x line and records one rule where the two differ today, so neither is left to be found by accident.

## Decision

### 1. `ValidationException` stays an `HttpException` throughout 1.x

`ValidationException` (`packages/daravel/lib/src/validation/validation_exception.dart`) extends `HttpException`. The code builds it as follows:

- **Status:** always `422`. The constructor passes `422` to `HttpException`, so `status` is `422` and `headers` is empty.
- **Message:** the first error plus how many more, as Laravel 9 to 13 writes it (`The name field is required. (and 1 more error)`); `The given data was invalid.` for `COMPAT_LARAVEL_VERSION=8` or an empty error map.
- **Errors:** `errors`, an unmodifiable map from attribute (`items.0.id`) to its list of messages.
- **Default response:** the exception handler checks for `ValidationException` before `HttpException` and answers `Response.json(toJson(), status: 422)`, a body of `{"message": "...", "errors": {"field": ["..."]}}`. It is not pretty-printed, which matches Laravel's 422 body, whereas other HTTP errors are.
- **Reporting:** like any `HttpException` below 500, it is not logged by default.

Laravel's `Illuminate\Validation\ValidationException` extends `Exception`, not an HTTP exception (`src/Illuminate/Validation/ValidationException.php`, 12.x, line 9). Daravel's differs, and separating the two types would be the cleaner model. It is also a change of a public type relationship: any code that catches or matches `HttpException`, or registers `handler.render<HttpException>(...)`, receives 422 validation failures today and would stop receiving them. That is a breaking change, so it can only happen in a major version. It is not made in 1.x and is a candidate for 2.0.

**What an application can rely on until then:**

- `ValidationException` is an `HttpException`, so `catch (HttpException e)`, `e is HttpException` and a renderer or reporter registered for `HttpException` keep receiving validation failures, with `status == 422`.
- The default response is the 422 JSON above, and the shape of `toJson()` does not change.
- `ValidationException`, `errors`, `withMessages` and `summarize` keep their names and meaning.
- Code that wants to treat validation failures apart from other HTTP errors should test for `ValidationException` first (or register its renderer for it: the first matching renderer wins). That ordering stays correct if the types are separated in 2.0.

### 2. Rule parity: `boolean` accepts more than Laravel (`boolean:strict` does not)

Laravel 12.x `validateBoolean` (`src/Illuminate/Validation/Concerns/ValidatesAttributes.php`, branch `12.x`, lines 494 to 503):

```php
$acceptable = [true, false, 0, 1, '0', '1'];

if (($parameters[0] ?? null) === 'strict') {
    $acceptable = [true, false];
}

return in_array($value, $acceptable, true);
```

The comparison is strict, so only those exact values pass, and `boolean:strict` passes only `true` and `false`. A PHP 8.4 run of `in_array($v, [true, false, 0, 1, '0', '1'], true)` gives `false` for `'true'`, `'false'`, `1.0`, `0.0` and `'yes'`.

Daravel's `BooleanRule` (`packages/daravel/lib/src/validation/rules.dart`) reads its input through `BooleanRule.asBool`, which accepts `true`, `false`, `1`, `0`, `'1'`, `'0'`, `'true'` and `'false'`. A run of `Validator({'f': value}, {'f': 'boolean'})` on Daravel 1.27.7 gives:

| Input | Laravel 12.x `boolean` | Daravel `boolean` | Laravel `boolean:strict` | Daravel `boolean:strict` (from this revision) |
| :-- | :-- | :-- | :-- | :-- |
| `true`, `false` | passes | passes | passes | passes |
| `1`, `0`, `'1'`, `'0'` | passes | passes | fails | fails |
| `'true'`, `'false'` | fails | **passes** | fails | fails |
| `1.0`, `0.0` (a JSON `1.0` decodes to a double) | fails | **passes** | fails | fails |
| `'yes'` | fails | fails | fails | fails |

The Daravel `boolean` column is the behaviour of 1.27.7 and is unchanged. Before this revision `boolean:strict` gave the Daravel `boolean` column too. So Daravel `boolean` differs from Laravel in two ways:

- **`'true'` and `'false'`** pass. This is written in the code (`asBool` documents it) and is the difference this record is about.
- **`1.0` and `0.0`** pass, because the `switch` in `asBool` matches `1` and `0` as constant patterns, which compare with `==`, and `1.0 == 1` in Dart. PHP's strict comparison rejects them. This is an observation of the code's behaviour; this record does not say whether it was intended.

And one difference is closed:

- **`boolean:strict`** is implemented as Laravel reads it: only the first parameter counts, and only when it is `strict`, compared exactly (same case), and then only the values `true` and `false` pass. The error key and message are those of `boolean`. `Rules.boolean(strict: true)` and the `boolean({strict})` chain step (`RuleBuilder` and rule chains) build the same rule. `bool` is an alias of `boolean` in both, since Laravel's `ValidationRuleParser::normalizeRule` maps `Bool` to `Boolean`, so `bool:strict` is strict too. One difference stays on the parameter: Laravel does not trim it, so `boolean: strict` and `boolean:strict ` (a space before or after) are NOT strict in Laravel, while Daravel's rule parser trims every parameter of every rule, so they ARE strict in Daravel. `boolean:x,strict` and `boolean:STRICT` are not strict in either, and neither are `boolean:s trict`, `boolean:` and `boolean`. A form (`application/x-www-form-urlencoded`), multipart or query value is always a string, so `boolean:strict` rejects every value sent that way, in Laravel and in Daravel; use plain `boolean` for form input.

`validated()` and the typed accessors read the same way (`ValidatedData.boolean`, `maybeBoolean`), so a value that passes the rule is read back as the matching `bool`.

**Who is affected:** an application that validates the same payload in Laravel and in Daravel side by side gets different answers. `"true"` and `"false"` are a valid boolean in Daravel and a 422 in Laravel. The same holds for `1.0`. `boolean:strict` matches Laravel, so a request that sent `1`, `0`, `1.0`, `0.0`, `'1'`, `'0'`, `'true'` or `'false'` to a rule written `boolean:strict` was accepted before this revision and is a 422 now.

**Status of the deviation:** the two plain `boolean` differences are KNOWN deviations, and they stay through 1.28.x. Tightening `boolean` turns requests that pass today into 422 responses, which is not a change to make quietly in a minor release. Whether and how to align is left open and will be decided in a later revision of this ADR: for example a configuration switch that selects Laravel's list, or the change in 2.0. Until then:

- Do not rely on `'true'` or `'false'` passing `boolean` if the same request must also pass in Laravel; send JSON `true` and `false`, or `1` and `0`.
- `boolean:strict` gives Laravel's answer. For the exact Laravel list on plain `boolean` (`true`, `false`, `0`, `1`, `'0'`, `'1'`), a custom `Rule` is the way until the alignment is decided.

### 3. Rule parity policy

A rule's behaviour changes toward Laravel in a minor release only when:

- the difference is proven against the Laravel source (cited by file, method and branch or tag) and against a real PHP run of the same input; and
- the change ships with an upgrade note in the changelog.

A difference whose fix would reject input that is accepted today is recorded in an ADR first, together with who is affected, and the fix waits for the decision there. Until then it is also named in the `note:` of the rule's row in `parity.yaml`, so the parity page shows it.

### 4. Rule parity: a value taken from the request is shown up to 255 characters

Some messages show a value that the request supplied. For `required_if`, `accepted_if`, `declined_if`, `prohibited_if`, `missing_if` and `present_if`, the placeholder `:value` is the input of the other field (`The x field is required when plan is paid.`), as in Laravel (`replaceRequiredIf` is `replaceAcceptedIf`, which writes the input through `getDisplayableValue`); the messages of Laravel 13 are pinned by `packages/daravel/test/validation/fixtures/laravel_required_if.json` and `laravel_dependent_messages.json`. For `array_keys`, `:unexpected` (in a custom message; the default message does not use it) is the list of the keys the request sent that the rule does not allow.

Laravel shows such a value whole. From this revision Daravel shows at most 255 characters of it:

| The value has | Laravel | Daravel before this revision | Daravel from this revision |
| :-- | :-- | :-- | :-- |
| 255 characters or fewer | whole | whole | whole |
| more than 255 characters | whole | whole | its first 255 characters, then `...` |

So for a value of 255 characters or fewer, the message is byte for byte what it was and what Laravel writes. `empty` (a null), `array` (a list or a map), a number and a bool are shown as before. For `:unexpected` the limit is on the whole list of keys, not on each key.

The form is that of Laravel's `Str::limit($value, 255)` (`src/Illuminate/Support/Str.php`, tag `v13.44.1`, lines 771 to 779), with two differences:

- **A character is a Unicode code point**, and each counts one. A character outside the Basic Multilingual Plane (an emoji, for one) is two UTF-16 code units in Dart; it counts once and is never cut in half. A code point is not a grapheme: a combining mark or a ZWJ sequence can be separated from its base at the cut. `Str::limit` measures `mb_strwidth`, where a wide character (CJK, for one) counts two.
- **The characters kept are not trimmed.** `Str::limit` removes the whitespace at the end of what it keeps (`rtrim`) before the dots.

**Why:** one field can be shown in the message of every attribute that depends on it (`items.*.x` with `required_if:plan,paid` has one such attribute for each item). The size of the error messages of one request therefore grew with the length of that field times the number of those attributes; it now grows with the number of attributes only. PHP bounds what one request can allocate with `memory_limit`; the isolates of a Daravel server share one process, so the limit is put on the message.

**What is not limited:** the limit is on what `:value` shows for these six rules and on `:unexpected`, whatever its origin. `:value` is the input of the other field, so when that input matches a rule value of more than 255 characters that the developer wrote (`required_if:b,` followed by 300 characters, with the same 300 characters in `b`), the message shows it cut too. Everything else the developer writes in the rule is shown whole, however long: `:values` of `in:`, `starts_with:`, `required_unless:` or `prohibited_unless:`, `:value` of `missing_unless` and `present_unless` (the rule's own first value), `:min`, `:max`, `:format`, `:date`. Attribute names are not values and are shown as before: `:attribute`, `:other`, and the lists of fields of `required_with` and its relatives, with a custom name from `attributes:` where one is given. `:value` of `gt`, `gte`, `lt` and `lte` is not the other field's text either: it is the size of that field or, when the request has no value for the field, the field's name.

**Who is affected:** an application or a client that reads the other field's value back out of the message, or that compares the message with Laravel's, for a value longer than 255 characters. A custom message that uses `:value` (or `:unexpected`) gets the limited value too. Nothing else changes: which attributes fail, their keys in `errors`, and the rule names in `failed()` are the same.

**To show the whole value:** the limit is not configurable. Write a custom message for the rule that does not use `:value` (`'x.required_if': 'A company needs a tax number.'`): for a `FormRequest` (its `messages()`) and for `request.validate(rules, messages: ...)` that is the way. Or show the value in the application: the client still has what it sent. On a `Validator` that the application builds itself, and only there, an `after` hook can also add an error with any text (`validator.after((v) => v.addError('x', '...'))`), built from the input the application holds.

## Consequences

- `docs/guide/parity.md` lists the `boolean` rule with a note that points here.
- The first version of this record changed nothing in `lib/`. The revision implements `boolean:strict` (`BooleanRule.strict`, `Rules.boolean(strict:)`, the `boolean({strict})` step of `RuleBuilder` and rule chains) and ships with an upgrade note.
- A later revision of this ADR decides the `boolean` alignment; if it changes behaviour, it ships with an upgrade note.
- The revision of 2026-11-30 limits a displayed request value (section 4): `_displayedValue` in `packages/daravel/lib/src/validation/rules.dart`, tested by `packages/daravel/test/validation/message_value_length_test.dart`, with an upgrade note. The rows of `required_if`, of `accepted_if` / `declined_if`, of `prohibited_if`, of `missing_if` and of `array_keys` in `docs/guide/parity.md` name it.
