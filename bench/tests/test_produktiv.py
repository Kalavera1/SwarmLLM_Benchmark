"""Selbsttest für produktiv/benchmark-starten.sh – ohne Docker und ohne GPU.

Das Skript läuft gegen Attrappen: "docker", "nvidia-smi" und "df" sind kleine
Python-Skripte vorn im PATH. Die Docker-Attrappe führt Buch über Container,
Netze, Volumes und Images (JSON-Datei) und protokolliert jeden Aufruf. So lässt
sich prüfen, was der Wrapper anlegt, ob er alles wieder entfernt, dass kein
Port nach außen geht und dass der API-Key nirgends im Log landet.

Aufruf: python3 -m unittest bench.tests.test_produktiv -v
"""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SKRIPT = REPO / "produktiv" / "benchmark-starten.sh"
IMAGE = "vllm/vllm-openai@sha256:" + "c" * 64

# ---------------------------------------------------------------------------
# Attrappe für docker: Zustand in FAKE_ZUSTAND, jeder Aufruf als JSON-Zeile in
# FAKE_AUFRUFE (Argumente plus die Umgebungswerte, die Docker per "-e NAME"
# übernehmen würde). Verhalten über FAKE_PHASEN, FAKE_BENCH_RC, FAKE_BENCH_SCHLAF.
# ---------------------------------------------------------------------------
DOCKER = r'''#!/usr/bin/env python3
import json, os, sys, time

PFAD = os.environ["FAKE_ZUSTAND"]
MIT_WERT = {"--name", "--label", "--network", "--gpus", "--shm-size", "--ulimit", "--memory",
            "--memory-swap", "--oom-score-adj", "--cpus", "-v", "-e", "-w", "--user", "--entrypoint",
            "--filter", "--format", "-f", "-t"}


def lade():
    try:
        with open(PFAD) as f:
            return json.load(f)
    except FileNotFoundError:
        return {"container": {}, "netze": {}, "volumes": {}, "images": [], "phase": 0}


def speichere(z):
    with open(PFAD + ".neu", "w") as f:
        json.dump(z, f)
    os.replace(PFAD + ".neu", PFAD)


def optionen(args):
    """Trennt Optionen (mit Werten) vom Rest; liefert (dict name->[werte], flags, rest)."""
    werte, flags, i = {}, set(), 0
    while i < len(args) and args[i].startswith("-"):
        if args[i] in MIT_WERT and i + 1 < len(args):
            werte.setdefault(args[i], []).append(args[i + 1])
            i += 2
        else:
            flags.add(args[i])
            i += 1
    return werte, flags, args[i:]


def passt(labels, filter_werte):
    for f in filter_werte:
        if not f.startswith("label="):
            continue
        schluessel, _, wert = f[len("label="):].partition("=")
        if schluessel not in labels or (wert and labels[schluessel] != wert):
            return False
    return True


args = sys.argv[1:]
with open(os.environ["FAKE_AUFRUFE"], "a") as f:
    f.write(json.dumps({"args": args, "kv": os.environ.get("KV_CPU_OFFLOAD_GB"),
                        "key": os.environ.get("VLLM_API_KEY", "")}) + "\n")
z = lade()
befehl = args[0] if args else ""

if befehl == "info":
    fmt = args[-1]
    print({"{{.ServerVersion}}": "27.3.1", "{{.DockerRootDir}}": os.environ["FAKE_DOCKER_ROOT"]}.get(
        fmt, '{"nvidia":{},"runc":{}}'))
elif befehl == "image" and args[1] == "inspect":
    sys.exit(0 if args[2] in z["images"] else 1)
elif befehl == "pull":
    z["images"].append(args[1])
    speichere(z)
    print("Status: Downloaded newer image for " + args[1])
elif befehl == "images":
    pass
elif befehl in ("network", "volume"):
    art = "netze" if befehl == "network" else "volumes"
    unter = args[1]
    werte, flags, rest = optionen(args[2:])
    if unter == "create":
        z[art][rest[0]] = dict(l.partition("=")[::2] for l in werte.get("--label", []))
        speichere(z)
        print(rest[0])
    elif unter == "inspect":
        sys.exit(0 if rest[0] in z[art] else 1)
    elif unter == "rm":
        for name in rest:
            z[art].pop(name, None)
        speichere(z)
    elif unter == "ls":
        for name, labels in z[art].items():
            if passt(labels, werte.get("--filter", [])):
                print(name)
elif befehl == "ps":
    werte, flags, rest = optionen(args[1:])
    for name, c in z["container"].items():
        if passt(c["labels"], werte.get("--filter", [])):
            print(name)
elif befehl == "run":
    werte, flags, rest = optionen(args[1:])
    image, kommando = rest[0], rest[1:]
    name = werte.get("--name", ["?"])[0]
    labels = dict(l.partition("=")[::2] for l in werte.get("--label", []))
    entry = werte.get("--entrypoint", [""])[0]
    if entry == "nvidia-smi":
        geraete = werte["--gpus"][0].strip('"').removeprefix("device=").split(",")
        for i, g in enumerate(geraete):
            print(f"GPU {i}: Fake RTX (UUID: {g})")
        sys.exit(0)
    z["container"][name] = {"labels": labels, "laeuft": True}
    if "-d" in flags:
        z["phase"] = 0
        speichere(z)
        print("c0ffee")
        sys.exit(0)
    speichere(z)
    rc = 0
    if "auswertung" in kommando:
        print("| Block | test |")
    else:
        print("bench " + " ".join(kommando), flush=True)
        time.sleep(float(os.environ.get("FAKE_BENCH_SCHLAF", "0")))
        rc = int(os.environ.get("FAKE_BENCH_RC", "0"))
    if "--rm" in flags:
        z = lade()
        z["container"].pop(name, None)
        speichere(z)
    sys.exit(rc)
elif befehl == "exec":
    phasen = os.environ.get("FAKE_PHASEN", "start,bereit").split(",")
    phase = phasen[min(z["phase"], len(phasen) - 1)]
    z["phase"] += 1
    speichere(z)
    detail = "Container läuft" if phase == "start" else ("kaputt" if phase == "fehler" else phase)
    print(json.dumps({"phase": phase, "detail": detail, "zeit": 1.0}))
elif befehl == "inspect":
    name = args[-1]
    if name not in z["container"]:
        sys.exit(1)
    print("true" if z["container"][name]["laeuft"] else "false")
elif befehl == "logs":
    print("INFO start")
    print("INFO Engine 000: Avg prompt throughput: 10.0 tokens/s, Prefix cache hit rate: 50.0%")
elif befehl == "cp":
    ziel = args[-1]
    os.makedirs(ziel, exist_ok=True)
    with open(os.path.join(ziel, "host.json"), "w") as f:
        f.write("{}")
elif befehl == "rm":
    for name in [a for a in args[1:] if not a.startswith("-")]:
        z["container"].pop(name, None)
    speichere(z)
elif befehl == "rmi":
    if args[1] in z["images"]:
        z["images"].remove(args[1])
        speichere(z)
    else:
        sys.exit(1)
elif befehl == "stats":
    print("1GiB / 10GiB, CPU 5%")
'''

# ---------------------------------------------------------------------------
# Attrappen für nvidia-smi (zwei Karten, Belegung per FAKE_GPU_MIB) und df
# (immer reichlich Platz, damit der Test nicht vom Runner abhängt)
# ---------------------------------------------------------------------------
NVIDIA_SMI = r"""#!/usr/bin/env python3
import os, sys
args = " ".join(sys.argv[1:])
belegt = os.environ.get("FAKE_GPU_MIB", "5,5").split(",")
if "--query-gpu=index,uuid,name" in args:
    for i, mib in enumerate(belegt):
        print(f"{i}, GPU-{i}, Fake RTX, {mib}, 97887, 0")
elif "--query-compute-apps" in args:
    pass
elif "--query-gpu=driver_version" in args:
    for _ in belegt:
        print("580.95")
elif "--query-gpu=index,utilization" in args:
    for i, _ in enumerate(belegt):
        print(f"{i}, 50, 1000, 60, 300.5")
"""

DF = r"""#!/usr/bin/env python3
print("Filesystem 1024-blocks Used Available Capacity Mounted on")
print("fake 1000000000 0 900000000 0% /")
"""

PROFIL = f"""PROFIL_STATUS=bereit
MODEL_ID=org/test-modell
MODEL_REVISION={"ab" * 20}
VLLM_IMAGE={IMAGE}
SERVED_NAME=test-modell
SERVE_ARGS='--max-model-len 1024'
KV_CPU_OFFLOAD_GB=10
GPU_ANZAHL=2
DISK_GB=1
HOST_RAM_MIN_GB=1
P2P_PFLICHT=0
"""


@unittest.skipUnless(shutil.which("flock") and shutil.which("bash"), "flock und bash nötig")
class TestProduktivWrapper(unittest.TestCase):
    # -----------------------------------------------------------------------
    # Aufbau: Mini-Repo mit Wrapper, Startskript, Profil "test" und zwei
    # Blockdateien; Attrappen in einem eigenen bin-Ordner
    # -----------------------------------------------------------------------
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.repo = self.tmp / "repo"
        for rel in ("produktiv/benchmark-starten.sh", "server/start-im-container.sh"):
            (self.repo / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(REPO / rel, self.repo / rel)
        (self.repo / "bench" / "bloecke").mkdir(parents=True)
        for block in ("lastmix", "wiederkehr"):
            (self.repo / "bench" / "bloecke" / f"{block}.py").write_text("")
        (self.repo / "profiles" / "test").mkdir(parents=True)
        (self.repo / "profiles" / "test" / "profile.env").write_text(PROFIL)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name, inhalt in (("docker", DOCKER), ("nvidia-smi", NVIDIA_SMI), ("df", DF)):
            (self.bin / name).write_text(inhalt)
            (self.bin / name).chmod(0o755)
        self.zustand = self.tmp / "zustand.json"
        self.aufrufe = self.tmp / "aufrufe.jsonl"
        self.aufrufe.touch()

    def umgebung(self, **extra) -> dict:
        return {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "FAKE_ZUSTAND": str(self.zustand),
            "FAKE_AUFRUFE": str(self.aufrufe),
            "FAKE_DOCKER_ROOT": str(self.tmp),
            "FAKE_PHASEN": "start,hostcheck,download,laden,bereit",
            "PRODUKTIV_TAKT_S": "0",
            "PRODUKTIV_PULS_S": "1",
            "XDG_RUNTIME_DIR": str(self.tmp),
            **extra,
        }

    def befehl(self, *optionen: str, ja: bool = True) -> list[str]:
        basis = ["bash", str(self.repo / "produktiv" / "benchmark-starten.sh"), "test", "--ram-reserve-gb", "0"]
        return basis + (["--ja"] if ja else []) + list(optionen)

    def starte(self, *optionen: str, ja: bool = True, **extra) -> subprocess.CompletedProcess:
        return subprocess.run(
            self.befehl(*optionen, ja=ja),
            env=self.umgebung(**extra),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=90,
        )

    def zustand_setzen(self, **werte):
        z = {"container": {}, "netze": {}, "volumes": {}, "images": [], "phase": 0} | werte
        self.zustand.write_text(json.dumps(z))

    def lies_zustand(self) -> dict:
        return json.loads(self.zustand.read_text()) if self.zustand.exists() else {}

    def lies_aufrufe(self) -> list[dict]:
        return [json.loads(z) for z in self.aufrufe.read_text().splitlines() if z.strip()]

    def server_starts(self) -> list[dict]:
        return [a for a in self.lies_aufrufe() if a["args"][:2] == ["run", "-d"]]

    def log_ordner(self) -> Path:
        ordner = list((self.repo / "produktiv" / "logs").iterdir())
        self.assertEqual(len(ordner), 1, ordner)
        return ordner[0]

    def assert_alles_weg(self):
        z = self.lies_zustand()
        self.assertEqual(z.get("container"), {}, "Container übrig")
        self.assertEqual(z.get("netze"), {}, "Netz übrig")
        self.assertEqual(z.get("volumes"), {}, "Volume übrig")

    # -----------------------------------------------------------------------
    # Normaler Lauf: anlegen, messen, alles wieder entfernen; Key nie im Log
    # -----------------------------------------------------------------------
    def test_lauf_legt_stack_an_und_raeumt_alles_auf(self):
        lauf = self.starte("--bloecke", "lastmix,wiederkehr")
        self.assertEqual(lauf.returncode, 0, lauf.stdout + lauf.stderr)
        self.assert_alles_weg()
        self.assertEqual(self.lies_zustand()["images"], [], "selbst geladenes Image muss weg")
        befehle = [a["args"] for a in self.lies_aufrufe()]
        self.assertIn(["pull", IMAGE], befehle)
        self.assertTrue(any(b[:2] == ["network", "create"] for b in befehle))
        self.assertTrue(any(b[:2] == ["volume", "create"] for b in befehle))
        self.assertIn(["rmi", IMAGE], befehle)

        # Kein Port nach außen, kein --ipc host, Key nur als "-e VLLM_API_KEY" ohne Wert
        for b in befehle:
            if b[0] == "run":
                self.assertFalse({"-p", "--publish", "-P", "--ipc"} & set(b), b)
        start = self.server_starts()[0]["args"]
        self.assertIn('"device=GPU-0,GPU-1"', start)
        self.assertIn("VLLM_API_KEY", start)
        self.assertFalse(any(a.startswith("VLLM_API_KEY=") for a in start))
        self.assertIn("--oom-score-adj", start)
        self.assertEqual(self.server_starts()[0]["kv"], "10")

        # Testsuite: richtiges Ziel im eigenen Netz, gewählte Blöcke
        bench = next(a["args"] for a in self.lies_aufrufe() if a["args"][0] == "run" and "run" in a["args"][1:])
        self.assertIn("http://" + start[start.index("--name") + 1] + ":8000/v1", bench)
        self.assertIn("lastmix", bench)
        self.assertIn("wiederkehr", bench)

        # Ausgabe und Log-Ordner
        self.assertIn("Server-Phase: start – Container läuft", lauf.stdout)
        self.assertIn("Nichts übrig außer dem Log-Ordner", lauf.stdout)
        ordner = self.log_ordner()
        for datei in ("lauf.log", "lauf-info.txt", "vllm.log", "status/host.json"):
            self.assertTrue((ordner / datei).exists(), datei)
        self.assertIn("Nichts übrig außer dem Log-Ordner", (ordner / "lauf.log").read_text())

        key = self.server_starts()[0]["key"]
        self.assertEqual(len(key), 48)
        self.assertNotIn(key, lauf.stdout)
        for datei in ordner.rglob("*"):
            if datei.is_file():
                self.assertNotIn(key, datei.read_text(errors="replace"), datei)

    def test_vergleich_startet_zweimal_mit_und_ohne_offloading(self):
        lauf = self.starte("--vergleich-kv-offload", "--bloecke", "wiederkehr")
        self.assertEqual(lauf.returncode, 0, lauf.stdout + lauf.stderr)
        self.assertEqual([s["kv"] for s in self.server_starts()], ["10", "0"])
        bench = [a["args"] for a in self.lies_aufrufe() if a["args"][0] == "run" and "run" in a["args"][1:]]
        self.assertEqual(len(bench), 2)
        self.assertNotIn("--variante", bench[0])
        self.assertEqual(bench[1][bench[1].index("--variante") + 1], "ohne-kv-offload")
        ordner = self.log_ordner()
        self.assertTrue((ordner / "vllm.log").exists())
        self.assertTrue((ordner / "vllm-ohne-kv-offload.log").exists())
        self.assert_alles_weg()

    # -----------------------------------------------------------------------
    # Fehlerfälle: Aufräumen läuft trotzdem, Rückgabewert sagt, was war
    # -----------------------------------------------------------------------
    def test_server_fehler_bricht_ab_und_raeumt_auf(self):
        lauf = self.starte(FAKE_PHASEN="start,hostcheck,fehler")
        self.assertEqual(lauf.returncode, 3, lauf.stdout)
        self.assertIn("Server meldet Fehler: kaputt", lauf.stdout)
        self.assert_alles_weg()
        self.assertTrue((self.log_ordner() / "status" / "host.json").exists())

    def test_testsuite_fehler_gibt_4(self):
        lauf = self.starte(FAKE_BENCH_RC="1")
        self.assertEqual(lauf.returncode, 4, lauf.stdout)
        self.assert_alles_weg()

    def test_abbruch_mit_term_raeumt_auf(self):
        prozess = subprocess.Popen(
            self.befehl(),
            env=self.umgebung(FAKE_BENCH_SCHLAF="60"),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        frist = time.monotonic() + 30
        while time.monotonic() < frist:
            if any(a["args"][0] == "run" and "run" in a["args"][1:] for a in self.lies_aufrufe()):
                break
            time.sleep(0.2)
        time.sleep(1.5)
        prozess.send_signal(signal.SIGTERM)
        ausgabe, _ = prozess.communicate(timeout=30)
        self.assertEqual(prozess.returncode, 143, ausgabe)
        self.assertIn("abgebrochen (TERM)", ausgabe)
        self.assertIn("[puls]", ausgabe)
        self.assert_alles_weg()

    def test_sperre_und_aufraeumen_nach_kill(self):
        """Zweiter Lauf wird abgewiesen; nach kill -9 gibt es keine hängende Sperre,
        und --aufraeumen entfernt die liegen gebliebenen Container."""
        erster = subprocess.Popen(
            self.befehl(),
            env=self.umgebung(FAKE_BENCH_SCHLAF="3"),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        frist = time.monotonic() + 30
        while time.monotonic() < frist:
            if any(a["args"][0] == "run" and "run" in a["args"][1:] for a in self.lies_aufrufe()):
                break
            time.sleep(0.2)
        zweiter = self.starte()
        self.assertEqual(zweiter.returncode, 1)
        self.assertIn("anderer Benchmark-Lauf", zweiter.stderr)

        erster.send_signal(signal.SIGKILL)
        erster.wait(timeout=10)
        self.assertTrue(self.lies_zustand()["container"], "nach kill -9 liegen Container herum")
        aufraeumen = subprocess.run(
            ["bash", str(self.repo / "produktiv" / "benchmark-starten.sh"), "--aufraeumen"],
            env=self.umgebung(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(aufraeumen.returncode, 0, aufraeumen.stdout + aufraeumen.stderr)
        self.assert_alles_weg()

    def test_belegte_gpu_startet_nichts(self):
        lauf = self.starte(FAKE_GPU_MIB="50000,5")
        self.assertEqual(lauf.returncode, 1, lauf.stdout)
        self.assertIn("BELEGT", lauf.stdout)
        befehle = [a["args"][0] for a in self.lies_aufrufe()]
        self.assertNotIn("run", befehle)
        self.assertNotIn("pull", befehle)

    def test_reste_frueherer_laeufe_blockieren(self):
        self.zustand_setzen(container={"alt": {"labels": {"swarmllm.lauf": "x"}, "laeuft": False}})
        lauf = self.starte()
        self.assertEqual(lauf.returncode, 1, lauf.stdout)
        self.assertIn("--aufraeumen", lauf.stdout)

    def test_ohne_terminal_nur_mit_ja(self):
        lauf = self.starte(ja=False)
        self.assertEqual(lauf.returncode, 1, lauf.stdout)
        self.assertIn("mit --ja starten", lauf.stdout)

    def test_falscher_aufruf_gibt_2(self):
        lauf = self.starte("--bloecke", "gibtsnicht")
        self.assertEqual(lauf.returncode, 2)
        self.assertIn("unbekannter Block", lauf.stderr)

    # -----------------------------------------------------------------------
    # Probelauf, vorhandenes Image, Aufräum-Modus
    # -----------------------------------------------------------------------
    def test_trocken_startet_nichts_und_schreibt_keine_logs(self):
        lauf = self.starte("--trocken")
        self.assertEqual(lauf.returncode, 0, lauf.stdout)
        self.assertIn("Prüfung bestanden, nichts gestartet", lauf.stdout)
        befehle = {a["args"][0] for a in self.lies_aufrufe()}
        self.assertFalse({"run", "pull", "rm"} & befehle)
        self.assertFalse((self.repo / "produktiv" / "logs").exists())

    def test_vorhandenes_image_bleibt(self):
        self.zustand_setzen(images=[IMAGE])
        lauf = self.starte()
        self.assertEqual(lauf.returncode, 0, lauf.stdout)
        befehle = [a["args"][0] for a in self.lies_aufrufe()]
        self.assertNotIn("pull", befehle)
        self.assertNotIn("rmi", befehle)
        self.assertEqual(self.lies_zustand()["images"], [IMAGE])

    def test_aufraeumen_entfernt_nur_gelabelte_reste(self):
        self.zustand_setzen(
            container={
                "rest": {"labels": {"swarmllm.lauf": "x"}, "laeuft": True},
                "produktiv-dienst": {"labels": {}, "laeuft": True},
            },
            netze={"swarmllm-x-netz": {"swarmllm.lauf": "x"}},
            volumes={"swarmllm-x-modelle": {"swarmllm.lauf": "x"}, "cache": {"swarmllm.modell-cache": "1"}},
        )
        lauf = subprocess.run(
            ["bash", str(self.repo / "produktiv" / "benchmark-starten.sh"), "--aufraeumen"],
            env=self.umgebung(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(lauf.returncode, 0, lauf.stdout + lauf.stderr)
        z = self.lies_zustand()
        self.assertEqual(list(z["container"]), ["produktiv-dienst"])
        self.assertEqual(z["netze"], {})
        self.assertEqual(list(z["volumes"]), ["cache"])


if __name__ == "__main__":
    unittest.main()
