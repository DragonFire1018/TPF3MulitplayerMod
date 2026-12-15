# Architektur

Grundlage ist ausschließlich die offizielle Scripting-Referenz von Transport Fever 3
(<https://tf3-docs.transportfever.net/en/reference/index.html>) und das Modding-Wiki
(<https://wiki.transportfever3.com/doku.php?id=modding:start>). Kein `io`, keine globalen
Variablen (außer `data` in Ressourcen-Dateien), Dateinamen klein, UTF-8 ohne BOM.

## Mod-Aufbau

```
lan_multiplayer_1/
  mod.json                               modId, revision, severity, Skript-Felder als Objekte
  _metadata/modinfo.json                 Name (≤32), Kurzbeschreibung (≤100), Beschreibung, Autor, Tags
  lanmp/liesmich.txt                     mitgelieferter Austauschordner (Ausweichordner 2, siehe unten)
  content/lanmp/
    lan_multiplayer.gs.lua               Game-Script-Ressource: data() mit den vier Skript-Verweisen
    lan_multiplayer.script.lua           update / handleEvent / guiUpdate / guiHandleEvent
    lanmp_gamebar.res.lua                react-plugin ::GameBarInfoDisplayExtension
    lanmp_ui.script.lua                  React-Rezept der Spielleiste mit aufklappbarer Tafel
    session.lua … util.lua               Logik (siehe unten)
```

Module werden mit `require "/lanmp/x.lua"` geladen (Pfad relativ zum `content`-Ordner der Mod).

## Bausteine

| Datei | Aufgabe |
|---|---|
| `lan_multiplayer.script.lua` | Einstieg. **Engine-Teil** (`update`/`handleEvent`): abonniert `lanmpPersist` und legt den Mod-Zustand mit `state:set` in den Spielstand. **GUI-Teil** (`guiUpdate`): erzeugt nach 2 s die Session und ruft je Frame `tick`; `guiHandleEvent` bekommt die Bau-Ereignisse und die Anfragen der Oberfläche (`lanmp_ui`) und gibt ihnen den Rückgabewert. Zusätzlich schickt `guiUpdate` die Daten alle 0,5 s mit `api.gui.fireReactEvent("lanmpView", …)` an die Spielleiste, auch schon vor dem Start der Session. Das Diagnose-Ergebnis geht als `lanmpDiag` hinterher. |
| `lanmp_ui.script.lua` | Spielleiste: Kurzstatus als Knopf, ein Klick klappt darunter die Tafel auf (nur `BoxLayout`, `Component`, `TextView`, `Button`, `TextInputField` – kein `Window`, kein `ModEntryPointExtension`). Daten kommen auf zwei Wegen: als Abfrage alle 0,5 s per `api.gui.fireGuiScriptEvent("lanmp_ui","view")` und als Push per `react.onEvent("lanmpView")`. Kommt 5 s lang nichts, steht „keine Daten vom Game-Script“ da. |
| `session.lua` | Hauptschleife (`tick`): Status lesen, Nachrichten verarbeiten, Fremd-Aktionen anwenden, lokale Änderungen erfassen, Zeit, Anwesenheit, Gelände → Karten-Abgleich. |
| `game_api.lua` | **Einzige** Datei mit Spiel-API-Aufrufen (Adapter). Jeder Aufruf läuft über `pcall` und wird für die Diagnose gezählt. |
| `infra.lua` | Cache der Spieler-Infrastruktur; Bereichs-Abgleich → Bau-Operation; Positions-Identifikation. |
| `fleet.lua` | Fahrzeuge & Linien des gemeinsamen Unternehmens, Netzwerk-IDs (NID). |
| `timesync.lua` | Lockstep: Taktgeber beim Gastgeber (`Pacer`), Nachlauf-Regelung bei Mitspielern (`TimeSync`). |
| `presence.lua` | Kamera, Mausposition, Werkzeug der Mitspieler. |
| `exchange.lua` | Austausch mit der Bridge über `app.saveUserdata`/`loadUserdata`/`removeUserdata`. |
| `bridge/tpf3mp/core.py` | Gastgeber-Logik (ohne Netzwerk, testbar). |
| `bridge/tpf3mp/net.py` | TCP-Server/-Client, Spielstand-Übertragung, Browser-Lobby (HTTP auf 127.0.0.1:47880). |
| `bridge/tpf3mp/exchange.py` | Gegenstück zu `exchange.lua`. |
| `bridge/tpf3mp/luatable.py` | Liest/schreibt die Lua-Tabellen-Dateien von `app.saveUserdata`. |
| `bridge/tpf3mp/paths.py` | Sucht Userdata-Ordner (über die `probe` in einem der Austauschordner) und Spielstand-Ordner. |
| `bridge/tpf3mp/discovery.py` | UDP-Suche im LAN. |
| `bridge/tpf3mp/lobby.html` | Lobby-Oberfläche im Browser. |

## Verwendete API (laut Referenz)

| Zweck | Aufrufe |
|---|---|
| Zeit, Tempo, Geld | `api.engine.getComponent(…, GAME_TIME / GAME_SPEED)`, `api.cmd.makeGameSetSpeedCmd`, `api.engine.util.finance.getPlayersBalance`, `api.engine.util.getPlayer`, `api.util.getApplicationTime` |
| Kamera, Maus | `api.gui.camera.getCenter/getHeightAboveTerrain/focusPosition`, `api.gui.mouse.hasTerrainPosition/getTerrainPosition` |
| Welt lesen | `api.engine.util.octree.findEntitiesInCircle`, `api.engine.system.*.getEntitiesWithComponent`, Komponenten `BASE_EDGE`, `BASE_EDGE_TRACK/STREET`, `EDGE_OBJECT`, `SIGNAL_LIST`, `CONSTRUCTION`, `PLAYER_OWNED`, `streetConnectorSystem` |
| Bauen | `api.type.SimpleProposal` + `SimpleStreetProposal` (Knoten, Kanten, Kantenobjekte, Konstruktionen), `api.cmd.makeWorldBuildProposalCmd(proposal, context, true, false)` |
| Fuhrpark, Linien | `makeVehicleBuy/Replace/Sell/SetLineCmd`, `lineSystem.getLinesForPlayer`, `makeLineCreate/Update/DestroyCmd`, `makeEntitySetNameCmd`, `api.engine.util.vehicle.getPosition` |
| Markierungen | `api.gui.mission.setZoneCircle`, `removeZone` |
| Spielstand | `app.saveGame`, `app.loadGame` (`SavegameId`), `app.findAllSavegames`, `app.SaveGameNamespace.getSavegame` |
| Determinismus-Test | `api.cmd.debug.makeGamePerformSimulationStepsCmd`, `api.engine.getEntitiesWithComponent` (ohne Filter), Komponenten `TRANSPORT_VEHICLE`, `SIM_PERSON` (`targetOrAtEntity`, `happiness`), `TOWN_BUILDING` (`level`, `timeBuilt`), `INDUSTRY` (`level`, `upgradeProgress`, `closureTimeStamp`, `stockList`), `STOCK_LIST` (`thrownAwayCargo`) |
| Austausch | `app.saveUserdata`, `app.loadUserdata`, `app.removeUserdata`, `app.getUserDataFolder` |
| Zustand im Spielstand | `state:subscribeToEvent`, `state:set/get`, `api.cmd.makeScriptingSendEventCmd` |
| Oberfläche | `ug_require "::/gui/main/react.lua"`, `builtin.lua`, `game_bar_widgets.tl`, `react.RegisterPluginRecipe/useState/onStepTimer/onEvent`, `api.gui.fireReactEvent`, `api.gui.fireGuiScriptEvent` |

**Nicht in der Referenz – deshalb nicht benutzt:** einzelne Geländehöhen setzen (`GridVec2f` hat nur
`new` und `at`; `makeWorldReplaceTerrainCmd` ersetzt das ganze Gelände wie im Karteneditor),
Fahrzeuge versetzen, freier Dateizugriff. Reine Geländeformung wird erkannt (`proposal.terrain.baseHeightMod`
ändert Höhen, der Vorschlag baut aber nichts: keine `toAdd`/`toRemove`, keine `addedSegments`/
`removedSegments`/`edgeObjectsToAdd`) und löst einen Karten-Abgleich aus.

## Gemeinsames Unternehmen

Alle Spieler steuern eine Firma. Es gibt keine Eigentumsprüfung: jede Fuhrpark-Operation
(`vehicle.*`, `line.*`) und jede Bau-Operation wird vom Gastgeber nur in die Reihenfolge gebracht
und an alle verteilt. Netzwerk-IDs (`p2:v17`) tragen das Präfix des PCs, an dem das Objekt
angelegt wurde, damit nie zwei PCs dieselbe ID vergeben; vergebene IDs werden übersprungen
(der Zähler liegt im Spielstand und kann nach dem Laden der Gastgeber-Karte zurückliegen).
Jeder PC führt alle Aktionen aus und bezahlt sie, die Kasse läuft deshalb überall gleich.
Den Namen des Unternehmens legt der Gastgeber in der Lobby fest (`players.json`, `company`).

## Welt-Abgleich

Jeder PC simuliert Einwohner, Städte, Industrie und Fracht selbst. Der Gastgeber verteilt seine
Karte daher (Ablauf wie beim Beitreten, siehe unten):

- **nach Geländeformung:** Die Mod wartet 10 s nach dem letzten Pinselstrich (`TERRAIN_SYNC_DELAY`)
  und schickt `resync_request{reason="Gelände"}`. Vom Gastgeber: alle Mitspieler bekommen seine
  Karte. Von einem Mitspieler: nur er selbst (seine Geländeänderung wird zurückgesetzt).
- **regelmäßig:** `HostCore.tick()` startet alle `--world-sync` Minuten (Standard 30, 0 = aus)
  einen Abgleich für alle aktiven Mitspieler, sofern gerade keiner läuft.
- **bei Desync** und von Hand (*Karte neu abgleichen*).

## Datei-Austausch Mod ↔ Bridge

Jede Datei ist eine Lua-Tabelle (von `app.saveUserdata` geschrieben bzw. im selben Format von der
Bridge), Nutzlast im Feld `json`. Welche Ordner `app.saveUserdata` annimmt, sagt die Referenz nicht
(„a folder in the userdata directory“); im Spiel (0.5.5) meldete es für `lanmp` „The directory you
trying to access is not available or invalid“, obwohl der Ordner existierte. Die Mod probiert deshalb
der Reihe nach (`Exchange.DIRS` bzw. `paths.EXCHANGE_SLOTS`) und bleibt beim ersten, der klappt:

| Ordner (relativ zu `<Userdata>`) | Datei-Präfix | Herkunft |
|---|---|---|
| `lanmp` | – | legt die Bridge an |
| `mods/lan_multiplayer_1/lanmp` | – | liegt der Mod bei |
| `mod_presets` | `lanmp_` | Ordner des Spiels für Mod-Voreinstellungen (dafür ist `saveUserdata` gedacht) |

Die Mod nennt den gewählten Ordner in `probe` (`exchangeDir`). Die Bridge schaut in alle drei, nimmt
den mit der frischesten `probe` und wechselt (neue Epoche, Status im alten Ordner gelöscht), sobald
die Mod anderswo schreibt. In `mod_presets` fasst sie nur Dateien mit Präfix `lanmp_` an.

- `probe` – Mod → Bridge: Mod-Version, `userDataFolder`, `exchangeDir`, Spielstandnamen. Dient der Bridge zugleich
  als **Formatvorlage**: Text vor/nach der Tabelle und Dateiendung übernimmt sie von hier, statt sie anzunehmen.
- `status` – Bridge → Mod, atomar ersetzt: `epoch`, `ts`, `inSeq`, `role`, `playerId`, `players[]`, `connected`, `sessionToken`, `lobbyStarted`.
- `in_<epoch>_<n>` – Bridge → Mod, fortlaufend; die Mod liest bis `status.inSeq` und löscht gelesene Dateien.
- `out_<instanz>_<n>` – Mod → Bridge, fortlaufend; die Bridge löscht gelesene Dateien. Eine halb
  geschriebene Datei blockiert ihre Instanz höchstens 5 s.

Jede Bridge-Sitzung ist eine neue Epoche, jeder Mod-Start eine neue Instanz – nie zwei Schreiber
auf einer Datei. Die Mod liest den Status 4×/s und schreibt höchstens 10×/s.

## Netzwerkprotokoll (TCP, eine JSON-Nachricht pro Zeile)

Verbindungsaufbau: Client → `{"t":"join","name":…,"proto":5,"version":…,"game":{build,steam,dlcs}}`; Gastgeber → `welcome` oder `error`.

| Nachricht | Richtung | Inhalt |
|---|---|---|
| `op` | Mod → Gastgeber → alle synchronen | `kind` = `build` (Kanten inkl. Brücke/Tunnel, Konstruktionen inkl. Assets, Signale/Wegpunkte: hinzu/weg/ausbau) oder `fleet` (`line.add/update/remove`, `vehicle.add/setLine/config/rename/remove`); `lseq`, `inst`, `gt` (Spielzeit) vom Absender, `gseq`, `from` vom Gastgeber |
| `reject` | Gastgeber → Absender | Aktion abgelehnt (Spieler nicht synchron, unbekannte Operation) |
| `applyResult` | Mod → Gastgeber | Anwenden einer Aktion fehlgeschlagen → Hinweis an alle |
| `time` | Gastgeber-Mod → alle | Spielzeit, Geschwindigkeit, Tempo-Wunsch, auf wen gewartet wird (5×/s) |
| `ack` | Mitspieler-Mod → Gastgeber-Mod | eigene Spielzeit (4×/s) – Grundlage für „der Langsamste bestimmt das Tempo“ |
| `speed_request` | Mitspieler-Mod → Gastgeber-Mod | Spieler hat Pause/Tempo verstellt |
| `sync_check` | jede Mod → Gastgeber-Bridge | Prüfsummen je Takt (`slot`), `applied` = zuletzt ausgeführte gseq |
| `sync_status` | Gastgeber-Bridge → Mitspieler | Ergebnis des Vergleichs; bei `desync` folgt automatisch die Neusynchronisation |
| `lobby` / `start_game` | Mod oder Browser → Gastgeber | Farbe, Bereit / Spielstart |
| `resync_request` | Mod oder Browser → Gastgeber | Karten-Abgleich (`reason`, z.B. „Gelände“); vom Gastgeber für alle, sonst für den Absender |
| `presence` | jede Mod → alle | Kamera, Mausposition, Werkzeug (≤5×/s, nur bei Änderung) |
| `chat` | jede Mod → alle | Text |
| `hello` | Mod → Gastgeber | Mod (neu) gestartet; enthält `token` und `saved` (was im geladenen Spielstand steckt) |
| `pause` / `save_request` / `saved` | Gastgeber-Bridge ↔ Gastgeber-Mod | Beitritts-Ablauf |
| `file_begin` / `file_chunk` / `file_end` / `sync_ready` | Gastgeber → Mitspieler | Spielstand-Übertragung (Base64, SHA-256 geprüft) |
| `players`, `info`, `ping` | Gastgeber → Mitspieler | Spielerliste, Hinweise, Lebenszeichen |
| `dettest_request` | Gastgeber-Mod oder Browser → Gastgeber-Bridge | Determinismus-Test starten |
| `save_request.dettest` | Gastgeber-Bridge → Gastgeber-Mod | `{id, plan}` – kommt in den Spielstand |
| `dettest_load` | Gastgeber-Bridge → Gastgeber-Mod | Gastgeber lädt `lanmp_sync` selbst |
| `dettest_run` | Gastgeber-Bridge → alle Teilnehmer | messen, `plan[i]` Schritte rechnen, messen … |
| `dettest_result` | jede Mod → Gastgeber-Bridge | `round`, `steps`, `fp` (Messwerte als Text) oder `err` |
| `dettest_done` | Gastgeber-Bridge → alle Teilnehmer | `ok`, `text`, `rows` (je Runde: gleich/verschieden, was weicht ab) |
| `step_mode` | Browser → Gastgeber-Bridge → alle | Schritt-Lockstep an/aus (`on`); der Modus steht auch in `players`, `welcome` und im Status (`stepMode`) |
| `step_pause` | Gastgeber-Bridge → alle | Abgleich beginnt, Runden ruhen (`reason`) |
| `save_request.stepMode` | Gastgeber-Bridge → Gastgeber-Mod | kommt in den Spielstand: wer ihn lädt, hält sofort an |
| `step_load` | Gastgeber-Bridge → Gastgeber-Mod | Gastgeber lädt `lanmp_sync` selbst (`token`) |
| `step_wait` | Mod → Gastgeber-Bridge | Diagnose: `{e, n, secs, what}` – die Mod wartet seit `secs` s ohne Fortschritt (nur Protokoll) |
| `step_unknown` | Mod → Gastgeber-Bridge | `{e, n, have}`: Runde einer Epoche empfangen, die die Mod nicht kennt → Abgleich |
| `money_fix` | Gastgeber-Bridge → Mitspieler-Mod | Kasse angleichen: `{e, n, amount}` (Buchung „Sonstiges“); die Mod meldet noch nicht bestätigte Buchungen in `step_check.moneyPending` |
| `step_start` | Gastgeber-Bridge → alle Teilnehmer | neue Epoche `e`, `speed`, `steps`, `checkEvery`; davor der Rückstand als `op` mit `at = 0`, `all = true` |
| `turn` | Gastgeber-Bridge → alle Teilnehmer | Runde `n` der Epoche `e`: `steps` Simulationsschritte, `speed` |
| `turn_done` | jede Mod → Gastgeber-Bridge | Runde `n` gerechnet; `gt` (Spielzeit), `total` (Schritte seit Epochenbeginn) oder `err` |
| `step_check` | jede Mod → Gastgeber-Bridge | Messwerte an Grenze `n` (`fp` ohne Entity-IDs, `infra`, `fleet`) |
| `step_hold` / `step_release` | Mod → Gastgeber-Bridge | Spieler baut an Grenze `bnd` → keine neue Runde, bis die Aktion da ist / doch keine Aktion |
| `step_speed` | Gastgeber-Bridge → alle Teilnehmer | neues Tempo für alle (`speed`, `by`) |
| `op.at` / `op.e` / `op.bnd` | | Schritt-Lockstep: Grenze, an der alle anderen anwenden / Epoche / Grenze beim Bauenden |

## Lobby

Der Gastgeber startet im Lobby-Modus (`started = false`). Mitspieler verbinden sich, wählen ihre Farbe (dauerhaft in `<Userdata>/lanmp/players.json`) und melden sich bereit; den Namen des gemeinsamen Unternehmens legt der Gastgeber fest (`welcome`/`players` tragen `company`). `start_game` startet für alle Verbundenen den Ablauf unten. Wer danach beitritt, durchläuft ihn sofort (Drop-in). Die Browser-Lobby ist ein kleiner HTTP-Server der Bridge (`GET /`, `GET /api/state`, `POST /api/settings|chat|start|resync|dettest|connect`), nur an 127.0.0.1 gebunden.

## Beitreten / Resync

1. Client verbindet → Gastgeber vergibt dauerhafte ID pro Name (`p2`, `p3`, …; gespeichert in `<Userdata>/lanmp/players.json`), erzeugt ein Sitzungs-Token.
2. Gastgeber-Mod bekommt `pause` + `save_request(token)`: Token in den Mod-Zustand, alle noch offenen lokalen Änderungen erfassen und senden, Zustand sichern (inkl. `sync = {inst, lseq, gseq}`), speichern mit `app.saveGame("lanmp_sync")`.
3. Bridge erkennt die fertige Datei `lanmp_sync.*` im Spielstand-Ordner (Größe/Zeit stabil), überträgt sie, schickt `sync_ready(token)`.
4. Client-Bridge legt die Dateien in den Spielstand-Ordner, setzt das Token im Status. Die Mod lädt den Spielstand mit `app.loadGame` (sonst Aufforderung, ihn von Hand zu laden).
5. Die Mod des Clients ist **aktiv**, sobald das Token im geladenen Spielstand dem Token im Status entspricht – vorher sendet und empfängt sie keine Weltänderungen.
6. `hello(saved)` → der Gastgeber liefert genau die Aktionen nach, die nicht im Spielstand stecken (Aktionen des Gastgebers mit `lseq` > gespeichert, alle anderen mit `gseq` > gespeichert – auch die eigenen des Mitspielers, die der Gastgeber erst nach dem Speichern ausgeführt hat, denn dessen Welt wurde durch den Spielstand ersetzt), und hebt die Pause auf.

Lädt der Gastgeber neu, oder lädt ein Mitspieler neu, oder bricht die Verbindung ab, wird automatisch neu synchronisiert.

## Erfassen lokaler Änderungen

- **Bauen:** Nach `builder.proposalApply` (`trackBuilder`, `streetBuilder`, `constructionBuilder`, `streetTerminalBuilder`, `bulldozer`) wird der betroffene Bereich 0,3 s später neu eingelesen und mit dem Cache verglichen. Zusätzlich alle 5 s der Bereich um die Kamera (Sicherheitsnetz, falls ein Ereignis anders heißt). Nur vom Spieler gebaute Objekte (`PLAYER_OWNED`) zählen – Stadtstraßen nicht. Kanten, die zu einer Konstruktion gehören (Bahnhofsgleise), gehören zur Konstruktion.
- **Fuhrpark/Linien:** 1×/s Vergleich aller Fahrzeuge und Linien mit dem letzten Stand.
- **Kein Echo:** Nach dem Anwenden einer Fremd-Aktion wird der Bereich still eingelesen; während Fremd-Aktionen laufen, wird nicht verglichen.

## Anwenden fremder Änderungen

Strikt nacheinander (Warteschlange, je Aktion auf die Rückmeldung des Spiels warten, Zeitlimit 8 s). Bau-Operationen werden zu einem Bauvorschlag: Kanten werden über ihre Endpunkte gefunden (Toleranz 1 m), Endpunkte an bestehende Knoten angeschlossen (0,5 m), neue Knoten innerhalb des Vorschlags zusammengefasst; bereits vorhandene Kanten werden übersprungen.

## Lockstep

- Jede `op` trägt die Spielzeit `gt` des Absenders. Empfänger führen sie erst aus, wenn ihre eigene Spielzeit `gt − 0,05` erreicht hat (höchstens 3 s Wartezeit).
- Gastgeber-Mod (`Pacer`): sammelt die `ack` der Mitspieler; liegt einer mehr als 1,5 s zurück, setzt er das Spiel auf Pause, bis der aufgeholt hat („warte auf …“). Ändert der Gastgeber selbst das Tempo oder kommt ein `speed_request`, wird das der neue Tempo-Wunsch für alle.
- Mitspieler-Mod (`TimeSync`): rechnet die Gastgeber-Zeit hoch; > 0,3 s voraus → Pause, > 0,6 s zurück → eine Stufe schneller, sonst Tempo des Gastgebers. Verstellt der Spieler selbst das Tempo, wird daraus ein `speed_request`.

## Desync-Erkennung

Alle `syncPeriod` Spielsekunden (Standard 20) schickt jede Mod ein `sync_check`, sobald keine Fremd-Aktion mehr aussteht. Der Gastgeber merkt sich, welche gseq zum Zeitpunkt der Prüfung vergeben war, und vergleicht Gastgeber und Mitspieler nur, wenn beide Stände genau dieselben Aktionen enthalten (eigene Aktionen bis zur Prüfung, fremde bis `applied`). Verglichen werden Anzahl, Typ-Hashes und Positionssummen (Toleranz 0,5 m je Objekt) von Kanten, Konstruktionen und Signalen, Fahrzeug- und Linien-Hashes sowie die mittlere Abweichung der Fahrzeugpositionen (Grenze 400 m). Zwei Abweichungen hintereinander → `sync_status{desync}` und automatische Neusynchronisation dieses Spielers.

## Determinismus-Test

Prüft die Voraussetzung für einen echten Lockstep (nur Befehle übertragen, jeder rechnet selbst): Rechnen alle Rechner aus demselben Spielstand mit derselben Anzahl Simulationsschritte exakt dasselbe?

1. `dettest_request` (nur Gastgeber, Spiel gestartet, kein Abgleich im Gange, mindestens ein Mitspieler aktiv) → Phase `sync`: Karten-Abgleich für alle aktiven Mitspieler; `save_request` trägt `dettest = {id, plan}`. Die Gastgeber-Mod schreibt das in ihren Zustand und damit in den Spielstand.
2. Jede Mod, die einen Spielstand mit `dettest` lädt, hält sofort an (schon beim ersten `guiUpdate`, vor dem Sitzungsstart) und arbeitet bis zum Ergebnis nichts anderes ab (keine Erfassung, kein Lockstep, keine Prüfsummen).
3. Sind alle Mitspieler aktiv → Phase `hostload`: `dettest_load` an den Gastgeber, er lädt `lanmp_sync` ebenfalls. Sein `hello` nach dem Neustart führt hier nicht zum Neuabgleich, sondern zu Phase `run`: `dettest_run{plan}` an alle Teilnehmer.
4. Jede Mod: Messung (Runde 0) → `dettest_result`; dann `performSimulationSteps(plan[1])`, 0,5 s warten, Messung (Runde 1) … bis `#plan`. Standardplan 10, 100, 1000 Schritte.
5. Gastgeber-Bridge vergleicht je Runde Gastgeber mit jedem Mitspieler. Werte, die mit `?` beginnen, waren nicht lesbar und zählen nicht (werden als „nicht messbar“ genannt). Urteil: Startzustand verschieden → nicht aussagekräftig; Spielzeit unverändert → Debug-Befehl rechnet nicht; alles gleich → bestanden; sonst erste abweichende Runde mit Bereichen.
6. `dettest_done` an alle; die Mods verwerfen den Auftrag (auch aus dem Spielstand) und geben das Tempo frei. War das Ergebnis nicht „bestanden“, folgt ein Karten-Abgleich für alle.

Zeitlimits ohne Fortschritt: `sync` 15 min, `hostload` 5 min, `run` 10 min; verlässt ein Teilnehmer die Sitzung, wird abgebrochen. Eine Mod, die einen Auftrag ohne Startsignal geladen hat, verwirft ihn nach 30 min.

## Schritt-Lockstep

Umschaltbar (Lobby, `--lockstep`, `lockstep = ja`). Grundlage: Der Determinismus-Test hat im Spiel bestanden.

**Epoche** (`core.py`: `_step_sync` → `_step_after_sync` → `_step_begin`):

1. `sync`: alle verbundenen Mitspieler bekommen die Karte, mit **einem** gemeinsamen Token; `save_request.stepMode` sorgt dafür, dass jedes Spiel nach dem Laden sofort anhält (schon im ersten `guiUpdate`). Aktionen von Mitspielern werden in dieser Zeit abgelehnt, weil der Spielstand schon verteilt ist.
2. Der Gastgeber lädt den Spielstand ebenfalls (`step_load`), und zwar sofort, wenn er fertig geschrieben ist (`step_host_load`, aufgerufen nach `on_save_ready`). Er lädt also gleichzeitig mit den Mitspielern. Sein `hello` mit dem Token setzt `step_host.loaded` (samt `saved`). Die Runden beginnen, wenn beides vorliegt. Sind die Mitspieler zuerst fertig, heißt die Phase `hostload` (Warten auf den Gastgeber; ohne vorheriges Signal geht `step_load` erst dann raus). Ein doppelter `step_load` mit dem Token des schon geladenen Spielstands (`loadedToken`) lädt nicht noch einmal. Ohne Mitspieler beginnt die Epoche sofort, ohne Neuladen.

   Speichern: Befehle wirken erst im nächsten Simulationsschritt, auch das Sichern des Mod-Zustands (`lanmpPersist`). Steht das Spiel, wartet `doPendingSave` auf den Rückruf dieses Befehls und lässt dafür einen Schritt rechnen. Erst dann wird gespeichert. Ohne das stand ein veralteter `sync`-Zustand im Spielstand, und schon enthaltene Aktionen wurden ein zweites Mal nachgeholt (im Spiel 0.5.8: „Bauvorschlag abgelehnt“, „Fahrzeug konnte nicht gekauft werden“). Bei `step_start` lesen alle Infrastruktur und Fuhrpark neu ein.
3. `run`: Aktionen, die nicht im Spielstand stecken (`_in_save` mit dem `saved` des Gastgebers), gehen an **alle**, auch an den Absender, mit `at = 0`. Dann `step_start` und die Runden.

Jeder Beitritt, jeder Desync, ein Neuladen des Gastgebers und eine Geländeformung starten eine neue Epoche für alle. Der regelmäßige Welt-Abgleich ist im Schritt-Lockstep aus.

**Runden** (`_step_tick`, alle 0,05 s): neue Runde, wenn (a) kein `step_hold` offen ist (höchstens 2 s), (b) kein Teilnehmer mehr als `step_window` Runden zurückliegt (Einstellung `vorlauf`, Standard 2 seit 0.5.13; bis 0.5.12 fest 1), (c) 0,2 s seit der letzten vergangen sind, (d) das Tempo nicht 0 ist. Schritte je Runde = Tempo × tatsächlicher Rundenabstand / Schrittlänge. Die Schrittlänge misst die Bridge aus den `turn_done` des Gastgebers (Spielzeit gegen Schrittzahl), bis dahin gelten 200 ms.

**Mod** (`session.lua`: `stepTick`): Tempo des Spiels immer 0; eine Tempo-Taste wird zu `speed_request` (höchstens 1×/s gleich) und sofort zurückgesetzt. Nach dem Rückruf des Schritte-Befehls (laut Referenz ein Bild nach der Ausführung, Zustand dann sichtbar): Messung `turn_done`, bei `n % checkEvery == 0` `step_check`. Danach die fälligen Fremd-Aktionen (`at ≤ done`) in gseq-Reihenfolge, dann eigene Änderungen erfassen (`bnd = done`), dann die nächste Runde. Während des Wartens auf eine Runde wird laufend erfasst (Fuhrpark alle 0,25 s), damit Aktionen den Gastgeber vor der nächsten Runde erreichen. Ein Bau-Ereignis schickt sofort `step_hold`. Ändert sich die Spielzeit zwischen den Runden, zählt die Mod das als `oob` und meldet es im Protokoll.

**Aktionen:** Der Gastgeber setzt `at` = zuletzt vergebene Runde. Weil jede Nachricht an einen Teilnehmer in Reihenfolge ankommt (Aktion vor der nächsten Runde), wenden alle außer dem Absender die Aktion an derselben Grenze an. Ist `bnd < at`, war sie verspätet: Mit Fenster 1 sind das höchstens 1 Runde. Die Prüfungen mit `bnd < n ≤ at` werden ausgelassen.

**Gleichlauf-Hilfen** (`determinism.lua`, eingesetzt in `lan_multiplayer.script.lua` beim ersten `update()` jedes Lua-Zustands der Simulation, wenn der Spielstand `stepMode` trägt): `save_request.det = {random, order}` → `store.detRandom`/`store.detOrder`. `random`: `math.random`/`math.randomseed` ersetzt; eine Zahl = Mischung aus Spielzeit (ms), Stelle (Dateiname ohne Ordner und Zeile, über `debug.getinfo`) und Zahl der Züge dieser Stelle zu dieser Spielzeit; `randomseed(n)` gibt der Datei der Stelle eine eigene Folge ab n. `order`: globales `pairs` durch eine Fassung ersetzt, die Tabellen mit Text-Schlüsseln sortiert durchläuft (Zahlen < Texte < Wahrheitswerte < Rest in Originalreihenfolge); Tabellen ohne Text-Schlüssel und solche mit `__pairs` gehen ans Original. Idee und Befund: MPFever, `docs/RESEARCH.md` Abschnitte 3 und 6.2.

**Spielversion und DLCs** (`bridge/tpf3mp/gameinfo.py`, seit 0.5.11): Die Bridge findet den Spielordner über die Steam-Bibliotheken (`libraryfolders.vdf`, eigener kleiner KeyValues-Leser) oder `spielordner =` aus den Einstellungen und schickt im `join` ein Feld `game = {build, steam, dlcs}` (Link-Zeitstempel der EXE als Hex-Text, Steam-`buildid`, sortierte DLC-Ordnernamen; Unbekanntes als `null`, nie der lokale Pfad). `HostCore._check_game` vergleicht mit den Angaben des Gastgebers (nur Felder, die beide kennen) und legt den Unterschied als `gameWarn` in die Spielerliste; dazu ein `info` an alle.

**Speichern und laufende Fremd-Aktionen** (seit 0.5.11): `doPendingSave` wartet in der Stufe `capture`, solange `self.current` (eine angewendete Fremd-Aktion ohne Rückmeldung) besteht, höchstens `SAVE_APPLY_WAIT` = 10 s.

**Bauen im Abgleich** (seit 0.5.11): `syncLosesBuilds` wird beim Mitspieler mit `step_pause`, beim Gastgeber nach dem geschriebenen Abgleich-Spielstand gesetzt und mit `step_start` (neue Epoche) oder dem Ausschalten des Schritt-Lockstep gelöscht. Ein Bau-Ereignis in dieser Zeit zählt `stats.lostBuilds` und zeigt einmal den Hinweis.

**Werkzeug `tools/tf3_seedcheck.py`** (nur lesen): eigener PE32+-Leser (Kopf, Abschnitte, Importe, `.pdata`), sucht `call/jmp [rip+x]` auf den IAT-Platz von `_time64`, bestimmt die umgebende Funktion über `.pdata` und bewertet sie nach Mustern des Lua-Streuwerts (`xor r32, 32`, `shl 5`, `shr 2`). Grundlage für einen möglichen späteren, byte-geprüften Eingriff an `makeseed`; selbst ändert es nichts.

**Prüfung** (`compare_step`): Messwerte ohne Entity-IDs (`simFingerprint{noIds = true}`: sortierte Fahrzeugpositionen, Einwohner nach Fortbewegungsart und Reisezeit, Stadtgebäude, Industrien), dazu `infra`/`fleet` wie im normalen Takt. Nicht lesbare Werte (`?…`) zählen nicht, die Kasse ist nur ein Hinweis. Zweimal hintereinander verschieden → Desync → neue Epoche.

**Hängende Runden** (seit 0.5.13): `HostCore._step_stalled` merkt sich, seit wann der langsamste Rechner bei derselben Runde steht. Nach `STEP_STALL_RESEND` = 5 s bekommt er die offenen `turn`-Nachrichten erneut (die Mod nimmt nur `n > done` an, doppelte schaden nicht), nach `STEP_STALL_SYNC` = 30 s folgt `_step_sync`. Pause (Tempo 0) und Halt-Signale setzen die Uhr zurück. Wartet die Mod `STEP_DONE_RESEND` = 2 s auf die nächste Runde, wiederholt sie `turn_done` mit `again = true` (der Gastgeber nimmt das Maximum und zählt `lostDone`, wenn es etwas änderte). Die Mod misst in `stepTick` den Fortschritt (`s.done`) und meldet nach `STEP_WAIT_REPORT` = 5 s mit `step_wait`, an welcher Stelle sie steht.

**Protokoll** (seit 0.5.13): `Printer` in `net.py` schreibt in `LAN-MP Protokoll.txt` im Paketordner (die Datei des letzten Starts bleibt als „(vorher)“). Drei Stufen: wichtige Meldungen (Konsole + Datei), Zustandszeilen `detail` (Konsole außer bei `ausfuehrlich = nein`, Datei) und jede Nachricht `trace` mit Millisekunden (nur Datei, Konsole bei `ausfuehrlich = alles`; ohne `ping`, `presence`, `file_chunk`). Der Gastgeber schreibt alle 2 s eine Zeile je Runde (`_step_report`: Runde, Tempo, Schritte, fertig je Rechner, worauf gewartet wird, seit wann). Jede Mod schickt alle 2 s `step_trace` (fertig/erhalten/offen, rechnet seit, angewendete Aktion, Warteschlange, eigene Bauten, Spieltempo, Spielzeit, Austausch-Zähler und -Fehler); Gastgeber und eigene Bridge geben es als Zeile aus (`format_step_trace`). Im Status steht `trace`; dann schreibt die Mod jede Runde ins Spiel-Log („rechne“, „gerechnet in … ms“, „wende Aktion an“).
