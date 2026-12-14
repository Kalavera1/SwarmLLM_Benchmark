"""Unit-Tests für die vLLM-Argumente im Startskript (server/start-im-container.sh).

Das Startskript läuft sonst nur im GPU-Container. Mit NUR_FUNKTIONEN=1 lädt der
Test nur die Funktion vllm_argumente und prüft, welche Argumente aus den
Profilwerten entstehen – vor allem KV-Offloading und Async-Scheduling.
"""

from __future__ import annotations

import os
import subprocess
import unittest

from bench.konfig import REPO

SKRIPT = REPO / "server" / "start-im-container.sh"


# ---------------------------------------------------------------------------
# Funktion in einer frischen Bash aufrufen, Argumente zeilenweise zurück
# ---------------------------------------------------------------------------
def argumente(**werte: str) -> tuple[int, list[str], str]:
    umgebung = {k: v for k, v in os.environ.items() if k not in ("KV_CPU_OFFLOAD_GB", "ASYNC_SCHEDULING")}
    umgebung |= {"NUR_FUNKTIONEN": "1", **werte}
    befehl = f'source "{SKRIPT}" && vllm_argumente && printf "%s\\n" "${{ARGUMENTE[@]}}"'
    lauf = subprocess.run(["bash", "-c", befehl], env=umgebung, capture_output=True, text=True, timeout=30)
    return lauf.returncode, [z for z in lauf.stdout.splitlines() if z], lauf.stderr


class TestVllmArgumente(unittest.TestCase):
    def test_offloading_und_async(self):
        code, args, _ = argumente(SERVE_ARGS="--tensor-parallel-size 2", KV_CPU_OFFLOAD_GB="150")
        self.assertEqual(code, 0)
        self.assertEqual(
            args,
            [
                "--tensor-parallel-size",
                "2",
                "--kv-offloading-backend",
                "native",
                "--kv-offloading-size",
                "150",
                "--async-scheduling",
            ],
        )

    def test_null_oder_leer_heisst_aus(self):
        for wert in ("", "0", "0.0"):
            code, args, _ = argumente(KV_CPU_OFFLOAD_GB=wert)
            self.assertEqual(code, 0)
            self.assertNotIn("--kv-offloading-size", args)
            self.assertEqual(args, ["--async-scheduling"])

    def test_async_abschaltbar(self):
        _, args, _ = argumente(ASYNC_SCHEDULING="0")
        self.assertEqual(args, ["--no-async-scheduling"])

    def test_spec_config_bleibt_ein_argument(self):
        _, args, _ = argumente(SPEC_CONFIG='{"method": "mtp", "num_speculative_tokens": 3}')
        self.assertEqual(args[:2], ["--speculative-config", '{"method": "mtp", "num_speculative_tokens": 3}'])

    def test_ungueltige_werte_werden_abgelehnt(self):
        code, _, fehler = argumente(KV_CPU_OFFLOAD_GB="viel")
        self.assertEqual(code, 1)
        self.assertIn("keine Zahl", fehler)
        code, _, fehler = argumente(ASYNC_SCHEDULING="ja")
        self.assertEqual(code, 1)
        self.assertIn("0 oder 1", fehler)


if __name__ == "__main__":
    unittest.main()
