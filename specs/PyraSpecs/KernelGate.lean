import Lean

open Lean

def allowedAxioms : List Name :=
  [``propext, ``Classical.choice, ``Quot.sound]

def axiomsOf (env : Environment) (cname : Name) : IO (Array Name) := do
  let ctx : Core.Context := { fileName := "<kernel-gate>", fileMap := default }
  let act : CoreM (Array Name) := Lean.collectAxioms cname
  match ← (act.run ctx { env := env }).toIO' with
  | .ok (axs, _) => return axs
  | .error e => throw (IO.userError (← e.toMessageData.toString))

def main (args : List String) : IO UInt32 := do
  let targetMods := args.map String.toName
  if targetMods.isEmpty then
    IO.eprintln "usage: pyra-kernel-gate <ModuleName>..."
    return 2
  initSearchPath (← findSysroot)
  let imports := targetMods.toArray.map (fun m => { module := m : Import })
  let env ← importModules imports {}
  let mut checked := 0
  let mut bad := 0
  for modName in targetMods do
    match env.getModuleIdx? modName with
    | none =>
      IO.eprintln s!"KERNEL_GATE ERROR: missing module {modName}"
      return 1
    | some modIdx =>
      let modData := env.header.moduleData[modIdx]!
      for cname in modData.constNames do
        checked := checked + 1
        match env.find? cname with
        | some (.axiomInfo _) =>
          IO.eprintln s!"KERNEL_GATE FAIL: {cname} is a custom axiom declaration"
          bad := bad + 1
        | some (.thmInfo tv) =>
          match Kernel.check env {} tv.type with
          | .error e =>
            IO.eprintln s!"KERNEL_GATE FAIL: {cname} type kernel check failed: {← (e.toMessageData Options.empty).toString}"
            bad := bad + 1
          | .ok _ => pure ()
          match Kernel.check env {} tv.value with
          | .error e =>
            IO.eprintln s!"KERNEL_GATE FAIL: {cname} proof kernel check failed: {← (e.toMessageData Options.empty).toString}"
            bad := bad + 1
          | .ok _ => pure ()
        | none =>
          IO.eprintln s!"KERNEL_GATE FAIL: missing constant {cname}"
          bad := bad + 1
        | some _ => pure ()
        let axs ← axiomsOf env cname
        for ax in axs do
          if !allowedAxioms.contains ax then
            IO.eprintln s!"KERNEL_GATE FAIL: {cname} depends on disallowed axiom {ax}"
            bad := bad + 1
  if bad > 0 then
    IO.eprintln s!"KERNEL_GATE REJECTED ({bad} violations across {checked} constants)"
    return 1
  IO.println s!"KERNEL_GATE OK ({checked} constants checked, 0 disallowed axioms)"
  return 0
