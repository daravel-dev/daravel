### Changed

- A request with a short JSON body that is validated costs less, and answers the same: a POST with two fields, validated and sent back, takes about 13 % fewer instructions. `Request.validate`, `.rules()` and a `FormRequest` keep what they read of rules that are nothing but texts under keys without a dot or an asterisk (`'text': 'required|string|max:255'`) for the next request, as long as each of these rules only looks at the input; the input is then read where the decoder put it, without a copy. Input that fails goes the way it went before.
