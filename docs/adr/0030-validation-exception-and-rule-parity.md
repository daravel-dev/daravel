# ADR-030: Validation exception type and rule parity

- **Status:** accepted 2026-11-25; revised 2026-11-25: `boolean:strict` now follows Laravel (section 2), and the plain `boolean` deviation stands; revised 2026-11-30: a value taken from the request is shown in a validation message up to 255 characters (section 4); revised 2026-11-30: the placeholders of a validation message are found in the text of its template only, so a name or a value that holds the text of a placeholder is shown as written, where Laravel replaces that text (section 5).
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

### 5. Message placeholders: a name or a value put into a message is not read for placeholders again

Laravel fills a validation message in steps, and each step reads the whole message so far (`src/Illuminate/Validation/Concerns/FormatsMessages.php`, tag `v13.44.1`): `makeReplacements` first calls `replaceAttributePlaceholder`, which puts the displayable name of the attribute in place of `:attribute` with `str_replace`, and then the replacer of the rule, another `str_replace` over the message that now holds that name. For `between` the replacer is `replaceBetween` (`src/Illuminate/Validation/Concerns/ReplacesAttributes.php`, the same tag), which replaces `:min` and `:max`. So text in a name or in a value that has the form of a placeholder of a later step is replaced as well. This is read from the source at that tag, and the example below was run in Laravel 13.44.1 on PHP 8.4.28 with that result. Daravel did the same up to this revision.

From this revision Daravel looks for a placeholder in the text of the template only. The order is as before: `:attribute` first, then each parameter of the rule in its order, and where two names start at the same place (`:value` and `:values`) the earlier one is replaced. A name or a value that was put in stays as it is written:

- text inside it that has the form of a placeholder is not replaced; and
- it forms no placeholder with what stands next to it: not with the text of the template before or after it, not as an empty value between two pieces of that text, and not with another value next to it.

The example is a field whose custom name holds such text:

```dart
Validator(
  {'range': 50},
  {'range': 'integer|between:1,5'},
  attributes: {'range': 'Range (min:max)'},
)
```

| | The message |
| :-- | :-- |
| Laravel 13.44.1 (run on PHP 8.4.28) | `The Range (min5) field must be between 1 and 5.` |
| Daravel before this revision | `The Range (min5) field must be between 1 and 5.` |
| Daravel from this revision | `The Range (min:max) field must be between 1 and 5.` |

The step for `between` finds `:max` in the name and puts the rule's maximum there; `:min` is not in the name, since no colon stands before `min`.

**Why:** a name or a value is text to show, not a template. The template is what the developer or the language file wrote. A name can be a key of the request (the attribute of `items.*.x` is `items.`, the key the request sent, and `.x`), a custom name is a label, and a value can be the input of the request. What a message shows of them does not depend on which other placeholders its template has. Daravel's translator already reads a line this way (`Translator.makeReplacements` replaces the placeholders of a line in one pass).

**Who is affected:** an application whose messages show a name or a value that holds a colon followed by the name of a placeholder of the same message (a key of the request under a rule with `*`, a custom name from `attributes:` or `FormRequest.attributes()`, a value of the rule or of the input), and that reads the message back or compares it with Laravel's: for such text Laravel gives the message of the middle row. A custom message in which a value completed a placeholder with what stood next to it (`::attribute` for an attribute named `other`) shows that text as written, too. Nothing else changes: which attributes fail, their keys in `errors`, the rule names in `failed()`, and where a template comes from (a custom message, `lang/<locale>/validation.php`, the built-in lines of each locale, the lines of Laravel 8 and 9 under `COMPAT_LARAVEL_VERSION`); the difference holds for all of them alike. A message is exactly what it was when no name or value put into it holds a colon and its template has no placeholder directly after a colon, or after a colon and text without a space (`::attribute`, `:val:attribute`; the names of the framework's placeholders hold no space). No built-in template has one: between two colons of a built-in line there is always a space, and each placeholder ends at a space, a `.`, a `,` or the end of the line, which a test pins.

**Status of the deviation:** deliberate, and not configurable. A name that is meant to show a value of the rule belongs in the message, where placeholders are read: `messages: {'range.between': 'The range (:min to :max) is not met.'}`.

## Consequences

- `docs/guide/parity.md` lists the `boolean` rule with a note that points here.
- The first version of this record changed nothing in `lib/`. The revision implements `boolean:strict` (`BooleanRule.strict`, `Rules.boolean(strict:)`, the `boolean({strict})` step of `RuleBuilder` and rule chains) and ships with an upgrade note.
- A later revision of this ADR decides the `boolean` alignment; if it changes behaviour, it ships with an upgrade note.
- The revision of 2026-11-30 limits a displayed request value (section 4): `_displayedValue` in `packages/daravel/lib/src/validation/rules.dart`, tested by `packages/daravel/test/validation/message_value_length_test.dart`, with an upgrade note. The rows of `required_if`, of `accepted_if` / `declined_if`, of `prohibited_if`, of `missing_if` and of `array_keys` in `docs/guide/parity.md` name it.
- The second revision of 2026-11-30 looks for message placeholders in the text of the template only (section 5): `ValidationMessages._fill` in `packages/daravel/lib/src/validation/messages.dart`, tested by `packages/daravel/test/validation/message_placeholders_test.dart`, with an upgrade note. The row of `Validator::make` in `docs/guide/parity.md` names it.
