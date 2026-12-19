# Transport Fever 3 – LAN Multiplayer Mod

Gemeinsam auf **einer Karte** spielen – zwei (oder mehr) PCs im selben Netzwerk, so wie man es von OpenTTD oder Age of Empires kennt:

- **Lobby wie bei Age of Empires** (im Browser): Spiel im LAN auswählen, eigene Farbe wählen, „Bereit“, Chat – der Gastgeber benennt das Unternehmen, klickt **„Spiel starten“** und die Karte wird an alle verteilt (mit Fortschrittsbalken).
- **Spät dazukommen** (wie OpenTTD): Wer nach dem Start beitritt, bekommt die aktuelle Karte automatisch – das Spiel pausiert dafür kurz.
- **Ein gemeinsames Unternehmen**: Alle Spieler steuern zusammen eine Transportfirma mit einer Kasse. **Jeder darf alles** bauen, abreißen, kaufen, verkaufen, umrüsten und jede Linie ändern – egal, wer es angelegt hat.
- **Alles wird synchron gehalten** – was einer macht, erscheint beim anderen: Gleise, Straßen, Brücken, Tunnel, Bahnhöfe, Depots, Häfen, Flughäfen, **Signale, Wegpunkte, Assets** (Deko, Bäume …), **Ausbauten** (Oberleitung, Gleis-/Straßentyp – Signale bleiben erhalten), Abriss, Fahrzeuge und Linien.
- **Gelände und Simulation per Welt-Abgleich**: Geländeformung wird direkt übertragen, wenn das Spiel es zulässt (seit 0.5.18, siehe [Spielen](#spielen)); sonst bekommen alle automatisch die Karte des Gastgebers. Zusätzlich gleicht der Gastgeber regelmäßig (Standard: alle 30 Minuten) die ganze Welt ab – danach sind Gelände, Einwohner, Städte, Industrie und Fracht auf allen PCs wieder exakt gleich.
- **Lockstep-Takt** (wie OpenTTD / AoE): Die Spielzeit des Gastgebers ist der Taktgeber, fremde Befehle werden zur selben Spielzeit ausgeführt wie beim Absender, und **der Langsamste bestimmt das Tempo**. Jeder Spieler darf pausieren oder schneller stellen – das gilt dann für alle.
- **Desync-Erkennung** (wie OpenTTD): Alle Rechner vergleichen regelmäßig Prüfsummen der Welt (Infrastruktur, Signale, Fahrzeuge, Linien, Fahrzeugpositionen). Weichen sie ab, wird **automatisch neu synchronisiert**.
- **Man sieht, wo der andere ist und baut**: farbige Markierung in seiner Spielerfarbe auf der Karte, in der Tafel „LAN Multiplayer“ Werkzeug, „Hinspringen“ und „Folgen“.
- Chat (Lobby und im Spiel), Resync-Knopf und Diagnose im Spiel.
- **Determinismus-Test (experimentell)**: prüft, ob TF3 auf beiden PCs exakt gleich rechnet – die Voraussetzung für einen echten Lockstep wie bei OpenTTD (siehe [unten](#determinismus-test-experimentell)).

> **Wichtig – bitte lesen:** Transport Fever 3 hat keinen eingebauten Mehrspielermodus und seine Lua-Umgebung keine Netzwerkfunktionen. Diese Mod baut Multiplayer deshalb *um* das Spiel herum (siehe [Wie es funktioniert](#wie-es-funktioniert)). Die Mod benutzt **ausschließlich Funktionen aus der offiziellen TF3-Scripting-Referenz** (<https://tf3-docs.transportfever.net/en/reference/index.html>) – kein `io`, keine erfundenen Aufrufe. Die Logik ist mit einer simulierten Spielwelt vollständig getestet; im echten Spiel erprobt ist sie noch nicht. Wo die Referenz eine Einzelheit offenlässt, steht im Code `OFFEN:` – siehe [Stand & Grenzen](#stand--grenzen).

---

## Inhalt

```
mod/lan_multiplayer_1/        Die Mod (in den TF3-Mod-Ordner kopieren)
  mod.json                    Mod-Kennung, Revision
  _metadata/modinfo.json      Name, Beschreibung, Autor, Tags
  content/lanmp/              Game-Script, Oberfläche (React-Plugins), Logik
bridge/tpf3mp/                LAN-Bridge (Python, nur Standardbibliothek) inkl. Browser-Lobby
LAN-MP Gastgeber.bat          Startet die Bridge als Gastgeber (Windows)
LAN-MP Beitreten.bat          Startet die Bridge als Mitspieler (Windows)
lanmp.sh                      Dasselbe für Linux/macOS
docs/ARCHITEKTUR.md           Technische Details & Protokoll
tools/build_release.sh        Baut die Release-Pakete nach dist/
.github/workflows/            Tests bei jedem Push, Release nach Merge in main
tests/                        Unit- und End-to-End-Tests
```

## Download

Fertige Pakete gibt es unter **[Releases](https://github.com/DragonFire1018/TPF3MulitplayerMod/releases)**:

- `lan_multiplayer_1-<version>.zip` – nur die Mod, zum Entpacken in den TF3-Mod-Ordner.
- `TPF3-LAN-Multiplayer-<version>.zip` – komplett: Mod, LAN-Bridge, Startdateien und Anleitung.

Ein neuer Release entsteht automatisch, sobald ein Pull Request in `main` gemergt wird (GitHub Action `.github/workflows/release.yml`: Tests → Pakete bauen → Release). Die Version kommt aus `bridge/tpf3mp/__init__.py`; wird sie nicht erhöht, bekommt der Release eine Build-Nummer (`v0.3.0-build.7`). Von Hand: *Actions → Release → Run workflow*. Lokal bauen: `tools/build_release.sh`.

## Installation (auf **jedem** PC)

1. **Python 3.8 oder neuer** installieren (<https://www.python.org/downloads/> – beim Installieren „Add Python to PATH“ anhaken).
2. Die Mod (`lan_multiplayer_1-<version>.zip` entpacken bzw. den Ordner `mod/lan_multiplayer_1`) in den Mod-Ordner von Transport Fever 3 kopieren, z.B.
   `C:\Program Files (x86)\Steam\userdata\<DeineID>\3493540\local\mods\lan_multiplayer_1`
3. Im Spiel beim Starten/Laden eines Spielstands die Mod **„LAN Multiplayer“** aktivieren.
4. Windows-Firewall: Beim ersten Start der Bridge den Zugriff für **private Netzwerke** erlauben
   (TCP-Port 47800, UDP-Port 47801). Die Browser-Lobby (Port 47880) ist nur auf dem eigenen PC erreichbar.

**Reihenfolge:** egal. Mod und Bridge tauschen sich über kleine Dateien im Userdata-Ordner des Spiels aus. Welche Ordner das Spiel dafür zulässt, verrät die Scripting-Referenz nicht: In 0.5.5 lehnte `app.saveUserdata` den Ordner `…\local\lanmp` ab („The directory you trying to access is not available or invalid“), obwohl er existierte. Seit 0.5.6 probiert die Mod der Reihe nach `…\local\lanmp`, den mitgelieferten Ordner `…\local\mods\lan_multiplayer_1\lanmp` und `…\local\mod_presets` (dort mit `lanmp_` vor jedem Dateinamen) und bleibt beim ersten, der klappt. Welcher das ist, zeigt die Tafel „LAN Multiplayer“ als „Austauschordner“. Die Bridge schaut in alle drei und folgt der Mod. Dort schreibt die Mod eine Datei `probe` mit dem Ordnerpfad und den Namen der vorhandenen Spielstände; daran erkennt die Bridge das Dateiformat und den Spielstand-Ordner. Klappt keiner, versucht die Mod es alle 3 Sekunden erneut.

Bei mehreren Steam-Konten nimmt sie das Konto, in dem die Mod unter `mods\lan_multiplayer_1` liegt.

**Findet sie den Ordner nicht**, gibt es drei Wege (der erste reicht):

1. **`LAN-MP Einstellungen.txt`** neben den Startdateien mit dem Editor öffnen und den Ordner eintragen – so, wie er im Explorer oben in der Adresszeile steht, ohne Anführungszeichen:
   ```
   userdata = C:\Program Files (x86)\Steam\userdata\<DeineID>\3493540\local
   ```
   Gemeint ist der Ordner `local`, in dem auch `mods` liegt (wer `…\local\mods` einträgt, wird verstanden). Ein Eintrag dort hat immer Vorrang vor der Suche. In derselben Datei lassen sich auch `spielstaende`, `name` und (beim Beitreten) `host` festlegen. Achtung: Beim Ersetzen des Ordners durch eine neue Version die Datei vorher sichern.
2. Die Bridge fragt im Konsolenfenster nach (Nummer wählen oder Ordner einfügen) und trägt die Antwort selbst in `LAN-MP Einstellungen.txt` ein.
3. Auf der Kommandozeile:
   ```bash
   python -m tpf3mp host --name Anna --userdata "C:\Program Files (x86)\Steam\userdata\<DeineID>\3493540\local"
   ```

Den Ordner zeigt auch die Tafel „LAN Multiplayer“ im Spiel an.

`--save-dir` braucht man nur, falls der Spielstand-Ordner nicht automatisch gefunden wird.

## Allein prüfen, ob alles läuft

Dafür braucht es keinen Mitspieler: Spiel mit Mod laden, `LAN-MP Gastgeber.bat` starten, dann:

1. **Spielleiste im Spiel:** nach wenigen Sekunden „LAN-MP: Lobby“ (vor *Spiel starten*) bzw. „LAN-MP: 1 Spieler“ (danach). Andere Anzeigen:
   - „kein Austauschordner beschreibbar“: das Spiel hat keinen der drei Ordner angenommen. Die Tafel nennt unter „Schreiben dort“ die Fehlermeldung je Ordner – bitte die Zeile `[LAN-MP] Kann in keinen Austauschordner schreiben …` aus dem Spiel-Log melden.
   - „Bridge nicht verbunden“: die Mod kann schreiben, aber keine Bridge antwortet.
   - „keine Daten vom Game-Script“: das Game-Script der Mod läuft nicht. Steht im Spiel-Log eine Zeile mit `[LAN-MP]`?
2. **Lobby im Browser:** in der Zeile des Gastgebers steht **„Mod ✔ 0.5.33“**, sobald sich die Mod im Spiel gemeldet hat. „Mod fehlt“ heißt: Die Bridge läuft, aber vom Spiel kommt nichts. Wichtig: „im Spiel“ allein sagt das nicht, das zeigt die Lobby für den Gastgeber immer.
3. **Konsolenfenster der Bridge:** `Mod von <Name> verbunden (Mod 0.5.33) – Spiel und Bridge sprechen miteinander`. Haben Mod und Bridge verschiedene Versionen, folgt eine Warnung.
4. **Austauschordner** (siehe Tafel, z.B. `…\local\mod_presets`): dort liegen `probe.lua`, `status.lua` und kurzlebige `in_…`/`out_…`-Dateien (in `mod_presets` jeweils mit `lanmp_` davor). Die Bridge meldet im Konsolenfenster „Die Mod schreibt in …“, wenn sie dorthin wechselt.
5. **Spiel-Log** (dasselbe Protokoll wie bei Fehlermeldungen): `[LAN-MP] Mod 0.5.33 geladen …` und `[LAN-MP] Sitzung aktiv als p1 (host)`.

Was sich allein **nicht** prüfen lässt: das Übertragen von Bauten an andere PCs, den Karten-Abgleich und den Determinismus-Test. Dafür braucht es mindestens einen Mitspieler.

## Spielen

**Gastgeber (PC 1):**

1. Transport Fever 3 starten, Karte laden oder neues Spiel beginnen (Mod „LAN Multiplayer“ aktiviert).
2. `LAN-MP Gastgeber.bat` starten (oder `./lanmp.sh host --name Anna`). Die **Lobby** öffnet sich im Browser.

**Mitspieler (PC 2, 3 …):**

1. Transport Fever 3 starten, irgendeinen Spielstand mit aktivierter Mod laden (die Mod läuft nur in einem Spiel, nicht im Hauptmenü).
2. `LAN-MP Beitreten.bat` starten (oder `./lanmp.sh join --name Ben`). In der Lobby erscheinen die Spiele im LAN → **Beitreten**. (Wird nichts gefunden: IP des Gastgebers eintippen.)

**In der Lobby:** Der Gastgeber gibt dem gemeinsamen Unternehmen einen Namen; jeder wählt seine Farbe (für die Markierung auf der Karte), klickt **Bereit** und chattet. Der Gastgeber sieht, wer bereit ist, und klickt **Spiel starten** (auch im Spielfenster „LAN Multiplayer“ möglich).

**Danach läuft es automatisch:**

1. Das Spiel des Gastgebers pausiert und wird mit `app.saveGame` als **`lanmp_sync`** gespeichert.
2. Die Bridge überträgt den Spielstand an alle Mitspieler (Fortschrittsbalken in der Lobby).
3. Die Mod der Mitspieler lädt **`lanmp_sync`** mit `app.loadGame`. Klappt das nicht, steht in der Tafel die Aufforderung, ihn von Hand zu laden.
4. Sobald alle drin sind, läuft das Spiel weiter – ab jetzt im Lockstep.

Wer später dazukommt, durchläuft dieselben Schritte (Drop-in); alle anderen pausieren währenddessen kurz.

Im Spiel steht unten in der **Spielleiste** der Kurzstatus („LAN-MP: 2 Spieler“). Ein Klick darauf klappt die Tafel **„LAN Multiplayer“** auf (ein zweiter Klick klappt sie zu), mit Unternehmen, Kasse und Fahrzeugzahl, Mitspielern (Status, Werkzeug), Takt und Tempo, Prüfsummen-Status, Chat, *Hinspringen*, *Folgen*, *Bereit*, *Spiel starten*, *Karte neu abgleichen*, *Determinismus-Test* (nur Gastgeber) und *Diagnose*.

**Tempo/Pause:** Jeder stellt im Spiel wie gewohnt Pause oder 1×/2×/4× ein – der Wunsch geht an den Gastgeber und gilt für alle. Hängt ein Rechner hinterher, wartet das Spiel auf ihn („Gastgeber wartet auf …“).

**Desync:** Weicht eine Welt ab, zeigt die Tafel „Prüfsumme: Abweichung erkannt“; passiert das zweimal hintereinander, wird der Mitspieler automatisch neu synchronisiert (Karte kommt neu). *Karte neu abgleichen* löst das jederzeit von Hand aus.

**Gelände:** Seit 0.5.18 versucht die Mod, Geländeformung direkt zu übertragen: Laut Referenz nimmt `makeWorldBuildProposalCmd` auch einen vollständigen `api.type.Proposal`, dessen `terrain.baseHeightMod` (ein `GridVec2f`) genau die Höhenänderung des Werkzeugs enthält. Die Mod liest dieses Raster beim Formenden und baut es beim Mitspieler als Vorschlag nach. Offen ist, ob sich das Raster beschreiben lässt: `GridVec2f` hat laut Referenz nur `new` und `at`. Die Mod prüft das beim ersten Mal und schreibt das Ergebnis in die Diagnose (`terrainWritable`). Klappt es nicht, kommt Gelände wie bisher mit der Karte:
- Formt der **Gastgeber** Gelände, verteilt die Mod 10 s nach dem letzten Pinselstrich automatisch seine Karte an alle (mehrere Striche werden gebündelt).
- Formt ein **Mitspieler** Gelände, holt er sich danach die Karte des Gastgebers neu, und seine Änderung wird zurückgesetzt.
- **Bodentexturen malen** und mit dem Pinsel gesetzte Bäume/Asset-Gruppen: Dafür nennt die Referenz weder einen Befehl noch ein Feld im Bauvorschlag (`Proposal.Terrain` hat nur `baseHeightMod`). Das kommt nur mit dem nächsten Karten-Abgleich an.
- Gelände, das beim Bauen entsteht (Dämme, Einschnitte unter Gleisen und Straßen, Fläche unter Bahnhöfen), ist kein Problem: Es entsteht beim Mitspieler durch denselben Bau von selbst.

**Welt-Abgleich (Einwohner, Städte, Fracht):** Transport Fever hat keinen Mehrspielermodus; jeder PC simuliert Einwohner, Stadtwachstum, Industrie und Fracht selbst. Weil beide dieselben Bauten und Fahrzeuge zur selben Spielzeit haben, laufen sie ähnlich – exakt gleich ist aber nicht garantiert. Deshalb verteilt der Gastgeber regelmäßig seine Karte (`--world-sync 30` = alle 30 Minuten, Standard; `--world-sync 0` = aus). Das kostet jedes Mal eine kurze Pause, während der Mitspieler die Karte lädt.

### Determinismus-Test (experimentell)

OpenTTD und Age of Empires übertragen nur die Befehle der Spieler – jeder PC rechnet die ganze Welt selbst und kommt bitgenau zum selben Ergebnis. Das geht nur, wenn die Simulation **deterministisch** ist. Ob TF3 das ist, sagt die Referenz nicht. Der Test findet es heraus:

1. Gastgeber klickt in der Tafel „LAN Multiplayer“ (oder in der Browser-Lobby) auf **Determinismus-Test** – mindestens ein Mitspieler muss im Spiel sein.
2. Die Karte wird wie beim Abgleich verteilt; der Spielstand trägt den Test-Auftrag, deshalb hält jedes Spiel nach dem Laden sofort an. Dann lädt **auch der Gastgeber** genau diesen Spielstand – alle starten aus derselben Datei.
3. Alle PCs messen den Startzustand, rechnen mit dem Debug-Befehl `api.cmd.debug.makeGamePerformSimulationStepsCmd` 10, dann 100, dann 1000 Simulationsschritte und messen nach jeder Runde: Spielzeit, Kasse, Position jedes Fahrzeugs (auf 1 cm), Einwohner (Ziel, Zufriedenheit), Stadtgebäude (Stufe), Industrien (Stufe, Fortschritt, Lager).
4. Der Gastgeber vergleicht und zeigt das Ergebnis bei allen an (Tafel, Lobby, Konsole):
   - **BESTANDEN** – alles gleich: ein echter Lockstep ist vermutlich machbar (dann könnte z.B. jeder Gelände formen, ohne Karten-Abgleich).
   - **NICHT gleich** – nennt, was ab welcher Runde abweicht: mit dieser Spielversion ist kein exakter Lockstep möglich.
   - **Debug-Befehl hat nicht gerechnet / abgebrochen** – der Befehl ist im normalen Spiel nicht nutzbar.
5. Danach geht das Spiel normal weiter; waren die Welten verschieden, wird die Karte automatisch neu verteilt.

Der Test dauert je nach Kartengröße ein paar Minuten (zweimal Laden). Man kann ihn jederzeit in einer normalen Sitzung machen und mehrmals wiederholen.

### Gleichtakt (Standard seit 0.5.14, wie OpenTTD)

Seit 0.5.14 läuft der Lockstep standardmäßig im **Gleichtakt**. Ziel: Beide Spiele laufen genau gleich und **so flüssig wie im Einzelspiel**. Was der andere baut, erscheint mit etwas Verzögerung, dafür bei allen im **selben Simulationsschritt**.

**Einschalten:** wie bisher das Häkchen **„Lockstep (wie OpenTTD)“** in der Browser-Lobby des Gastgebers, `lockstep = ja` in `LAN-MP Einstellungen.txt` oder `--lockstep`. Darunter wählt man die Art: **„Gleichtakt (flüssig)“** (Standard) oder **„Runden (alt)“**, den Modus von 0.5.9 bis 0.5.13. Die Art steht auch als `takt = gleich | runden` in den Einstellungen (`--takt` auf der Kommandozeile).

**So läuft er:**

1. **Gemeinsamer Start** wie beim Schritt-Lockstep: Alle laden dieselbe Karte, auch der Gastgeber.
2. **Die Spiele laufen frei** im gewählten Tempo, also ohne Debug-Befehl und ohne stehendes Spiel. Jede Mod meldet 10-mal pro Sekunde ihre Spielzeit. Der Gastgeber vergibt jedem eine **Grenze** (Spielzeit): So weit darf das Spiel laufen. Kurz davor hält es an (Tempo 0) und läuft weiter, sobald wieder Luft ist. Normalerweise liegt die Grenze rund 2 Sekunden voraus, dann merkt man davon nichts.
3. **Wer baut, ist vorn:** Sobald ein Spieler etwas tut (Werkzeug, Bauvorschlag, Fenster), meldet seine Mod „baut gerade“. Alle anderen bleiben dann ein Stück Spielzeit hinter ihm (bei 1x 0,6 s). Beim Bauen schickt die Mod sofort Zeitpunkt und Bereich, und bei den anderen wird der Bereich als **Bauverbotszone markiert**. Die Aktion trägt ihren exakten Spielzeitpunkt aus dem Spiel (`timeBuilt` bei Bauwerken, `purchaseTime` bei Fahrzeugen).
4. **Ausführen im selben Schritt:** Bei den anderen führt der **Simulationsteil** der Mod (Game-Script `update`, läuft in jedem Simulationsschritt) die Aktion genau dann aus, wenn ihre Spielzeit erreicht ist. Laut Referenz wirken Befehle dort sofort, also im selben Schritt wie beim Bauenden.
5. **Exakte Prüfung** alle 15 s Spielzeit (bei 0, 15, 30 … s) im Simulationsteil, mit denselben Messwerten wie im Schritt-Lockstep. Die Kasse gleicht der Gastgeber an. Weicht etwas zweimal ab, laden alle die Karte neu.

**Tempo und Pause:** Die Tempo-Tasten des Spiels gehen hier wieder (als Wunsch an den Gastgeber, der dann für alle gilt), ebenso die LAN-MP-Knöpfe.

**Grenzen (ehrlich):**

- **Wechselt der Bauende,** muss der bisherige kurz warten, bis der neue vorn ist (in der Testwelt 2–3 s). Das passiert nur, wenn ein anderer zu bauen anfängt.
- **Bauen zwei gleichzeitig,** kann nur einer exakt sein. Die Aktionen des anderen kommen bei ihm zu spät an. Die Mod meldet das („kam … zu spät an“), die Prüfungen dazwischen zählen nicht, und die nächste Prüfung zeigt, ob das Spiel tatsächlich abweicht. Wenn ja, laden alle die Karte neu.
- Kauft man ein Fahrzeug **ohne vorher etwas anzuklicken** (gibt es im Spiel kaum), gilt dasselbe.
- **Notbetrieb:** Meldet sich der Simulationsteil nicht (3 s Spielzeit nach Beginn), führt die GUI-Seite die Aktionen selbst aus, so gut sie kann (nicht ganz im selben Schritt). Die Tafel und das Protokoll zeigen „NOTBETRIEB“.
- Offen ist, ob das Spiel die Zeitpunkte in Millisekunden angibt (sonst nimmt die Mod die aktuelle Spielzeit und meldet es einmal), ob `update` wirklich jeden Schritt läuft (die Mod misst das und warnt), und ob Bauverbotszonen außerhalb von Missionen wirken.

**Absturz in 0.5.14 (behoben in 0.5.15):** Eine Sekunde nach „Gleichtakt beginnt“ stürzte das Spiel auf beiden PCs ab. Dafür gab es drei Gründe:

- Die GUI-Seite hatte sich den Lesezugriff auf den Zustand des Game-Scripts (`stateRO`) aus dem ersten Bild gemerkt und im Gleichtakt später benutzt. Das Spiel gibt ihn aber nur für den laufenden Aufruf. Seit 0.5.15 liest die Mod ihn nur noch innerhalb von `guiUpdate`/`guiHandleEvent`.
- Die Simulation hat mehrere Lua-Zustände (im Spiel-Log „Sim Pool 1“ bis „Sim Pool 10“), und `update`/`handleEvent` laufen mal im einen, mal im anderen. Der Simulationsteil hält seit 0.5.15 nichts mehr in Lua-Variablen. Warteschlange, Messwerte und Zuordnungen stehen im Zustand des Skripts.
- `rawget`/`rawset` gibt es in den Lua-Zuständen des Spiels nicht. Die Gleichlauf-Hilfen (Zufall, Reihenfolge) brachen deshalb seit 0.5.10 im Spiel mit „attempt to call global 'rawget'“ ab und waren nie aktiv. Seit 0.5.15 kommen sie ohne aus.

**Anzeige:** Die Lobby zeigt „Gleichtakt läuft · Tempo · Spielzeit jedes PCs · baut: …“. Im Konsolenfenster des Gastgebers steht alle 2 s die Spielzeit und Grenze jedes PCs, wer gerade baut und auf wen gewartet wird. Dazu schickt jede Mod eine Zeile (Spielzeit, Grenze, WARTET (Grund), Simulationsteil bereit, Aktionen offen/ausgeführt/zu spät).

### Schritt-Lockstep („Runden (alt)“, 0.5.9 bis 0.5.13)

Der Determinismus-Test hat im Spiel bestanden: Aus demselben Spielstand rechnen alle PCs mit derselben Anzahl Simulationsschritte exakt dasselbe (1110 Schritte, alle Messwerte gleich). Darauf baut dieser Modus. Er nutzt nur die offizielle API, kein Reverse Engineering.

**Einschalten:** in der Browser-Lobby des Gastgebers das Häkchen **„Schritt-Lockstep“** setzen (geht vor dem Start und mitten im Spiel). Alternativ `lockstep = ja` in `LAN-MP Einstellungen.txt` oder `python -m tpf3mp host --lockstep`.

**So läuft er:**

1. **Gemeinsamer Start:** Alle Mitspieler laden die Karte des Gastgebers, und **auch der Gastgeber** lädt genau diesen Spielstand. So starten alle aus derselben Datei, nicht aus dem Zustand im Speicher des Gastgebers. Seit 0.5.9 lädt der Gastgeber gleichzeitig mit den Mitspielern, sobald die Datei geschrieben ist. Vorher kam er erst danach dran, und die Ladezeiten addierten sich. Das gilt für jeden Abgleich: beim Start, beim Beitreten, nach einem Desync und nach Geländeformung. Den regelmäßigen Welt-Abgleich (alle 30 min) gibt es im Schritt-Lockstep seit 0.5.9 nicht mehr, denn die exakten Prüfungen finden jede Abweichung. **Ein Abgleich dauert so lange, wie der langsamste PC zum Laden braucht** (plus Übertragung). Er ist deshalb nur für diese Fälle gedacht, nicht als Normalfall.
2. **Das Spiel steht still (Tempo 0).** Der Gastgeber gibt etwa 5-mal pro Sekunde eine Runde vor: „rechne k Simulationsschritte“. Jeder PC rechnet sie mit dem Befehl `api.cmd.debug.makeGamePerformSimulationStepsCmd` und meldet sich zurück. Die nächste Runde gibt es erst, wenn alle die letzte gerechnet haben. Wie viel Spielzeit ein Schritt ist, misst die Bridge selbst und rechnet daraus k für das gewählte Tempo.
3. **Aktionen gelten an Rundengrenzen:** Baut jemand, meldet seine Mod das sofort („Halt“), und der Gastgeber vergibt keine neue Runde, bis die Aktion bei ihm ist. Alle anderen wenden sie dann an derselben Rundengrenze an, an der sie beim Bauenden passiert ist.
4. **Exakte Prüfung:** Alle 25 Runden (etwa alle 5 s) messen alle PCs direkt nach den Schritten Spielzeit, Fahrzeugpositionen, Einwohner, Stadtgebäude und Industrien, dazu Infrastruktur und Fuhrpark. Der Gastgeber vergleicht exakt. Die Messung ist ohne Entity-IDs, weil nachgebaute Straßen und Fahrzeuge auf den anderen PCs andere IDs bekommen. Weicht etwas zweimal hintereinander ab, laden alle die Karte neu. Eine abweichende **Kasse** allein löst keinen Abgleich aus (Baukosten können beim Nachbauen leicht anders ausfallen); sie steht als Hinweis in der Lobby.

**Tempo und Pause** gelten für alle und gehen über die Knöpfe **Pause / 1x / 2x / 4x** in der Browser-Lobby (jeder Spieler) oder in der Tafel „LAN Multiplayer“. Die Tempo-Tasten des Spiels selbst werden ebenfalls als Wunsch weitergegeben, das Spiel hält aber sofort wieder an. Läuft dabei doch ein Stück Spielzeit außerhalb der Runden, meldet die Mod das, und die nächste Prüfung zeigt, ob das Spiel abweicht. Besser also die LAN-MP-Knöpfe nehmen. Die Pause-Taste des Spiels wirkt im Schritt-Lockstep nicht, weil das Spiel ohnehin auf Tempo 0 steht.

**Anzeige:** Die Lobby zeigt Runde, Schritte je Runde, gemessene Schrittlänge, auf wen gewartet wird, wie viele exakte Prüfungen gleich waren und wie viele Aktionen verspätet ankamen. Die Spielleiste zeigt „LAN-MP: 2 Spieler · Runde 1234“.

**Grenzen (ehrlich):**

- **Eine Aktion kann eine Runde zu spät ankommen.** Die Mod kann einen Bau im Spiel nicht aufhalten; er passiert beim Bauenden sofort. Fällt er genau in die Zeit, in der die nächste Runde schon unterwegs ist, wenden die anderen ihn eine Runde später an. Der Gastgeber zählt das, schreibt es ins Protokoll („Aktion von … kam 1 Runde zu spät“) und lässt die Prüfungen dazwischen aus. Bei Straßen und Gleisen ist ein Schritt Unterschied vermutlich folgenlos. Bei Linienzuweisungen fährt das Fahrzeug dann einen Schritt früher los, das erkennt die Prüfung, und alle laden die Karte neu.
- **Nachgebaute Aktionen sind nicht bitgleich:** Der Bauende baut über das Werkzeug des Spiels, die anderen über einen nachgebauten Bauvorschlag. Ob die Simulation danach exakt gleich weiterläuft, zeigt die Prüfung; wenn nicht, gibt es einen Abgleich.
- **Bewegung ist stufiger** als im normalen Takt, weil das Spiel zwischen den Runden steht. Wie flüssig es im echten Spiel aussieht, ist offen.
- Der Determinismus-Test ist im Schritt-Lockstep abgeschaltet, er läuft dort ohnehin laufend.
- **Mehrere Aktionen an derselben Rundengrenze** wendet jeder PC in der Reihenfolge des Gastgebers an. Beim Bauenden selbst ist seine Aktion aber schon vorher passiert (siehe oben). Bei zwei Bauten verschiedener Spieler im selben Augenblick kann die Reihenfolge deshalb je PC verschieden sein. Das lässt sich aus Lua nicht verhindern; die Prüfung erkennt es.

Ausschalten (Häkchen weg) lässt die Spiele wieder selbst laufen (normaler Takt über die Spielzeit).

**Gleichlauf-Hilfen (seit 0.5.10):**

- **Kasse:** Der Gastgeber gibt sie vor. Weicht sie bei einer Prüfung ab, bucht die Mod des Mitspielers den Unterschied als „Sonstiges“ (`api.cmd.makeJournalBookAssetCmd`). Das Protokoll zeigt „Kasse an den Gastgeber angeglichen“.
- **Zufall:** Die Skripte des Spiels (Städte, Industrien, Kredite …) ziehen Zufallszahlen mit `math.random`, und jeder PC zieht andere. Im Schritt-Lockstep hängt eine Zufallszahl nur noch von Spielzeit, Stelle im Code und Anzahl der Züge dort ab. Sie ist damit auf allen PCs gleich. Abschalten: `zufall = aus` in `LAN-MP Einstellungen.txt`.
- **Reihenfolge:** Lua durchläuft Tabellen mit Text-Schlüsseln auf jedem PC in anderer Reihenfolge, weil Texte mit einem Zufallswert je Programmstart gemischt werden. Laut MPFever ist das **die Hauptursache** dafür, dass Städte auseinanderlaufen. Seit 0.5.27 werden solche Tabellen in der Simulation standardmäßig sortiert durchlaufen. Wird die Simulation dadurch spürbar langsamer, schaltet `reihenfolge = aus` es ab. OFFEN: ob die Skripte des Spiels `pairs` zur Laufzeit holen (dann wirkt es).
- **Stadtbewertung:** Verschmutzung, Lärm und Verkehr einer Stadt rechnet das Spiel auf mehreren Threads. PCs mit anderer Kernzahl bekommen andere letzte Stellen; das Stadt-Skript merkt sich den Wert und lässt danach anders wachsen (Befund von MPFever). Seit 0.5.27 werden die drei Werte auf 1/64 gerundet. Abschalten: `stadtbewertung = aus`.
- **Eingebauter Zufall je Schritt:** Skripte, die sich `math.random` vor dem Einsetzen gemerkt haben, ziehen aus dem eingebauten Generator. Er wird seit 0.5.27 in jedem Simulationsschritt aus der Spielzeit neu gestartet.
- **Nachgebaute Bauten** gelten als „vom Spieler gebaut“ (wie beim Bauenden). Das Stadt-Skript wertet nur solche Bauten aus. Vorher rechneten die Städte beim Mitspieler anders.

Die Hilfen stehen im Spielstand und gelten ab dem Laden auf allen PCs gleichzeitig. Ein Umschalten wirkt deshalb erst beim nächsten Abgleich.

**Seit 0.5.11:**

- **Bauen während eines Abgleichs:** Zwischen „Karten-Abgleich“ und dem Beginn der Runden lädt jeder gleich die Karte des Gastgebers. Wer in dieser Zeit baut, verliert das beim Laden (der Gastgeber nimmt im Abgleich keine Aktionen an). Die Mod sagt das jetzt einmal deutlich: „Während des Karten-Abgleichs gebaut – das geht beim Laden verloren“. Beim Gastgeber gilt das erst, sobald sein Spielstand geschrieben ist.
- **Hängende Runde (seit 0.5.13):** Im Spiel blieben die Runden einmal bei 19 stehen („wartet auf drago“), für immer. Jetzt gilt: Meldet ein Rechner seine Runde 5 s lang nicht, schickt der Gastgeber ihm die offenen Runden noch einmal. Umgekehrt wiederholt eine Mod, die 2 s lang keine neue Runde bekommt, ihre Meldung „Runde fertig“ (falls die verloren ging; das Konsolenfenster meldet dann „kam erst beim zweiten Mal an“). Nach 30 s laden alle die Karte neu, statt ewig zu warten. Die Mod meldet nach 5 s ohne Fortschritt selbst, worauf sie wartet (Runde nicht angekommen, Befehl „Simulationsschritte“ ohne Rückmeldung, Aktion wird angewendet …); das steht im Konsolenfenster des Gastgebers. Bekommt eine Mod Runden, kennt die laufende Epoche aber nicht, meldet sie das, und es gibt sofort einen Abgleich. Eine Pause zählt nicht als Hängen.
- **Flüssiger (seit 0.5.13):** Der Gastgeber darf bis zu 2 Runden voraus sein (`vorlauf =` in `LAN-MP Einstellungen.txt`, 1 bis 5). Bis 0.5.12 wartete jede Runde auf alle Bestätigungen, so dass jede Runde einen ganzen Hin- und Rückweg über Dateien und Netz kostete und das Spiel zäh lief. Mod und Bridge fragen außerdem öfter nach (alle 0,02 s statt 0,05 s). Preis: Eine Bauaktion kommt bei den anderen öfter eine Runde später an; die Prüfungen erkennen, wenn das einen Unterschied macht. `vorlauf = 1` ist das alte Verhalten.
- **Protokoll (seit 0.5.13):** Alles steht in `LAN-MP Protokoll.txt` neben den Startdateien, auch jede einzelne Nachricht mit Uhrzeit auf die Millisekunde. Die Datei vom letzten Start bleibt als `LAN-MP Protokoll (vorher).txt`. Im Konsolenfenster des Gastgebers steht alle 2 s, in welcher Runde jeder PC ist und worauf gewartet wird. Dazu kommt von jeder Mod eine Zeile wie „Mod drago (2) (p2): fertig 40, erhalten bis 41 · RECHNET seit 3.2 s · …“. Das Spiel-Log enthält jede gerechnete Runde mit Dauer. Mit `ausfuehrlich = alles` erscheint jede Nachricht auch in der Konsole, mit `ausfuehrlich = nein` nur das Wichtigste. **Bei Problemen bitte `LAN-MP Protokoll.txt` von beiden PCs schicken.**
- **Gleicher Name:** Heißt ein Mitspieler genauso wie der Gastgeber (z.B. gleicher Windows-Benutzername), wird er als „Name (2)“ geführt.
- **Speichern wartet auf eine laufende Aktion:** Wendet die Mod gerade eine Aktion eines Mitspielers an, wartet das Speichern für den Abgleich deren Rückmeldung ab (höchstens 10 s). Sonst stünde sie nur halb im Spielstand.

Ohne Lobby (Beitritt jederzeit, Spiel läuft sofort): `python -m tpf3mp host --no-lobby`. Ohne Browser: `--no-browser` (Adresse steht im Konsolenfenster).

## Wie es funktioniert

```
 PC 1 (Gastgeber)                                   PC 2 (Mitspieler)
┌───────────────────────┐                         ┌───────────────────────┐
│ Transport Fever 3     │                         │ Transport Fever 3     │
│  └ Mod (Lua)          │                         │  └ Mod (Lua)          │
│   ▲ app.saveUserdata ▼│                         │   ▲ app.saveUserdata ▼│
│ LAN-Bridge (Python) ◄─┼──── TCP im LAN ────────►┼─ LAN-Bridge (Python) │
└───────────────────────┘                         └───────────────────────┘
```

- **Mod ↔ Bridge über Userdata-Dateien:** Die Lua-Umgebung des Spiels hat keine Sockets und keinen freien Dateizugriff. Die Referenz bietet aber `app.saveUserdata` / `app.loadUserdata` / `app.removeUserdata`, die Lua-Tabellen im Userdata-Ordner des Spiels ablegen. Darüber tauschen Mod und Bridge kleine Nachrichten-Dateien aus (`lanmp/out_…`, `lanmp/in_…`, `lanmp/status`). Das genaue Dateiformat lernt die Bridge aus der Datei `probe`, die die Mod selbst geschrieben hat.
- **Gastgeber ist die Autorität:** Er bringt alle Änderungen in eine feste Reihenfolge, gibt Spielzeit und Geschwindigkeit vor und seine Karte ist die Vorlage für jeden Abgleich.
- **Änderungen statt Positionen:** Übertragen werden Aktionen (Gleis gebaut, Bahnhof ausgebaut, Fahrzeug gekauft, Linie geändert …). Beide Spiele simulieren dieselbe Welt mit denselben Fahrzeugen auf denselben Linien zur selben Spielzeit – dadurch fahren die Züge auf beiden PCs gleich.
- **Bauen** wird am Ereignis `builder.proposalApply` der Bauwerkzeuge (`trackBuilder`, `streetBuilder`, `constructionBuilder`, `streetTerminalBuilder`, `bulldozer`) erkannt. Der betroffene Bereich wird mit `api.engine.util.octree.findEntitiesInCircle` neu eingelesen und mit dem letzten Stand verglichen. Angewendet wird beim Mitspieler über `api.cmd.makeWorldBuildProposalCmd` (Kanten, Knoten, Signale/Wegpunkte als Kantenobjekte, Konstruktionen).
- **Infrastruktur wird über die Position erkannt**, Fahrzeuge und Linien über eine Netzwerk-ID (z.B. `p2:v17` = 17. Fahrzeug, das an PC 2 gekauft wurde), weil die internen IDs auf beiden PCs verschieden sind. Das Präfix sorgt nur dafür, dass zwei PCs nie dieselbe ID vergeben – ändern darf jeder alles.
- **Lockstep:** Jede Aktion trägt die Spielzeit (`GAME_TIME`), zu der sie gemacht wurde; die anderen führen sie zur selben Spielzeit aus. Mitspieler melden ihre Spielzeit laufend zurück; liegt einer mehr als 1,5 s zurück, hält der Gastgeber an (`makeGameSetSpeedCmd`), bis er aufgeholt hat.
- **Desync-Prüfung:** Alle 20 Spielsekunden schickt jede Mod eine Prüfsumme (Kanten, Konstruktionen, Signale, Fahrzeuge, Linien, Stichprobe der Fahrzeugpositionen). Der Gastgeber vergleicht nur Stände, die nachweislich dieselben Befehle enthalten.
- **Gemeinsame Kasse:** Jeder PC führt dieselben Bauten und Käufe aus und bezahlt sie deshalb auch – die Kasse läuft auf allen PCs gleich. Kleine Unterschiede bei den Einnahmen (eigene Simulation) gleicht der Welt-Abgleich aus.
- **Welt-Abgleich:** Der Gastgeber pausiert, speichert `lanmp_sync`, die Bridge überträgt die Datei, die Mitspieler laden sie, danach geht es im Lockstep weiter. Das passiert beim Start, beim Beitreten, nach Geländeformung, regelmäßig und bei erkanntem Desync.
- **Mod-Zustand im Spielstand:** über das Game-Script-State-API (`state:set`, Ereignis `lanmpPersist`), damit nach dem Laden klar ist, welche Aktionen schon enthalten sind.

Details: [docs/ARCHITEKTUR.md](docs/ARCHITEKTUR.md).

## Von MPFever gelernt

[MPFever](https://github.com/dkdknight/MPFever) ist ein anderes, viel weiter entwickeltes Multiplayer-Projekt für Transport Fever 3: übers Internet, mit eigenem Launcher und dedizierten Servern. Seine Forschungsnotizen (`docs/RESEARCH.md` dort) beschreiben genau, warum Spiele auseinanderlaufen. Diese Mod übernimmt daraus **Erkenntnisse, keinen Code** (MPFever steht unter der GPL-3.0):

- Nachgebaute Bauten mit `playerInitiated = true` (Städte rechnen sonst anders), Kassen-Angleichung über eine Journal-Buchung, deterministischer Zufall und sortierte Reihenfolge in der Simulation (siehe oben), feste Reihenfolge der Signale beim Nachbauen.
- **Die wichtigste Grenze dieser Mod:** MPFever greift mit einem eigenen Windows-Modul direkt in das Spiel ein, also per Reverse Engineering. So behebt es Dinge, die aus Lua heraus nicht erreichbar sind:
  - den Zufallswert, mit dem Lua Texte mischt (die Hauptursache);
  - die Reihenfolge, in der freie Entity-IDs vergeben werden;
  - Tiere, die parallel auf mehreren Kernen bewegt werden;
  - Rechenfunktionen, die je nach Windows-Version minimal anders rechnen;
  - das Alter neuer Straßenstücke.

  Laut MPFever laufen zwei Spiele ohne diese Eingriffe nach etwa 1600 bis 1900 Schritten auseinander (bei 1x etwa 5 bis 6 Minuten Spielzeit), auch ohne dass jemand etwas tut. Diese Mod bleibt bei der offiziellen Schnittstelle. Im Schritt-Lockstep ist deshalb mit einem Abgleich alle paar Minuten zu rechnen, bis die Hilfen oben (vor allem „Reihenfolge“) zeigen, wie weit es auch ohne Eingriff geht.
- **Auf allen PCs gleich** müssen sein: die Spielversion (Build), die DLCs (die Zusatzpakete setzen eigene Tiere, Personen und Fahrzeuge in die Welt) und die Mods. Seit 0.5.11 prüft die Lobby Spielversion und DLCs selbst (siehe unten).

### Spielversion und DLCs (seit 0.5.11)

Jede Bridge sucht beim Start den Spielordner (Steam: `steamapps/libraryfolders.vdf`, alle Bibliotheken) und liest:

- die **Steam-Build-ID** aus `appmanifest_3493540.acf`,
- die **Kennung des Spielprogramms** (Link-Zeitstempel im Kopf von `TransportFever3.exe`; das klappt auch bei GOG/Epic),
- die **DLCs**: die Ordner unter `<Spielordner>\dlcs`, in denen eine `mod.json` liegt.

Das Konsolenfenster zeigt es unter „Spiel:“. Beim Beitreten vergleicht der Gastgeber. Weicht etwas ab, steht in der Lobby beim Spieler z.B. „⚠ andere DLCs (fehlt: …)“, und alle bekommen einen Hinweis. Spielen lässt es sich trotzdem, aber die Simulationen laufen dann auseinander. Findet die Bridge den Spielordner nicht (z.B. GOG/Epic), bitte in `LAN-MP Einstellungen.txt` bei `spielordner =` eintragen; ohne Angabe wird nicht verglichen. Bestätigt im Spiel (0.5.11, Steam): Spielordner, Steam-Build, Programmkennung und DLCs (z.B. `urbangames_preorder_pack`) werden gefunden.

### Vorbereitung für einen späteren Eingriff ins Spiel: `LAN-MP Spielpruefung.bat`

Die Hauptursache für auseinanderlaufende Städte (der Zufallswert, mit dem Lua Texte mischt) lässt sich nur im Spielprogramm selbst beheben. Bevor so ein Eingriff gebaut wird, muss klar sein, wo die betroffene Funktion in **deiner** Spielversion liegt. Dafür gibt es `LAN-MP Spielpruefung.bat` (bzw. `python tools/tf3_seedcheck.py "<Pfad>\TransportFever3.exe"`). Es **liest** die EXE nur, ändert nichts und schreibt `tf3_seedcheck_bericht.txt`:

- Kennung, Abschnitte und importierte DLLs der EXE (und ob sie mit SteamStub verpackt ist; dann ist der Code verschlüsselt und die Suche zwecklos),
- alle Funktionen, die die Uhrzeit (`_time64`) lesen, bewertet danach, wie sehr sie nach der Lua-Funktion `makeseed` aussehen,
- die Bytes an der Stelle, die MPFever für seine Spielversion nennt.

Den Bericht bitte an den Entwickler der Mod schicken. Ob es den Eingriff später gibt, ist offen: Er greift in das Spielprogramm ein (das kann gegen die Nutzungsbedingungen des Spiels verstoßen) und muss nach jedem Spiel-Update neu geprüft werden.

## Stand & Grenzen

| Bereich | Stand |
|---|---|
| LAN-Bridge (Verbindung, Suche, Lobby im Browser, Spielstand-Übertragung, Reihenfolge, Welt-Abgleich, Desync-Vergleich) | fertig, getestet |
| Mod-Logik (Bau-Abgleich inkl. Signale/Wegpunkte/Assets/Ausbau/Brücken/Tunnel, Fuhrpark/Linien des gemeinsamen Unternehmens, Gelände → Abgleich, Lockstep, Tempo, Prüfsummen, Anwesenheit) | fertig, mit simulierter Welt getestet |
| Spiel-Adapter `content/lanmp/game_api.lua` | nur dokumentierte Aufrufe; **im echten Spiel noch nicht erprobt**. Alles Spielspezifische steckt in dieser Datei. Der Knopf *Diagnose* zeigt, welche Aufrufe im Spiel fehlschlagen. |
| Geländeformung | direkt als `api.type.Proposal` mit `terrain.baseHeightMod` (seit 0.5.18, OFFEN: ob das Raster beschreibbar ist); sonst automatischer Karten-Abgleich |
| Einwohner, Städte, Industrie, Fracht | simuliert jeder PC selbst, werden nicht laufend verglichen → gleich nach jedem Welt-Abgleich (Standard alle 30 min), dazwischen kleine Abweichungen möglich |
| Fahrzeugpositionen | werden nicht direkt übertragen (die Referenz bietet kein „Fahrzeug versetzen“). Die Desync-Prüfung erkennt auseinanderlaufende Fahrzeuge und synchronisiert neu. |
| Gleichzeitiges Bauen am selben Fleck | kann kollidieren → Fehlermeldung bzw. Desync → automatischer Resync |
| Kasse | eine gemeinsame; Einnahmen können zwischen zwei Abgleichen leicht abweichen. Im Schritt-Lockstep gleicht der Gastgeber sie bei jeder Prüfung an (seit 0.5.10). |
| Mehr als 2 Spieler | vorgesehen (bis 8 Farben), getestet ist der Ablauf mit 2 |
| Determinismus-Test | fertig, mit simulierter Welt getestet (gleich und absichtlich ungleich); im echten Spiel bestanden (1110 Schritte) |
| Gleichtakt (Lockstep, Standard seit 0.5.14) | fertig, mit simulierter Welt in festen Schritten getestet (Bauen und Fahrzeuge im selben Schritt, alle Prüfungen gleich, absichtlich ungleich erkannt, Tempo-Taste). Im Spiel stürzte 0.5.14 beim Start ab (siehe oben), 0.5.15 ist **im echten Spiel noch nicht erprobt** |
| Schritt-Lockstep („Runden (alt)“) | fertig, mit simulierter Welt getestet (gleich, absichtlich ungleich, Bauen, Tempo); im Spiel zäh, umschaltbar |

**Was die Referenz offenlässt (im Spiel zu prüfen, im Code mit `OFFEN:` markiert):**

- Einheit von `GAME_TIME.gameTime` (angenommen: Millisekunden).
- Ob die Indizes der `old2new`-Zuordnung im Bau-Ergebnis bei 0 oder 1 beginnen (angenommen: 0).
- Neue Straßen und Gleise beim Mitspieler: Bis 0.5.6 brach `makeWorldBuildProposalCmd` mit „Unknown exception“ ab. Die Straße kam dann nur über den Karten-Abgleich an, und der dauert. Seit 0.5.7 bekommt jede neue Kante Fahrspuren, Straßentyp und Stil aus ihrer Straßenvorlage (`streetTemplateRep`) sowie den Kantentyp „normal“. Neue Knoten und Kanten werden je Liste ab −1 nummeriert, und lehnt das Spiel das ab, wird ein gemeinsamer Zähler versucht. Welche Nummerierung das Spiel verlangt, ist offen. Die Diagnose zeigt die angenommene Variante als `buildIdMode:…`. Scheitert der Bau weiterhin, nennt die Fehlermeldung, was im Vorschlag steckte.
- Bauwerke (Bahnhöfe, Depots, Assets) beim Mitspieler: In 0.5.8 scheiterte ein Bauwerk schon beim Erstellen des Baubefehls („Unknown exception“, 1 Bauwerk, keine Kanten). Seit 0.5.9 werden Zahlenschlüssel in den Bauwerk-Parametern (z.B. Modul-Slots), die über JSON als Text ankommen, wieder zu Zahlen, und der Befehl wird mit und ohne Kontext versucht (alle Beispiele des Spiels für Bauwerke übergeben keinen). Die Diagnose zeigt die angenommene Variante als `buildContext:…`. Scheitert es weiter, nennt die Meldung Datei und Parameter-Namen des Bauwerks.
- Fahrtrichtung von Signalen (nur über die Kantenrichtung abgeleitet).
- Ob vom Spieler gesetzte Assets einen Besitzer tragen. Seit 0.5.18 zählen Bauwerke mit einer Datei unter `asset/` auch ohne Besitzer. Mit dem Asset-Pinsel gesetzte Gruppen (`ASSET_GROUP`) sind womöglich keine Bauwerke; dafür gibt es keinen dokumentierten Befehl.
- Ob `app` (Speichern/Laden, Userdata) im GUI-Teil des Game-Scripts verfügbar ist, und das genaue Dateiformat von `app.saveUserdata` (die Bridge liest es aus `probe`, statt es anzunehmen).
- Welche Ordner `app.saveUserdata` annimmt. Bestätigt (0.5.5): nicht `lanmp`, auch wenn er existiert. Die Mod probiert seit 0.5.6 zusätzlich `mods/lan_multiplayer_1/lanmp` und `mod_presets`; welcher klappt, steht in der Tafel und im Spiel-Log.
- Ob `api.gui.fireGuiScriptEvent` Tabellen als Rückgabewert durchreicht. Im Spiel (0.5.4) kam so nichts an („LAN-MP: lädt“). Seit 0.5.5 schickt das Game-Script die Daten zusätzlich alle 0,5 s mit `api.gui.fireReactEvent` an die Spielleiste. Die Tafel zeigt, wie viele Ereignisse der Leiste beim Game-Script ankommen. Bleibt die Zahl bei 0, erreichen auch die Knöpfe das Game-Script nicht.
- Eigene Fenster: Ein Plugin am `::ModEntryPointExtension` muss ein Layout liefern („Recipe child must be a layout“, v0.5.1), und ein leeres `FloatingLayout` dort ließ das Spiel abstürzen (v0.5.2). Die Tafel „LAN Multiplayer“ klappt deshalb direkt in der Spielleiste auf; offen ist, wie viel Platz die Spielleiste ihr lässt.
- `mod.json`: Das Spiel-Log meldet beim Durchsuchen der Mods „Failed to parse mod.json (mod will be skipped) … Value is not an object“, lädt die Mod danach aber trotzdem („Active mods: lan_multiplayer_1 (rev. 5)“). Die Meldung kam bisher mit drei Varianten der Datei: mit `""` in den Skript-Feldern (bis 0.5.0), ganz ohne diese Felder (0.5.1/0.5.2) und im Aufbau der mitgelieferten `urbangames_no_costs`-Mod (seit 0.5.3). Ihre Ursache ist offen. Möglich ist eine zweite, veraltete Kopie der Mod.
- Ob `guiHandleEvent` die `builder.proposalApply`-Ereignisse bekommt (die Missions-Beispiele sprechen dafür).
- Wo genau das Spiel Spielstände ablegt (die Bridge sucht sie über die Namen aus `probe`).
- Ob Debug-Befehle (`api.cmd.debug.*`) im normalen Spiel ausgeführt werden und bei Pause rechnen, und ob ein geladener Spielstand pausiert startet (der Determinismus-Test prüft die Spielzeit und meldet, wenn der Startzustand schon verschieden ist). Bestätigt (0.5.6): Der Befehl rechnet im Spiel bei Pause, 1110 Schritte gaben auf zwei PCs dasselbe Ergebnis.
- Schritt-Lockstep: wie lang ein Simulationsschritt in Spielzeit ist (die Bridge misst es; die simulierte Welt nimmt 200 ms an), wie schnell der Befehl im Spiel kleine Schrittzahlen 5-mal pro Sekunde rechnet, ob eine Tempo-Taste des Spiels vor dem Zurücksetzen schon einen Schritt rechnet, und ob Bauvorschläge bei Tempo 0 sofort ausgeführt werden. Die Tafel und die Lobby zeigen die Messwerte; bitte das Protokoll schicken.
- Gleichlauf-Hilfen (0.5.10): ob die Skripte des Spiels das ersetzte `math.random` bzw. `pairs` benutzen (oder sich vorher eine eigene Kopie gemerkt haben), ob `debug.getinfo` in der Simulation verfügbar ist (sonst zählen alle Stellen gemeinsam), und wie viel Rechenzeit das Sortieren kostet (gemessen mit Lua 5.2: eine Tabelle mit 200 Text-Schlüsseln braucht sortiert etwa 10-mal so lange). Lua vergleicht Texte über die Spracheinstellung des Systems (`strcoll`); stellt das Spiel sie je nach Windows-Sprache um, könnten PCs mit verschiedener Sprache dennoch verschieden sortieren. Ob die Buchung zum Angleichen der Kasse im Finanzfenster als „Sonstiges“ erscheint.
- Spielversion/DLCs (0.5.11): bestätigt mit Steam (Spielordner, Build, DLC-Ordner unter `dlcs`); offen für GOG/Epic. Die Prüfung der EXE (`tf3_seedcheck.py`) ist nur an einer selbst gebauten Test-EXE erprobt, nicht am echten Spiel.
- Ob ein Spielstand, der gespeichert und wieder geladen wird, exakt dem Zustand im Speicher entspricht. Der Schritt-Lockstep verlässt sich nicht darauf: Bei jedem Abgleich lädt auch der Gastgeber.

## Fehlerbehebung

- **„Der Anschluss 47800 ist auf diesem PC schon belegt“** (bis 0.5.11: Absturz mit `WinError 10048`) → Auf diesem PC läuft die Bridge schon, meist in einem zweiten Fenster „TPF3 LAN-Multiplayer“. Das alte Fenster schließen bzw. mit Strg+C beenden und neu starten. Pro PC immer nur eine Bridge (Gastgeber **oder** Beitreten).
- **„LAN-MP: kein Austauschordner beschreibbar“** → Das Spiel nimmt keinen der drei Austauschordner an (`lanmp`, `mods\lan_multiplayer_1\lanmp`, `mod_presets`). Prüfen, ob der Mod-Ordner den Unterordner `lanmp` enthält (er gehört zur Mod), und die Zeile `[LAN-MP] Kann in keinen Austauschordner schreiben …` aus dem Spiel-Log melden.
- **Einträge `lanmp_…` bei den Mod-Voreinstellungen** → Schreibt die Mod in `mod_presets`, können ihre Dateien (`lanmp_probe`, `lanmp_status`) in der Liste der Mod-Voreinstellungen auftauchen. Nicht laden; sie lassen sich bei geschlossenem Spiel gefahrlos löschen.
- **„LAN-MP: lädt …“ bzw. „keine Daten vom Game-Script“** → Das Game-Script der Mod antwortet nicht. Das Spiel-Log auf Zeilen mit `[LAN-MP]` durchsehen.
- **„LAN-MP: Bridge nicht verbunden“** in der Spielleiste → Bridge auf diesem PC starten; zeigt sie keinen Austauschordner an, den Ordner, der in der Tafel als „Austauschordner“ steht (ohne `/lanmp`), in `LAN-MP Einstellungen.txt` bei `userdata =` eintragen.
- **„TF3-Userdata-Ordner nicht gefunden“** beim Start der Bridge → siehe oben: Ordner in `LAN-MP Einstellungen.txt` eintragen. (Bis 0.5.3 fand die Bridge den Ordner nicht, wenn Steam doppelt erkannt wurde – über die Registry und über „Programme (x86)“ mit anderer Schreibweise.)
- **Mitspieler findet den Gastgeber nicht** → `--host <IP des Gastgebers>` angeben (die IP zeigt die Gastgeber-Bridge beim Start an); Firewall prüfen.
- **„Warte auf Spielstand lanmp_sync“** → beim Gastgeber im Spiel unter genau diesem Namen speichern; ggf. `--save-dir` angeben.
- **Spiel bleibt dauerhaft pausiert, keine Einwohner** (bis 0.5.6): Der Gastgeber wartete auf einen zurückliegenden Mitspieler, und der hielt ebenfalls an, statt aufzuholen. Seit 0.5.7 holt der Mitspieler bis zur Spielzeit des Gastgebers auf, danach laufen beide weiter. Die Grenze, ab der der Gastgeber wartet, wächst mit dem Tempo (1,5 Spielsekunden mal Tempo). Bei 2x und 4x hält er deshalb nicht mehr ständig kurz an. Den Zustand zeigt die Tafel unter „Takt“.
- **„Aktion … konnte nicht angewendet werden“** → Die Mod gleicht die Karte dann von selbst ab, sobald die Prüfsumme abweicht. Das dauert, weil der Gastgeber speichert und der Mitspieler neu lädt. Bitte die vollständige Meldung schicken: Seit 0.5.7 steht darin, welche Kanten und Vorlagen im Vorschlag waren. *Karte neu abgleichen* stößt den Abgleich sofort an.
- **Nach einem Abgleich im Schritt-Lockstep „Bauvorschlag abgelehnt“ / „Fahrzeug konnte nicht gekauft werden“, danach „Gleise/Straßen: 0 statt …“** (0.5.8): Beim Speichern stand das Spiel still. Dadurch kam ein veralteter Mod-Zustand in den Spielstand, und schon enthaltene Aktionen wurden ein zweites Mal nachgebaut. Außerdem kannte die Mod des Mitspielers die Gleise der geladenen Karte nicht. Beides ist seit 0.5.9 behoben.
- **Gleichtakt läuft, Gleise/Bahnhof des anderen erscheinen aber nicht; im Bridge-Fenster „Aktion #… konnte bei … nicht angewendet werden (… Callbacks are currently disallowed)“** (0.5.16): Im Simulationsschritt verbietet das Spiel Rückrufe beim Befehl und führt ihn dann gar nicht aus. Seit 0.5.17 schickt die Mod den Befehl dort ohne Rückruf (er wirkt im Simulationsteil sofort); neue Fahrzeuge und Linien findet sie dann an ihrer neuen ID.
- **Gleichtakt: endlos neue Linien; Straßen, Gleise, Signale, Bushaltestellen, Buslinien und Fahrzeuge erscheinen beim anderen nicht (Bahnhöfe, Depots und Bahnhofsausbau schon); nach einem Karten-Abgleich ist alles da** (0.5.17): Der Simulationsteil musste Befehle ohne Rückruf schicken. Dort kamen nur Bauwerke an, keine Kanten (Straßen, Gleise, Signale, Haltestellen), und neue Linien/Fahrzeuge waren keiner Netzwerk-ID zuzuordnen. Die Mod des Mitspielers hielt sie dann für eigene und schickte sie als neue zurück, und so ging es endlos hin und her. Seit 0.5.18 führt der GUI-Teil fremde Aktionen zu ihrem Spielzeitpunkt aus (mit Rückruf, wie vor dem Gleichtakt); der Simulationsteil misst nur noch die Prüfsummen. Taucht eine fremde Linie oder ein fremdes Fahrzeug erst später auf, erkennt die Mod es und schickt es nicht zurück. Assets ohne Besitzer (Datei unter `asset/`) werden seitdem auch erfasst, Depots für Flugzeuge und Schiffe auch weiter weg gesucht.
- **Gleise und Straßen kommen nie beim Mitspieler an („Bauvorschlag abgelehnt“), auch ohne Kreuzung; Bahnhöfe und Depots schon** (bis 0.5.19): Neue Knoten und Kanten eines Bauvorschlags brauchen im Spiel einen gemeinsamen Zähler für die vorläufigen Nummern (laut Referenz gibt das Gleiswerkzeug des Spiels der Kante −1 und den Knoten −3/−4). Die Mod nahm zuerst getrennte Zähler, sodass Knoten −1 und Kante −1 zusammenfielen. Der Befehl ließ sich trotzdem erstellen, also wurde nie eine andere Nummerierung versucht, und das Spiel lehnte jeden Gleis- und Straßenbau beim Ausführen ab. Bauwerke haben keine Knoten und waren deshalb nicht betroffen. Seit 0.5.20 bekommen Kanten −1 … −E und Knoten die folgenden Nummern; lehnt das Spiel trotzdem ab, versucht die Mod die anderen Nummerierungen und merkt sich die, mit der ein Bau gelingt. Außerdem werden die Endpunkte der Kante (`position0/1`) gesetzt, sie blieben vorher leer. Und wie in MPFever werden Unterobjekte (`streetProposal`, `comp` von Kante und Knoten, `streetEdge`, `playerOwned`, beim Fahrzeugkauf `part`, bei Kasse und Gelände `category`/`terrain`) erst ausgelesen, dann geändert und als Ganzes zurückgeschrieben. Liefert das Spiel beim Lesen eine Kopie, gingen die Werte vorher verloren: Der Vorschlag war dann leer bzw. das Fahrzeug ohne Modell. Signale und Haltestellen auf neuen Kanten stehen jetzt zusätzlich in der Objektliste der Kante.
- **Mitspieler hängt nach einem fremden Straßenbau, dann Absturz „person0 == person1“; im Spiel-Log „Sidewalk in inner lane“ und „Valid(result.laneConfigs)“** (0.5.20): Die Mod legte die Spuren des Absenders über die Spuren der Straßenvorlage. Die Verkehrsarten der Spuren kamen dabei verschoben an, sodass z. B. ein Gehweg in der Mitte lag. Seit 0.5.20 wird das wirklich ins Spiel geschrieben, deshalb fiel es erst jetzt auf. Seit 0.5.21 kommen die Spuren nur aus der Vorlage. Außerdem probiert die Mod bei einem Fehler beim Erstellen des Bauvorschlags höchstens zwei Varianten statt sechs, denn jeder Versuch hält das Spiel kurz an.
- **Abgleich mit MPFever (0.5.22)**: MPFever hat den Nachbau von Straßen und Gleisen per Skript im Spiel erprobt. Daraus übernommen: Neue Knoten und neue Kanten werden wieder je für sich ab −1 nummeriert (die andere Zählung gilt nur für die Vorschläge des Bauwerkzeugs selbst). Und an bestehenden Knoten, an die neue Kanten anschließen oder an denen Kanten wegfallen, wird die Knoten-Konfiguration (Weichen, Kreuzungen) mit entfernt, das Spiel legt sie neu an.
- **Mitspieler stürzt ab, wenn eine Weiche oder ein Gleis mit Signal gebaut wird; Spiel-Log endet nach „Kanten-Objekte: 1 neu“ (0.5.32; seit 0.5.33 behoben)**: Die Umrechnung der Kanten-Nummer für Signale und Haltestellen aus 0.5.32 bestand zwar die Prüfung des Spiels, ließ es aber im Probelauf abstürzen. Kanten-Objekte zeigen wieder auf die Nummer der neuen Kante. Bauten mit Signalen oder Haltestellen auf neuen Kanten verwenden die Variante mit Kanten-Nummern ab −1001 („split“) nicht mehr.
- **Mitspieler hat das Spiel geschlossen oder ist abgestürzt, die Lobby zeigt ihn trotzdem „im Spiel“, und nach 30 s bekommt er die Karte geschickt (bis 0.5.32; seit 0.5.33 behoben)**: Nach dem Laden der Karte blieb ein interner Merker stehen. Er schaltete die Erkennung „Spiel verlassen“ ab. Jetzt gilt: Antwortet die Mod eines Mitspielers 20 s lang nicht, steht er in der Lobby als „Spiel verlassen (geschlossen/abgestürzt)“. Der Gleichtakt läuft ohne ihn weiter, und es gibt keinen Abgleich für alle. Auch aus einem laufenden Karten-Abgleich fällt er heraus und bekommt die Karte nicht. Beim Laden der Karte darf die Mod bis zu 5 Minuten schweigen. Startet er das Spiel neu und lädt einen Spielstand, bekommt er automatisch die aktuelle Karte.
- **Mitspieler stürzt ab, wenn ein Depot oder Bahnhof direkt an eine Straße gebaut wird; im Spiel-Log vorher „CreateShapes: Assertion 'pr.second' failed“ und „proposal_util.cpp:206 … edgeEntity“ (bis 0.5.31; seit 0.5.32 behoben)**: Bauwerk und Straße zusammen scheiterten bei allen üblichen Bau-Varianten. Dann wurde eine Variante mit anderer Knoten-Nummerierung gesendet, und dieser Vorschlag ließ das Spiel abstürzen. Die beiden Nummerierungen „edgesFirst“ und „shared“ gibt es nicht mehr. Scheitert jetzt alles, baut der Mitspieler erst das Bauwerk und danach die Straße. Kanten-Objekte (Haltestellen, Signale) zeigen bei Kanten-Nummern ab −1001 auf die richtige neue Kante. Wirft schon der Probelauf eine Ausnahme, wird diese Variante nicht mehr erstellt. Außerdem schreiben Bridge und Mod während eines Karten-Abgleichs keine sich wiederholenden Statuszeilen mehr, sondern nur noch Änderungen. **Kasse:** Ein Unterschied von genau 6 Mio. kam im Test zweimal vom Gastgeber. Vermutlich stockt dort eine Mod mit Sandkasten-Einstellung das Geld auf, das ist aber offen. Die Mod gleicht die Kasse des Mitspielers selbst an (Spiel-Log: „Kasse an den Gastgeber angeglichen … +6000000“), ohne Neuladen.
- **Abriss oder Straßenübergang (z. B. Stadtstraße an Landstraße) löst beim Mitspieler einen Karten-Abgleich aus, im Bridge-Fenster „Unknown exception“ bei allen Bau-Varianten (bis 0.5.30; seit 0.5.31 behoben)**: Blieb beim Nachbau ein bestehender Knoten ohne Kante zurück (letztes Stück einer Gleiskette abgerissen, alter Anschlusspunkt beim Übergang), lehnte das Spiel den Vorschlag ab. Die Werkzeuge des Spiels entfernen solche Knoten mit; der Nachbau tut das jetzt auch. Im Bau-Protokoll steht dann „Knoten weg (ohne Kanten): …“.
- **Rotes Fenster „Failed to load userdata … lanmp_status.lua: Permission denied“, Abgleich lädt auch beim Gastgeber, Spieler weg ohne Anzeige (0.5.30)**:
  - *Statusdatei:* Das Spiel liest den Status im Gleichtakt bis zu 50-mal je Sekunde, die Bridge ersetzte die Datei mehrmals je Sekunde. Unter Windows ist sie beim Ersetzen kurz gesperrt; traf das Lesen genau diesen Moment, kam die Meldung (im Log hundertfach, als rotes Fenster). Jetzt hat die Datei eine feste Länge und wird an Ort und Stelle überschrieben – ohne Sperre. Ein Lesen mitten im Schreiben erkennt die Mod an der Prüfsumme `ck` und behält den letzten Stand.
  - *Abgleich:* Im Gleichtakt laden nur die Mitspieler die Karte. Der Gastgeber speichert sie nur und spielt dann weiter; was ihm aus der Zeit des Abgleichs fehlt, bekommt er nachgereicht. Früher lud auch er neu. Im exakten Runden-Lockstep lädt er weiter mit, dort muss die Simulation bitgenau gleich sein (`HOST_RELOAD` in `core.py`).
  - *Spieler verlassen das Spiel:* Antwortet die Mod eines Mitspielers im laufenden Spiel 20 s lang nicht (Spiel beendet, abgestürzt, im Hauptmenü), steht er in der Lobby als „Spiel verlassen“, die anderen bekommen eine Meldung, und es geht ohne ihn weiter. Meldet sich seine Mod wieder, bekommt er automatisch die aktuelle Karte. Vorher tat die Lobby so, als wäre er noch da, und beim Wiederkommen wurde die Karte nicht abgeglichen.
  - *Anschluss an bestehende Straßen:* Die alte Kante, die der Anschluss teilt, wurde beim Mitspieler nur gefunden, wenn auch ihre Höhe auf 1 m stimmte. Bei leicht anders geformtem Gelände oder einer dort schon anders geteilten Stadtstraße blieb sie liegen, die neue Kante kollidierte, und die Karte wurde neu geladen. Jetzt darf die Höhe bis 4 m abweichen, und schon geteilte Stücke, die ganz auf der alten Kante liegen, werden mit entfernt (im Log: `Kante … hier in N Stück(en)`).
  - *Malwerkzeug:* weiterhin nicht übertragbar – die Bodenfarbe ist für Skripte weder lesbar noch setzbar (auch MPFever kann das nicht, selbst mit eigenem nativen Teil).
- **Neuladen nach Abriss, Bäumen und Gelände; Straßenausbau fehlte (Log von 0.5.28, belegt; 0.5.29)**:
  - *Abriss (Aktion #14):* Das Spiel vergibt die ID einer gelöschten Kante sofort neu. Die Mod hielt die Kante darum für noch vorhanden und schickte den Abriss einer Stadtstraße nicht mit; der Mitspieler scheiterte dann mit „Bau nicht möglich“ und die Karte wurde neu geladen. Jetzt gilt eine Kante nur als vorhanden, wenn unter ihrer ID noch dieselben Endpunkte liegen.
  - *Bäume/Steine (Aktionen #12, #16, „Unknown exception“):* Modellgruppen lassen sich nicht über einen einfachen Bauvorschlag entfernen. Jetzt entfernt die Mod sie über einen echten Spiel-Vorschlag (`toRemove`), notfalls einzeln. Klappt eine einzelne Gruppe nicht, steht das nur im Log und löst kein Neuladen mehr aus.
  - *Gelände (Aktion #3, Abweichung 8,35 m):* Die Hilfs-Konstruktion wurde zum Prüfen in zu kleinem Umkreis gesucht. Jetzt wird über die ganze Kachel gesucht; eine Restabweichung steht nur im Log, statt die Karte neu zu laden.
  - *Straßenausbau:* Wer eine Stadtstraße ausbaut, ändert nur eine Kante der Stadt. Die galt als Stadtwachstum und ging nie mit. Jetzt geht eine geänderte oder verschwundene Stadtkante mit, wenn sie höchstens 60 m von einer Mausposition der letzten 10 s liegt.
  - *Noch offen:* Gelände bis knapp unter den Wasserspiegel kann beim Mitspieler etwas flacher ausfallen (4-m-Raster). Das Malwerkzeug lässt sich aus einem Skript weder lesen noch setzen und geht weiterhin nicht mit.
- **Gelände, Bäume/Steine und Malwerkzeug kommen beim Mitspieler nicht an (Test mit 0.5.26, belegt; 0.5.28)**:
  - *Ursache:* Im Spiel-Log steht keine einzige Zeile `[LAN-MP] Ereignis …`. Das Spiel ruft die Ereignis-Funktion der Mod also nie auf, obwohl gebaut, geformt, gemalt und gepflanzt wurde. Gelände wurde nur über diese Ereignisse erfasst und kam deshalb nie an. Bauten kamen nur an, weil der Kamera-Scan sie gefunden hat („Bau über den Kamera-Scan erfasst (kein Bau-Ereignis)“).
  - *Bäume/Steine:* Der Asset-Pinsel legt keine Konstruktion an, sondern eine Modellgruppe (`ASSET_GROUP`). Der Scan las nur Konstruktionen und hat sie nie gesehen. Seit 0.5.28 sieht die Mod jede Sekunde im Umkreis des Mauszeigers nach. Neue, veränderte und verschwundene Gruppen gehen an die Mitspieler und werden dort mit der Hilfs-Konstruktion `lanmp_asset.con` an denselben Stellen nachgebaut. Wie MPFever es auch macht, denn ein Skript kann keine Modellgruppe anlegen. Im Log: `Bäume/Steine erfasst: …`. Wiederaufforstung und Stadtwachstum gehen nicht mit, weil sie auf jedem PC selbst laufen. Darum zählt nur, was nahe der letzten Mauspositionen entsteht.
  - *Gelände:* Die Mod vergleicht jede Sekunde die Geländehöhen in einem 4-m-Raster um den Mauszeiger. Ruht die Formung 1,5 s, gehen die geänderten Höhen an die Mitspieler. Dort formt die Hilfs-Konstruktion `lanmp_terrain.con` das Gelände auf genau diese Höhen und wird danach wieder entfernt. Höhen, die ein eigener Bau (Gleis, Straße, Bahnhof) verändert hat, gehen nicht mit, weil derselbe Bau sie beim Mitspieler selbst formt. Im Log: `Geländeformung erfasst: …`, beim Mitspieler `[lanmp-bau] Gelände übernommen …, größte Abweichung danach …`. OFFEN: Ob die Formung nach dem Entfernen der Hilfs-Konstruktion bleibt, sagt die Referenz nicht. Darum wird zurückgelesen: Weicht das Gelände danach mehr als 0,5 m ab, gleicht die Bridge die Karte ab, wie bisher bei Gelände.
  - *Malwerkzeug:* Die Bodenfarbe ist für Skripte nicht lesbar. Auch MPFever überträgt sie nicht, dort gilt sie als nur über einen Eingriff ins Spiel erreichbar. Gemalte Flächen bleiben deshalb nur auf dem eigenen PC und lösen kein Neuladen aus.
  - Im Bridge-Fenster zeigt die Zeile `Mod <Name>: …` jetzt `Spiel-Ereignisse N`. Bleibt die Zahl bei 0, ist belegt, dass das Spiel der Mod keine Ereignisse schickt.
- **Weniger Neuladen, Abriss, Städte (0.5.27)**:
  - Über 60 von 64 Neu-Abgleichen in den Logs von 0.5.24 kamen allein von Abweichungen der Simulation (Sims, Fahrzeugpositionen, Stadtgebäude). Weichen nur diese ab, lädt die Bridge die Karte nicht mehr neu, sondern vermerkt es im Protokoll („nur Simulation weicht ab … kein Neuabgleich“). Fehlt Gebautes (Gleise, Straßen, Bauwerke, Linien), wird weiter abgeglichen. Das alte Verhalten bringt `abweichung_neuladen = an` in `LAN-MP Einstellungen.txt` zurück.
  - Abriss langer Strecken ging nur teilweise mit: Eine Kante galt nur als entfernt, wenn Anfang, Ende oder Mitte im eingelesenen Kreis lagen. Jetzt werden nach jedem gefundenen Abriss alle bekannten Kanten und Bauwerke geprüft und der Kreis bei Bedarf vergrößert (bis 2 km). Im Log: `[lanmp-bau] Abriss reicht über den Bereich hinaus`.
  - Städte: Stadtbewertungen auf 1/64 gerundet, sortierte Tabellen-Reihenfolge standardmäßig an, eingebauter Zufall je Schritt neu gestartet (siehe „Gleichlauf-Hilfen“). Exakt gleiches Stadtwachstum braucht laut MPFever zusätzlich Eingriffe ins Spiel selbst; ohne sie bleiben kleine Unterschiede, die aber kein Neuladen mehr auslösen.
- **Ursachen aus dem Log von 0.5.24, belegt (0.5.26)**:
  1. *„Infrastruktur eingelesen: 0 Kanten“ nach jedem Laden:* Das Spiel lehnt eine Schleife über alle Kanten (`BASE_EDGE`) ab. MPFever hat das im Spiel festgestellt. Darum fehlten nach dem Laden die geteilten Kanten beim Bau, Abriss bestehender Gleise und Straßen wurde nie erkannt, und alle Kanten wurden nach jedem Laden neu gesendet. Jetzt liest die Mod alle Kanten über das Straßennetz (`streetSystem.getNode2SegmentMap`).
  2. *Bau-Ereignisse kamen nie bei der Mod an:* Im ganzen Log fehlen „Gleichtakt: Eingabe …“ und „bauend:“. Erfasst hat nur der Kamera-Scan alle 5 s. Folgen: Zeitstempel bis zu 5 s zu spät, kein Zurückhalten der anderen und keine geteilten Stadtstraßen beim Anschluss. Der Scan läuft im Gleichtakt jetzt jede Sekunde und nimmt geteilte Stadtstraßen mit. Die ersten 60 Ereignisse jeder Art stehen nun im Spiel-Log (`[LAN-MP] Ereignis <Werkzeug>/<Name>`), Fehler dabei als `[LAN-MP] Fehler bei Ereignis …`. **Bitte das Spiel-Log nach dem nächsten Test schicken:** Daran sehe ich, ob und mit welchem Namen die Bau-Ereignisse ankommen.
  3. *Anschluss an Stadtstraßen abgelehnt („Kollision“, „1 Gebäude wird entfernt“):* Seit 0.5.25 wird derselbe Bau mit „Fehler übergehen“ wiederholt. So wurde er im Log von 0.5.24 bei Aktion #32 angenommen.
  4. *Noch offen, nicht ohne Eingriff ins Spiel lösbar:* Fremde Aktionen führt der GUI-Teil aus, laut Referenz „im nächsten Simulationsschritt“, also mindestens einen Schritt später als beim Bauenden. MPFever hat gemessen, dass schon wenige Schritte Verspätung Sims, Fahrzeuge und Städte in Minuten auseinanderlaufen lassen. Außerdem würfelt Lua die Reihenfolge von Tabellen in jedem Spielprozess neu, sodass Städte auch ohne Eingaben verschieden wachsen. MPFever behebt beides mit einem Programmteil, der den laufenden Spielprozess verändert. Kleine Abweichungen bei Sims, Fahrzeugen und Stadtgebäuden lösen darum erst nach 90 s einen Abgleich aus (seit 0.5.25).
- **Anschlüsse, Kantenteilungen, Abriss, Linien und ständige Karten-Abgleiche (0.5.25)**: Nach jedem Laden las die Mod „Infrastruktur eingelesen: 0 Kanten“. Danach galt die ganze Umgebung als neu gebaut und wurde beim Mitspieler noch einmal gebaut, samt Stadtstraßen und Kosten. Wurde eine Kante geteilt, fehlte ihr Entfernen („Bau nicht möglich“). Jetzt sucht die Mod die Karte notfalls in Kreisen ab. Im Spiel-Log steht dazu „Karte in Kreisen abgesucht: N BASE_EDGE gefunden“, und „Infrastruktur eingelesen“ nennt jetzt auch die Stadtkanten. Wird ein Bau mit Anschluss an eine Stadtstraße abgelehnt („Kollision“), versucht der Mitspieler dieselbe Variante noch einmal so wie das Werkzeug des Bauenden: mit „Fehler übergehen“, wobei Stadtgebäude im Weg abgerissen werden. Danach kommen die übrigen Varianten an die Reihe, statt sofort abzugleichen. Abriss zählt jetzt auch, wenn das Spiel ihn als `builder.apply` meldet. Linien übertragen zusätzlich Ladeart, Mindest- und Höchstwartezeit sowie Ausweichgleise je Halt. Im Gleichtakt bleibt der zuletzt Bauende vorn, damit seine Aktionen bei den anderen nicht zu spät ankommen; das war die Ursache für abweichende Sims, Fahrzeuge und abweichendes Stadtwachstum. Weichen nur Sims, Fahrzeugpositionen oder Stadtgebäude ab, gleicht die Bridge erst nach 6 Prüfungen hintereinander ab (90 s), nicht schon nach 2. Nach einem Abgleich zeigt die Spielleiste „!! NICHT BAUEN … !!“, bis alle Mitspieler die Karte geladen haben. **Hinweis:** Unterschiedliche Spielversionen (im Bridge-Fenster: „Steam-Build … statt …“) können ebenfalls zu Abweichungen führen; beide PCs sollten das Spiel auf denselben Stand aktualisieren.
- **Straßen und Gleise: „Unknown exception“ beim Mitspieler (0.5.24)**: Auch mit 0.5.23 scheiterte der Nachbau schon beim Erstellen des Baubefehls. Jetzt probiert die Mod eine feste Folge von Varianten durch, bis eine angenommen wird, und merkt sich die gelungene. Darunter ist die Bauart, mit der MPFever Straßen und Gleise im Spiel erprobt neu baut: Spuren der Vorlage, Kanten-Nummern ab -1001, Kontext wie das Straßenwerkzeug und Fehler nicht übergehen. **Fehlersuche:** Jeder Versuch steht im Spiel-Log des Mitspielers mit allen Feldern jeder Kante, dem Probelauf des Spiels (`makeProposalData` mit dessen Fehlermeldungen) und dem genauen Fehler. Die Zeilen beginnen mit `[lanmp-bau]` und erscheinen zusätzlich im Bridge-Fenster des Gastgebers als `<Name>: [lanmp-bau] …`. Beim Bauenden steht unter `[lanmp-bau] erfasst:`, was hinausging. **Sicherheitsnetz:** Kann ein Mitspieler einen Bau nicht übernehmen, gleicht die Bridge die Karte nach 8 s automatisch ab. Bis dahin gehen weitere Bauten noch mit, damit nicht jeder Fehler einzeln neu lädt.
- **Straßen und Gleise: „Unknown exception“ beim Mitspieler (0.5.23)**: 0.5.21/0.5.22 gaben einer neuen Kante die Spurliste der Straßenvorlage direkt mit; das Spiel lehnte den Baubefehl dann ab. Jetzt wird jede Spur wie bei MPFever neu angelegt (Tempo, Breite, Richtung, Versatz, Verkehrsarten), mit den Spuren der Kante des Bauenden, sonst denen der Vorlage. Die Verkehrsarten werden ab Index 0 gelesen und geschrieben; ob das Spiel beim Schreiben um eins verschiebt, misst die Mod einmal selbst. Dazu Vorfahrt 2 an beiden Enden, wenn nichts übertragen wurde, und ein neues Besitzer-Objekt für die Kante.
- **„Permission denied“ bei `lanmp_status.lua` im Spiel-Log** (bis 0.5.29; seit 0.5.30 behoben, siehe oben): Die Bridge ersetzte die Datei genau, als das Spiel sie las. Die Mod behält dann den letzten Stand (Bridge-Fenster: „Status-Datei … nicht lesbar (überbrückt)“).
- **Gleichtakt: Gleise/Straßen „Bauvorschlag abgelehnt“, gekaufte Fahrzeuge und neue Linien erscheinen beim anderen erst nach einem Karten-Abgleich; danach häufige Neuabgleiche** (0.5.18): Die Mod schickte nur Kanten, die dem Spieler gehören. Kreuzt ein Gleis eine Stadtstraße oder mündet eine neue Straße in eine, teilt das Spiel die Stadtstraße. Diese Teilung kam beim Mitspieler nicht an, und sein Spiel lehnte den Bau ab. Fahrzeuge gingen nur mit Modell und Richtung über (ohne Ladeeinstellung, Gruppen, Kaufzeit), und das Depot wurde nur nach der Entfernung gesucht, auch ein Straßendepot für einen Zug. Bushaltestellen am Straßenrand fand die Mod des Mitspielers nicht. Jede fehlgeschlagene Aktion ließ die Spiele auseinanderlaufen und löste einen Neuabgleich aus. Seit 0.5.19 gehen geteilte Stadtstraßen und Haltestellen darauf mit, außerdem Spuren und Gleisabstand der Kanten, die volle Fahrzeug-Konfiguration und das Depot des Absenders. Lehnt das Spiel des Mitspielers einen Bau trotzdem ab, steht der Grund des Spiels im Bridge-Fenster (Meldung und Kollision), und die Mod versucht ihn in zwei Schritten. Nach einem Abgleich wurde vor dem Rundenstart ein schon vorhandener Bahnhof noch einmal verschickt; das passiert seitdem nicht mehr.
- **Gleichtakt läuft, aber nach 10–30 s „… kennt die laufenden Runden nicht (keine)“ und alle laden die Karte neu** (0.5.15): Die Mod liest die Statusdatei der Bridge im Lockstep bis zu 50-mal pro Sekunde, die Bridge ersetzt sie jede Sekunde. Traf das Lesen genau diesen Moment, hielt die Mod den Lockstep kurz für ausgeschaltet und verwarf ihren Gleichtakt. Seit 0.5.16 gilt der letzte Status bei einem Fehlversuch bis zu 5 s weiter. Wie oft das vorkommt, steht im Konsolenfenster („Status-Datei N× nicht lesbar (überbrückt)“).
- **Diagnose** in der Tafel listet jede Spiel-API-Funktion, die einen Fehler geliefert hat, mit der Fehlermeldung. Zusätzlich schreibt die Mod über `debugPrint` ins Spiel-Log.

## Entwicklung & Tests

```bash
./run_tests.sh
```

- `tests/lua/test_units.lua` – Mod-Logik mit simulierter Welt (JSON, Bau-Abgleich, Abriss, Bahnhofsausbau, Signale/Wegpunkte, Oberleitung, Assets, Fuhrpark des gemeinsamen Unternehmens, Netzwerk-IDs, gleichzeitiges Bauen, Gelände → Abgleich, Lockstep, Tempo, Austausch über Userdata, Determinismus-Test: Auftrag im Spielstand, sofortige Pause, Runden, fehlender Debug-Befehl).
- `tests/lua/test_gamescript.lua` – lädt das echte Game-Script (`.gs.lua` / `.script.lua`) gegen strenge Stubs der dokumentierten API: Ereignis-Abo, Zustand im Spielstand, `probe` (auch wenn der Ordner `lanmp` erst später entsteht), Daten per `fireReactEvent` an die Spielleiste, Bau-Ereignis, Daten der Tafel, Erkennung reiner Geländeformung, Debug-Befehl und Messwerte des Determinismus-Tests.
- `tests/lua/test_references.lua` – löst jeden Skript-Verweis aus `.gs.lua`, `.res.lua` und `mod.json` so auf wie das Spiel (Pfadregeln, Zieldatei ausführen, `data()` aufrufen, Funktion nachschlagen) und prüft die Form der Ressourcen. Hätte die Abstürze aus 0.5.0–0.5.2 vor dem Release gefunden.
- `tests/lua/test_ui.lua` – rendert die Spielleiste mit Tafel (React-Rezept) gegen Attrappen: nur erlaubte Bausteine, Auf-/Zuklappen, Knöpfe, Chat, Diagnose, Determinismus-Test, Daten über `react.onEvent`, wenn die Abfrage nichts liefert, und Hinweise statt „lädt“.
- `tests/python/test_core.py` – Gastgeber-Logik (Lobby, gemeinsames Unternehmen, Bereit/Start, Drop-in, Reihenfolge, Rückstand inkl. eigener Aktionen nach dem Speichern, Welt-Abgleich, Neuladen, Desync-Erkennung, Determinismus-Test: bestanden, Abweichung, Befehl ohne Wirkung, Fehler, Zeitüberschreitung).
- `tests/python/test_exchange.py` – Lesen/Schreiben der Userdata-Tabellen (Lua-Tabellen-Parser, Format aus `probe`, halb geschriebene Dateien, Spielstand-Suche).
- `tests/python/test_mod_rules.py` – Mod-Regeln: Längen in `modinfo.json`, Dateinamen klein, UTF-8 ohne BOM, keine Skripte im Mod-Ordner, Lua-Syntax, keine globalen Variablen.
- `tests/python/test_e2e.py` – **komplette Sitzung**: zwei echte Bridges über TCP + zwei simulierte Spieler mit der echten Mod-Logik: Lobby mit Unternehmensname, Start, Spielstand-Übertragung, gemeinsames Bauen, gemeinsames Unternehmen (Gastgeber stellt den Bus des Mitspielers um), Anwesenheit, Lockstep, Tempo-Wunsch, Gelände → automatischer Karten-Abgleich, künstlicher Desync → automatische Neusynchronisation. Dazu Sitzungen im Gleichtakt (Bauen, Fahrzeug, Tempo-Taste; alle Prüfungen gleich; würfelnde Simulation → erkannt, Karte neu verteilt) und zwei Sitzungen mit Determinismus-Test (gleiche Simulation → bestanden; absichtlich würfelnde Simulation beim Mitspieler → erkannt, Karte neu verteilt, Spiel geht weiter).

Benötigt: Python 3.8+, Lua 5.1 (oder LuaJIT).

**Anpassen an Abweichungen im echten Spiel:** nur `mod/lan_multiplayer_1/content/lanmp/game_api.lua` ändern. Die Schnittstelle steht oben in der Datei; `tests/lua/fake_world.lua` ist eine Referenz-Implementierung derselben Schnittstelle.
