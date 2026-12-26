"""Guarded single-threaded HTTP `/v1/systemone` server for Gemma 4 E2B.

Uses main-thread `HTTPServer` so MLX Metal commands always run on the thread
that loaded the model, and reuses a shared `state` prefix KV cache across
multi-question `POST /v1/systemone` requests.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from typing import Any

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")

_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_REPO_SRC = os.path.abspath(os.path.join(_THIS_DIR, "..", "..", "src"))
for _p in (_REPO_SRC, _THIS_DIR):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import mlx.core as mx

import model_io
from pyra.checkpoint import CheckpointManager
from pyra.metrics import validate_probs

MAX_BODY_BYTES = 65536


class DeciderServerState:
    def __init__(
        self,
        model: Any,
        tokenizer: Any,
        letter_ids: dict[str, int],
        temperature: float,
        adapter_sha256: str | None,
        use_prefix_cache: bool,
    ) -> None:
        self.model = model
        self.tokenizer = tokenizer
        self.letter_ids = letter_ids
        self.temperature = temperature
        self.adapter_sha256 = adapter_sha256
        self.use_prefix_cache = use_prefix_cache


def make_handler(state: DeciderServerState):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            return

        def _send_json(self, code: int, payload: dict[str, Any]) -> None:
            raw = (json.dumps(payload, sort_keys=True) + "\n").encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:  # noqa: N802
            if self.path == "/health":
                self._send_json(200, {
                    "ok": True,
                    "model": "gemma-4-e2b-it-4bit",
                    "adapter_sha256": state.adapter_sha256,
                    "temperature": state.temperature,
                    "prefix_cache": state.use_prefix_cache,
                })
                return
            self._send_json(404, {"ok": False, "error": "not found"})

        def do_POST(self) -> None:  # noqa: N802
            if self.path != "/v1/systemone":
                self._send_json(404, {"ok": False, "error": "not found"})
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                self._send_json(400, {"ok": False, "error": "invalid Content-Length"})
                return
            if length <= 0 or length > MAX_BODY_BYTES:
                self._send_json(400, {"ok": False, "error": f"body length out of bounds (1..{MAX_BODY_BYTES})"})
                return
            try:
                body = json.loads(self.rfile.read(length).decode("utf-8"))
            except Exception as exc:
                self._send_json(400, {"ok": False, "error": f"malformed JSON: {exc}"})
                return
            if not isinstance(body, dict):
                self._send_json(400, {"ok": False, "error": "request body must be an object"})
                return

            req_state = body.get("state", "")
            req_inst = body.get("instructions", "")
            questions = body.get("questions")
            req_use_cache = body.get("use_prefix_cache", state.use_prefix_cache)
            if not isinstance(req_state, str) or not isinstance(req_inst, str):
                self._send_json(400, {"ok": False, "error": "state and instructions must be strings"})
                return
            if not isinstance(req_use_cache, bool):
                self._send_json(400, {"ok": False, "error": "use_prefix_cache must be boolean"})
                return
            if not isinstance(questions, list) or not (1 <= len(questions) <= 8):
                self._send_json(400, {"ok": False, "error": "questions must be a list of 1..8 entries"})
                return

            parsed_qs: list[tuple[str, str, dict[str, str]]] = []
            for q in questions:
                if not isinstance(q, dict):
                    self._send_json(400, {"ok": False, "error": "each question must be an object"})
                    return
                qid = q.get("id")
                qtype = q.get("type")
                criteria = q.get("criteria")
                if not isinstance(qid, str) or not qid:
                    self._send_json(400, {"ok": False, "error": "question missing non-empty id"})
                    return
                if qtype != "choice":
                    self._send_json(400, {"ok": False, "error": f"unsupported question type: {qtype!r}"})
                    return
                if not isinstance(criteria, dict) or not (2 <= len(criteria) <= 8):
                    self._send_json(400, {"ok": False, "error": "criteria must be a dict with 2..8 entries"})
                    return
                if not all(isinstance(k, str) and isinstance(v, str) for k, v in criteria.items()):
                    self._send_json(400, {"ok": False, "error": "criteria keys and values must be strings"})
                    return
                parsed_qs.append((qid, str(q.get("instructions", req_inst)), criteria))

            t0 = time.perf_counter()
            results, cache_used = model_io.score_decisions_batch(
                state.model,
                state.tokenizer,
                state.letter_ids,
                state=req_state,
                questions=parsed_qs,
                temperature=state.temperature,
                apply_gate=True,
                use_prefix_cache=req_use_cache,
            )

            answers: list[dict[str, Any]] = []
            for (qid, _qinst, criteria), res in zip(parsed_qs, results):
                probs_map = res["probs"]
                if (
                    not res["valid_probs"]
                    or set(probs_map.keys()) != set(criteria.keys())
                    or not validate_probs(list(probs_map.values()))
                ):
                    self._send_json(500, {"ok": False, "error": f"response validation failed for {qid}"})
                    return
                answers.append({
                    "id": qid,
                    "choice": res["choice"],
                    "raw_choice": res["raw_choice"],
                    "probs": probs_map,
                    "confidence": round(res["confidence"], 6),
                    "pmax": round(res["pmax"], 6),
                    "margin": round(res["margin"], 6),
                    "abstained": res["abstained"],
                })

            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            self._send_json(200, {
                "ok": True,
                "model": "gemma-4-e2b-it-4bit",
                "temperature": state.temperature,
                "prefix_cache_used": cache_used,
                "answers": answers,
                "latency_ms": round(elapsed_ms, 2),
            })

    return Handler


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8787)
    ap.add_argument("--model-path", default=model_io.DEFAULT_MODEL_PATH)
    ap.add_argument("--ckpt-dir")
    ap.add_argument("--temperature", type=float, default=1.0)
    ap.add_argument("--no-prefix-cache", action="store_true")
    args = ap.parse_args()

    model, tokenizer, letter_ids = model_io.load_base_model(args.model_path)
    adapter_sha = None
    temp = args.temperature
    if args.ckpt_dir:
        model_io.attach_lora(model)
        mgr = CheckpointManager(args.ckpt_dir, keep_last=2)
        adapter_path, manifest = mgr.resume(expected_model_sha=model_io.DEFAULT_MODEL_SHA)
        model.load_weights(adapter_path, strict=False)
        mx.eval(model.trainable_parameters())
        adapter_sha = manifest["adapter_sha256"]
        tfile = os.path.join(args.ckpt_dir, "temperature.json")
        if os.path.exists(tfile):
            with open(tfile, encoding="utf-8") as f:
                temp = float(json.load(f)["temperature"])

    srv_state = DeciderServerState(
        model,
        tokenizer,
        letter_ids,
        temp,
        adapter_sha,
        not args.no_prefix_cache,
    )
    server = HTTPServer((args.host, args.port), make_handler(srv_state))
    print(json.dumps({
        "event": "server_ready",
        "host": args.host,
        "port": args.port,
        "pid": os.getpid(),
        "temperature": temp,
        "adapter_sha256": adapter_sha,
        "prefix_cache": not args.no_prefix_cache,
    }), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
