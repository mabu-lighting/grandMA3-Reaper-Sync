# grandMA3 ⇄ Reaper Sync

Verwandelt MIDI-Noten aus Reaper in Timecode-Events in grandMA3, wahlweise live.

- **Jede Note ist einer Sequenz zugeordnet** (Standard: Note 0 → Sequenz 101, Note 1 → 102 …, pro Note änderbar).
- **Die Velocity bestimmt die Taste**:

  | Velocity | Taste | Note-Start | Note-Ende |
  |---|---|---|---|
  | 1–31   | Go+   | Press | – |
  | 32–63  | Temp  | Press (Temp On) | Release (Temp Off) |
  | 64–95  | Flash | Press (Flash On) | Release (Flash Off) |
  | 96–127 | Top   | Press | – |

  Die Zonen sind frei einstellbar. Swop, Toggle, Go-, On und Off gibt es zusätzlich.
  Pro Note lässt sich die Taste auch fest einstellen, statt sie aus der Velocity zu nehmen.
- **Timecode-Start** wird automatisch aus dem LTC-Generator-Item im Projekt gelesen
  (AMG Reveal: `STARTTIME 10800` → 03:00:00:00) und als *Offset TC Slot* gesetzt.
- Die Tempo-Map, geloopte MIDI-Items, Item-Offsets und gemutete Items und Noten werden berücksichtigt (gemutete Spuren werden standardmäßig mitgenommen, weil MIDI-Spuren für Licht oft stumm sind).

```
Reaper (MA3_ReaperSync.lua)  ──OSC /cmd──▶  grandMA3  Plugin "ReaperSync"
  Noten → Events                 UDP         baut Timecode-XML → Import in Timecode-Pool
```

## Installation

### grandMA3 (Konsole oder onPC)

1. `grandma3/ReaperSync.xml` und `grandma3/ReaperSync.lua` nach `gma3_library/datapools/plugins/` kopieren
   (auf dem USB-Stick bzw. bei onPC auf dem Mac nach `~/MALightingTechnology/gma3_library/datapools/plugins/`,
   dort liegen sie schon).
2. Plugin importieren: `Import Plugin 1 /File "ReaperSync.xml"` (oder Plugin-Pool → Import → *ReaperSync*).
   Den Namen `ReaperSync` beibehalten (oder in Reaper unter „Plugin“ den Namen bzw. die Nummer eintragen).
3. **Menu → In & Out → OSC**:
   - *Enable Input* an
   - eine Zeile: *Port* 8000, *Mode* UDP, *Receive* und **Receive Command = Yes**
4. **Netzwerk muss laufen**: Menu → Network → das Feld *MA-Net Interface* auf die Netzwerkkarte stellen
   (bei onPC auf dem Mac z. B. `en0`). Solange die Station dort „No Cable“/Standalone zeigt, öffnet MA den
   OSC-Port gar nicht (im Test erst danach: Status *IdleMaster*, UDP 8000 offen).
5. Test: `Plugin "ReaperSync"` in die Kommandozeile tippen → `[ReaperSync] Bereit …`.
   Danach in Reaper auf **Test** – dieselbe Meldung muss erneut erscheinen.

### Reaper

1. **Actions → New action → Load ReaScript…** → `reaper/MA3_ReaperSync.lua` (direkt aus diesem Ordner).
2. Optional für den MIDI-Editor: die vier Skripte `MA3 Sync - Noten auf GoPlus/Temp/Flash/Top setzen.lua`
   ebenfalls laden (Section *MIDI Editor*) und auf Shortcuts legen. Sie setzen die markierten Noten auf die
   Mitte der jeweiligen Velocity-Zone.
3. Voraussetzung: **ReaImGui** (ist installiert). Für UDP wird das LuaSocket aus *MA Tools MArkers* mitbenutzt;
   ohne LuaSocket wird über `nc` gesendet (macOS hat das dabei).

## Benutzung

1. `MA3_ReaperSync.lua` starten.
2. **Verbindung**: IP der Konsole (onPC auf demselben Mac: `127.0.0.1`), Port 8000 → **Test**.
3. **Timecode**: Pool-Nummer und Name wählen. TC-Start steht auf *Automatisch* (LTC-Item).
4. **Noten → Sequenzen**: Alle im Projekt gefundenen Noten werden mit Notennamen, Anzahl und Velocity-Bereich
   aufgelistet. Sequenznummer und Taste lassen sich pro Note anpassen, einzelne Noten können deaktiviert werden.
   Die Zuordnung wird im Reaper-Projekt gespeichert.
5. **Jetzt an MA senden** – oder **Live-Sync** einschalten: Jede Änderung im Projekt (Noten verschieben,
   Velocity ändern, Items kopieren …) wird nach 0,25 s an MA geschickt. Gesendet wird nur, wenn sich
   tatsächlich etwas am Ergebnis geändert hat.
6. Ohne Netzwerk: **Datei schreiben** legt `reaper_sync.txt` in `gma3_library` ab. Den Stick an die Konsole,
   dann `Plugin "ReaperSync" "LOAD"`.

Die Vorschau zeigt für jede Sequenz, welche Events mit welchem Timecode entstehen.

### Was im Timecode passiert

- **Timecode existiert schon** (z. B. dein „AMG Reveal“ mit MArkers-Gruppe): Das Plugin sucht pro Sequenz den Track,
  dessen Target diese Sequenz ist – egal in welcher TrackGroup – und ersetzt **nur dessen Cmd-Events**. Alles andere
  bleibt unverändert: andere TrackGroups, Marker-Track, Tracks anderer Sequenzen (z. B. der MArkers-Master), andere
  Subtracks, Track-Namen, Offset, TC-Slot und weitere Timecode-Einstellungen.
  - Sequenzen ohne passenden Track bekommen einen neuen Track in einer TrackGroup **„Reaper“**.
  - Befüllte Tracks erhalten die Notiz `ReaperSync`. Wird eine Note später deaktiviert oder gelöscht, leert der
    nächste Sync diesen Track (der Track selbst bleibt stehen).
  - Weicht der *Offset TC Slot* des Timecodes von Reaper ab, werden die Event-Zeiten entsprechend verschoben
    (mit Hinweis im Command Line History).
- **Timecode existiert nicht**: Er wird angelegt, mit Offset und Dauer aus Reaper und einer TrackGroup „Reaper“
  mit einem Track pro Sequenz.
- Fehlende Sequenzen werden leer angelegt und mit dem Notennamen beschriftet (abschaltbar in
  `ReaperSync.lua` → `CREATE_MISSING_SEQUENCES`).
- Liegt ein Release genau auf dem nächsten Press derselben Sequenz (Noten direkt hintereinander), wird das Release
  um 20 ms vorgezogen, damit MA zuerst loslässt und dann neu drückt. Überlappende Temp/Flash-Noten auf derselben
  Sequenz erzeugen nur ein Release am Ende.

### Plugin-Befehle in MA

| Befehl | Wirkung |
|---|---|
| `Plugin "ReaperSync"` | Status und letzter Sync |
| `Plugin "ReaperSync" "LOAD"` | `gma3_library/reaper_sync.txt` laden |
| `Plugin "ReaperSync" "LOAD /pfad/datei.txt"` | beliebige Datei laden |
| `Plugin "ReaperSync" "REAPPLY"` | letzten Stand neu aufbauen (z. B. nach Umbenennen von Sequenzen) |

## Getestet

- Kernlogik und Plugin gegen eine nachgebaute MA-API: `lua tests/test_core_and_plugin.lua`
- In echtem Reaper 7 mit `AMG Reveal.RPP`: 243 Noten → 9 Sequenzen, 250 Events, TC 03:00:00:00 erkannt;
  UI läuft, Versand über LuaSocket und über nc.
- **In grandMA3 onPC 2.5.1** (leere Test-Show), Reaper → OSC → Plugin:
  - Timecode 101 „AMG Reveal“ mit 9 Tracks / 250 Events gebaut, fehlende Sequenzen angelegt und beschriftet
  - Offset TC Slot 3h00m00, Tracks zeigen auf die Sequenzen
  - Re-Export aus MA: 236× Top On, 7× Temp On, 7× Temp Off (MA nennt sie selbst „Temp(Release)“)
  - Zweiter Sync mit geänderter Zuordnung ersetzt den Inhalt sauber (8 Tracks / 145 Events, eine TrackGroup,
    Timecode-Objekt bleibt erhalten)
  - `LOAD` aus Datei funktioniert ebenso

- **In der echten Show** (onPC 2.5.1.1, AMG Reveal, Kopie von Timecode 2): 13 vorhandene Tracks befüllt, Master-
  und Marker-Track unverändert, keine neue TrackGroup. Verglichen mit einer Live-Aufnahme desselben Songs liegen
  alle Press- und Release-Zeiten im Mittel 0–28 ms, maximal 60 ms daneben (Frame-Raster der Aufnahme).
- Beim Abspielen schalten Temp-Sequenzen beim Note-Start ein und am Note-Ende aus; Top startet den ersten Cue,
  danach laufen die Follow-Cues der Sequenz.

Nicht geprüft: Flash, Go+ und Swop als Token (gleiches Format wie Top/Temp).

Hinweis: Jede OSC-Nachricht erscheint im Command Line History als `OK: Plugin "ReaperSync" …`
(ein Sync = Anzahl Pakete). Das ist normales MA-Verhalten für Befehle über OSC.

Schlägt etwas fehl, steht eine Meldung `[ReaperSync] …` im Command Line History. Das erzeugte XML liegt dann im
MA-Temp-Ordner (`reapersync_timecode.xml`).

## Protokoll (v1)

Jede Nachricht ist ein OSC-Paket `/cmd ,s "Plugin "ReaperSync" "<payload>""`:

```
B|sid|1|tcNo|tcName|offsetSec|durationSec      Sync-Start
T|sid|trackIdx|seqNo|label                     Track (Sequenz)
E|sid|idx,Token,1|0,sec idx,Token,1|0,sec …    Events, max. 400 Zeichen pro Nachricht
C|sid|nTracks|nEvents                          Abschluss – Plugin prüft Vollständigkeit
```

Fehlen Pakete, verwirft das Plugin den Sync und meldet es. Beim nächsten Senden ist wieder alles da.

## Dateien

```
reaper/MA3_ReaperSync.lua        Hauptskript (UI, Projekt lesen, senden)
reaper/ma3sync_core.lua          Logik: Noten → Events, Protokoll, OSC (ohne Reaper-API)
reaper/ma3sync_setvel.lua        Velocity-Helfer für die vier Aktionen
reaper/MA3 Sync - Noten auf … setzen.lua
grandma3/ReaperSync.xml|.lua     grandMA3-Plugin
tests/                           Tests
```
