//! Standalone `pyra-spine` persistent shared-memory & 32-byte doorbell daemon.

use std::env;
use std::io::{self, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use pyra_spine::{
    prepare_and_bind, serve_with_shutdown, SpineState, DEFAULT_ARENA_BYTES, DEFAULT_SLOTS,
};

static SHUTDOWN: AtomicBool = AtomicBool::new(false);

extern "C" fn handle_signal(_sig: libc::c_int) {
    SHUTDOWN.store(true, Ordering::Release);
}

fn install_signal_handlers() {
    // SAFETY: `handle_signal` only performs an async-signal-safe atomic store,
    // and ignoring `SIGPIPE` prevents abrupt client disconnects from killing the daemon.
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
        let handler = handle_signal as *const () as libc::sighandler_t;
        libc::signal(libc::SIGTERM, handler);
        libc::signal(libc::SIGINT, handler);
    }
}

struct CliArgs {
    socket: PathBuf,
    slots: usize,
    arena_bytes: usize,
}

fn parse_args() -> Result<CliArgs, String> {
    let mut socket: Option<PathBuf> = None;
    let mut slots: usize = DEFAULT_SLOTS;
    let mut arena_bytes: usize = DEFAULT_ARENA_BYTES;
    let mut args = env::args().skip(1);

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--socket" => {
                let val = args
                    .next()
                    .ok_or_else(|| "missing value for --socket".to_string())?;
                socket = Some(PathBuf::from(val));
            }
            "--slots" => {
                let val = args
                    .next()
                    .ok_or_else(|| "missing value for --slots".to_string())?;
                slots = val
                    .parse::<usize>()
                    .map_err(|_| format!("invalid --slots value: {val}"))?;
            }
            "--arena-bytes" => {
                let val = args
                    .next()
                    .ok_or_else(|| "missing value for --arena-bytes".to_string())?;
                arena_bytes = val
                    .parse::<usize>()
                    .map_err(|_| format!("invalid --arena-bytes value: {val}"))?;
            }
            "-h" | "--help" => {
                return Err(
                    "usage: pyra-spine --socket <unix_path> [--slots <n>] [--arena-bytes <n>]"
                        .to_string(),
                );
            }
            other => {
                return Err(format!("unknown argument: {other}"));
            }
        }
    }

    let socket = socket.ok_or_else(|| {
        "usage: pyra-spine --socket <unix_path> [--slots <n>] [--arena-bytes <n>]".to_string()
    })?;
    Ok(CliArgs {
        socket,
        slots,
        arena_bytes,
    })
}

fn should_stop() -> bool {
    SHUTDOWN.load(Ordering::Acquire)
}

fn main() -> ExitCode {
    let cli = match parse_args() {
        Ok(c) => c,
        Err(msg) => {
            eprintln!("{msg}");
            return ExitCode::from(2);
        }
    };

    install_signal_handlers();

    let state = match SpineState::new(cli.slots, cli.arena_bytes) {
        Ok(st) => Arc::new(Mutex::new(st)),
        Err(e) => {
            eprintln!("pyra-spine init failed: {e}");
            return ExitCode::FAILURE;
        }
    };

    let (listener, _guard) = match prepare_and_bind(&cli.socket) {
        Ok(pair) => pair,
        Err(e) => {
            eprintln!("pyra-spine bind failed: {e}");
            return ExitCode::FAILURE;
        }
    };

    let mut stdout = io::stdout().lock();
    if writeln!(
        stdout,
        "READY pid={} socket={}",
        std::process::id(),
        cli.socket.display()
    )
    .and_then(|()| stdout.flush())
    .is_err()
    {
        return ExitCode::FAILURE;
    }
    drop(stdout);

    if let Err(e) = serve_with_shutdown(listener, state, should_stop) {
        eprintln!("pyra-spine accept failed: {e}");
        return ExitCode::FAILURE;
    }

    ExitCode::SUCCESS
}
