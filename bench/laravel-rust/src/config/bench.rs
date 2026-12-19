use laravel::config::Section;

/// The settings of scenario 14, under the names `bench/laravel` reads.
#[derive(Debug, Clone, Section)]
pub struct Bench {
    /// The cache store the session is remembered in (`memory`: in the
    /// process; `redis` needs the framework's `redis` feature).
    #[env("BENCH_CACHE_STORE", default = "memory")]
    pub cache_store: String,

    /// Whether an authenticated request writes the token's `last_used_at`
    /// when the stored second is not the current one, as Sanctum does
    /// unless its `last_used_at` is false.
    #[env("SANCTUM_LAST_USED_AT", default = true)]
    pub last_used_at: bool,
}
