package models

import "time"

// PersonalAccessToken is a row of Sanctum's table, which Daravel seeds with
// one token of user 1.
type PersonalAccessToken struct {
	ID            int64      `json:"id"`
	TokenableType string     `json:"tokenable_type"`
	TokenableID   int64      `json:"tokenable_id"`
	Name          string     `json:"name"`
	Token         string     `json:"-"`
	Abilities     *string    `json:"abilities"`
	LastUsedAt    *time.Time `json:"last_used_at"`
	ExpiresAt     *time.Time `json:"expires_at"`
	CreatedAt     *time.Time `json:"created_at"`
	UpdatedAt     *time.Time `json:"updated_at"`
}
