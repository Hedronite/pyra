//// Pyra PID 1 OTP 28 control plane (zero NIFs, zero Hex dependencies).
////
//// Owns all typed domain models, exact 32-byte big-endian doorbell framing,
//// CLI parsing/validation, and WorkloadCoordinator state transitions.
//// Thin OTP 28 glue (supervisor, gen_server, OS ports, gen_tcp AF_UNIX,
//// file I/O, json:encode) lives in `pyra_control_ffi.erl`.

pub type OptStr {
  NoStr
  SomeStr(String)
}

pub type OptInt {
  NoInt
  SomeInt(Int)
}

pub type DoorbellOp {
  OpPing
  OpPong
  OpFenceEpoch
  OpSubmitBatch
  OpAck
  OpErrStaleEpoch
  OpErrInvalid
  OpQueryCommitted
  OpUnknown(Int)
}

pub fn op_to_int(op: DoorbellOp) -> Int {
  case op {
    OpPing -> 1
    OpPong -> 2
    OpFenceEpoch -> 3
    OpSubmitBatch -> 4
    OpAck -> 5
    OpErrStaleEpoch -> 6
    OpErrInvalid -> 7
    OpQueryCommitted -> 8
    OpUnknown(code) -> code
  }
}

pub fn op_from_int(code: Int) -> DoorbellOp {
  case code {
    1 -> OpPing
    2 -> OpPong
    3 -> OpFenceEpoch
    4 -> OpSubmitBatch
    5 -> OpAck
    6 -> OpErrStaleEpoch
    7 -> OpErrInvalid
    8 -> OpQueryCommitted
    other -> OpUnknown(other)
  }
}

pub type DoorbellFrame {
  DoorbellFrame(
    op: DoorbellOp,
    worker_id: Int,
    flags: Int,
    epoch: Int,
    slot_idx: Int,
    cursor: Int,
    trace_id: BitArray,
  )
}

pub fn encode_frame(frame: DoorbellFrame) -> BitArray {
  let op = op_to_int(frame.op)
  let wid = frame.worker_id
  let flags = frame.flags
  let epoch = frame.epoch
  let slot_idx = frame.slot_idx
  let cursor = frame.cursor
  let trace = frame.trace_id
  <<
    op:8,
    wid:8,
    flags:16-big,
    epoch:64-big,
    slot_idx:32-big,
    cursor:32-big,
    trace:bits,
  >>
}

pub fn decode_frame(bytes: BitArray) -> Result(DoorbellFrame, String) {
  case bytes {
    <<
      op:8,
      wid:8,
      flags:16-big,
      epoch:64-big,
      slot_idx:32-big,
      cursor:32-big,
      trace_id:bytes-size(12),
    >> ->
      Ok(DoorbellFrame(
        op: op_from_int(op),
        worker_id: wid,
        flags: flags,
        epoch: epoch,
        slot_idx: slot_idx,
        cursor: cursor,
        trace_id: trace_id,
      ))
    _ -> Error("expected exact 32-byte doorbell frame")
  }
}

pub fn ping_frame() -> BitArray {
  encode_frame(DoorbellFrame(
    op: OpPing,
    worker_id: 0,
    flags: 0,
    epoch: 0,
    slot_idx: 0,
    cursor: 0,
    trace_id: <<0:96>>,
  ))
}

pub fn fence_frame() -> BitArray {
  encode_frame(DoorbellFrame(
    op: OpFenceEpoch,
    worker_id: 0,
    flags: 0,
    epoch: 0,
    slot_idx: 0,
    cursor: 0,
    trace_id: <<0:96>>,
  ))
}

pub fn query_committed_frame() -> BitArray {
  encode_frame(DoorbellFrame(
    op: OpQueryCommitted,
    worker_id: 0,
    flags: 0,
    epoch: 0,
    slot_idx: 0,
    cursor: 0,
    trace_id: <<0:96>>,
  ))
}

pub fn on_ping_reply(bytes: BitArray) -> Result(Int, String) {
  case decode_frame(bytes) {
    Ok(DoorbellFrame(op: OpPong, epoch: ep, ..)) -> Ok(ep)
    Ok(_) -> Error("unexpected reply opcode to OP_PING")
    Error(msg) -> Error(msg)
  }
}

pub type ControlConfig {
  ControlConfig(
    socket: OptStr,
    total_batches: OptInt,
    spine_bin: OptStr,
    python_bin: OptStr,
    spine_pid_file: OptStr,
    pause_on_cursor: OptInt,
    ready_file: OptStr,
    pause_ms: OptInt,
    fenced_file: OptStr,
    release_file: OptStr,
    max_restarts: Int,
  )
}

pub fn default_config() -> ControlConfig {
  ControlConfig(
    socket: NoStr,
    total_batches: NoInt,
    spine_bin: NoStr,
    python_bin: NoStr,
    spine_pid_file: NoStr,
    pause_on_cursor: NoInt,
    ready_file: NoStr,
    pause_ms: NoInt,
    fenced_file: NoStr,
    release_file: NoStr,
    max_restarts: 16,
  )
}

pub fn parse_args(args: List(String)) -> Result(ControlConfig, String) {
  parse_args_loop(args, default_config())
}

fn parse_args_loop(
  args: List(String),
  cfg: ControlConfig,
) -> Result(ControlConfig, String) {
  case args {
    [] -> Ok(cfg)
    ["--socket", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, socket: SomeStr(val)))
    ["--total-batches", val, ..rest] ->
      case parse_int(val) {
        Ok(n) ->
          parse_args_loop(rest, ControlConfig(..cfg, total_batches: SomeInt(n)))
        Error(msg) -> Error(msg)
      }
    ["--spine-bin", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, spine_bin: SomeStr(val)))
    ["--python-bin", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, python_bin: SomeStr(val)))
    ["--spine-pid-file", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, spine_pid_file: SomeStr(val)))
    ["--pause-on-cursor", val, ..rest] ->
      case parse_int(val) {
        Ok(n) ->
          parse_args_loop(
            rest,
            ControlConfig(..cfg, pause_on_cursor: SomeInt(n)),
          )
        Error(msg) -> Error(msg)
      }
    ["--ready-file", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, ready_file: SomeStr(val)))
    ["--pause-ms", val, ..rest] ->
      case parse_int(val) {
        Ok(n) ->
          parse_args_loop(rest, ControlConfig(..cfg, pause_ms: SomeInt(n)))
        Error(msg) -> Error(msg)
      }
    ["--fenced-file", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, fenced_file: SomeStr(val)))
    ["--release-file", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, release_file: SomeStr(val)))
    ["--max-restarts", val, ..rest] ->
      case parse_int(val) {
        Ok(n) ->
          parse_args_loop(rest, ControlConfig(..cfg, max_restarts: n))
        Error(msg) -> Error(msg)
      }
    [other, ..] -> Error("unknown or incomplete argument: " <> other)
  }
}

pub fn validate_config(cfg: ControlConfig) -> Result(ControlConfig, String) {
  case cfg.socket, cfg.total_batches {
    NoStr, _ -> Error("missing required --socket")
    _, NoInt -> Error("missing required --total-batches")
    SomeStr(sock), SomeInt(total) -> {
      case string_byte_size(sock) > 103 {
        True -> Error("socket path exceeds 103 bytes")
        False ->
          case total < 0 {
            True -> Error("--total-batches must be >= 0")
            False ->
              case
                resolve_bin(cfg.spine_bin, "PYRA_SPINE_BIN", "pyra-spine"),
                resolve_bin(cfg.python_bin, "PYRA_PYTHON_BIN", "python3")
              {
                Ok(sb), Ok(pb) ->
                  Ok(ControlConfig(
                    ..cfg,
                    spine_bin: SomeStr(sb),
                    python_bin: SomeStr(pb),
                  ))
                Error(msg), _ -> Error(msg)
                _, Error(msg) -> Error(msg)
              }
          }
      }
    }
  }
}

// Config accessors so Erlang glue never depends on Gleam record tuple layout.
pub fn config_socket(cfg: ControlConfig) -> String {
  opt_str_or(cfg.socket, "")
}

pub fn config_spine_bin(cfg: ControlConfig) -> String {
  opt_str_or(cfg.spine_bin, "")
}

pub fn config_python_bin(cfg: ControlConfig) -> String {
  opt_str_or(cfg.python_bin, "")
}

pub fn config_spine_pid_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.spine_pid_file, "")
}

pub fn config_fenced_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.fenced_file, "")
}

pub fn config_release_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.release_file, "")
}

pub fn config_total_batches(cfg: ControlConfig) -> Int {
  case cfg.total_batches {
    SomeInt(n) -> n
    NoInt -> 0
  }
}

fn opt_str_or(opt: OptStr, default: String) -> String {
  case opt {
    SomeStr(s) -> s
    NoStr -> default
  }
}

pub type RunSummary {
  RunSummary(
    spine_pid: Int,
    initial_epoch: Int,
    final_epoch: Int,
    restarts: Int,
    committed_batches: Int,
    digest_bytes: BitArray,
  )
}

pub type CoordState {
  CoordState(
    config: ControlConfig,
    spine_pid: Int,
    initial_epoch: Int,
    current_epoch: Int,
    current_cursor: Int,
    total_batches: Int,
    attempt: Int,
    restarts: Int,
  )
}

pub fn new_coord_state(
  cfg: ControlConfig,
  spine_pid: Int,
  initial_epoch: Int,
) -> CoordState {
  CoordState(
    config: cfg,
    spine_pid: spine_pid,
    initial_epoch: initial_epoch,
    current_epoch: initial_epoch,
    current_cursor: 0,
    total_batches: config_total_batches(cfg),
    attempt: 0,
    restarts: 0,
  )
}

pub fn state_current_epoch(st: CoordState) -> Int {
  st.current_epoch
}

pub fn state_current_cursor(st: CoordState) -> Int {
  st.current_cursor
}

pub fn state_use_chaos_flags(st: CoordState) -> Bool {
  st.attempt == 0
}

pub fn state_restarts(st: CoordState) -> Int {
  st.restarts
}

pub fn state_initial_epoch(st: CoordState) -> Int {
  st.initial_epoch
}

pub fn state_spine_pid(st: CoordState) -> Int {
  st.spine_pid
}

pub type CoordDecision {
  DecisionQuery
  DecisionFence(next_state: CoordState)
  DecisionRespawn(next_state: CoordState)
  DecisionComplete(summary: RunSummary)
  DecisionFail(reason: String)
}

/// Transition triggered when a Python worker OS Port exits.
pub fn on_worker_exit(st: CoordState, exit_status: Int) -> CoordDecision {
  case exit_status == 0 {
    True -> DecisionQuery
    False -> {
      let next_restarts = st.restarts + 1
      let next_attempt = st.attempt + 1
      case next_restarts > st.config.max_restarts {
        True ->
          DecisionFail(
            "max restarts exceeded (last exit="
            <> int_to_string(exit_status)
            <> ")",
          )
        False ->
          DecisionFence(CoordState(
            ..st,
            restarts: next_restarts,
            attempt: next_attempt,
          ))
      }
    }
  }
}

/// Transition triggered when `OP_FENCE_EPOCH` returns a 32-byte frame.
pub fn on_fence_reply(st: CoordState, frame_bytes: BitArray) -> CoordDecision {
  case decode_frame(frame_bytes) {
    Ok(DoorbellFrame(op: OpAck, epoch: new_epoch, cursor: replay_cursor, ..)) ->
      DecisionRespawn(CoordState(
        ..st,
        current_epoch: new_epoch,
        current_cursor: replay_cursor,
      ))
    Ok(_) -> DecisionFail("OP_FENCE_EPOCH returned unexpected opcode")
    Error(msg) -> DecisionFail("OP_FENCE_EPOCH decode failed: " <> msg)
  }
}

/// Transition triggered when `OP_QUERY_COMMITTED` returns a 32-byte frame.
pub fn on_query_reply(st: CoordState, frame_bytes: BitArray) -> CoordDecision {
  case decode_frame(frame_bytes) {
    Ok(DoorbellFrame(
      op: OpAck,
      epoch: final_epoch,
      slot_idx: committed,
      trace_id: digest,
      ..,
    )) ->
      case committed == st.total_batches {
        True ->
          DecisionComplete(RunSummary(
            spine_pid: st.spine_pid,
            initial_epoch: st.initial_epoch,
            final_epoch: final_epoch,
            restarts: st.restarts,
            committed_batches: committed,
            digest_bytes: digest,
          ))
        False ->
          DecisionFail(
            "commit count mismatch: expected "
            <> int_to_string(st.total_batches)
            <> ", got "
            <> int_to_string(committed),
          )
      }
    Ok(_) -> DecisionFail("OP_QUERY_COMMITTED returned unexpected opcode")
    Error(msg) -> DecisionFail("OP_QUERY_COMMITTED decode failed: " <> msg)
  }
}

/// Build the argv list for spawning `pyra.worker`.
/// Optional one-shot chaos pause flags are included ONLY when `use_chaos` is True.
pub fn worker_args(st: CoordState) -> List(String) {
  let base = [
    "-m",
    "pyra.worker",
    "--socket",
    config_socket(st.config),
    "--epoch",
    int_to_string(st.current_epoch),
    "--cursor",
    int_to_string(st.current_cursor),
    "--total-batches",
    int_to_string(st.total_batches),
  ]
  case st.attempt == 0 {
    True -> append_list(base, chaos_args(st.config))
    False -> base
  }
}

fn chaos_args(cfg: ControlConfig) -> List(String) {
  let a1 = case cfg.pause_on_cursor {
    SomeInt(k) -> ["--pause-on-cursor", int_to_string(k)]
    NoInt -> []
  }
  let a2 = case cfg.ready_file {
    SomeStr(path) -> ["--ready-file", path]
    NoStr -> []
  }
  let a3 = case cfg.pause_ms {
    SomeInt(ms) -> ["--pause-ms", int_to_string(ms)]
    NoInt -> []
  }
  append_list(a1, append_list(a2, a3))
}

fn append_list(xs: List(a), ys: List(a)) -> List(a) {
  case xs {
    [] -> ys
    [head, ..tail] -> [head, ..append_list(tail, ys)]
  }
}

pub fn main() -> Int {
  let args = get_plain_args()
  case parse_args(args) {
    Ok(parsed) ->
      case validate_config(parsed) {
        Ok(cfg) -> run_supervisor(cfg)
        Error(msg) -> {
          print_stderr("pyra-control: " <> msg)
          halt_code(2)
        }
      }
    Error(msg) -> {
      print_stderr("pyra-control: " <> msg)
      halt_code(2)
    }
  }
}

@external(erlang, "pyra_control_ffi", "get_plain_args")
fn get_plain_args() -> List(String)

@external(erlang, "pyra_control_ffi", "parse_int")
fn parse_int(val: String) -> Result(Int, String)

@external(erlang, "pyra_control_ffi", "int_to_string")
fn int_to_string(val: Int) -> String

@external(erlang, "pyra_control_ffi", "string_byte_size")
fn string_byte_size(val: String) -> Int

@external(erlang, "pyra_control_ffi", "resolve_bin")
fn resolve_bin(
  opt: OptStr,
  env_var: String,
  fallback: String,
) -> Result(String, String)

@external(erlang, "pyra_control_ffi", "run_supervisor")
fn run_supervisor(cfg: ControlConfig) -> Int

@external(erlang, "pyra_control_ffi", "print_stderr")
fn print_stderr(msg: String) -> Nil

@external(erlang, "pyra_control_ffi", "halt_code")
fn halt_code(code: Int) -> Int
