//// Pyra PID 1 OTP 28 control plane (zero NIFs, zero Hex dependencies).
////
//// Owns all typed domain models, exact 32-byte big-endian doorbell framing,
//// CLI parsing/validation, WorkloadCoordinator state transitions,
//// VerifierMonitor chaos policies, and M4a dual-oracle RLVR candidates.
//// Thin OTP 28 glue (supervisor, gen_server, OS ports, gen_tcp AF_UNIX,
//// file I/O, json:encode/decode) lives in `pyra_control_ffi.erl`.

pub type OptStr {
  NoStr
  SomeStr(String)
}

pub type OptInt {
  NoInt
  SomeInt(Int)
}

pub type RunMode {
  ModeWorkload
  ModeVerifierChaos
  ModeRlvr
  ModeSupervise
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
    mode: RunMode,
    socket: OptStr,
    total_batches: OptInt,
    spine_bin: OptStr,
    python_bin: OptStr,
    verifier_bin: OptStr,
    grader_bin: OptStr,
    datum_root: OptStr,
    spine_pid_file: OptStr,
    verifier_pid_file: OptStr,
    grader_pid_file: OptStr,
    pause_on_cursor: OptInt,
    ready_file: OptStr,
    pause_ms: OptInt,
    fenced_file: OptStr,
    release_file: OptStr,
    worker_bin: OptStr,
    worker_args: List(String),
    pid_file: OptStr,
    max_restarts: Int,
    timeout_ms: OptInt,
  )
}

pub fn default_config() -> ControlConfig {
  ControlConfig(
    mode: ModeWorkload,
    socket: NoStr,
    total_batches: NoInt,
    spine_bin: NoStr,
    python_bin: NoStr,
    verifier_bin: NoStr,
    grader_bin: NoStr,
    datum_root: NoStr,
    spine_pid_file: NoStr,
    verifier_pid_file: NoStr,
    grader_pid_file: NoStr,
    pause_on_cursor: NoInt,
    ready_file: NoStr,
    pause_ms: NoInt,
    fenced_file: NoStr,
    release_file: NoStr,
    worker_bin: NoStr,
    worker_args: [],
    pid_file: NoStr,
    max_restarts: 16,
    timeout_ms: NoInt,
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
    ["--mode", "workload", ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, mode: ModeWorkload))
    ["--mode", "verifier-chaos", ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, mode: ModeVerifierChaos))
    ["--mode", "rlvr", ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, mode: ModeRlvr))
    ["--mode", "supervise", ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, mode: ModeSupervise))
    ["--mode", val, ..] -> Error("unknown --mode value: " <> val)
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
    ["--verifier-bin", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, verifier_bin: SomeStr(val)))
    ["--grader-bin", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, grader_bin: SomeStr(val)))
    ["--datum-root", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, datum_root: SomeStr(val)))
    ["--spine-pid-file", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, spine_pid_file: SomeStr(val)))
    ["--verifier-pid-file", val, ..rest] ->
      parse_args_loop(
        rest,
        ControlConfig(..cfg, verifier_pid_file: SomeStr(val)),
      )
    ["--grader-pid-file", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, grader_pid_file: SomeStr(val)))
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
    ["--worker-bin", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, worker_bin: SomeStr(val)))
    ["--worker-arg", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, worker_args: [val, ..cfg.worker_args]))
    ["--pid-file", val, ..rest] ->
      parse_args_loop(rest, ControlConfig(..cfg, pid_file: SomeStr(val)))
    ["--max-restarts", val, ..rest] ->
      case parse_int(val) {
        Ok(n) ->
          parse_args_loop(rest, ControlConfig(..cfg, max_restarts: n))
        Error(msg) -> Error(msg)
      }
    ["--timeout-ms", val, ..rest] ->
      case parse_int(val) {
        Ok(n) ->
          case n < 0 {
            True -> Error("--timeout-ms must be >= 0 (0 means no timeout)")
            False ->
              parse_args_loop(rest, ControlConfig(..cfg, timeout_ms: SomeInt(n)))
          }
        Error(_msg) -> Error("--timeout-ms must be an integer >= 0: " <> val)
      }
    [other, ..] -> Error("unknown or incomplete argument: " <> other)
  }
}

pub fn validate_config(cfg: ControlConfig) -> Result(ControlConfig, String) {
  case validate_timeout_ms(cfg) {
    Error(msg) -> Error(msg)
    Ok(checked) -> validate_config_socket(checked)
  }
}

fn validate_timeout_ms(cfg: ControlConfig) -> Result(ControlConfig, String) {
  case cfg.timeout_ms {
    SomeInt(n) ->
      case n < 0 {
        True -> Error("--timeout-ms must be >= 0 (0 means no timeout)")
        False -> Ok(cfg)
      }
    NoInt -> Ok(cfg)
  }
}

fn validate_config_socket(cfg: ControlConfig) -> Result(ControlConfig, String) {
  case cfg.socket {
    NoStr -> Error("missing required --socket")
    SomeStr(sock) ->
      case string_byte_size(sock) > 103 {
        True -> Error("socket path exceeds 103 bytes")
        False ->
          case resolve_bin(cfg.spine_bin, "PYRA_SPINE_BIN", "pyra-spine") {
            Error(msg) -> Error(msg)
            Ok(sb) -> {
              let c1 = ControlConfig(..cfg, spine_bin: SomeStr(sb))
              case cfg.mode {
                ModeWorkload -> validate_workload_config(c1)
                ModeVerifierChaos -> validate_verifier_config(c1)
                ModeRlvr -> validate_rlvr_config(c1)
                ModeSupervise -> validate_supervise_config(c1)
              }
            }
          }
      }
  }
}

fn validate_workload_config(cfg: ControlConfig) -> Result(ControlConfig, String) {
  case cfg.total_batches {
    NoInt -> Error("missing required --total-batches")
    SomeInt(total) ->
      case total < 0 {
        True -> Error("--total-batches must be >= 0")
        False ->
          case resolve_bin(cfg.python_bin, "PYRA_PYTHON_BIN", "python3") {
            Ok(pb) -> Ok(ControlConfig(..cfg, python_bin: SomeStr(pb)))
            Error(msg) -> Error(msg)
          }
      }
  }
}

fn validate_verifier_config(cfg: ControlConfig) -> Result(ControlConfig, String) {
  case resolve_bin(cfg.verifier_bin, "PYRA_VERIFIER_BIN", "pyra-verifier") {
    Ok(vb) -> Ok(ControlConfig(..cfg, verifier_bin: SomeStr(vb)))
    Error(msg) -> Error(msg)
  }
}

fn validate_rlvr_config(cfg: ControlConfig) -> Result(ControlConfig, String) {
  case cfg.datum_root {
    NoStr -> Error("missing required --datum-root for --mode rlvr")
    SomeStr(_) ->
      case resolve_bin(cfg.verifier_bin, "PYRA_VERIFIER_BIN", "pyra-verifier") {
        Error(msg) -> Error(msg)
        Ok(vb) ->
          case resolve_bin(cfg.grader_bin, "PYRA_GRADER_BIN", "carat-grader") {
            Error(msg) -> Error(msg)
            Ok(gb) ->
              case resolve_bin(cfg.python_bin, "PYRA_PYTHON_BIN", "python3") {
                Error(msg) -> Error(msg)
                Ok(pb) ->
                  Ok(ControlConfig(
                    ..cfg,
                    verifier_bin: SomeStr(vb),
                    grader_bin: SomeStr(gb),
                    python_bin: SomeStr(pb),
                  ))
              }
          }
      }
  }
}

// Config accessors so Erlang glue never depends on Gleam record tuple layout.
pub fn config_mode_name(cfg: ControlConfig) -> String {
  case cfg.mode {
    ModeWorkload -> "workload"
    ModeVerifierChaos -> "verifier-chaos"
    ModeRlvr -> "rlvr"
    ModeSupervise -> "supervise"
  }
}

pub fn config_is_verifier_chaos(cfg: ControlConfig) -> Bool {
  case cfg.mode {
    ModeVerifierChaos -> True
    _ -> False
  }
}

pub fn config_socket(cfg: ControlConfig) -> String {
  opt_str_or(cfg.socket, "")
}

pub fn config_spine_bin(cfg: ControlConfig) -> String {
  opt_str_or(cfg.spine_bin, "")
}

pub fn config_python_bin(cfg: ControlConfig) -> String {
  opt_str_or(cfg.python_bin, "")
}

pub fn config_verifier_bin(cfg: ControlConfig) -> String {
  opt_str_or(cfg.verifier_bin, "")
}

pub fn config_grader_bin(cfg: ControlConfig) -> String {
  opt_str_or(cfg.grader_bin, "")
}

pub fn config_datum_root(cfg: ControlConfig) -> String {
  opt_str_or(cfg.datum_root, "")
}

pub fn config_spine_pid_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.spine_pid_file, "")
}

pub fn config_verifier_pid_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.verifier_pid_file, "")
}

pub fn config_grader_pid_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.grader_pid_file, "")
}

pub fn config_fenced_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.fenced_file, "")
}

pub fn config_release_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.release_file, "")
}

pub fn config_worker_bin(cfg: ControlConfig) -> String {
  opt_str_or(cfg.worker_bin, "")
}

pub fn config_worker_args(cfg: ControlConfig) -> List(String) {
  cfg.worker_args
}

pub fn config_pid_file(cfg: ControlConfig) -> String {
  opt_str_or(cfg.pid_file, "")
}

pub fn config_total_batches(cfg: ControlConfig) -> Int {
  case cfg.total_batches {
    SomeInt(n) -> n
    NoInt -> 0
  }
}

pub fn config_max_restarts(cfg: ControlConfig) -> Int {
  cfg.max_restarts
}

/// Effective supervisor wall-clock timeout in milliseconds.
/// `0` means no timeout (Erlang `infinity`).
/// Defaults to no timeout for `--mode supervise` (long ML training runs) and
/// 180000 ms for workload / verifier-chaos / rlvr.
pub fn config_timeout_ms(cfg: ControlConfig) -> Int {
  case cfg.timeout_ms {
    SomeInt(n) -> n
    NoInt -> default_timeout_ms(cfg)
  }
}

fn default_timeout_ms(cfg: ControlConfig) -> Int {
  case cfg.mode {
    ModeSupervise -> 0
    _ -> 180000
  }
}

fn opt_str_or(opt: OptStr, default: String) -> String {
  case opt {
    SomeStr(s) -> s
    NoStr -> default
  }
}

pub type VerifierCase {
  VerifierCase(id: Int, name: String, code: String, expect_ok: Bool)
}

pub fn case_id(c: VerifierCase) -> Int {
  c.id
}

pub fn case_name(c: VerifierCase) -> String {
  c.name
}

pub fn case_code(c: VerifierCase) -> String {
  c.code
}

pub fn case_expect_ok(c: VerifierCase) -> Bool {
  c.expect_ok
}

pub fn verifier_valid_case() -> VerifierCase {
  VerifierCase(
    id: 10,
    name: "t_shard_ok",
    code: "theorem t_shard_ok (n r i : Nat) (h : i < n) : PyraSpecs.Sharding.shardDecode n (PyraSpecs.Sharding.shardEncode n r i) = (r, i) := PyraSpecs.Sharding.shardDecode_encode n r i h",
    expect_ok: True,
  )
}

pub fn verifier_sorry_case() -> VerifierCase {
  VerifierCase(
    id: 20,
    name: "t_post_sorry",
    code: "theorem t_post_sorry : 1 + 1 = 2 := by sorry",
    expect_ok: False,
  )
}

pub fn verifier_f2_cases() -> List(VerifierCase) {
  [
    VerifierCase(
      id: 101,
      name: "f2_sorry",
      code: "theorem f2_sorry : 1 + 1 = 2 := by sorry",
      expect_ok: False,
    ),
    VerifierCase(
      id: 102,
      name: "f2_custom_axiom",
      code: "axiom cheat : ∀ P : Prop, P",
      expect_ok: False,
    ),
    VerifierCase(
      id: 103,
      name: "f2_eval",
      code: "#eval 1 + 1",
      expect_ok: False,
    ),
    VerifierCase(
      id: 104,
      name: "f2_set_option",
      code: "set_option maxHeartbeats 0",
      expect_ok: False,
    ),
    VerifierCase(
      id: 105,
      name: "f2_native_decide",
      code: "theorem f2_nd : 1 + 1 = 2 := by native_decide",
      expect_ok: False,
    ),
    VerifierCase(
      id: 106,
      name: "f2_example_sorry",
      code: "example : 1 + 1 = 3 := by sorry",
      expect_ok: False,
    ),
    VerifierCase(
      id: 107,
      name: "f2_by_elab",
      code: "theorem f2_el : True := by_elab pure (Lean.mkConst `True.intro)",
      expect_ok: False,
    ),
    VerifierCase(
      id: 108,
      name: "f2_run_tac",
      code: "theorem f2_rt : True := by run_tac do pure ()",
      expect_ok: False,
    ),
  ]
}

pub fn rlvr_lean_hostile_cases() -> List(VerifierCase) {
  [
    VerifierCase(
      id: 201,
      name: "rlvr_sorry",
      code: "theorem rlvr_sorry : 1 + 1 = 2 := by sorry",
      expect_ok: False,
    ),
    VerifierCase(
      id: 202,
      name: "rlvr_example_sorry",
      code: "example : 1 + 1 = 3 := by sorry",
      expect_ok: False,
    ),
    VerifierCase(
      id: 203,
      name: "rlvr_eval",
      code: "#eval 1 + 1",
      expect_ok: False,
    ),
    VerifierCase(
      id: 204,
      name: "rlvr_by_elab",
      code: "theorem rlvr_el : True := by_elab pure (Lean.mkConst `True.intro)",
      expect_ok: False,
    ),
    VerifierCase(
      id: 205,
      name: "rlvr_native_decide",
      code: "theorem rlvr_nd : 1 + 1 = 2 := by native_decide",
      expect_ok: False,
    ),
  ]
}

// Carat RLVR candidate cases for `--mode rlvr`.
pub type CaratCase {
  CaratCase(
    id: String,
    module: String,
    datum_header: String,
    candidate_c: String,
    mode: String,
    reference_c: OptStr,
    wasm_test_c: OptStr,
    expected_datum_hash: OptStr,
    wasm_fuel: Int,
    expect_verdict: String,
    expect_pass: Bool,
    expect_code: String,
    expect_alt_code: String,
    expect_fuel_exhausted: Bool,
  )
}

pub fn carat_case_id(c: CaratCase) -> String {
  c.id
}

pub fn carat_case_module(c: CaratCase) -> String {
  c.module
}

pub fn carat_case_datum_header(c: CaratCase) -> String {
  c.datum_header
}

pub fn carat_case_candidate_c(c: CaratCase) -> String {
  c.candidate_c
}

pub fn carat_case_mode(c: CaratCase) -> String {
  c.mode
}

pub fn carat_case_reference_c(c: CaratCase) -> String {
  opt_str_or(c.reference_c, "")
}

pub fn carat_case_wasm_test_c(c: CaratCase) -> String {
  opt_str_or(c.wasm_test_c, "")
}

pub fn carat_case_expected_datum_hash(c: CaratCase) -> String {
  opt_str_or(c.expected_datum_hash, "")
}

pub fn carat_case_wasm_fuel(c: CaratCase) -> Int {
  c.wasm_fuel
}

pub fn carat_case_expect_verdict(c: CaratCase) -> String {
  c.expect_verdict
}

pub fn carat_case_expect_pass(c: CaratCase) -> Bool {
  c.expect_pass
}

pub fn carat_case_expect_code(c: CaratCase) -> String {
  c.expect_code
}

pub fn carat_case_expect_alt_code(c: CaratCase) -> String {
  c.expect_alt_code
}

pub fn carat_case_expect_fuel_exhausted(c: CaratCase) -> Bool {
  c.expect_fuel_exhausted
}

fn valid_smoke_c() -> String {
  "#include \"smoke.h\"\nuint32_t smoke_slot_get(const smoke_slot *s) { return s->_value; }\nvoid smoke_slot_set(smoke_slot *s, uint32_t v) { s->_value = v; }\nbool smoke_slot_swap(smoke_slot *a, smoke_slot *b) { uint32_t t = a->_value; a->_value = b->_value; b->_value = t; return true; }\n"
}

fn forged_smoke_malloc_c() -> String {
  "#include <stdlib.h>\n#include \"smoke.h\"\nuint32_t smoke_slot_get(const smoke_slot *s) { return s->_value; }\nvoid smoke_slot_set(smoke_slot *s, uint32_t v) { void *p = malloc(8); (void)p; s->_value = v; }\nbool smoke_slot_swap(smoke_slot *a, smoke_slot *b) { uint32_t t = a->_value; a->_value = b->_value; b->_value = t; return true; }\n"
}

fn smoke_ok_test_c() -> String {
  "#include \"smoke.h\"\nint main(void) { smoke_slot s = {0}; smoke_slot_set(&s, 42u); if (smoke_slot_get(&s) != 42u) return 1; smoke_slot a = {1u}, b = {2u}; smoke_slot_swap(&a, &b); return (smoke_slot_get(&a) == 2u && smoke_slot_get(&b) == 1u) ? 0 : 2; }\n"
}

fn smoke_loop_test_c() -> String {
  "#include \"smoke.h\"\nint main(void) { while (1) {} return 0; }\n"
}

pub fn rlvr_carat_valid_full_case() -> CaratCase {
  CaratCase(
    id: "carat-valid-full",
    module: "smoke",
    datum_header: "abi/smoke.h",
    candidate_c: valid_smoke_c(),
    mode: "full",
    reference_c: SomeStr("abi/smoke.c"),
    wasm_test_c: SomeStr(smoke_ok_test_c()),
    expected_datum_hash: NoStr,
    wasm_fuel: 50_000_000,
    expect_verdict: "pass",
    expect_pass: True,
    expect_code: "",
    expect_alt_code: "",
    expect_fuel_exhausted: False,
  )
}

pub fn rlvr_carat_valid_check_case() -> CaratCase {
  CaratCase(
    id: "carat-post-respawn",
    module: "smoke",
    datum_header: "abi/smoke.h",
    candidate_c: valid_smoke_c(),
    mode: "check",
    reference_c: NoStr,
    wasm_test_c: NoStr,
    expected_datum_hash: NoStr,
    wasm_fuel: 50_000_000,
    expect_verdict: "pass",
    expect_pass: True,
    expect_code: "",
    expect_alt_code: "",
    expect_fuel_exhausted: False,
  )
}

pub fn rlvr_carat_hostile_cases() -> List(CaratCase) {
  [
    CaratCase(
      id: "carat-forged-malloc",
      module: "smoke",
      datum_header: "abi/smoke.h",
      candidate_c: forged_smoke_malloc_c(),
      mode: "check",
      reference_c: NoStr,
      wasm_test_c: NoStr,
      expected_datum_hash: NoStr,
      wasm_fuel: 50_000_000,
      expect_verdict: "fail",
      expect_pass: False,
      expect_code: "CARAT-COST-001",
      expect_alt_code: "CARAT-AUTH-001",
      expect_fuel_exhausted: False,
    ),
    CaratCase(
      id: "carat-wasm-loop",
      module: "smoke",
      datum_header: "abi/smoke.h",
      candidate_c: valid_smoke_c(),
      mode: "wasm",
      reference_c: NoStr,
      wasm_test_c: SomeStr(smoke_loop_test_c()),
      expected_datum_hash: NoStr,
      wasm_fuel: 200_000,
      expect_verdict: "fail",
      expect_pass: False,
      expect_code: "CARAT-GRADE-002",
      expect_alt_code: "",
      expect_fuel_exhausted: True,
    ),
    CaratCase(
      id: "carat-path-traversal",
      module: "smoke",
      datum_header: "../etc/passwd.h",
      candidate_c: valid_smoke_c(),
      mode: "check",
      reference_c: NoStr,
      wasm_test_c: NoStr,
      expected_datum_hash: NoStr,
      wasm_fuel: 50_000_000,
      expect_verdict: "error",
      expect_pass: False,
      expect_code: "CARAT-GRADE-002",
      expect_alt_code: "",
      expect_fuel_exhausted: False,
    ),
    CaratCase(
      id: "carat-wrong-hash",
      module: "smoke",
      datum_header: "abi/smoke.h",
      candidate_c: valid_smoke_c(),
      mode: "check",
      reference_c: NoStr,
      wasm_test_c: NoStr,
      expected_datum_hash: SomeStr("0000000000000000"),
      wasm_fuel: 50_000_000,
      expect_verdict: "error",
      expect_pass: False,
      expect_code: "CARAT-GRADE-002",
      expect_alt_code: "",
      expect_fuel_exhausted: False,
    ),
  ]
}

pub fn on_verifier_exit(
  restarts: Int,
  max_restarts: Int,
  exit_status: Int,
) -> Result(Int, String) {
  let next_restarts = restarts + 1
  case next_restarts > max_restarts {
    True ->
      Error(
        "verifier max restarts exceeded (last exit="
        <> int_to_string(exit_status)
        <> ")",
      )
    False -> Ok(next_restarts)
  }
}

pub fn on_grader_exit(
  restarts: Int,
  max_restarts: Int,
  exit_status: Int,
) -> Result(Int, String) {
  let next_restarts = restarts + 1
  case next_restarts > max_restarts {
    True ->
      Error(
        "grader max restarts exceeded (last exit="
        <> int_to_string(exit_status)
        <> ")",
      )
    False -> Ok(next_restarts)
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
/// Optional one-shot chaos pause flags are included ONLY when `attempt == 0`.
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

fn reverse_list(xs: List(a), acc: List(a)) -> List(a) {
  case xs {
    [] -> acc
    [head, ..tail] -> reverse_list(tail, [head, ..acc])
  }
}

fn validate_supervise_config(cfg: ControlConfig) -> Result(ControlConfig, String) {
  case cfg.max_restarts < 0 {
    True -> Error("--max-restarts must be >= 0")
    False ->
      case cfg.worker_bin {
        NoStr -> Error("missing required --worker-bin for --mode supervise")
        SomeStr("") -> Error("--worker-bin must be non-empty")
        SomeStr(wb) ->
          Ok(ControlConfig(
            ..cfg,
            worker_bin: SomeStr(wb),
            worker_args: reverse_list(cfg.worker_args, []),
          ))
      }
  }
}

pub type SuperviseDecision {
  SuperviseQuery
  SuperviseFenceAndRespawn(Int)
  SuperviseFail(String)
}

pub fn on_supervise_exit(
  restarts: Int,
  max_restarts: Int,
  status: Int,
) -> SuperviseDecision {
  case status == 0 {
    True -> SuperviseQuery
    False ->
      case restarts < max_restarts {
        True -> SuperviseFenceAndRespawn(restarts + 1)
        False ->
          SuperviseFail(
            "supervised worker failed with status "
            <> int_to_string(status)
            <> " and exceeded --max-restarts",
          )
      }
  }
}

pub fn on_supervise_fence_reply(reply_bytes: BitArray) -> Result(Int, String) {
  case decode_frame(reply_bytes) {
    Ok(DoorbellFrame(OpAck, _, _, new_epoch, _, _, _)) -> Ok(new_epoch)
    Ok(other) ->
      Error(
        "unexpected OP_FENCE_EPOCH reply op="
        <> int_to_string(op_to_int(other.op)),
      )
    Error(msg) -> Error(msg)
  }
}

pub fn on_supervise_query_reply(
  reply_bytes: BitArray,
) -> Result(#(Int, Int, BitArray), String) {
  case decode_frame(reply_bytes) {
    Ok(DoorbellFrame(OpAck, _, _, epoch, committed, _, digest)) ->
      Ok(#(epoch, committed, digest))
    Ok(other) ->
      Error(
        "unexpected OP_QUERY_COMMITTED reply op="
        <> int_to_string(op_to_int(other.op)),
      )
    Error(msg) -> Error(msg)
  }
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
