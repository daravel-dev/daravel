### Fixed

- `Number`: an `int` is written digit by digit up to 64 bits, and a `double` by its shortest digits, with any `precision`: `Number.format(10000000000000000)` answered `-8,446,744,073,709,551.616`. A tie is one by those digits, as ICU has it: `Number.format(17.775, precision: 2)` is `17.78` and that of `128.205` is `128.20`, where a tie could go either way. `NaN` and infinity are `NaN` and `∞`, where they threw; `Number.abbreviate` of infinity or of the smallest `int` ended in a stack overflow.
