# Benchmark auf der Produktivmaschine

Ein Skript für Maschinen, auf denen schon etwas im Betrieb läuft, z. B. der eigene GPU-Server mit Chat-Diensten. `benchmark-starten.sh` macht drei Dinge:

- startet für einen Lauf einen **eigenen, abgeschotteten Docker-Stack**: vLLM und die Testsuite
- berichtet laufend, was passiert
- **räumt am Ende alles wieder ab**, auch bei Fehler, Strg+C, Zeitüberschreitung oder abgerissener SSH-Verbindung

Übrig bleibt nur der Log-Ordner.

Gemessen wird mit demselben Startskript (`server/start-im-container.sh`) und derselben Testsuite wie auf allen anderen Wegen. Die Ergebnisse sind deshalb direkt vergleichbar.

## Voraussetzungen

- Linux mit NVIDIA-Treiber, **Docker** und **NVIDIA Container Toolkit**. Dein Benutzer darf `docker` aufrufen (Gruppe `docker`).
- Bash 4.4 oder neuer, dazu `flock`, `nvidia-smi` und die üblichen Werkzeuge (`awk`, `sed`, `df`, `od`, `tee`, `find`). Python auf dem Host ist **nicht** nötig.
- Internet für das vLLM-Image (Docker Hub) und die Gewichte (Hugging Face)
- das Repo auf der Maschine und das Profil gepinnt ([ANLEITUNG Teil 2](../ANLEITUNG.md#teil-2--modell-vorbereiten-kostenlos-einmal-pro-modell))
- für geschützte Modelle eine `benchmark.conf` mit `HF_TOKEN`; sonst braucht das Skript nichts daraus. Den vLLM-Key erzeugt jeder Lauf selbst.

```bash
git clone https://github.com/Kalavera1/SwarmLLM_Benchmark.git && cd SwarmLLM_Benchmark
printf 'HF_TOKEN=%s\n' '<dein-token>' > benchmark.conf && chmod 600 benchmark.conf
```

## Kurz

```bash
produktiv/benchmark-starten.sh qwen38-27b --trocken      # nur prüfen und Plan zeigen
produktiv/benchmark-starten.sh qwen38-27b                # Lauf mit Rückfrage
```

Über SSH immer in `tmux` starten. Reißt die Verbindung ab, läuft der Lauf dort weiter:

```bash
tmux new -s bench
produktiv/benchmark-starten.sh qwen38-27b --vergleich-kv-offload --bloecke "lastmix wiederkehr"
# abkoppeln: Strg+B, dann D    wieder ankoppeln: tmux attach -t bench
```

Ohne tmux beendet eine abgerissene Verbindung den Lauf, das Skript räumt dann auf.

## Was das Skript tut

1. **Vorprüfung.** Schlägt ein Punkt fehl, startet nichts. Geprüft wird:
   - Werkzeuge und Docker
   - Profil gepinnt (Regel 4)
   - genug **freie** GPUs: keine Rechenprozesse, höchstens 2 GiB belegt
   - freier RAM, Plattenplatz
   - keine Reste früherer Läufe
2. **Plan und Rückfrage.** Das Skript zeigt Profil, GPUs, Läufe, Grenzen und den Log-Ordner. Starten erst nach `j`; ohne Terminal nur mit `--ja`.
3. **Image** holen, falls nicht vorhanden, und kurz prüfen, ob ein Container die gewählten GPUs sieht.
4. **Eigener Stack** `swarmllm-<lauf-id>`:
   - ein Docker-Netz nur für diesen Lauf
   - ein Volume für die Gewichte
   - ein API-Key nur für diesen Lauf
5. **Server starten und warten.** Das Skript zeigt die Phasen (`hostcheck`, `download`, `laden`, `bereit`) und das vLLM-Log.
6. **Testsuite** in einem eigenen Container. Alle 60 s kommt ein Puls:
   - Last, Speicher, Temperatur und Leistung je GPU
   - RAM und CPU des vLLM-Containers
   - die letzte Statistikzeile von vLLM (Durchsatz, KV-Cache, Treffer)
7. Bei `--vergleich-kv-offload` Server neu starten, diesmal ohne Offloading, und dieselben Blöcke noch einmal. Die Gewichte liegen dann schon im Volume.
8. **Auswertung** (`bench auswertung`) in den Log-Ordner schreiben.
9. **Aufräumen** und prüfen, dass nichts übrig ist.

## Schutz für den Produktivbetrieb

| Was | Wie |
|---|---|
| Nichts Fremdes anfassen | Alle Container, Netze und Volumes tragen das Label `swarmllm.lauf=<id>`. Aufgeräumt wird nur, was dieses Label trägt. |
| Keine offenen Ports | Kein `-p`: vLLM ist nur im eigenen Docker-Netz erreichbar, die Testsuite läuft im selben Netz. Kein `--ipc host`, stattdessen eigenes `/dev/shm`. |
| Key (Regel 8) | Neu für jeden Lauf, nur im Arbeitsspeicher. Docker bekommt ihn per Umgebung (`-e VLLM_API_KEY` ohne Wert), deshalb steht er weder in der Prozessliste noch im Log. |
| GPUs | Nur freie Karten, fest per UUID zugewiesen (`--gpus`). Belegte Karten führen zum Abbruch vor dem Start. |
| RAM | vLLM bekommt eine harte Grenze: freier RAM minus Reserve (Standard 16 GB), ohne Swap. Dazu `oom-score-adj 1000`: Wird es eng, beendet der Kernel zuerst vLLM, nicht die Produktivdienste. |
| Laufzeit (Regel 5) | Nach `--max-stunden` (Standard 12) bricht der Lauf ab und räumt auf. Der Server muss nach `--start-timeout-min` (Standard 180) bereit sein. |
| Ein Lauf gleichzeitig | Eine Sperre (`flock`) verhindert einen zweiten Lauf auf derselben Maschine. |
| Rechte | Die Testsuite läuft als dein Benutzer, nicht als root. Das Repo ist im Container nur lesbar. |

## Optionen

| Option | Bedeutung | Standard |
|---|---|---|
| `--bloecke "a b"` | Blöcke der Testsuite, Leerzeichen oder Komma | `alle` |
| `--stufe schnell\|voll` | Stufe der Testsuite | `schnell` |
| `--variante NAME` | Name für die Ergebnisse | – |
| `--ohne-kv-offload` | KV-Offloading aus (Variante `ohne-kv-offload`) | – |
| `--vergleich-kv-offload` | zwei Läufe: wie im Profil, dann ohne Offloading | – |
| `--weiter` | bei `alle` auch nach fehlgeschlagenem Wächter weitermachen | – |
| `--gpus 0,1` | diese GPUs (Nummern wie in `nvidia-smi`) | die ersten freien |
| `--modell-cache VOLUME` | Gewichte in diesem Volume ablegen und **behalten**; spart den Download beim nächsten Lauf | Volume je Lauf, wird gelöscht |
| `--image-behalten` | vLLM-Image nach dem Lauf nicht löschen | löschen, wenn dieser Lauf es geladen hat |
| `--cpus N` | CPU-Kerne für vLLM begrenzen | keine Grenze |
| `--max-stunden N` | Abbruch und Aufräumen nach N Stunden | 12 |
| `--start-timeout-min N` | Server muss nach N Minuten bereit sein (inkl. Download) | 180 |
| `--ram-reserve-gb N` | freier RAM, der für den Produktivbetrieb bleibt | 16 |
| `--ram-min-gb N` | RAM-Bedarf statt `HOST_RAM_MIN_GB` aus dem Profil | Profilwert |
| `--log-ordner DIR` | Basisordner für die Logs | `produktiv/logs` |
| `--trocken` | nur prüfen und Plan zeigen | – |
| `--ja` | ohne Rückfrage starten (nötig ohne Terminal) | – |
| `--aufraeumen` | Reste abgebrochener Läufe entfernen | – |

Für Spezialfälle gibt es eine Umgebungsvariable: `GPU_BELEGT_MAX_MIB` (Standard 2048) legt fest, ab wie viel belegtem Speicher eine Karte als belegt gilt. Höher setzen, wenn z. B. ein Monitor an der Karte hängt.

## Was übrig bleibt

`produktiv/logs/<lauf-id>-<profil>/` (steht in `.gitignore`):

| Datei | Inhalt |
|---|---|
| `lauf.log` | alles, was im Terminal stand (stdout und stderr) |
| `lauf-info.txt` | Eckdaten: Zeit, Host, Repo-Stand, Modell, Image-Digest, GPUs, Treiber, Grenzen, Rückgabewert |
| `vllm.log`, `vllm-<variante>.log` | vollständiges Log des vLLM-Containers je Lauf |
| `status/`, `status-<variante>/` | `host.json` (GPUs, CPU, RAM-Bandbreite, P2P), `start.json` (tatsächliche vLLM-Argumente), `topologie.txt` |
| `ergebnisse/` | Ergebnisse der Testsuite wie sonst unter `results/`, dazu `zusammenfassung.md` |

Ergebnisse übernehmen: den Profilordner aus `ergebnisse/` nach `results/` kopieren, z. B. `ergebnisse/qwen38-27b/`. Rohdaten unter `ergebnisse/raw/` bleiben draußen.

Was nach dem Lauf **nicht** mehr da ist: Container, Netz, Volume (außer `--modell-cache`), das Image (wenn dieser Lauf es geladen hat) und der Key.

## Rückgabewerte

| Wert | Bedeutung |
|---|---|
| 0 | fertig |
| 1 | Vorprüfung nicht bestanden oder Abbruch |
| 2 | Aufruf falsch |
| 3 | Server startet nicht (Phase `fehler`, Timeout, Container beendet) |
| 4 | Testsuite meldet Fehler |
| 5 | maximale Laufzeit erreicht |
| 129 / 130 / 143 | Terminal-Verbindung weg / Strg+C / TERM |

## Wenn etwas schiefgeht

| Problem | Lösung |
|---|---|
| `GPU … BELEGT` | Produktivdienst auf diesen Karten anhalten oder mit `--gpus` freie Karten wählen |
| `RAM: … frei, nötig …` | `--ohne-kv-offload` braucht weniger. Oder bewusst `--ram-min-gb` / `--ram-reserve-gb` senken. |
| Server-Phase `fehler`, `vLLM-Container läuft nicht mehr` | In `vllm.log` nachsehen. Steht dort nichts, war es meist die RAM-Grenze: weniger Offloading oder mehr RAM frei machen. |
| `GPUs im Container nicht nutzbar` | NVIDIA Container Toolkit installieren bzw. Docker neu starten |
| `Ein anderer Benchmark-Lauf ist aktiv` | Es läuft tatsächlich noch einer, z. B. in einer anderen tmux-Sitzung: `tmux ls`, `pgrep -af benchmark-starten` |
| `Reste früherer Läufe` | `produktiv/benchmark-starten.sh --aufraeumen`. Es entfernt nur Objekte mit dem Label `swarmllm.lauf`. Images zeigt es nur an. |
| SELinux (RHEL, Fedora): Container kann das Startskript nicht lesen | Bind-Mounts brauchen dort das Kennzeichen `:z`. Das ändert den SELinux-Kontext des Repos, deshalb nicht automatisch. |
| ABAP-Block ohne Syntaxprüfung | Im Container gibt es kein `npx`; der Block bewertet dann nur die Kriterien (wie ohne Node auf dem Laptop). |

Die Testsuite selbst ist in [bench/README.md](../bench/README.md) beschrieben. Der Selbsttest des Skripts (ohne Docker und GPU) steht in `bench/tests/test_produktiv.py`.
