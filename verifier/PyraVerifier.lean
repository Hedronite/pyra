import Lean

open Lean Elab Command

def allowedAxioms : List Name :=
  [``propext, ``Classical.choice, ``Quot.sound]

def maxCodeBytes : Nat := 65536
def maxErrorBytes : Nat := 8192
def defaultHeartbeats : Nat := 50000
def maxAllowedHeartbeats : Nat := 200000

def clampHeartbeats (hb : Nat) : Nat :=
  if hb == 0 then 1
  else if hb > maxAllowedHeartbeats then maxAllowedHeartbeats
  else hb

def isIdentStart (c : Char) : Bool :=
  ('A' <= c && c <= 'Z') || ('a' <= c && c <= 'z') || c == '_'

def isIdentCont (c : Char) : Bool :=
  isIdentStart c || ('0' <= c && c <= '9') || c == '\''

def isValidIdent (s : String) : Bool :=
  let chars := s.toList
  match chars with
  | [] => false
  | h :: t =>
    chars.length <= 128 && isIdentStart h && t.all isIdentCont

def allowedDeclBodyKinds : List Name := [
  `Lean.Parser.Command.theorem,
  `Lean.Parser.Command.lemma,
  `Lean.Parser.Command.definition,
  `Lean.Parser.Command.abbrev,
  `Lean.Parser.Command.structure,
  `Lean.Parser.Command.inductive
]

def forbiddenAtoms : List String := [
  "import", "#eval", "#check", "#print", "#reduce",
  "set_option", "axiom", "opaque", "unsafe", "partial",
  "meta", "extern", "implemented_by", "export_name",
  "initialize", "builtin_initialize", "syntax", "macro",
  "macro_rules", "elab", "elab_rules", "local", "attribute",
  "native_decide", "run_tac", "by_elab", "run_cmd", "run_meta",
  "unsafeCast", "unsafeBaseIO", "unsafeIO"
]

def forbiddenIdents : List String := [
  "implemented_by", "extern", "export_name",
  "initialize", "builtin_initialize", "native_decide",
  "run_tac", "by_elab", "run_cmd", "run_meta",
  "unsafeCast", "unsafeBaseIO", "unsafeIO",
  "Lean.ofReduceBool", "ofReduceBool",
  "Lean.trustCompiler", "trustCompiler", "sorryAx"
]

def forbiddenSyntaxKinds : List Name := [
  `Lean.Parser.Command.axiom,
  `Lean.Parser.Command.opaque,
  `Lean.Parser.Command.unsafe,
  `Lean.Parser.Command.partial,
  `Lean.Parser.Command.example,
  `Lean.Parser.Command.set_option,
  `Lean.Parser.Command.eval,
  `Lean.Parser.Command.check,
  `Lean.Parser.Command.print,
  `Lean.Parser.Command.reduce,
  `Lean.Parser.Command.initialize,
  `Lean.Parser.Command.builtin_initialize,
  `Lean.Parser.Command.syntax,
  `Lean.Parser.Command.macro,
  `Lean.Parser.Command.macro_rules,
  `Lean.Parser.Command.elab,
  `Lean.Parser.Command.elab_rules,
  `Lean.Parser.Command.attribute,
  `Lean.Parser.Command.runCmd,
  `Lean.Parser.Command.runMeta,
  `Lean.Parser.Term.attributes,
  `Lean.Parser.Term.attrInstance,
  `Lean.Parser.Term.byElab,
  `Lean.Parser.Tactic.nativeDecide,
  `Lean.Parser.Tactic.runTac,
  `Lean.Parser.Module.import
]

partial def scanForbiddenSyntax (stx : Syntax) : Option String :=
  match stx with
  | .missing => none
  | .atom _ val =>
    if forbiddenAtoms.contains val then
      some s!"forbidden keyword or directive '{val}'"
    else
      none
  | .ident _ _ val _ =>
    let s := val.toString
    if forbiddenIdents.contains s then
      some s!"forbidden identifier '{s}'"
    else
      none
  | .node _ kind args =>
    if forbiddenSyntaxKinds.contains kind then
      some s!"forbidden syntax kind '{kind}'"
    else
      args.findSome? scanForbiddenSyntax

def validateDeclarationCommand (stx : Syntax) : Option String :=
  match scanForbiddenSyntax stx with
  | some err => some err
  | none =>
    if stx.getKind != `Lean.Parser.Command.declaration then
      some s!"disallowed command kind '{stx.getKind}'"
    else
      let args := stx.getArgs
      if args.size < 2 then
        some "malformed declaration command"
      else
        let bodyKind := args[1]!.getKind
        if allowedDeclBodyKinds.contains bodyKind then
          none
        else
          some s!"disallowed declaration form '{bodyKind}'"

def checkAxioms (env : Environment) (newNames : Array Name) : IO (Array Name) := do
  let ctx : Core.Context := { fileName := "<verifier>", fileMap := default }
  let mut bad : Array Name := #[]
  for cname in newNames do
    match env.find? cname with
    | some (.axiomInfo _) =>
      if !bad.contains cname then
        bad := bad.push cname
    | _ => pure ()
    let act : CoreM (Array Name) := Lean.collectAxioms cname
    let res ← (act.run ctx { env := env }).toIO'
    match res with
    | .ok (axs, _) =>
      for ax in axs do
        if !allowedAxioms.contains ax && !bad.contains ax then
          bad := bad.push ax
    | .error _ =>
      if !bad.contains `collectAxioms_error then
        bad := bad.push `collectAxioms_error
  return bad

def hasUnsafeOrPartialDecl (env : Environment) (newNames : Array Name) : Option String := Id.run do
  for cname in newNames do
    match env.find? cname with
    | some (.axiomInfo _) =>
      return some s!"disallowed axiom declaration '{cname}'"
    | some (.opaqueInfo _) =>
      return some s!"disallowed opaque declaration '{cname}'"
    | some ci =>
      if ci.isUnsafe then
        return some s!"disallowed unsafe declaration '{cname}'"
    | none => pure ()
  return none

def truncateUtf8 (s : String) (maxBytes : Nat) : String := Id.run do
  let mut acc : String := ""
  let mut used : Nat := 0
  for c in s.toList do
    let cb := c.utf8Size
    if used + cb > maxBytes then
      break
    acc := acc.push c
    used := used + cb
  return acc

def hexDigit (n : Nat) : Char :=
  if n < 10 then Char.ofNat ('0'.toNat + n)
  else Char.ofNat ('a'.toNat + (n - 10))

def escapeJson (raw : String) : String := Id.run do
  let s := truncateUtf8 raw maxErrorBytes
  let mut out : String := ""
  for c in s.toList do
    let code := c.toNat
    if c == '"' then out := out ++ "\\\""
    else if c == '\\' then out := out ++ "\\\\"
    else if code == 8 then out := out ++ "\\b"
    else if code == 9 then out := out ++ "\\t"
    else if code == 10 then out := out ++ "\\n"
    else if code == 12 then out := out ++ "\\f"
    else if code == 13 then out := out ++ "\\r"
    else if code < 32 then
      out := out ++ "\\u00"
      out := out.push (hexDigit (code / 16))
      out := out.push (hexDigit (code % 16))
    else
      out := out.push c
  return out

def checkSource (baseEnv : Environment) (name code : String) (maxHeartbeats : Nat) :
    IO (Bool × String × Array Name × Nat) := do
  let t0 ← IO.monoNanosNow
  if !isValidIdent name then
    let t1 ← IO.monoNanosNow
    return (false, "invalid declaration name", #[], (t1 - t0) / 1000)
  if code.utf8ByteSize > maxCodeBytes then
    let t1 ← IO.monoNanosNow
    return (false, "code exceeds 65536 byte cap", #[], (t1 - t0) / 1000)
  let hb := clampHeartbeats maxHeartbeats
  let opts := Lean.maxHeartbeats.set Options.empty hb
  let ictx := Parser.mkInputContext code "<candidate>"
  let pstate0 : Parser.ModuleParserState := {}
  let (stx, pstate1, msgs1) := Parser.parseCommand ictx { env := baseEnv, options := opts } pstate0 {}
  if msgs1.hasErrors then
    let mut em := ""
    for m in msgs1.toList do
      em := em ++ (← m.toString) ++ " "
    let t1 ← IO.monoNanosNow
    return (false, em, #[], (t1 - t0) / 1000)
  if Parser.isTerminalCommand stx then
    let lead := code.trimAsciiStart.toString
    let msg :=
      if lead.startsWith "import" then
        "security policy rejected: forbidden keyword or directive 'import'"
      else if !lead.isEmpty then
        "security policy rejected: non-declaration or header command"
      else
        "empty declaration input"
    let t1 ← IO.monoNanosNow
    return (false, msg, #[], (t1 - t0) / 1000)
  -- Reject any trailing / multi-command input.
  let (stx2, _, msgs2) := Parser.parseCommand ictx { env := baseEnv, options := opts } pstate1 {}
  if msgs2.hasErrors || !Parser.isTerminalCommand stx2 then
    let t1 ← IO.monoNanosNow
    return (false, "multiple commands rejected", #[], (t1 - t0) / 1000)
  -- Strict pre-elaboration Syntax AST whitelist (F2).
  match validateDeclarationCommand stx with
  | some reason =>
    let t1 ← IO.monoNanosNow
    return (false, s!"security policy rejected: {reason}", #[], (t1 - t0) / 1000)
  | none => pure ()
  let cmdState := Command.mkState baseEnv {} opts
  let beforeNames := baseEnv.constants.map₂
  let ctx : Command.Context := {
    fileName := "<candidate>"
    fileMap := ictx.fileMap
    snap? := none
    cancelTk? := none
  }
  let res ← EIO.toIO' (Command.elabCommandTopLevel stx |>.run ctx |>.run cmdState)
  let mut ok := true
  let mut errMsg := ""
  let mut badAxioms : Array Name := #[]
  match res with
  | .error ex =>
    ok := false
    errMsg := ← ex.toMessageData.toString
  | .ok (_, nextCmdState) =>
    if nextCmdState.messages.hasErrors then
      ok := false
      let mut em := ""
      for m in nextCmdState.messages.toList do
        if m.severity == .error then
          em := em ++ (← m.toString) ++ " "
      errMsg := em
    else
      let mut addedNames : Array Name := #[]
      for (n, _) in nextCmdState.env.constants.map₂.toList do
        if !beforeNames.contains n then
          addedNames := addedNames.push n
      if addedNames.isEmpty then
        ok := false
        errMsg := "declaration produced no kernel constant"
      else
        match hasUnsafeOrPartialDecl nextCmdState.env addedNames with
        | some reason =>
          ok := false
          errMsg := reason
        | none =>
          badAxioms ← checkAxioms nextCmdState.env addedNames
          if !badAxioms.isEmpty then
            ok := false
            errMsg := s!"disallowed axioms: {badAxioms.toList}"
  let t1 ← IO.monoNanosNow
  return (ok, errMsg, badAxioms, (t1 - t0) / 1000)

def checkKernelDecl (baseEnv : Environment) (name kind : String) :
    IO (Bool × String × Array Name × Nat) := do
  let t0 ← IO.monoNanosNow
  if !isValidIdent name then
    let t1 ← IO.monoNanosNow
    return (false, "invalid declaration name", #[], (t1 - t0) / 1000)
  if kind != "valid" && kind != "sorry" && kind != "ill_typed" then
    let t1 ← IO.monoNanosNow
    return (false, s!"unknown check_kernel kind '{kind}'", #[], (t1 - t0) / 1000)
  let thmName := Name.mkSimple s!"_kern_{name}"
  let natExpr := Expr.const `Nat []
  let a := Expr.bvar 1
  let b := Expr.bvar 0
  let lhs := Expr.app (Expr.app (Expr.const `Nat.add []) a) b
  let rhs := Expr.app (Expr.app (Expr.const `Nat.add []) b) a
  let eqType := Expr.app (Expr.app (Expr.app (Expr.const `Eq [Level.succ Level.zero]) natExpr) lhs) rhs
  let fullType := Expr.forallE `a natExpr (Expr.forallE `b natExpr eqType .default) .default
  let proofVal :=
    match kind with
    | "valid" =>
      Expr.lam `a natExpr (Expr.lam `b natExpr (Expr.app (Expr.app (Expr.const `Nat.add_comm []) a) b) .default) .default
    | "sorry" =>
      Expr.app (Expr.app (Expr.const `sorryAx [Level.zero]) fullType) (Expr.const `Bool.false [])
    | _ =>
      Expr.const `Nat.zero []
  let decl := Declaration.thmDecl {
    name := thmName
    levelParams := []
    type := fullType
    value := proofVal
  }
  let mut ok := true
  let mut errMsg := ""
  let mut badAxioms : Array Name := #[]
  match baseEnv.addDeclCore 200000 0 decl none true with
  | .error e =>
    ok := false
    errMsg ← (e.toMessageData Options.empty).toString
  | .ok newEnv =>
    badAxioms ← checkAxioms newEnv #[thmName]
    if !badAxioms.isEmpty then
      ok := false
      errMsg := s!"disallowed axioms: {badAxioms.toList}"
  let t1 ← IO.monoNanosNow
  return (ok, errMsg, badAxioms, (t1 - t0) / 1000)

unsafe def main : IO Unit := do
  initSearchPath (← findSysroot)
  enableInitializersExecution
  let baseEnv ← importModules
    #[{ module := `PyraSpecs.Sharding }, { module := `PyraSpecs.RngTree }]
    {}
    (loadExts := true)
  let pid ← IO.Process.getPID
  let stdin ← IO.getStdin
  let stdout ← IO.getStdout
  stdout.putStrLn s!"READY pid={pid} lean={Lean.versionString}"
  stdout.flush
  while true do
    let line ← stdin.getLine
    if line.isEmpty then break
    let trimmed := line.trimAscii.toString
    if trimmed.isEmpty then continue
    match Json.parse trimmed with
    | .error e =>
      stdout.putStrLn s!"\{\"ok\":false,\"error\":\"json parse: {escapeJson e}\"}"
      stdout.flush
    | .ok j =>
      let op := (j.getObjValAs? String "op").toOption.getD ""
      let id := (j.getObjValAs? Nat "id").toOption.getD 0
      if op == "shutdown" then
        stdout.putStrLn s!"\{\"id\":{id},\"ok\":true,\"op\":\"bye\"}"
        stdout.flush
        break
      else if op == "ping" then
        stdout.putStrLn s!"\{\"id\":{id},\"ok\":true,\"op\":\"pong\",\"pid\":{pid}}"
        stdout.flush
      else if op == "check_source" then
        let name := (j.getObjValAs? String "name").toOption.getD ""
        let code := (j.getObjValAs? String "code").toOption.getD ""
        let hb := (j.getObjValAs? Nat "max_heartbeats").toOption.getD defaultHeartbeats
        let (ok, err, axs, us) ← checkSource baseEnv name code hb
        let axJson := ",".intercalate (axs.toList.map (fun a => s!"\"{escapeJson a.toString}\""))
        stdout.putStrLn s!"\{\"id\":{id},\"ok\":{ok},\"op\":\"verdict\",\"axioms\":[{axJson}],\"error\":\"{escapeJson err}\",\"elapsed_us\":{us}}"
        stdout.flush
      else if op == "check_kernel" then
        let name := (j.getObjValAs? String "name").toOption.getD ""
        let kind := (j.getObjValAs? String "kind").toOption.getD ""
        let (ok, err, axs, us) ← checkKernelDecl baseEnv name kind
        let axJson := ",".intercalate (axs.toList.map (fun a => s!"\"{escapeJson a.toString}\""))
        stdout.putStrLn s!"\{\"id\":{id},\"ok\":{ok},\"op\":\"verdict\",\"axioms\":[{axJson}],\"error\":\"{escapeJson err}\",\"elapsed_us\":{us}}"
        stdout.flush
      else
        stdout.putStrLn s!"\{\"id\":{id},\"ok\":false,\"error\":\"unknown op: {escapeJson op}\"}"
        stdout.flush
