# Architektur

## Bausteine

| Datei | Aufgabe |
|---|---|
| `mod/.../game_script/lan_multiplayer.lua` | Einstieg ins Spiel. Engine-Zustand speichert die Mod-Daten im Spielstand; im GUI-Zustand läuft die Session (dort gibt es Befehle mit Rückmeldung und die Ereignisse der Bauwerkzeuge). |
| `lanmp/session.lua` | Hauptschleife (`tick` pro Frame): Status lesen, Nachrichten verarbeiten, Fremd-Aktionen anwenden, lokale Änderungen erfassen, Zeit/Kasse/Anwesenheit. |
| `lanmp/game_api.lua` | **Einzige** Datei mit Spiel-API-Aufrufen (Adapter). |
| `lanmp/infra.lua` | Cache der Spieler-Infrastruktur; Bereichs-Abgleich → Bau-Operation; Positions-Identifikation. |
| `lanmp/fleet.lua` | Fahrzeuge & Linien, Netzwerk-IDs (NID) mit Besitzer, Eigentumsschutz. |
| `lanmp/ledger.lua` | Firmenkassen (nur beim Gastgeber gerechnet). |
| `lanmp/timesync.lua` | Geschwindigkeitsregelung der Mitspieler. |
| `lanmp/presence.lua` | Kamera, Mausposition, Werkzeug der Mitspieler. |
| `lanmp/exchange.lua` | Datei-Austausch mit der Bridge. |
| `lanmp/ui.lua` | Fenster im Spiel. |
| `bridge/tpf3mp/core.py` | Gastgeber-Logik (ohne Netzwerk, testbar). |
| `bridge/tpf3mp/net.py` | TCP-Server/-Client, Spielstand-Übertragung. |
| `bridge/tpf3mp/discovery.py` | UDP-Suche im LAN. |
| `bridge/tpf3mp/exchange.py` | Datei-Austausch mit der Mod. |

## Datei-Austausch Mod ↔ Bridge

Im Ordner `<mod>/exchange/`:

- `status.json` – von der Bridge, ~1×/s, atomar ersetzt: `epoch`, `role` (`host`/`client`), `playerId`, `players[]`, `connected`, `sessionToken`, `ts`.
- `inbox_<epoch>.jsonl` – Bridge → Mod, nur Anhängen.
- `outbox_<epoch>.jsonl` – Mod → Bridge, nur Anhängen.

Jeder Bridge-Start erzeugt eine neue Epoche (neue Dateien) – es gibt nie zwei Schreiber auf einer Datei und nie Abschneiden während des Lesens. Beide Seiten lesen nur vollständige Zeilen. Startet die Mod neu, während die Bridge läuft (Spielstand geladen), beginnt sie am Ende der Inbox; die Bridge schickt nach dem `hello` der Mod alles Nötige neu.

## Netzwerkprotokoll (TCP, eine JSON-Nachricht pro Zeile)

Verbindungsaufbau: Client → `{"t":"join","name":…,"proto":1}`; Gastgeber → `welcome` oder `error`.

| Nachricht | Richtung | Inhalt |
|---|---|---|
| `op` | Mod → Gastgeber → alle synchronen | `kind` = `build` (Kanten/Konstruktionen hinzu/weg/ausbau) oder `fleet` (`line.add/update/remove`, `vehicle.add/setLine/rename/remove`), `lseq`, `inst` (vom Absender), `gseq`, `from` (vom Gastgeber vergeben) |
| `reject` | Gastgeber → Absender | Aktion abgelehnt (Eigentum, nicht synchron) |
| `applyResult` | Mod → Gastgeber | Anwenden einer Aktion fehlgeschlagen → Hinweis an alle |
| `time` | Gastgeber-Mod → alle | Spielzeit, Geschwindigkeit (2×/s) |
| `ledger` | Gastgeber-Mod → alle | Firmenkassen (alle 2 s) |
| `presence` | jede Mod → alle | Kamera, Mausposition, Werkzeug (≤5×/s, nur bei Änderung) |
| `chat` | jede Mod → alle | Text |
| `checksum` | Gastgeber-Mod → alle | grobe Prüfsumme der Infrastruktur |
| `hello` | Mod → Gastgeber | Mod (neu) gestartet; enthält `token` und `saved` (was im geladenen Spielstand steckt) |
| `pause` / `save_request` / `saved` | Gastgeber-Bridge ↔ Gastgeber-Mod | Beitritts-Ablauf |
| `file_begin` / `file_chunk` / `file_end` / `sync_ready` | Gastgeber → Mitspieler | Spielstand-Übertragung (Base64, SHA-256 geprüft) |
| `players`, `info`, `ping` | Gastgeber → Mitspieler | Spielerliste, Hinweise, Lebenszeichen |

## Beitreten / Resync

1. Client verbindet → Gastgeber vergibt dauerhafte ID pro Name (`p2`, `p3`, …; gespeichert in `exchange/players.json`), erzeugt ein Sitzungs-Token.
2. Gastgeber-Mod bekommt `pause` + `save_request(token)`: Token in den Mod-Zustand, alle noch offenen lokalen Änderungen erfassen und senden, Zustand sichern (inkl. `sync = {inst, lseq, gseq}`), speichern (automatisch, falls das Spiel es erlaubt, sonst Aufforderung).
3. Bridge erkennt die fertige Datei `lanmp_sync.*` im Spielstand-Ordner (Größe/Zeit stabil), überträgt sie, schickt `sync_ready(token)`.
4. Client-Bridge legt die Dateien in den Spielstand-Ordner, setzt das Token im Status. Der Spieler lädt den Spielstand.
5. Die Mod des Clients ist **aktiv**, sobald das Token im geladenen Spielstand dem Token im Status entspricht – vorher sendet und empfängt sie keine Weltänderungen.
6. `hello(saved)` → der Gastgeber liefert genau die Aktionen nach, die nicht im Spielstand stecken (eigene Aktionen des Gastgebers mit `lseq` > gespeichert, fremde mit `gseq` > gespeichert), und hebt die Pause auf.

Lädt der Gastgeber neu, oder lädt ein Mitspieler neu, oder bricht die Verbindung ab, wird automatisch neu synchronisiert.

## Erfassen lokaler Änderungen

- **Bauen:** Nach `builder.apply` (Gleis-, Straßen-, Konstruktionswerkzeug, Abriss) wird der betroffene Bereich 0,3 s später neu eingelesen und mit dem Cache verglichen. Zusätzlich alle 5 s der Bereich um die Kamera (Sicherheitsnetz, falls ein Ereignis anders heißt). Nur vom Spieler gebaute Objekte (`PLAYER_OWNED`) zählen – Stadtstraßen nicht. Kanten, die zu einer Konstruktion gehören (Bahnhofsgleise), gehören zur Konstruktion.
- **Fuhrpark/Linien:** 1×/s Vergleich aller Fahrzeuge und Linien mit dem letzten Stand.
- **Kein Echo:** Nach dem Anwenden einer Fremd-Aktion wird der Bereich still eingelesen; während Fremd-Aktionen laufen, wird nicht verglichen.

## Anwenden fremder Änderungen

Strikt nacheinander (Warteschlange, je Aktion auf die Rückmeldung des Spiels warten, Zeitlimit 8 s). Bau-Operationen werden zu einem Bauvorschlag: Kanten werden über ihre Endpunkte gefunden (Toleranz 1 m), Endpunkte an bestehende Knoten angeschlossen (0,5 m), neue Knoten innerhalb des Vorschlags zusammengefasst; bereits vorhandene Kanten werden übersprungen.
