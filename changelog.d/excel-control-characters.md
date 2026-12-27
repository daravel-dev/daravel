### Fixed

- `daravel_excel`: a control character in a text of an XLSX export is written as Excel and PhpSpreadsheet write it (`_x0001_`) and read back as that character. It was left out. A text that only looks like such an escape is written with `_x005F_` before it, as Excel does, and stays that text; it came back as a control character. A NUL is still left out.

### Upgrade notes

- `daravel_excel`: an import reads `_x005F_` before what looks like an escape (`_x005F_x0001_`) as the underscore Excel means by it, and gives `_x0001_`. PhpSpreadsheet does not know `_x005F_`: a Laravel application reads such a text as `_x005F` and the control character.
