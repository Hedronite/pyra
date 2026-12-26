"""Tiny closed-world example plus the `@pyra.*` SDK surface.

Pyra was formerly python-gate. ``import python_gate`` remains as an alias.
"""

from importlib.metadata import version

from rich.console import Console
from rich.table import Table

from .checkpoint import CheckpointIntegrityError, CheckpointManager
from .metrics import (
    MetricsSink,
    check_collapse,
    policy_gate,
    sanitize_markers,
    typesafe_confidence,
)
from .sdk import (
    DoorbellAck,
    DoorbellError,
    KernelMeta,
    PyraArenaView,
    PyraDoorbellClient,
    StaleEpochError,
    TaskMeta,
    rlvr_kernel,
    task,
)
from .specs import (
    collective_peer,
    mix_combine,
    rng_key,
    shard_decode,
    shard_encode,
    split_mix64,
    verify_tables,
)

__all__ = [
    "CheckpointIntegrityError",
    "CheckpointManager",
    "DoorbellAck",
    "DoorbellError",
    "KernelMeta",
    "MetricsSink",
    "PyraArenaView",
    "PyraDoorbellClient",
    "StaleEpochError",
    "TaskMeta",
    "check_collapse",
    "collective_peer",
    "greet",
    "main",
    "mix_combine",
    "policy_gate",
    "rlvr_kernel",
    "rng_key",
    "sanitize_markers",
    "shard_decode",
    "shard_encode",
    "split_mix64",
    "square",
    "task",
    "typesafe_confidence",
    "verify_tables",
]


def square(n: int) -> int:
    """A pure function. `nix run` must not need the network."""
    return n * n


def greet() -> str:
    return f"{version('pyra')} · rich {version('rich')} · square(12)={square(12)}"


def main() -> None:
    table = Table(title="Pyra · closed world")
    table.add_column("proof")
    table.add_column("value")
    table.add_row("pyra", version("pyra"))
    table.add_row("rich", version("rich"))
    table.add_row("square(12)", str(square(12)))
    Console().print(table)
