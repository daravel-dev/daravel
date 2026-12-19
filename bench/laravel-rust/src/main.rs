use std::process::ExitCode;

// As in the new application's `main.rs`: mimalloc instead of the system
// allocator.
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

fn main() -> ExitCode {
    app::configure().run()
}
