// Package apitokens is scenario 14's request guard. Laravel Go has no
// package like Sanctum: its documentation has an application write a guard
// of its own for bearer tokens. This one reads Sanctum's table and does per
// request what Sanctum's guard does.
package apitokens

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"strconv"
	"strings"

	"go.laravel.com/auth"
	"go.laravel.com/date"
	"go.laravel.com/db"
	"go.laravel.com/model"
	"go.laravel.com/web"

	"app/models"
	"app/services"
)

// User returns the user of the request's `id|secret` bearer token, or nil:
// the token's row by its id, its hash compared with the secret's sha256,
// then the user the token belongs to.
func User(r *web.Request) (*models.User, error) {
	key, secret, _ := strings.Cut(r.BearerToken(), "|")
	id, err := strconv.ParseInt(key, 10, 64)
	if err != nil {
		return nil, nil
	}
	row, err := model.Find[models.PersonalAccessToken](r, id)
	token, err := auth.Found(&row, err)
	if err != nil || token == nil {
		return nil, err
	}
	sum := sha256.Sum256([]byte(secret))
	if subtle.ConstantTimeCompare([]byte(token.Token), []byte(hex.EncodeToString(sum[:]))) != 1 {
		return nil, nil
	}
	now := date.Now(r)
	if token.ExpiresAt != nil && token.ExpiresAt.Before(now) {
		return nil, nil
	}

	owner, err := model.Find[models.User](r, token.TokenableID)
	user, err := auth.Found(&owner, err)
	if err != nil || user == nil {
		return nil, err
	}

	// Sanctum saves last_used_at on every request, and Eloquent sends no
	// UPDATE when the new value is the row's, which it compares to the
	// second. The same rule here; requests that read the row at the same
	// moment each see the old second and each write.
	if services.From(r).TrackLastUsedAt && (token.LastUsedAt == nil || token.LastUsedAt.Unix() != now.Unix()) {
		if err := model.Update(r, token, db.Values{"last_used_at": now}); err != nil {
			return nil, err
		}
	}

	return user, nil
}
