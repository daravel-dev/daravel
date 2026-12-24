//! Runs every order of events on the loop of the core, up to a depth; see
//! ../VERIFYING.md.
mod sim;

/// The core's own sources, as `build.rs` took them.
macro_rules! core {
    ($($name:ident)*) => {$(
        #[allow(dead_code, unused_imports, clippy::drop_non_drop)]
        #[rustfmt::skip]
        mod $name {
            include!(concat!(env!("OUT_DIR"), "/", stringify!($name), ".rs"));
        }
    )*};
}
core!(batch core http http1 pipe wire);
mod listener {
    pub use crate::sim::listener::*;
}
mod local {
    pub use crate::sim::local::*;
}

mod play;

use play::{Move, Play, SCENES, Scene};
use std::collections::HashSet;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Instant;

/// What came of one order of events: its state, or what is wrong.
fn run(scene: &Scene, path: &[Move]) -> Result<(u128, Vec<Move>), String> {
    let path = path.to_vec();
    std::panic::catch_unwind(move || {
        let mut play = Play::new(scene)?;
        for m in path {
            play.step(m)?;
        }
        Ok((play.look(), play.moves()))
    })
    .unwrap_or_else(|_| Err("a panic".into()))
}

/// And whether all comes right from there when nothing more happens: once with
/// peers that read and finish what they began, once with peers that do not.
fn run_out(scene: &Scene, path: &[Move]) -> Result<(), String> {
    for end in [Play::run_out, Play::fall_silent] {
        let path = path.to_vec();
        std::panic::catch_unwind(move || {
            let mut play = Play::new(scene)?;
            for m in path {
                play.step(m)?;
            }
            end(&mut play)
        })
        .unwrap_or_else(|_| Err("a panic".into()))?;
    }
    Ok(())
}

/// Level by level, so that the first fault found is a shortest one.
fn explore(scene: &Scene, depth: usize, threads: usize) -> bool {
    let start = Instant::now();
    let (first, moves) = run(scene, &[]).unwrap();
    let mut seen = HashSet::from([first]);
    let mut level = vec![(Vec::new(), moves)];
    let mut steps = 0;
    for deep in 1..=depth {
        let next = AtomicUsize::new(0);
        let tried = AtomicUsize::new(0);
        let found = Mutex::new(Vec::new());
        let known = Mutex::new(&mut seen);
        let fault = Mutex::new(None);
        std::thread::scope(|s| {
            for _ in 0..threads {
                s.spawn(|| {
                    while let Some((path, moves)) = level.get(next.fetch_add(1, Ordering::Relaxed)) {
                        if fault.lock().unwrap().is_some() {
                            return;
                        }
                        for m in moves {
                            let path: Vec<Move> = [&path[..], &[*m]].concat();
                            tried.fetch_add(1, Ordering::Relaxed);
                            let wrong = match run(scene, &path) {
                                Ok((state, moves)) => {
                                    if !known.lock().unwrap().insert(state) {
                                        continue;
                                    }
                                    match run_out(scene, &path) {
                                        Ok(()) => {
                                            found.lock().unwrap().push((path, moves));
                                            continue;
                                        }
                                        Err(e) => format!("{e}, after all ran out"),
                                    }
                                }
                                Err(e) => e,
                            };
                            fault.lock().unwrap().get_or_insert((path, wrong));
                            return;
                        }
                    }
                });
            }
        });
        steps += tried.into_inner();
        if let Some((path, wrong)) = fault.into_inner().unwrap() {
            println!("{}: FAULT after {deep} events, {} states: {wrong}", scene.name, seen.len());
            path.iter().for_each(|m| println!("    {m:?}"));
            return false;
        }
        level = found.into_inner().unwrap();
        println!(
            "{}: {deep} events, {} states ({} new), {steps} steps, {:.0?}",
            scene.name,
            seen.len(),
            level.len(),
            start.elapsed()
        );
        if level.is_empty() {
            println!("{}: that is all there is", scene.name);
            break;
        }
    }
    true
}

/// `model [scene|all] [depth] [threads]`
fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let name = args.first().map_or("all", String::as_str);
    let depth = args.get(1).map_or(6, |n| n.parse().expect("a depth"));
    let threads = args.get(2).map_or(1, |n| n.parse().expect("a number of threads"));
    let scenes: Vec<_> = SCENES.iter().filter(|s| name == "all" || s.name == name).collect();
    assert!(!scenes.is_empty(), "no scene is called {name}");
    if std::env::var_os("LOUD").is_none() {
        std::panic::set_hook(Box::new(|_| {}));
    }
    // Every scene runs, also after one that found a fault.
    let mut all_well = true;
    for scene in scenes {
        all_well &= explore(scene, depth, threads);
    }
    std::process::exit(!all_well as i32);
}
