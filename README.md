# Transport Fever 3 – LAN Multiplayer Mod

Gemeinsam auf **einer Karte** spielen – zwei (oder mehr) PCs im selben Netzwerk:

- **Jeder hat seine eigene Transportfirma**: eigene LKW, Busse, Züge, Flugzeuge und Schiffe, eigene Linien, eigene Firmenkasse.
- **Infrastruktur wird gemeinsam genutzt**: Gleise, Straßen, Bahnhöfe, Depots, Häfen und Flughäfen, die einer baut, erscheinen beim anderen und können von beiden benutzt werden.
- **Alles läuft synchron**: Die Spielzeit des Gastgebers ist der Taktgeber. Fährt beim einen ein Zug los, fährt er beim anderen auch.
- **Man sieht, wo der andere ist**: Fenster „LAN Multiplayer“ zeigt, wo der Mitspieler gerade baut (Werkzeug, Position, Entfernung), mit „Hinspringen“ und „Folgen“.
- **Eigentumsschutz**: Fremde Fahrzeuge und Linien kann man nicht umstellen (wird automatisch rückgängig gemacht).
- Chat, Resync-Knopf und Diagnose im Spiel.

> **Wichtig – bitte lesen:** Transport Fever 3 hat keinen eingebauten Mehrspielermodus und seine Lua-Umgebung keine Netzwerkfunktionen. Diese Mod baut Multiplayer deshalb *um* das Spiel herum (siehe [Wie es funktioniert](#wie-es-funktioniert)). Die Logik ist mit einer simulierten Spielwelt vollständig getestet; die Anbindung an die echte Spiel-API (`game_api.lua`) basiert auf der Lua-API der Transport-Fever-Reihe und muss im echten TF3 noch erprobt werden – siehe [Stand & Grenzen](#stand--grenzen).

---

## Inhalt

```
mod/lan_multiplayer_1/        Die Mod (in den TF3-Mod-Ordner kopieren)
bridge/tpf3mp/                LAN-Bridge (Python, nur Standardbibliothek)
LAN-MP Gastgeber.bat          Startet die Bridge als Gastgeber (Windows)
LAN-MP Beitreten.bat          Startet die Bridge als Mitspieler (Windows)
lanmp.sh                      Dasselbe für Linux/macOS
docs/ARCHITEKTUR.md           Technische Details & Protokoll
tests/                        Unit- und End-to-End-Tests
```

## Installation (auf **jedem** PC)

1. **Python 3.8 oder neuer** installieren (<https://www.python.org/downloads/> – beim Installieren „Add Python to PATH“ anhaken).
2. Den Ordner `mod/lan_multiplayer_1` in den Mod-Ordner von Transport Fever 3 kopieren, z.B.
   `C:\Program Files (x86)\Steam\userdata\<DeineID>\3493540\local\mods\lan_multiplayer_1`
3. Im Spiel beim Starten/Laden eines Spielstands die Mod **„LAN Multiplayer“** aktivieren.
4. Windows-Firewall: Beim ersten Start der Bridge den Zugriff für **private Netzwerke** erlauben
   (TCP-Port 47800, UDP-Port 47801).

Beim ersten Start sucht die Bridge Mod- und Spielstand-Ordner selbst. Findet sie sie nicht, gibt man sie einmal an – sie werden gemerkt:

```bash
python -m tpf3mp host --name Anna --mod-dir "C:\...\mods\lan_multiplayer_1" --save-dir "C:\...\local\save"
```

## Spielen

**Gastgeber (PC 1):**

1. `LAN-MP Gastgeber.bat` starten (oder `./lanmp.sh host --name Anna`).
2. Transport Fever 3 starten, Karte laden oder neues Spiel beginnen (Mod aktiviert).

**Mitspieler (PC 2):**

1. `LAN-MP Beitreten.bat` starten (oder `./lanmp.sh join --name Ben`). Der Gastgeber wird im LAN automatisch gefunden; sonst `--host 192.168.x.y` angeben.
2. Transport Fever 3 starten.

**Beitreten läuft dann so ab:**

1. Das Spiel des Gastgebers pausiert.
2. Der Gastgeber speichert unter dem Namen **`lanmp_sync`** (die Mod fordert dazu auf, falls das Spiel kein automatisches Speichern erlaubt).
3. Die Bridge überträgt den Spielstand automatisch an den Mitspieler.
4. Der Mitspieler lädt **`lanmp_sync`** (Hauptmenü → Spiel laden).
5. Sobald er drin ist, läuft das Spiel beim Gastgeber weiter – ab jetzt wird alles synchronisiert.

Im Spiel öffnet der Knopf **„LAN-MP“** unten in der Statusleiste das Fenster mit Mitspielern, Firmenkassen, Sync-Status, Chat, *Hinspringen*, *Folgen*, *Resync* und *Diagnose*.

**Resync:** Weichen die Welten einmal voneinander ab (Anzeige „⚠ Welten weichen ab“), auf *Resync* klicken: der Ablauf oben wird wiederholt.

## Wie es funktioniert

```
 PC 1 (Gastgeber)                                   PC 2 (Mitspieler)
┌───────────────────────┐                         ┌───────────────────────┐
│ Transport Fever 3     │                         │ Transport Fever 3     │
│  └ Mod (Lua)          │                         │  └ Mod (Lua)          │
│     ▲ Dateien ▼       │                         │     ▲ Dateien ▼       │
│ LAN-Bridge (Python) ◄─┼──── TCP im LAN ────────►┼─ LAN-Bridge (Python) │
└───────────────────────┘                         └───────────────────────┘
```

- **Mod ↔ Bridge über Dateien:** Die Lua-Umgebung des Spiels hat keine Sockets. Die Mod schreibt ihre Nachrichten zeilenweise in eine Datei im Ordner `exchange/`, die Bridge liest sie und schickt sie übers LAN – und umgekehrt.
- **Gastgeber ist die Autorität:** Er bringt alle Änderungen in eine feste Reihenfolge, prüft Eigentumsregeln und gibt Spielzeit und Geschwindigkeit vor.
- **Änderungen statt Positionen:** Übertragen werden Aktionen (Gleis gebaut, Bahnhof ausgebaut, Fahrzeug gekauft, Linie geändert …). Beide Spiele simulieren dieselbe Welt mit denselben Fahrzeugen auf denselben Linien zur selben Spielzeit – dadurch fahren die Züge auf beiden PCs gleich.
- **Infrastruktur wird über die Position erkannt**, Fahrzeuge und Linien über eine Netzwerk-ID mit Besitzer (z.B. `p2:v17` = 17. Fahrzeug von Spieler 2), weil die internen IDs auf beiden PCs verschieden sind.
- **Zeit-Sync:** Ist der Mitspieler voraus, pausiert er kurz; liegt er zurück, läuft er eine Stufe schneller.
- **Firmenkassen:** Das Spiel kennt nur eine Kasse. Die Mod teilt sie auf: Baukosten und Fahrzeugkäufe bekommt, wer gebaut/gekauft hat; das laufende Ergebnis wird nach Liniengewinn bzw. Anzahl Fahrzeugen verteilt.

Details: [docs/ARCHITEKTUR.md](docs/ARCHITEKTUR.md).

## Stand & Grenzen

Ehrlich gesagt, was geht und was (noch) nicht:

| Bereich | Stand |
|---|---|
| LAN-Bridge (Verbindung, Suche, Spielstand-Übertragung, Reihenfolge, Eigentumsprüfung) | fertig, getestet |
| Mod-Logik (Bau-Abgleich, Fuhrpark/Linien, Eigentum, Firmenkassen, Zeit-Sync, Anwesenheit) | fertig, mit simulierter Welt getestet |
| Spiel-Adapter `game_api.lua` (echte TF3-API) | **ungetestet im echten Spiel** – basiert auf der API der TF-Reihe (`api.engine`, `api.cmd`, `game.interface`, `game.gui`). Einzelne Funktionsnamen können in TF3 abweichen. Das Fenster *Diagnose* zeigt, welche Aufrufe funktionieren. Alles Spielspezifische steckt nur in dieser einen Datei. |
| Datei-Zugriff aus Lua (`io`) | Voraussetzung. Funktioniert er in TF3 nicht, meldet die Diagnose „Austauschordner-Problem“. |
| Automatisches Speichern/Laden | Die API bietet dafür keinen dokumentierten Befehl → Gastgeber speichert `lanmp_sync`, Mitspieler lädt ihn von Hand (wird angezeigt). |
| Fahrzeugpositionen | werden nicht direkt übertragen (das Spiel bietet kein „Fahrzeug versetzen“). Beide Spiele simulieren dasselbe; kleine Abweichungen über lange Zeit (z.B. Zufall beim Fahrgastwechsel, Stadtwachstum) sind möglich → *Resync*. |
| Signale, Wegpunkte, Gelände-Bearbeitung | noch nicht übertragen |
| Gleichzeitiges Bauen am selben Fleck | kann kollidieren → Fehlermeldung, *Resync* |
| Firmenkassen | Näherung (siehe oben); das Spiel blockiert Bauen nur, wenn die *gemeinsame* Kasse leer ist |

## Fehlerbehebung

- **„Bridge nicht gestartet“** im Spielfenster → Bridge auf diesem PC starten; prüfen, ob `--mod-dir` auf genau den Mod-Ordner zeigt, den das Spiel benutzt.
- **Mitspieler findet den Gastgeber nicht** → `--host <IP des Gastgebers>` angeben (die IP zeigt die Gastgeber-Bridge beim Start an); Firewall prüfen.
- **„Warte auf Spielstand lanmp_sync“** → beim Gastgeber im Spiel unter genau diesem Namen speichern; `--save-dir` prüfen.
- **„Aktion … konnte nicht angewendet werden“** → *Resync*.
- **Diagnose** im Fenster zeigt jede Spiel-API-Funktion mit OK/FEHL und die letzten Meldungen.

## Entwicklung & Tests

```bash
./run_tests.sh
```

- `tests/lua/test_units.lua` – Mod-Logik mit simulierter Welt (JSON, Bau-Abgleich inkl. Knoten-Verbindung, Abriss, Bahnhofsausbau, Fuhrpark, Eigentumsschutz, Kassen, Zeit-Sync, Dateiaustausch)
- `tests/python/test_core.py` – Gastgeber-Logik (Beitreten, Reihenfolge, Ablehnungen, Rückstand, Neuladen)
- `tests/python/test_e2e.py` – **komplette Sitzung**: zwei echte Bridges über TCP + zwei simulierte Spieler mit der echten Mod-Logik: Beitreten mit Spielstand-Übertragung, gemeinsames Bauen, je eigene Fahrzeuge/Linien, Eigentumsschutz, Kassen, Anwesenheit, Zeit-Sync

Benötigt: Python 3.8+, Lua 5.1 (oder LuaJIT).

**Anpassen an die echte TF3-API:** Nur `mod/lan_multiplayer_1/res/scripts/lanmp/game_api.lua` ändern. Die Schnittstelle steht oben in der Datei; `tests/lua/fake_world.lua` ist eine Referenz-Implementierung derselben Schnittstelle.
