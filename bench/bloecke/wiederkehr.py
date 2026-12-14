"""Block wiederkehr: Wie schnell ist eine lange Sitzung wieder da, nachdem anderer
Verkehr sie aus dem Grafikspeicher verdrängt hat?

Genau hier soll KV-Cache-Offloading in den Arbeitsspeicher helfen: Ein Coding-Agent
schickt bei jedem Schritt seinen ganzen Verlauf. Liegt der noch im Prefix-Cache,
kommt die Antwort schnell; wurde er verdrängt, liest das Modell alles neu ein.

Ablauf:
  1. kalt     langer neuer Text (die Sitzung) -> Zeit bis zum ersten Token
  2. warm     dieselbe Sitzung sofort noch einmal -> Prefix-Cache auf der GPU
  3. Flut     viele andere lange Texte, zusammen mehr als der KV-Cache der GPU
              fasst -> die Sitzung fliegt aus dem Grafikspeicher
  4. zurück   die Sitzung noch einmal -> ohne Offloading fast wieder "kalt",
              mit Offloading deutlich schneller

Wie groß der KV-Cache der GPU ist, liest der Block aus vLLMs Metrik
vllm:cache_config_info (num_gpu_blocks × block_size). Fehlt sie, flutet er eine
feste Menge. Bei Schritt 4 zeigen die vLLM-Zähler, woher die Treffer kamen:
GPU (prefix_cache_hits) oder externer Cache wie der Arbeitsspeicher
(external_prefix_cache_hits). Reine Messung, kein Bestehen.

Vergleich mit und ohne Offloading: denselben Block zweimal laufen lassen, einmal
mit --variante ohne-kv-offload gegen einen Server mit --ohne-kv-offload.
"""

from __future__ import annotations

import math
import re

from bench import texte
from bench.ablauf import parallel

EBENE = "System"
BESCHREIBUNG = "Lange Sitzung kommt nach Verdrängung zurück: Nutzen von KV-Offloading"

SITZUNG_TOKENS = {"schnell": 64_000, "voll": 128_000}
FLUT_FAKTOR = 1.5  # so viel mehr als der GPU-Cache fasst
FLUT_STANDARD = {"schnell": 1_500_000, "voll": 3_000_000}  # wenn vLLM die Größe nicht meldet
FLUT_HOECHSTENS = {"schnell": 4_000_000, "voll": 12_000_000}  # Laufzeit begrenzen
FLUT_STUECK = 128_000  # Länge eines Flut-Textes
GLEICHZEITIG = 4  # parallele Flut-Anfragen
RESERVE = 2_048
FRAGE = "\n\nNenne in einem Satz das Thema des Textes."


# ---------------------------------------------------------------------------
# Wie viele Tokens fasst der KV-Cache der GPU? Aus vllm:cache_config_info;
# bei Data-Parallel hat jede Kopie ihren eigenen Cache.
# ---------------------------------------------------------------------------
def gpu_cache_tokens(ctx) -> int | None:
    info = ctx.server_cache_config
    try:
        bloecke = int(float(info.get("num_gpu_blocks", "")))
        groesse = int(float(info.get("block_size", "")))
    except ValueError:
        return None
    return bloecke * groesse if bloecke > 0 and groesse > 0 else None


def kopien(ctx) -> int:
    treffer = re.search(r"--data-parallel-size[ =](\d+)", ctx.profil.get("SERVE_ARGS"))
    return int(treffer.group(1)) if treffer else 1


def flut_menge(ctx, kapazitaet: int | None) -> int:
    vorgabe = ctx.profil.get("WIEDERKEHR_FLUT_TOKENS")  # nur für Selbsttests (Mock)
    if vorgabe:
        return int(vorgabe)
    if kapazitaet:
        return min(int(kapazitaet * kopien(ctx) * FLUT_FAKTOR), FLUT_HOECHSTENS[ctx.stufe])
    return FLUT_STANDARD[ctx.stufe]


# ---------------------------------------------------------------------------
# Eine Anfrage an die Sitzung: Zeit bis zum ersten Token
# ---------------------------------------------------------------------------
def frage(ctx, text: str, art: str) -> dict:
    antwort = ctx.client.chat([{"role": "user", "content": text + FRAGE}], max_tokens=16, extra=ctx.denk_extra())
    ctx.merke("wiederkehr", antwort, messung=art)
    ctx.log(f"{art:<7} erstes Token: {f'{antwort.ttft:7.2f} s' if antwort.ttft else '   -   '}  {antwort.fehler[:80]}")
    return {
        "ok": antwort.ok,
        "prompt_tokens": antwort.prompt_tokens,
        "ttft_s": round(antwort.ttft, 3) if antwort.ttft else None,
        "fehler": antwort.fehler[:200] or None,
    }


# ---------------------------------------------------------------------------
# Treffer bei der Rückkehr: Differenz der vLLM-Zähler rund um eine Anfrage
# ---------------------------------------------------------------------------
def treffer(vorher: dict[str, float], nachher: dict[str, float]) -> dict:
    def diff(name: str) -> float | None:
        if f"vllm:{name}" not in nachher:
            return None
        return round(nachher[f"vllm:{name}"] - vorher.get(f"vllm:{name}", 0.0))

    return {
        "gpu_abfragen_tokens": diff("prefix_cache_queries_total"),
        "gpu_treffer_tokens": diff("prefix_cache_hits_total"),
        "extern_abfragen_tokens": diff("external_prefix_cache_queries_total"),
        "extern_treffer_tokens": diff("external_prefix_cache_hits_total"),
    }


# ---------------------------------------------------------------------------
# Block
# ---------------------------------------------------------------------------
def ausfuehren(ctx) -> dict:
    grenze = ctx.max_kontext() - RESERVE
    laenge = min(SITZUNG_TOKENS[ctx.stufe], grenze)
    stueck = min(FLUT_STUECK, grenze)
    kapazitaet = gpu_cache_tokens(ctx)
    menge = flut_menge(ctx, kapazitaet)
    anzahl = max(1, math.ceil(menge / stueck))
    ctx.log(
        f"Sitzung {laenge // 1000}k Tokens; GPU-Cache {f'{kapazitaet:,} Tokens' if kapazitaet else 'unbekannt'}"
        f" × {kopien(ctx)} Kopie(n); Flut {anzahl} × {stueck // 1000}k = {anzahl * stueck:,} Tokens"
    )

    sitzung = texte.fuelltext(laenge, seed=7100, zeichen_pro_token=ctx.zeichen_pro_token)
    kalt = frage(ctx, sitzung, "kalt")
    warm = frage(ctx, sitzung, "warm")

    # Flut: lauter verschiedene Texte, nur einlesen (1 Token Ausgabe)
    def flut_anfrage(nr: int):
        text = texte.fuelltext(stueck, seed=7200 + nr, zeichen_pro_token=ctx.zeichen_pro_token)
        return ctx.client.chat([{"role": "user", "content": text + FRAGE}], max_tokens=1, extra=ctx.denk_extra())

    flut = parallel([lambda nr=nr: flut_anfrage(nr) for nr in range(anzahl)], GLEICHZEITIG)
    flut_ok = sum(1 for a in flut if a.ok)
    ctx.log(f"Flut: {flut_ok}/{anzahl} Anfragen ok")

    vorher = ctx.client.metriken()
    zurueck = frage(ctx, sitzung, "zurück")
    quellen = treffer(vorher, ctx.client.metriken())

    # Wurde die Sitzung wirklich aus der GPU verdrängt? Nur mit Zählern feststellbar.
    verdraengt = None
    if quellen["gpu_treffer_tokens"] is not None and zurueck["prompt_tokens"]:
        verdraengt = quellen["gpu_treffer_tokens"] < 0.5 * zurueck["prompt_tokens"]
    if verdraengt is False:
        ctx.log("Hinweis: Die Sitzung lag noch auf der GPU – Flut zu klein, Ergebnis sagt nichts über Offloading.")

    ersparnis = None
    if kalt["ttft_s"] and zurueck["ttft_s"]:
        ersparnis = round(1 - zurueck["ttft_s"] / kalt["ttft_s"], 3)
    return {
        "bestanden": None,
        "kennzahlen": {
            "ttft_kalt_s": kalt["ttft_s"],
            "ttft_warm_s": warm["ttft_s"],
            "ttft_zurueck_s": zurueck["ttft_s"],
            "ersparnis_zurueck": ersparnis,
            "verdraengt": verdraengt,
            "extern_treffer_tokens": quellen["extern_treffer_tokens"],
        },
        "sitzung_tokens": laenge,
        "gpu_cache_tokens": kapazitaet,
        "kopien": kopien(ctx),
        "flut": {"anfragen": anzahl, "ok": flut_ok, "tokens": anzahl * stueck},
        "messungen": {"kalt": kalt, "warm": warm, "zurueck": zurueck},
        "treffer_bei_rueckkehr": quellen,
    }
