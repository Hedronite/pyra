"""Atomic SHA-verified checkpoint manager for Pyra ML workers.

Pure Python stdlib only. Writes adapter weights and `checkpoint.json` via
temp-file + fsync + `os.replace`, and verifies `adapter_sha256` (and optional
`model_sha`) on `resume()` before returning the adapter path.
"""

from __future__ import annotations

import hashlib
import json
import os
import time
from typing import Any, Callable


class CheckpointIntegrityError(RuntimeError):
    """Raised when a checkpoint manifest or adapter file fails integrity checks."""


def sha256_file(path: str | os.PathLike[str]) -> str:
    """Compute lowercase hex SHA-256 of a file using streaming 64 KiB reads."""
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def _atomic_write_bytes(target_path: str, data: bytes) -> None:
    parent = os.path.dirname(os.path.abspath(target_path))
    os.makedirs(parent, exist_ok=True)
    tmp_path = f"{target_path}.tmp.{os.getpid()}.{time.monotonic_ns()}"
    try:
        with open(tmp_path, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, target_path)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


class CheckpointManager:
    """Atomic, SHA-verified checkpoint storage rooted at `root_dir`."""

    MANIFEST_NAME = "checkpoint.json"

    def __init__(self, root_dir: str | os.PathLike[str], *, keep_last: int = 2) -> None:
        self.root_dir = os.path.realpath(os.fspath(root_dir))
        self.keep_last = max(1, int(keep_last))
        os.makedirs(self.root_dir, exist_ok=True)

    @property
    def manifest_path(self) -> str:
        return os.path.join(self.root_dir, self.MANIFEST_NAME)

    def save(
        self,
        *,
        step: int,
        epoch: int,
        rng_key: int | str,
        metrics: dict[str, Any],
        model_sha: str,
        adapter_bytes: bytes | None = None,
        save_adapter_fn: Callable[[str], None] | None = None,
        cursor: int = 0,
        extra: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Atomically persist adapter weights and `checkpoint.json`."""
        if (adapter_bytes is None) == (save_adapter_fn is None):
            raise ValueError("specify exactly one of adapter_bytes or save_adapter_fn")

        adapter_name = f"adapter_step_{int(step):06d}.safetensors"
        adapter_path = os.path.join(self.root_dir, adapter_name)
        tmp_adapter = os.path.join(self.root_dir, f".tmp.{os.getpid()}.{time.monotonic_ns()}.{adapter_name}")
        try:
            if adapter_bytes is not None:
                with open(tmp_adapter, "wb") as f:
                    f.write(adapter_bytes)
                    f.flush()
                    os.fsync(f.fileno())
            else:
                assert save_adapter_fn is not None
                save_adapter_fn(tmp_adapter)
                with open(tmp_adapter, "rb") as f:
                    os.fsync(f.fileno())
            os.replace(tmp_adapter, adapter_path)
        finally:
            if os.path.exists(tmp_adapter):
                try:
                    os.unlink(tmp_adapter)
                except OSError:
                    pass

        digest = sha256_file(adapter_path)
        manifest: dict[str, Any] = {
            "schema": "pyra.checkpoint/1",
            "step": int(step),
            "epoch": int(epoch),
            "cursor": int(cursor),
            "rng_key": str(rng_key),
            "adapter_file": adapter_name,
            "adapter_sha256": digest,
            "model_sha": str(model_sha),
            "metrics": metrics,
            "created_at_unix": time.time(),
        }
        if extra:
            manifest["extra"] = extra

        payload = (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode("utf-8")
        _atomic_write_bytes(self.manifest_path, payload)
        self._prune_old_adapters(keep_file=adapter_name)
        return manifest

    def _prune_old_adapters(self, *, keep_file: str) -> None:
        adapters = sorted(
            name
            for name in os.listdir(self.root_dir)
            if name.startswith("adapter_step_") and name.endswith(".safetensors")
        )
        to_keep = set(adapters[-self.keep_last :])
        to_keep.add(keep_file)
        for name in adapters:
            if name not in to_keep:
                try:
                    os.unlink(os.path.join(self.root_dir, name))
                except OSError:
                    pass

    def load_manifest(self) -> dict[str, Any] | None:
        if not os.path.exists(self.manifest_path):
            return None
        with open(self.manifest_path, encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict) or data.get("schema") != "pyra.checkpoint/1":
            raise CheckpointIntegrityError(f"invalid checkpoint manifest schema: {data!r}")
        return data

    def resume(self, *, expected_model_sha: str | None = None) -> tuple[str, dict[str, Any]]:
        """Return `(adapter_path, manifest)` after verifying SHA-256 integrity."""
        manifest = self.load_manifest()
        if manifest is None:
            raise CheckpointIntegrityError(f"no checkpoint found at {self.manifest_path}")

        adapter_file = manifest.get("adapter_file")
        expected_sha = manifest.get("adapter_sha256")
        if not isinstance(adapter_file, str) or not adapter_file:
            raise CheckpointIntegrityError("checkpoint manifest missing adapter_file")
        if "/" in adapter_file or "\\" in adapter_file or adapter_file in (".", ".."):
            raise CheckpointIntegrityError(f"unsafe adapter_file in manifest: {adapter_file!r}")
        if not isinstance(expected_sha, str) or len(expected_sha) != 64:
            raise CheckpointIntegrityError(f"invalid adapter_sha256: {expected_sha!r}")

        if expected_model_sha is not None and manifest.get("model_sha") != expected_model_sha:
            raise CheckpointIntegrityError(
                f"model_sha mismatch: manifest={manifest.get('model_sha')!r} "
                f"expected={expected_model_sha!r}"
            )

        adapter_path = os.path.realpath(os.path.join(self.root_dir, adapter_file))
        if os.path.commonpath([self.root_dir, adapter_path]) != self.root_dir:
            raise CheckpointIntegrityError(f"adapter path escapes root_dir: {adapter_path!r}")
        if not os.path.isfile(adapter_path):
            raise CheckpointIntegrityError(f"adapter file missing: {adapter_path!r}")

        actual_sha = sha256_file(adapter_path)
        if actual_sha != expected_sha:
            raise CheckpointIntegrityError(
                f"adapter_sha256 mismatch: actual={actual_sha} expected={expected_sha}"
            )

        return adapter_path, manifest
