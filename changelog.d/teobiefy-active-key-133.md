### Fixed

- Teobiefy: the config check warns when `withTeobiefyProfiles(keys:)` or `signingKeys:` has keys and `TEOBIEFY_ENCRYPTION_ACTIVE_KID` or `TEOBIEFY_SIGNING_ACTIVE_KID` does not name one of them. Such an application started without a word and answered 500 on the first encrypted or signed response.
