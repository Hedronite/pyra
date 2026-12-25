//! Persistent `pyra-spine` doorbell state machine and `AF_UNIX` `SOCK_STREAM` server.

use std::fs::{self, DirBuilder};
use std::io::{self, ErrorKind, Read};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use crate::arena::{LeaseSpec, ShmArena, DATA_OFFSET, SLOT_COUNT};
use crate::doorbell::{
    advance_rolling_digest, DoorbellFrame, FRAME_SIZE, OP_ACK, OP_ERR_INVALID, OP_ERR_STALE_EPOCH,
    OP_FENCE_EPOCH, OP_PING, OP_PONG, OP_QUERY_COMMITTED, OP_SUBMIT_BATCH, TRACE_ID_LEN,
};
use crate::ffi::{pyra_ring, PyraRing, RingEntry, PYRA_SLOT_MAX_NDIM};

pub const DEFAULT_SLOTS: usize = SLOT_COUNT;
pub const DEFAULT_ARENA_BYTES: usize = 1 << 20;
pub const MAX_SOCKET_PATH_LEN: usize = 103;
pub const SLOT_PAYLOAD_STRIDE: usize = 64;

/// Persistent spine state shared across connection threads under a mutex.
pub struct SpineState {
    ring: PyraRing,
    arena: ShmArena,
    slots: usize,
    next_cursor: u32,
    committed_count: u32,
    rolling_digest: [u8; TRACE_ID_LEN],
}

impl SpineState {
    pub fn new(slots: usize, arena_bytes: usize) -> io::Result<Self> {
        if slots == 0 || slots > SLOT_COUNT {
            return Err(io::Error::new(
                ErrorKind::InvalidInput,
                format!("slots must be in 1..={SLOT_COUNT}, got {slots}"),
            ));
        }
        let min_bytes = DATA_OFFSET
            .checked_add(
                slots
                    .checked_mul(SLOT_PAYLOAD_STRIDE)
                    .ok_or_else(|| io::Error::new(ErrorKind::InvalidInput, "slots overflow"))?,
            )
            .ok_or_else(|| io::Error::new(ErrorKind::InvalidInput, "arena size overflow"))?;
        if arena_bytes < min_bytes {
            return Err(io::Error::new(
                ErrorKind::InvalidInput,
                format!("arena_bytes must be at least {min_bytes}, got {arena_bytes}"),
            ));
        }
        let mut ring = PyraRing::zeroed();
        pyra_ring::pyra_ring_init(&mut ring);
        let arena = ShmArena::create(arena_bytes)?;
        Ok(Self {
            ring,
            arena,
            slots,
            next_cursor: 0,
            committed_count: 0,
            rolling_digest: [0u8; TRACE_ID_LEN],
        })
    }

    pub fn epoch(&self) -> u64 {
        pyra_ring::pyra_ring_epoch(&self.ring)
    }

    pub fn next_cursor(&self) -> u32 {
        self.next_cursor
    }

    pub fn committed_count(&self) -> u32 {
        self.committed_count
    }

    pub fn rolling_digest(&self) -> [u8; TRACE_ID_LEN] {
        self.rolling_digest
    }

    pub fn arena(&self) -> &ShmArena {
        &self.arena
    }

    fn status_frame(&self, op: u8, epoch: u64) -> DoorbellFrame {
        DoorbellFrame::new(
            op,
            0,
            0,
            epoch,
            self.committed_count,
            self.next_cursor,
            self.rolling_digest,
        )
    }

    /// Handle one 32-byte doorbell frame according to the frozen M2 contract.
    pub fn handle_frame(&mut self, frame: DoorbellFrame) -> DoorbellFrame {
        let current_epoch = self.epoch();
        match frame.op {
            OP_PING => self.status_frame(OP_PONG, current_epoch),
            OP_QUERY_COMMITTED => self.status_frame(OP_ACK, current_epoch),
            OP_FENCE_EPOCH => {
                if frame.worker_id != 0 {
                    return self.status_frame(OP_ERR_INVALID, current_epoch);
                }
                let new_epoch = pyra_ring::pyra_ring_fence(&mut self.ring);
                self.status_frame(OP_ACK, new_epoch)
            }
            OP_SUBMIT_BATCH => {
                if frame.epoch != current_epoch {
                    return self.status_frame(OP_ERR_STALE_EPOCH, current_epoch);
                }
                if frame.cursor < self.next_cursor {
                    return self.status_frame(OP_ACK, current_epoch);
                }
                if frame.cursor > self.next_cursor {
                    return self.status_frame(OP_ERR_INVALID, current_epoch);
                }
                let slot_idx = frame.slot_idx as usize;
                if slot_idx >= self.slots {
                    return self.status_frame(OP_ERR_INVALID, current_epoch);
                }
                let (Some(next_cursor), Some(committed_count)) = (
                    self.next_cursor.checked_add(1),
                    self.committed_count.checked_add(1),
                ) else {
                    return self.status_frame(OP_ERR_INVALID, current_epoch);
                };

                let entry = RingEntry {
                    epoch: current_epoch,
                    slot_idx: frame.slot_idx,
                    cursor: frame.cursor,
                };
                if !pyra_ring::pyra_ring_push(&mut self.ring, current_epoch, entry) {
                    return self.status_frame(OP_ERR_INVALID, current_epoch);
                }
                let mut popped = RingEntry::default();
                if !pyra_ring::pyra_ring_pop(&mut self.ring, current_epoch, &mut popped)
                    || popped != entry
                {
                    return self.status_frame(OP_ERR_INVALID, current_epoch);
                }

                let mut shape = [0i64; PYRA_SLOT_MAX_NDIM];
                shape[0] = FRAME_SIZE as i64;
                let spec = LeaseSpec {
                    arena_offset: (DATA_OFFSET + slot_idx * SLOT_PAYLOAD_STRIDE) as u64,
                    ndim: 1,
                    dtype_bytes: 1,
                    shape,
                };
                let Ok(snap) = self.arena.publish(slot_idx, spec) else {
                    return self.status_frame(OP_ERR_INVALID, current_epoch);
                };
                let encoded = frame.encode();
                if let Some(dst) = self.arena.data_mut(&snap) {
                    dst.copy_from_slice(&encoded);
                }

                self.rolling_digest =
                    advance_rolling_digest(&self.rolling_digest, frame.cursor, &frame.trace_id);
                self.next_cursor = next_cursor;
                self.committed_count = committed_count;
                self.status_frame(OP_ACK, current_epoch)
            }
            _ => self.status_frame(OP_ERR_INVALID, current_epoch),
        }
    }
}

/// Removes the bound Unix domain socket file when dropped.
pub struct SocketGuard {
    path: PathBuf,
}

impl SocketGuard {
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for SocketGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

/// Validate `SUN_LEN <= 103`, non-empty, and no interior NUL byte.
pub fn validate_socket_path(path: &Path) -> io::Result<()> {
    let bytes = path.as_os_str().as_bytes();
    if bytes.is_empty() {
        return Err(io::Error::new(
            ErrorKind::InvalidInput,
            "socket path must not be empty",
        ));
    }
    if bytes.contains(&0) {
        return Err(io::Error::new(
            ErrorKind::InvalidInput,
            "socket path must not contain NUL bytes",
        ));
    }
    if bytes.len() > MAX_SOCKET_PATH_LEN {
        return Err(io::Error::new(
            ErrorKind::InvalidInput,
            format!(
                "socket path length {} exceeds SUN_LEN limit ({MAX_SOCKET_PATH_LEN})",
                bytes.len()
            ),
        ));
    }
    Ok(())
}

/// Securely prepare, bind, chmod `0600`, and return a nonblocking listener.
pub fn prepare_and_bind(path: &Path) -> io::Result<(UnixListener, SocketGuard)> {
    validate_socket_path(path)?;

    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() && !parent.exists() {
            DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(parent)?;
        }
    }

    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(io::Error::new(
                    ErrorKind::AlreadyExists,
                    format!("refusing to bind over symlink {}", path.display()),
                ));
            }
            if !meta.file_type().is_socket() {
                return Err(io::Error::new(
                    ErrorKind::AlreadyExists,
                    format!("refusing to bind over non-socket {}", path.display()),
                ));
            }
            fs::remove_file(path)?;
        }
        Err(e) if e.kind() == ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }

    let listener = UnixListener::bind(path)?;
    let guard = SocketGuard {
        path: path.to_path_buf(),
    };
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    listener.set_nonblocking(true)?;
    Ok((listener, guard))
}

fn read_frame_with_shutdown<F: Fn() -> bool>(
    stream: &mut UnixStream,
    should_stop: &F,
) -> io::Result<Option<DoorbellFrame>> {
    let mut buf = [0u8; FRAME_SIZE];
    let mut offset = 0usize;
    while offset < FRAME_SIZE {
        if should_stop() {
            return Ok(None);
        }
        match stream.read(&mut buf[offset..]) {
            Ok(0) => {
                if offset == 0 {
                    return Ok(None);
                }
                return Err(io::Error::new(
                    ErrorKind::UnexpectedEof,
                    "truncated doorbell frame",
                ));
            }
            Ok(n) => offset += n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::TimedOut => {
                if should_stop() {
                    return Ok(None);
                }
                continue;
            }
            Err(e) => return Err(e),
        }
    }
    Ok(Some(DoorbellFrame::decode(&buf)))
}

fn handle_client<F>(mut stream: UnixStream, state: Arc<Mutex<SpineState>>, should_stop: F)
where
    F: Fn() -> bool,
{
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_millis(100)));
    loop {
        let frame = match read_frame_with_shutdown(&mut stream, &should_stop) {
            Ok(Some(frame)) => frame,
            Ok(None) | Err(_) => return,
        };
        let reply = match state.lock() {
            Ok(mut guard) => guard.handle_frame(frame),
            Err(poisoned) => poisoned.into_inner().handle_frame(frame),
        };
        if reply.write_to(&mut stream).is_err() {
            return;
        }
    }
}

/// Accept loop serving thread-per-connection over `Arc<Mutex<SpineState>>`.
pub fn serve_with_shutdown<F>(
    listener: UnixListener,
    state: Arc<Mutex<SpineState>>,
    should_stop: F,
) -> io::Result<()>
where
    F: Fn() -> bool + Copy + Send + 'static,
{
    let mut workers: Vec<thread::JoinHandle<()>> = Vec::new();
    while !should_stop() {
        match listener.accept() {
            Ok((stream, _addr)) => {
                workers.retain(|h| !h.is_finished());
                let st = Arc::clone(&state);
                workers.push(thread::spawn(move || handle_client(stream, st, should_stop)));
            }
            Err(e) if e.kind() == ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(10));
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => {
                for handle in workers {
                    let _ = handle.join();
                }
                return Err(e);
            }
        }
    }
    for handle in workers {
        let _ = handle.join();
    }
    Ok(())
}
