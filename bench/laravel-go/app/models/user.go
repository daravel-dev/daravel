// Package models maps the tables Daravel's seeding creates
// (bench/lib/bench_app.dart): the timestamps of users are nullable there,
// and posts and comments have none.
package models

import "time"

type User struct {
	ID        int64      `json:"id"`
	Name      string     `json:"name"`
	Email     string     `json:"email"`
	Password  string     `json:"-"`
	CreatedAt *time.Time `json:"created_at"`
	UpdatedAt *time.Time `json:"updated_at"`
}
