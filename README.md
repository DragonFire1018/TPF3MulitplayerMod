# Transport Fever 3 – LAN Multiplayer Mod

Gemeinsam auf **einer Karte** spielen – zwei (oder mehr) PCs im selben Netzwerk, so wie man es von OpenTTD oder Age of Empires kennt:

- **Lobby wie bei Age of Empires** (im Browser): Spiel im LAN auswählen, Firmenname und Firmenfarbe wählen, „Bereit“, Chat – der Gastgeber klickt **„Spiel starten“** und die Karte wird an alle verteilt (mit Fortschrittsbalken).
- **Spät dazukommen** (wie OpenTTD): Wer nach dem Start beitritt, bekommt die aktuelle Karte automatisch – das Spiel pausiert dafür kurz.
- **Jeder hat seine eigene Transportfirma**: eigene LKW, Busse, Züge, Flugzeuge und Schiffe, eigene Linien (mit Linienfarbe), eigene Firmenkasse.
- **Infrastruktur wird gemeinsam genutzt** – alles, was einer baut, erscheint beim anderen: Gleise, Straßen, Brücken, Tunnel, Bahnhöfe, Depots, Häfen, Flughäfen, **Signale, Wegpunkte, Assets** (Deko, Bäume …), **Ausbauten** (Oberleitung, Gleis-/Straßentyp – Signale bleiben erhalten), Abriss und **Geländeformung** (experimentell).
- **Lockstep-Takt** (wie OpenTTD / AoE): Die Spielzeit des Gastgebers ist der Taktgeber, fremde Befehle werden zur selben Spielzeit ausgeführt wie beim Absender, und **der Langsamste bestimmt das Tempo**. Jeder Spieler darf pausieren oder schneller stellen – das gilt dann für alle.
- **Desync-Erkennung** (wie OpenTTD): Alle Rechner vergleichen regelmäßig Prüfsummen der Welt (Infrastruktur, Signale, Fahrzeuge, Linien, Fahrzeugpositionen). Weichen sie ab, wird **automatisch neu synchronisiert**.
- **Man sieht, wo der andere ist und baut**: farbige Markierung in Firmenfarbe auf der Karte, im Fenster „LAN Multiplayer“ Werkzeug, Entfernung, „Hinspringen“ und „Folgen“.
- **Eigentumsschutz**: Fremde Fahrzeuge und Linien kann man nicht umstellen, umbauen oder umbenennen (wird automatisch rückgängig gemacht).
- Chat (Lobby und im Spiel), Resync-Knopf und Diagnose im Spiel.

> **Wichtig – bitte lesen:** Transport Fever 3 hat keinen eingebauten Mehrspielermodus und seine Lua-Umgebung keine Netzwerkfunktionen. Diese Mod baut Multiplayer deshalb *um* das Spiel herum (siehe [Wie es funktioniert](#wie-es-funktioniert)). Die Logik ist mit einer simulierten Spielwelt vollständig getestet; die Anbindung an die echte Spiel-API (`game_api.lua`) basiert auf der Lua-API der Transport-Fever-Reihe und muss im echten TF3 noch erprobt werden – siehe [Stand & Grenzen](#stand--grenzen).

---

## Inhalt

```
mod/lan_multiplayer_1/        Die Mod (in den TF3-Mod-Ordner kopieren)
bridge/tpf3mp/                LAN-Bridge (Python, nur Standardbibliothek) inkl. Browser-Lobby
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
   (TCP-Port 47800, UDP-Port 47801). Die Browser-Lobby (Port 47880) ist nur auf dem eigenen PC erreichbar.

Beim ersten Start sucht die Bridge Mod- und Spielstand-Ordner selbst. Findet sie sie nicht, gibt man sie einmal an – sie werden gemerkt:

```bash
python -m tpf3mp host --name Anna --mod-dir "C:\...\mods\lan_multiplayer_1" --save-dir "C:\...\local\save"
```

## Spielen

**Gastgeber (PC 1):**

1. Transport Fever 3 starten, Karte laden oder neues Spiel beginnen (Mod „LAN Multiplayer“ aktiviert).
2. `LAN-MP Gastgeber.bat` starten (oder `./lanmp.sh host --name Anna`). Die **Lobby** öffnet sich im Browser.

**Mitspieler (PC 2, 3 …):**

1. Transport Fever 3 starten (Mod aktiviert – im Hauptmenü warten genügt).
2. `LAN-MP Beitreten.bat` starten (oder `./lanmp.sh join --name Ben`). In der Lobby erscheinen die Spiele im LAN → **Beitreten**. (Wird nichts gefunden: IP des Gastgebers eintippen.)

**In der Lobby:** Firmenname und Farbe wählen, **Bereit** klicken, chatten. Der Gastgeber sieht, wer bereit ist, und klickt **Spiel starten** (auch im Spiel-Fenster „LAN-MP“ möglich).

**Danach läuft es automatisch:**

1. Das Spiel des Gastgebers pausiert und wird als **`lanmp_sync`** gespeichert (falls das Spiel kein automatisches Speichern erlaubt, fordert die Mod dazu auf).
2. Die Bridge überträgt den Spielstand an alle Mitspieler (Fortschrittsbalken in der Lobby).
3. Die Mitspieler laden **`lanmp_sync`** (Hauptmenü → Spiel laden).
4. Sobald alle drin sind, läuft das Spiel weiter – ab jetzt im Lockstep.

Wer später dazukommt, durchläuft dieselben Schritte (Drop-in); alle anderen pausieren währenddessen kurz.

Im Spiel öffnet der Knopf **„LAN-MP“** unten in der Statusleiste das Fenster mit Mitspielern (Firma, Status, Kasse, Werkzeug), Takt und Tempo, Prüfsummen-Status, Chat, *Hinspringen*, *Folgen*, *Resync* und *Diagnose*.

**Tempo/Pause:** Jeder stellt im Spiel wie gewohnt Pause oder 1×/2×/4× ein – der Wunsch geht an den Gastgeber und gilt für alle. Hängt ein Rechner hinterher, wartet das Spiel auf ihn („Gastgeber wartet auf …“).

**Desync:** Weicht eine Welt ab, zeigt das Fenster „⚠ Prüfsumme weicht ab“; passiert das zweimal hintereinander, wird der Mitspieler automatisch neu synchronisiert (Karte kommt neu, `lanmp_sync` laden). *Resync* löst das jederzeit von Hand aus.

Ohne Lobby (Beitritt jederzeit, Spiel läuft sofort): `python -m tpf3mp host --no-lobby`. Ohne Browser: `--no-browser` (Adresse steht im Konsolenfenster).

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
- **Lockstep:** Jede Aktion trägt die Spielzeit, zu der sie gemacht wurde; die anderen führen sie zur selben Spielzeit aus. Mitspieler melden ihre Spielzeit laufend zurück; liegt einer mehr als 1,5 s zurück, hält der Gastgeber an, bis er aufgeholt hat. Mitspieler, die voraus sind, warten kurz; liegen sie zurück, laufen sie eine Stufe schneller.
- **Desync-Prüfung:** Alle 20 Spielsekunden schickt jede Mod eine Prüfsumme (Anzahl/Positionen/Typen aller Kanten, Konstruktionen, Signale; Fahrzeuge, Linien; Stichprobe der Fahrzeugpositionen). Der Gastgeber vergleicht nur Stände, die nachweislich dieselben Befehle enthalten (keine Fehlalarme durch Befehle, die noch unterwegs sind).
- **Firmenkassen:** Das Spiel kennt nur eine Kasse. Die Mod teilt sie auf: Baukosten und Fahrzeugkäufe bekommt, wer gebaut/gekauft hat; das laufende Ergebnis wird nach Liniengewinn bzw. Anzahl Fahrzeugen verteilt.

Details: [docs/ARCHITEKTUR.md](docs/ARCHITEKTUR.md).

## Stand & Grenzen

Ehrlich gesagt, was geht und was (noch) nicht:

| Bereich | Stand |
|---|---|
| LAN-Bridge (Verbindung, Suche, Lobby im Browser, Spielstand-Übertragung, Reihenfolge, Eigentumsprüfung, Desync-Vergleich) | fertig, getestet |
| Mod-Logik (Bau-Abgleich inkl. Signale/Wegpunkte/Assets/Ausbau/Brücken/Tunnel, Gelände, Fuhrpark/Linien, Eigentum, Firmenkassen, Lockstep, Tempo, Prüfsummen, Anwesenheit) | fertig, mit simulierter Welt getestet |
| Spiel-Adapter `game_api.lua` (echte TF3-API) | **ungetestet im echten Spiel** – basiert auf der API der TF-Reihe (`api.engine`, `api.cmd`, `game.interface`, `game.gui`). Einzelne Funktionsnamen können in TF3 abweichen. Das Fenster *Diagnose* zeigt, welche Aufrufe funktionieren. Alles Spielspezifische steckt nur in dieser einen Datei. |
| Datei-Zugriff aus Lua (`io`) | Voraussetzung. Funktioniert er in TF3 nicht, meldet die Diagnose „Austauschordner-Problem“. |
| Automatisches Speichern/Laden | Die API bietet dafür keinen dokumentierten Befehl → Gastgeber speichert `lanmp_sync`, Mitspieler lädt ihn von Hand (wird angezeigt). |
| Fahrzeugpositionen | werden nicht direkt übertragen (das Spiel bietet kein „Fahrzeug versetzen“). Beide Spiele simulieren dasselbe im Lockstep; die Desync-Prüfung erkennt, wenn Fahrzeuge auseinanderlaufen (im Schnitt > 400 m), und synchronisiert neu. |
| Geländeformung | **experimentell**: wird als Höhenraster übertragen und über eine Hilfs-Konstruktion angewendet; das Ergebnis kann leicht abweichen. |
| Markierungen auf der Karte | über `game.interface.setZone` (aus TF2) – falls TF3 das nicht kennt, bleibt die Anzeige im Fenster. |
| Gleichzeitiges Bauen am selben Fleck | kann kollidieren → Fehlermeldung bzw. Desync → automatischer Resync |
| Firmenkassen | Näherung (siehe oben); das Spiel blockiert Bauen nur, wenn die *gemeinsame* Kasse leer ist |
| Mehr als 2 Spieler | vorgesehen (bis 8 Farben), getestet ist der Ablauf mit 2 |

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

- `tests/lua/test_units.lua` – Mod-Logik mit simulierter Welt (JSON, Bau-Abgleich inkl. Knoten-Verbindung, Abriss, Bahnhofsausbau, Signale/Wegpunkte auch bei umgekehrter Kantenrichtung, Oberleitungs-Ausbau mit Signalen, Assets, Fuhrpark, Fahrzeug-Umbau, Eigentumsschutz, Kassen, Lockstep, Tempo-Wunsch, Dateiaustausch)
- `tests/python/test_core.py` – Gastgeber-Logik (Lobby, Bereit/Start, Drop-in, Reihenfolge, Ablehnungen, Rückstand, Neuladen, Desync-Erkennung ohne Fehlalarm bei laufenden Befehlen)
- `tests/python/test_e2e.py` – **komplette Sitzung**: zwei echte Bridges über TCP + zwei simulierte Spieler mit der echten Mod-Logik: Lobby über die Browser-Schnittstelle, Start, Spielstand-Übertragung, gemeinsames Bauen (Gleise, Bahnhof, Asset, Oberleitung, Signale, Wegpunkt, Gelände), je eigene Fahrzeuge/Linien, Eigentumsschutz, Kassen, Anwesenheit, Lockstep, Tempo-Wunsch, künstlicher Desync → automatische Neusynchronisation

Benötigt: Python 3.8+, Lua 5.1 (oder LuaJIT).

**Anpassen an die echte TF3-API:** Nur `mod/lan_multiplayer_1/res/scripts/lanmp/game_api.lua` ändern. Die Schnittstelle steht oben in der Datei; `tests/lua/fake_world.lua` ist eine Referenz-Implementierung derselben Schnittstelle.
