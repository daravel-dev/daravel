package models

type Post struct {
	ID     int64  `json:"id"`
	UserID int64  `json:"user_id"`
	Title  string `json:"title"`

	Author   *User     `json:"author" model:"belongs_to,foreign_key=user_id"`
	Comments []Comment `json:"comments" model:"has_many"`
}

type Comment struct {
	ID     int64  `json:"id"`
	PostID int64  `json:"post_id"`
	Body   string `json:"body"`
}
