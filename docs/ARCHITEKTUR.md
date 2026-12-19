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
Bodentexturen malen, Fahrzeuge versetzen, freier Dateizugriff. Reine Geländeformung wird erkannt
(`proposal.terrain.baseHeightMod` ändert Höhen, der Vorschlag baut aber nichts: keine `toAdd`/`toRemove`,
keine `addedSegments`/`removedSegments`/`edgeObjectsToAdd`). Seit 0.5.18 liest die Mod dann das Raster
(`width`, `height`, `x0`, `y0`, `at`) und schickt es als Bau-Aktion `{ terrain = … }`; der Empfänger baut
einen `api.type.Proposal` mit diesem Raster und schickt ihn mit `makeWorldBuildProposalCmd` (laut
Referenz auch für `Proposal`). OFFEN: ob der Vec2f aus `at()` auf die Zelle verweist (sonst lässt sich
das Raster nicht füllen) – das wird beim ersten Mal zurückgelesen; klappt es nicht, gibt es wie
bisher einen Karten-Abgleich.

**Nummerierung seit 0.5.20:** Neue Kanten bekommen −1 … −E, neue Knoten −(E+1) … (Referenz zu
`api.engine.Entity`: das Gleiswerkzeug des Spiels gibt neuen Knoten −3 und −4). Lehnt das Spiel einen
Vorschlag mit Kanten beim Ausführen ab, solange noch keine Nummerierung bestätigt ist, kommen
„shared“ (ein Zähler in Vergabe-Reihenfolge) und „perList“ (je Liste ab −1) dran. Bis 0.5.19 wurde
nur bei einem Fehler beim Erstellen weitergewechselt, und „perList“ stand vorn. `position0/1` der
neuen Kante werden gesetzt.

**Seit 0.5.22 (Abgleich mit MPFever):** Reihenfolge der Nummerierungen „perList“, „edgesFirst“, „shared“

**Seit 0.5.33:** `EdgeObject.edgeEntity` ist wieder die Kanten-ID selbst. Die 0.5.32-Abbildung (−1001 → −1) ließ das Spiel des Beitretenden bei einer Weiche mit Signal im Probelauf (`makeProposalData`) abstürzen. `sendBuild` lässt `split`-Varianten weg, sobald neue Kanten Objekte tragen. Bridge: `_check_mods` ignorierte bisher jeden Mitspieler mit `sync_token`. Der Merker bleibt nach dem Laden stehen, also wurde ein abgestürzter Beitretender nie als „Spiel verlassen“ erkannt. Jetzt entscheidet `active`. Wartet der Mitspieler auf die Karte, zählt Schweigen nur, wenn er beim Start des Abgleichs im Spiel war (`sync_from_game`) und die Übertragung noch nicht begonnen hat. Nach der Übertragung gilt `SYNC_LOAD_TIMEOUT` (300 s). `_left_game` löscht `sync_token`, nimmt den Spieler aus `step_targets` und aus den Gleichtakt-Tabellen und ruft `_step_after_sync` auf. `_step_sync` lässt Spieler mit `left_game` aus. Die Hänger-Behandlung (`_takt_stalled`/`_step_stalled`) startet keinen Abgleich für alle, solange die Mod des Hängenden schweigt.

**Seit 0.5.32:** `VARIANTS` enthält keine Nummerierung `edgesFirst`/`shared` mehr. Im Test 0.5.31 bestand `voll/kontext/edgesFirst` bei einem Depot mit Straßenanschluss als einzige Variante den Probelauf (mit Kollisionen). Gesendet ließ der Vorschlag das Spiel abstürzen, denn die Knoten-Nummern −4/−5 zeigten hinter das Ende von `nodesToAdd`. Im Split-Modus verweist `EdgeObject.edgeEntity` auf die Stelle der neuen Kante (−k), denn das Spiel prüft `edgeEntity ∈ [−#edgesToAdd, −1]` (`proposal_util.cpp:206`). Wirft `makeProposalData` eine Ausnahme, erstellt `sendBuild` den Befehl dieser Variante nicht mehr; es geht zur nächsten Variante und am Ende zu `splitOp`. Status ohne laufenden Gleichlauf (`idle_trace_key`) und die Phasenzeile des Abgleichs schreibt die Bridge nur bei einer Änderung. „Tempo-Wunsch“ steht nur bei einem neuen Wert im Spiel-Log.

**Seit 0.5.31:** `buildProposal` setzt `sp.nodesToRemove`: bestehende Knoten an entfernten Kanten, an denen danach keine Kante mehr hängt (`segmentsAtNodes` über `streetSystem.getNode2SegmentMap()`, abzüglich `edgesToRemove`, keine neue Kante nutzt sie). Diese Knoten stehen nicht zusätzlich in `nodeConfigsToRemove` (wie bei MPFever). Ist das Netz nicht lesbar, wird nichts entfernt. Anlass: Im Test 0.5.30 scheiterten genau die Vorschläge mit „Unknown exception“, die einen Knoten ohne Kanten zurückließen.

**Seit 0.5.30:** Statusdatei: `Exchange._write_status_file` schreibt `{ck=<adler32>,json=[==[<JSON, mit Leerzeichen auf feste Länge>]==]}` an Ort und Stelle (`r+b`, ein `write`), statt `tmp` + `os.replace` (Windows sperrte die Datei beim Ersetzen, das Spiel meldete „Permission denied“). Wächst der Inhalt über `STATUS_CAP`, wird die Länge verdoppelt und die Datei einmal ersetzt. `exchange.lua` prüft `ck` (`Exchange.adler32`) und behält bei einem Mischstand den letzten Status (`statusTorn`). Abgleich im Gleichtakt: `HOST_RELOAD = None` (Gastgeber lädt nur im Runden-Lockstep mit) – `save_request` trägt `hostKeeps`, die Mod meldet in `saved` den Stand `sync = {inst, lseq, gseq}` vom Sichern; damit setzt die Bridge `step_host = {loaded, saved, kept}` ohne `step_load`. Im Rückstand bekommt der Gastgeber seine eigenen Aktionen nicht noch einmal; Fremd-Aktionen mit `gseq <= appliedGseq` überspringt seine Mod. `_check_mods`: Mitspieler, deren Mod im laufenden Spiel `MOD_LEFT_TIMEOUT` (20 s) schweigt, gelten als „Spiel verlassen“ (`left_game`, inaktiv, aus den Runden); ein späteres `hello` startet `start_sync`. `findEdge` lässt in der Höhe 4 m zu (`nearEnd`); nicht gefundene zu entfernende Kanten sucht `findEdgePieces` als Stücke auf der Hermite-Kurve der alten Kante (2 m). `edgesRemove` trägt dafür `t0`/`t1`.

**Seit 0.5.29:** Kanten-IDs werden vom Spiel sofort neu vergeben. `A.edgeStillThere(id, p0, p1)` prüft darum die Endpunkte (beide Richtungen, Toleranz 1 m); `infra.lua` nutzt das über `edgeGone` für eigene und Stadtkanten. Stadtstraßen-Ausbau: `Infra:noteCursor` merkt sich die Mauspositionen der letzten 10 s; bei `byBuild == "auto"` ohne eigene Kantenänderung zählt eine Stadtkante mit geänderter Signatur oder eine verschwundene Stadtkante als eigener Bau, wenn ihre Mitte höchstens `UPGRADE_CURSOR_R` (60 m) von einer solchen Position liegt. `A.applyAssets` entfernt Modellgruppen über `api.type.Proposal` (`toRemove`) und `makeWorldBuildProposalCmd`, bei Fehlern einzeln, und meldet immer Erfolg (Fehlschläge nur im Log). `A.applyTerrainHeights` sucht die Hilfs-Konstruktion über die halbe Kachel-Diagonale + 10 m und meldet Abweichungen nur im Log. `noteOwnBuild` liest Modellgruppen im Baubereich still neu ein, damit Bäume, die ein eigener Bau entfernt, nicht als eigene Aktion nachgeschickt werden.

**Seit 0.5.28:** Das Spiel ruft `guiHandleEvent` nicht auf (Spiel-Log 0.5.26 ohne eine `[LAN-MP] Ereignis`-Zeile; der Zähler geht jetzt als `guiEv` in `step_trace`, die Bridge zeigt „Spiel-Ereignisse N“). `watch.lua` erfasst darum ohne Ereignisse: `Watch.Assets` sieht jede Sekunde `ASSET_GROUP` im Umkreis von 250 m um den Mauszeiger an (`getAssetGroupsInArea`: erstes Modell, Ort, Anzahl; Hilfs-Konstruktionen zählen als dasselbe). Neu, verändert oder verschwunden in einer schon angesehenen 100-m-Zelle und höchstens 120 m von einer Mausposition der letzten 4 s ergibt eine Bauaktion `{ assets = { add = { {models} }, remove = { {n, model, pos} } } }`. `A.applyAssets` entfernt die Gruppen über `constructionsToRemove` und baut `lanmp_asset.con` mit den Modellen. `Watch.Terrain` vergleicht `terrain.getBaseHeightAt` in einem 4-m-Raster (Radius 96 m) und schickt geänderte Punkte samt einem Punkt Rand als `{ terrain = { x0, y0, step, w, h, z, area } }` (Kacheln bis 48×48), wenn 1,5 s nichts Neues kam. Bereiche eigener Bauten (`noteOwnBuild`) und fremder Bauten (`afterForeignBuild`) sind unterdrückt. `A.applyTerrainHeights` baut `lanmp_terrain.con` (Geländeanpassung `EQUAL`, zwei Dreiecke je Zelle) und entfernt sie wieder; ohne Rückruf (Simulationsteil) räumt `cleanupHelpers` sie aus der Oberfläche ab. `getConstructionsInArea` übergeht beide Hilfs-Konstruktionen, damit sie weder im Fingerabdruck noch im Bau-Scan auftauchen.

**Seit 0.5.27:** `core.DRIFT_RESYNC` (Standard aus, Einstellung `abweichung_neuladen`): Weichen bei einer Prüfung nur `SLOW_KEYS` ab (Sims, Fahrzeugpositionen, Stadtgebäude), gibt es keinen Neuabgleich, nur `step_stats["drift"]` und eine Logzeile. `Infra:scanArea` ruft `scanAreaOnce` auf; hat das etwas entfernt, prüft `goneOutside` alle bekannten Kanten/Bauwerke mit `entityExists` und liest bei Bedarf einen Kreis um alles zusammen (`Infra.enclose`, bis `GROW_MAX` = 2 km) noch einmal ein. `determinism.lua`: `installTownRatings` rundet `getRatingPollution/Noise/Traffic` des Stadt-Moduls (über `ug_require`) auf 1/64, `stepReseed` startet den eingebauten Generator je Spielzeit neu, `order` (sortiertes `pairs`) und `towns` sind standardmäßig an.

**Seit 0.5.26:** Alle Kanten kommen aus `streetSystem.getNode2SegmentMap()` (`allEdgeIds`), weil das Spiel `BASE_EDGE` in `getEntitiesWithComponent` ablehnt. Der Kamera-Scan ruft `scanArea(…, "auto")` auf: Geteilte Stadtstraßen gehen mit, sobald sich eigene Kanten geändert haben. Im Gleichtakt läuft er jede Sekunde (`CAMSCAN_TAKT`). `guiHandleEvent` protokolliert die ersten Ereignisse und Fehler von `onGuiEvent`.

**Seit 0.5.25:** `entitiesInArea` für die ganze Karte sucht in Kreisen (`GRID_R`), wenn `getEntitiesWithComponent` nichts liefert. Damit ist die Grundlage von `Infra:fullScan` nach dem Laden nicht mehr leer, und Kantenteilungen bekommen ihr `edgesRemove`. `sendBuild` gibt nach der Ablehnung der gemerkten Variante nicht mehr auf. Nach jeder Ablehnung ohne `ignoreErrors` folgt dieselbe Variante mit `ignoreErrors = true`. `isBuildEvent` nimmt auch `builder.apply` und `…apply`-Ereignisse des Abrisswerkzeugs. Linienhalte tragen `cfg` (`loadMode`, `min/maxWaitingTime`, `alternativeTerminals`). Bridge: Der Bauende bleibt über `TAKT_LEADER_TTL` hinaus Anführer. Abweichungen nur in `SLOW_KEYS` lösen erst nach `MISMATCH_LIMIT_SLOW` Prüfungen einen Abgleich aus. Die Mod setzt `syncWait` von `step_pause` bis zur neuen Epoche (Warnung in der Spielleiste).

**Seit 0.5.24:** `sendBuild` probiert die Varianten aus `VARIANTS` (Kontext `context`/`tool`/`nil`, Nummerierung `perList`/`split`/`edgesFirst`/`shared`, Bauart `full`/`mp`, `ignoreErrors`, fünftes Argument), auch wenn schon das Erstellen des Befehls scheitert; die gelungene wird gemerkt (`goodVariant`). `makeSegmentMp` folgt dem Straßen- und Gleisbau von MPFever: Spuren der Vorlage direkt, `roadType` des Absenders (`rec.rt`), Kanten ab -1001 (`split`). Vor jedem Befehl läuft `api.engine.util.proposal.makeProposalData` als Probelauf. Alle Schritte gehen als `[lanmp-bau]`-Zeilen ins Spiel-Log und über `applyResult.dbg` ins Bridge-Fenster. Die Bridge gleicht nach einem fehlgeschlagenen `applyResult` die Karte nach `REPAIR_DELAY` (8 s) ab.

**Seit 0.5.23:** Spuren neuer Kanten werden als neue `api.type.LaneConfig` aufgebaut (`buildLanes`), aus den Spuren des Absenders (`rec.lanes`, Verkehrsarten mit Index 0..15 gelesen) oder der Vorlage; die Schreibverschiebung von `transportModes` wird einmal gemessen (`transportModesShift`, Befund von MPFever). Die Spurliste der Vorlage direkt zuzuweisen ergab im Spiel „Unknown exception“. `streetEdge.precedenceNode0/1` standardmäßig 2, `playerOwned` aus `api.type.PlayerOwned.new()`.
(MPFever: "A script proposal numbers new nodes and new segments separately from -1"). Bestehende Knoten,
an denen Kanten angeschlossen oder entfernt werden, kommen mit vorhandener `BASE_NODE_CONFIG` in
`nodeConfigsToRemove`. Spuren nur aus der Straßenvorlage (seit 0.5.21). Scheitert das Erstellen des
Befehls, wird nur der andere Kontext versucht, nicht jede Nummerierung.

**Unterobjekte seit 0.5.20 (Idee aus MPFever):** Felder wie `proposal.streetProposal`, `seg.comp`,
`seg.streetEdge`, `seg.playerOwned`, `node.comp`, `vehiclePart.part`, `journalEntry.category` und
`proposal.terrain` werden ausgelesen, geändert und als Ganzes zurückgeschrieben
(`local c = seg.comp; c.node0 = …; seg.comp = c`). OFFEN: ob das Spiel beim Lesen eine Kopie liefert,
ist nicht dokumentiert; das Zurückschreiben schadet aber auch dann nicht, wenn es eine Referenz ist.
Signale/Haltestellen auf neuen Kanten stehen zusätzlich als `{−400000000−k, Typ}` in `comp.objects`.

**Nachbau seit 0.5.19:** Kanten tragen zusätzlich Spuren (`laneConfigs`: Tempo, Breite, Richtung,
Versatz, Verkehrsarten), Gleisabstand (`distance`), Bauschutz (`roadDevelopmentLocked`) und
Verzierungen (`edgeDecorations`, als Name aus `edgeDecorationRep`). Spuren und Abstand stehen außerhalb
von `data` (keine Fließkommazahlen in Signatur und Fingerabdruck). Die Referenz kennt keinen
Konstruktor für `LaneConfig`; geändert werden die Spuren, die die neue Kante aus der Vorlage bekommt.
Lehnt das Spiel einen Bauvorschlag ab, steht der Grund aus `resultProposalData` (`errorState`,
`collisionInfo`) in der Meldung. Enthält die Aktion Bauwerke und Kanten, wird sie dann in zwei
Schritten gebaut (erst Bauwerke samt wegfallender Kanten, dann neue Kanten und Signale), zuletzt
ohne Signale/Objekte. Fahrzeuge: der Absender liest für neue/umgerüstete Fahrzeuge die volle
Konfiguration (`compartment2loadConfig`, `autoLoadConfig`, Farbe, `purchaseTime`, Zustand,
`vehicleGroups`, `muFileNames`), die Verkehrsart und das Depot (Datei und Position der Konstruktion);
der Empfänger kauft in diesem Depot bzw. im nächsten Depot derselben Verkehrsart
(`VehicleDepot.carrier`). Haltestellen am Straßenrand haben keine Konstruktion; ihre Lage kommt aus
`EdgeObject.transf`.

**Gleichtakt seit 0.5.18:** Fremde Aktionen führt der GUI-Teil aus, sobald die eigene Spielzeit
ihren Zeitpunkt erreicht (mit Rückruf). Im Simulationsschritt (`update`) sind Rückrufe gesperrt;
ohne Rückruf kamen dort im Spiel (0.5.17) nur Bauwerke an, keine Kanten, und neue Linien/Fahrzeuge
waren nicht zuzuordnen. Der Simulationsteil misst weiter die Prüfsummen. Erscheint eine fremde
Linie/ein fremdes Fahrzeug erst nach dem Anwenden, ordnet `Fleet:scan` es der NID der fremden
Aktion zu (gleiche Signatur), statt es als eigenes zu senden.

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

- **Bauen:** Nach `builder.proposalApply` (`trackBuilder`, `streetBuilder`, `constructionBuilder`, `streetTerminalBuilder`, `bulldozer`) wird der betroffene Bereich 0,3 s später neu eingelesen und mit dem Cache verglichen. Zusätzlich alle 5 s der Bereich um die Kamera (Sicherheitsnetz, falls ein Ereignis anders heißt). Nur vom Spieler gebaute Objekte (`PLAYER_OWNED`) zählen – Stadtstraßen nicht für sich. Seit 0.5.19 gehen aber Stadtstraßen-Kanten mit, die eine eigene Bauaktion teilt, ersetzt oder entfernt (Kreuzung, Einmündung, Abriss): Der Cache kennt dafür auch Stadtstraßen (`Infra.town`, nicht im Fingerabdruck), und nur der Scan nach einem Bau-Ereignis (`scanArea(area, false, true)`) vergleicht sie. Neue Stadtkanten zählen nur, wenn sie an einem Punkt der Bauaktion liegen; der Empfänger baut sie ohne Besitzer (`town = true`). Haltestellen und andere Objekte des Spielers auf Stadtstraßen werden wie Signale erfasst. Kanten, die zu einer Konstruktion gehören (Bahnhofsgleise), gehören zur Konstruktion.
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

## Gleichtakt (seit 0.5.14, `step_style = "takt"`)

Standard-Art des Lockstep (`HostCore(step_style=…)`, `set_step_style`, Lobby `stepstyle`, Einstellung `takt`, `--takt`). Epochen, gemeinsamer Start, Abgleich und Prüfung wie beim Schritt-Lockstep. Anders ist der Takt.

**Freigaben** (`core.py`: `_takt_tick`, `_takt_grants`, `_takt_params`): Jede Mod meldet `tpos {e, gt (ms), busy, held, stepMs}` alle 0,1 s und sofort bei einer GUI-Eingabe. Der Gastgeber schickt jedem `grant {e, g, speed, m, r, why}`. Die Mod hält an, wenn `g − gt ≤ m`, und läuft weiter ab `g − gt ≥ r` (Hysterese). Mit Schrittlänge `step` (gemessen, sonst 200) und Tempo `v` gilt:

- `m = 2·step + 50·v`, `r = m + step`, `busy = step + 400·v`
- `lead = max(busy + 2r + 2·step, 750·vorlauf·v)`; bei 1x: m 450, r 650, busy 600, lead 2300.

Die Grenze ist `min(langsamster + lead, Halt der anderen − step, Bauender − busy)`. **Bauender** ist der zuletzt als `busy` gemeldete Spieler (höchstens `TAKT_LEADER_TTL` = 20 s her). Ein anderer übernimmt, sobald der bisherige `TAKT_LEADER_IDLE` = 0,3 s nicht mehr als `busy` gemeldet wurde (die Mod meldet `busy` 1 s nach der letzten Eingabe). Die Ungleichung `lead ≥ busy + 2r + 2·step` verhindert ein gegenseitiges Blockieren. Neu verschickt wird eine Grenze, wenn sie sinkt, um mindestens `max(step, r/2)` steigt, das Tempo wechselt oder 1 s vergangen ist.

**Eigene Aktionen** (`session.lua`: `onGuiEvent`, `captureLocal`): `builder.proposalApply` → `step_hold {e, gt = S, area}` mit S = `timeBuilt` (wenn plausibel: ≤ jetzt und höchstens 10 s alt; sonst die Spielzeit jetzt). Der Gastgeber begrenzt die anderen auf `S − step` und schickt ihnen `zone {from, area}` (`setZoneCircle(…, prohibitBuilding = true)`, 30 s). Die Aktion selbst geht 0,15 s später als `op` mit `gtm = S`. Fuhrpark-Aktionen nehmen `purchaseTime` bzw. die Spielzeit beim Erfassen. Der Gastgeber setzt `op.at = gtm` (`_takt_schedule`) und löst den Halt.

**Simulationsteil** (`engine_exec.lua`, eingebunden in `lan_multiplayer.script.lua`): Die GUI-Seite schickt mit `makeScriptingSendEventCmd(…, "lanmpExec", p)` die Ereignisse `epoch {e, checkMs}` (wiederholt alle 2 s bis zur Bestätigung; dieselbe Epoche ändert nichts), `ops {e, ops}` (mit `at`, `gseq`, bei Fuhrpark `ids` = lokale IDs der NIDs), `ack {res, chk}` und `stop`. `update()` führt jede Aktion mit `at ≤ Spielzeit` aus (sortiert nach `at`, dann `gseq`). Sie läuft vor dem Rechnen dieses Schritts, und Befehle wirken im Engine-Zustand sofort. Kam eine Aktion erst nach ihrer Zeit an, steht `late` im Ergebnis. Dazu kommen Messungen bei jedem vollen Vielfachen von `checkMs` (15000). Ergebnisse (`res`, `checks`, `stepMs`, `maxStep`) stehen in `state.exec`; die GUI-Seite liest sie über `stateRO:get()` (`session.readEngine`) und bestätigt sie mit `ack`. `stop` lässt ungelesene Ergebnisse stehen (`taktPrev`), damit der Spielstand weiß, welche fremden Aktionen er enthält. Als `sync.gseq` gilt dabei der lückenlose Anfang (`taktSyncGseq`), weil der Simulationsteil nach Zeit und nicht nach gseq ausführt.

**Ergebnisse auf der GUI-Seite** (`taktResult`): Bauten → stilles `scanArea` (kein Echo). Fuhrpark → `Fleet:noteApplied` übernimmt die Zuordnung NID → lokale ID und den neuen Zustand in den Zwischenspeicher. Fehler → `applyResult`. `late` → `tlate {e, gseq, at, gt}`; der Gastgeber lässt Prüfungen mit `at < n ≤ gt` aus. Prüfungen → `step_check {e, n, fp}` (nur Messwerte; Infrastruktur und Fuhrpark werden nicht im selben Schritt erfasst).

**Notbetrieb** (`taktFallback`): Bestätigt der Simulationsteil die Epoche nicht innerhalb von 3000 ms Spielzeit, wendet die GUI-Seite fällige Aktionen selbst an (`applyQueue`). Eigene Bauten, die noch nicht erfasst sind, halten das Spiel kurz an, wenn gleich eine fremde Aktion fällig ist (`selfHold`). Sonst würde das Erfassen die fremde mit einlesen.

**Hängen** (`_takt_stalled`): Kommt der Langsamste nicht voran, obwohl seine Grenze mehr als `r` voraus liegt (oder meldet er keine Spielzeit), bekommt er nach 5 s `step_start` mit `again = true` (gleiche Epoche: nur Grenzen auffrischen) und nach 30 s einen Abgleich. Bei Tempo 0 gibt es kein Hängen.

**Lua-Zustände im Spiel (seit 0.5.15):** Das Spiel-Log von 0.5.14 zeigt dieselbe Meldung aus „Sim Pool 1“ bis „Sim Pool 10“. Die Simulation hat also mehrere Lua-Zustände, und `update`/`handleEvent` eines Skripts laufen in wechselnden. `engine_exec.lua` ist deshalb nur eine Hülle um `state.exec`: `Exec.updateState`/`Exec.eventState` lesen den Zustand (`state:get()`), bauen ein frisches `Exec`, und schreiben nur bei einer Änderung zurück (`state:set()`, mit dem übrigen Inhalt wie `lanmp`). In `state.exec` stehen `e`, `active`, `checkMs`, `nextCheck`, `lastGt`, `queue`, `seq`, `res`, `checks`, `ready`, `stepMs`, `maxStep` und `fmap` (NID → lokale ID der hier angewandten Fuhrpark-Aktionen; eine Linie und ihr Zug kommen oft im selben Paket). `stop` setzt `active = false` und behält `e` und die Ergebnisse. Der Lesezugriff der GUI-Seite (`stateRO`) gilt nur während des Aufrufs von `guiUpdate`/`guiHandleEvent`: `session.readEngine` liest über `curRO`, das nur dort gesetzt ist. 0.5.14 hatte `stateRO` aus dem ersten Bild aufbewahrt, und das Spiel stürzte eine Sekunde nach dem Gleichtakt-Beginn ab. `rawget`/`rawset` fehlen in den Lua-Zuständen des Spiels; `determinism.lua` nutzt sie seit 0.5.15 nicht mehr. Die GUI-Seite liest den Zustand alle 0,1 s (`TAKT_READ_EVERY`), weil `get()` ihn ganz kopiert.

**Testwelt** (`tests/lua/fake_world.lua`, `discrete = true`): feste 200-ms-Schritte; jeder Schritt führt zuerst die Befehle aus (auch Skript-Ereignisse), dann `exec:update`, dann rechnet er weiter. Der Zustand des Skripts liegt dort als JSON-Text (`get()` liefert eine Kopie, `set()` speichert eine), und jeder Aufruf baut ein frisches `Exec`, wie in den wechselnden Lua-Zuständen des Spiels. Einwohner und Kasse hängen von der Zahl der Kanten, Bauwerke und Fahrzeuge in jedem Schritt ab. Eine Aktion, die nicht im selben Schritt ankommt, zeigt sich deshalb sofort in der Prüfung.

**Neue Nachrichten:** `tpos`, `grant`, `zone`, `tlate` (siehe oben); `step_start` trägt `style`, und bei `takt` zusätzlich `checkMs`, `m`, `r`, `busy`, `lead`, `step`. `op.gtm` (Spielzeitpunkt beim Absender) → `op.at`.
