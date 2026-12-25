//! Integration tests for the 32-byte BE doorbell protocol, `pyra_ring`
//! epoch fencing, rolling SHA-256 digest, UDS security guards, and
//! multi-client daemon survival.

use std::fs;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use pyra_spine::{
    advance_rolling_digest, prepare_and_bind, serve_with_shutdown, sha256, validate_socket_path,
    DoorbellFrame, SpineState, DEFAULT_ARENA_BYTES, DEFAULT_SLOTS, FRAME_SIZE, MAX_SOCKET_PATH_LEN,
    OP_ACK, OP_ERR_INVALID, OP_ERR_STALE_EPOCH, OP_FENCE_EPOCH, OP_PING, OP_PONG,
    OP_QUERY_COMMITTED, OP_SUBMIT_BATCH, TRACE_ID_LEN,
};

fn hex_string(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut s, "{b:02x}");
    }
    s
}

fn short_sock_path(tag: &str) -> PathBuf {
    static SEQ: AtomicUsize = AtomicUsize::new(0);
    let seq = SEQ.fetch_add(1, Ordering::Relaxed);
    let path = std::env::temp_dir().join(format!("p{}-{tag}-{seq}.sock", std::process::id()));
    assert!(
        path.as_os_str().len() <= MAX_SOCKET_PATH_LEN,
        "test socket path exceeds {MAX_SOCKET_PATH_LEN} bytes: {}",
        path.display()
    );
    path
}

fn round_trip(stream: &mut UnixStream, req: DoorbellFrame) -> DoorbellFrame {
    req.write_to(stream).expect("write frame");
    DoorbellFrame::read_from(stream).expect("read reply")
}

#[test]
fn sha256_matches_rfc6234_vectors() {
    assert_eq!(
        hex_string(&sha256(b"")),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    assert_eq!(
        hex_string(&sha256(b"abc")),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
}

#[test]
fn frame_round_trip_big_endian() {
    let trace = [0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x10, 0x20, 0x30, 0x40];
    let frame = DoorbellFrame::new(
        OP_SUBMIT_BATCH,
        7,
        0x1234,
        0x0102_0304_0506_0708,
        0x0a0b_0c0d,
        0x0e0f_1011,
        trace,
    );
    let raw = frame.encode();
    assert_eq!(raw.len(), FRAME_SIZE);
    assert_eq!(raw[0], OP_SUBMIT_BATCH);
    assert_eq!(raw[1], 7);
    assert_eq!(&raw[2..4], &[0x12, 0x34]);
    assert_eq!(&raw[4..12], &[0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]);
    assert_eq!(&raw[12..16], &[0x0a, 0x0b, 0x0c, 0x0d]);
    assert_eq!(&raw[16..20], &[0x0e, 0x0f, 0x10, 0x11]);
    assert_eq!(&raw[20..32], &trace);
    assert_eq!(DoorbellFrame::decode(&raw), frame);
}

#[test]
fn state_machine_ping_submit_fence_stale_idempotent_gap() {
    let mut state = SpineState::new(DEFAULT_SLOTS, DEFAULT_ARENA_BYTES).expect("init state");
    let zero = [0u8; TRACE_ID_LEN];

    let pong = state.handle_frame(DoorbellFrame::new(OP_PING, 0, 0, 0, 0, 0, zero));
    assert_eq!(pong.op, OP_PONG);
    assert_eq!(pong.epoch, 1);
    assert_eq!(pong.slot_idx, 0);
    assert_eq!(pong.cursor, 0);
    assert_eq!(pong.trace_id, zero);

    let bad_op = state.handle_frame(DoorbellFrame::new(0x7f, 0, 0, 0, 0, 0, zero));
    assert_eq!(bad_op.op, OP_ERR_INVALID);
    assert_eq!(bad_op.epoch, 1);

    let t0 = [0x11; TRACE_ID_LEN];
    let sub0 = DoorbellFrame::new(OP_SUBMIT_BATCH, 1, 0, 1, 0, 0, t0);
    let ack0 = state.handle_frame(sub0);
    let expected0 = advance_rolling_digest(&zero, 0, &t0);
    assert_eq!(ack0.op, OP_ACK);
    assert_eq!(ack0.epoch, 1);
    assert_eq!(ack0.slot_idx, 1);
    assert_eq!(ack0.cursor, 1);
    assert_eq!(ack0.trace_id, expected0);

    // Verify slot 0 was published in ShmArena with the 32B frame payload.
    let snap = state.arena().snapshot(0).expect("slot 0 snapshot");
    assert_eq!(snap.byte_len, FRAME_SIZE as u64);
    assert_eq!(state.arena().data(&snap), Some(sub0.encode().as_slice()));

    // Idempotent replay of cursor 0 does not double-apply.
    let replay0 = state.handle_frame(sub0);
    assert_eq!(replay0.op, OP_ACK);
    assert_eq!(replay0.slot_idx, 1);
    assert_eq!(replay0.cursor, 1);
    assert_eq!(replay0.trace_id, expected0);

    // Out-of-order gap (cursor 2 > next_cursor 1) rejected with zero mutation.
    let gap = state.handle_frame(DoorbellFrame::new(OP_SUBMIT_BATCH, 1, 0, 1, 2, 2, [0x22; 12]));
    assert_eq!(gap.op, OP_ERR_INVALID);
    assert_eq!(state.committed_count(), 1);
    assert_eq!(state.next_cursor(), 1);
    assert_eq!(state.rolling_digest(), expected0);

    // Non-supervisor worker_id != 0 cannot fence epoch.
    let bad_fence = state.handle_frame(DoorbellFrame::new(OP_FENCE_EPOCH, 1, 0, 1, 0, 0, zero));
    assert_eq!(bad_fence.op, OP_ERR_INVALID);
    assert_eq!(state.epoch(), 1);

    // Supervisor fences epoch 1 -> 2, preserving committed cursor and digest.
    let fence = state.handle_frame(DoorbellFrame::new(OP_FENCE_EPOCH, 0, 0, 1, 0, 0, zero));
    assert_eq!(fence.op, OP_ACK);
    assert_eq!(fence.epoch, 2);
    assert_eq!(fence.slot_idx, 1);
    assert_eq!(fence.cursor, 1);
    assert_eq!(fence.trace_id, expected0);

    // Stale epoch-1 submit is rejected with zero state mutation.
    let stale = state.handle_frame(DoorbellFrame::new(OP_SUBMIT_BATCH, 1, 0, 1, 1, 1, [0x33; 12]));
    assert_eq!(stale.op, OP_ERR_STALE_EPOCH);
    assert_eq!(stale.epoch, 2);
    assert_eq!(stale.slot_idx, 1);
    assert_eq!(stale.cursor, 1);
    assert_eq!(stale.trace_id, expected0);
    assert_eq!(state.committed_count(), 1);
    assert_eq!(state.next_cursor(), 1);
    assert_eq!(state.rolling_digest(), expected0);

    // Fresh epoch-2 submit advances cursor 1 -> 2.
    let t1 = [0x44; TRACE_ID_LEN];
    let ack1 = state.handle_frame(DoorbellFrame::new(OP_SUBMIT_BATCH, 1, 0, 2, 1, 1, t1));
    let expected1 = advance_rolling_digest(&expected0, 1, &t1);
    assert_eq!(ack1.op, OP_ACK);
    assert_eq!(ack1.epoch, 2);
    assert_eq!(ack1.slot_idx, 2);
    assert_eq!(ack1.cursor, 2);
    assert_eq!(ack1.trace_id, expected1);

    let query = state.handle_frame(DoorbellFrame::new(OP_QUERY_COMMITTED, 0, 0, 0, 0, 0, zero));
    assert_eq!(query, ack1);
}

#[test]
fn socket_path_security_guards() {
    let too_long = PathBuf::from(format!("/{}.sock", "a".repeat(MAX_SOCKET_PATH_LEN)));
    assert!(validate_socket_path(&too_long).is_err());

    // Refuse symlink at target path.
    let sym_path = short_sock_path("sym");
    let _ = fs::remove_file(&sym_path);
    symlink("/nonexistent-target", &sym_path).expect("create symlink");
    assert!(prepare_and_bind(&sym_path).is_err());
    fs::remove_file(&sym_path).expect("remove symlink");

    // Refuse regular file at target path.
    let file_path = short_sock_path("reg");
    fs::write(&file_path, b"not a socket").expect("write regular file");
    assert!(prepare_and_bind(&file_path).is_err());
    fs::remove_file(&file_path).expect("remove regular file");

    // Bind cleanly, verify 0600 mode, and unlink on guard drop.
    let sock_path = short_sock_path("perm");
    {
        let (_listener, guard) = prepare_and_bind(&sock_path).expect("bind socket");
        let mode = fs::metadata(guard.path()).expect("stat socket").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert!(sock_path.exists());
    }
    assert!(!sock_path.exists(), "SocketGuard must unlink socket on drop");
}

#[test]
fn uds_concurrent_multi_client_and_abrupt_disconnect_survival() {
    let sock_path = short_sock_path("srv");
    let state = Arc::new(Mutex::new(
        SpineState::new(DEFAULT_SLOTS, DEFAULT_ARENA_BYTES).expect("init state"),
    ));
    let (listener, guard) = prepare_and_bind(&sock_path).expect("bind");

    static STOP: AtomicBool = AtomicBool::new(false);
    STOP.store(false, Ordering::Release);
    fn should_stop() -> bool {
        STOP.load(Ordering::Acquire)
    }

    let srv_state = Arc::clone(&state);
    let server = thread::spawn(move || {
        serve_with_shutdown(listener, srv_state, should_stop).expect("serve");
        drop(guard);
    });

    // Abruptly disconnect a client after writing partial bytes.
    {
        let mut s = UnixStream::connect(&sock_path).expect("connect abrupt");
        use std::io::Write;
        s.write_all(&[OP_PING, 0, 0]).expect("partial write");
    }

    // Multiple concurrent clients hammer OP_PING and sequential OP_SUBMIT_BATCH.
    let mut handles = Vec::new();
    for _ in 0..4 {
        let p = sock_path.clone();
        handles.push(thread::spawn(move || {
            let mut s = UnixStream::connect(&p).expect("connect ping client");
            for _ in 0..8 {
                let r = round_trip(&mut s, DoorbellFrame::new(OP_PING, 0, 0, 0, 0, 0, [0; 12]));
                assert_eq!(r.op, OP_PONG);
            }
        }));
    }

    let mut sup = UnixStream::connect(&sock_path).expect("connect supervisor");
    let mut expected_digest = [0u8; TRACE_ID_LEN];
    for cursor in 0u32..4 {
        let trace = [cursor as u8 + 1; TRACE_ID_LEN];
        let ack = round_trip(
            &mut sup,
            DoorbellFrame::new(OP_SUBMIT_BATCH, 1, 0, 1, cursor % 16, cursor, trace),
        );
        expected_digest = advance_rolling_digest(&expected_digest, cursor, &trace);
        assert_eq!(ack.op, OP_ACK);
        assert_eq!(ack.cursor, cursor + 1);
        assert_eq!(ack.slot_idx, cursor + 1);
        assert_eq!(ack.trace_id, expected_digest);
    }

    let fenced = round_trip(
        &mut sup,
        DoorbellFrame::new(OP_FENCE_EPOCH, 0, 0, 1, 0, 0, [0; 12]),
    );
    assert_eq!(fenced.op, OP_ACK);
    assert_eq!(fenced.epoch, 2);

    let stale = round_trip(
        &mut sup,
        DoorbellFrame::new(OP_SUBMIT_BATCH, 1, 0, 1, 4, 4, [0x99; 12]),
    );
    assert_eq!(stale.op, OP_ERR_STALE_EPOCH);
    assert_eq!(stale.epoch, 2);

    for h in handles {
        h.join().expect("client thread");
    }
    drop(sup);

    STOP.store(true, Ordering::Release);
    server.join().expect("server thread");
    // Ensure a brief margin is not needed and socket is removed.
    thread::sleep(Duration::from_millis(10));
    assert!(!sock_path.exists());
}

#[test]
fn stalled_partial_frame_client_does_not_block_shutdown() {
    let sock_path = short_sock_path("stall");
    let state = Arc::new(Mutex::new(
        SpineState::new(DEFAULT_SLOTS, DEFAULT_ARENA_BYTES).expect("init state"),
    ));
    let (listener, guard) = prepare_and_bind(&sock_path).expect("bind");

    static STOP_STALLED: AtomicBool = AtomicBool::new(false);
    STOP_STALLED.store(false, Ordering::Release);
    fn should_stop_stalled() -> bool {
        STOP_STALLED.load(Ordering::Acquire)
    }

    let srv_state = Arc::clone(&state);
    let server = thread::spawn(move || {
        serve_with_shutdown(listener, srv_state, should_stop_stalled).expect("serve");
        drop(guard);
    });

    // Hold a client connection open with an incomplete 3-byte frame while signaling shutdown.
    let mut stalled = UnixStream::connect(&sock_path).expect("connect stalled");
    use std::io::Write;
    stalled.write_all(&[OP_PING, 0, 0]).expect("partial write");
    stalled.flush().expect("flush partial write");
    thread::sleep(Duration::from_millis(30));

    STOP_STALLED.store(true, Ordering::Release);
    let (tx, rx) = std::sync::mpsc::channel();
    let waiter = thread::spawn(move || {
        server.join().expect("server thread");
        let _ = tx.send(());
    });
    rx.recv_timeout(Duration::from_secs(2))
        .expect("server must shut down even with a stalled partial-frame client");
    waiter.join().expect("waiter thread");
    assert!(!sock_path.exists(), "socket must be unlinked on shutdown");
    drop(stalled);
}
