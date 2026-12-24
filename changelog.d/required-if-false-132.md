### Upgrade notes

- Breaking: `required_if` and `required_unless` read the text `'false'` of a field with a `boolean` rule as false, as `prohibited_if`, `accepted_if` and the others of that kind do. With `flag=false` from a form, `required_if:flag,false` now requires the field and `required_if:flag,true` no longer does; it was the other way round. `required_unless` likewise. An application that wrote the opposite value to get what it wanted now writes the one it means.
