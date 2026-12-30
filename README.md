# MA3 Timecode Sync

Timecode-Workflow zwischen Reaper und grandMA3:

- **Main-Sequenz aus Markern:** Jeder Reaper-Marker wird ein Cue (Name = Marker-Name). Im Timecode setzt ein
  Main-Track pro Marker ein Go+ (oder Goto) mit fester Cue-Destination.
- **Bumps aus MIDI:** Jede Notennummer gehört zu einer Sequenz. Am Note-Start drückt das Tool die *Press*-Action, am
  Note-Ende folgt die *Unpress*-Action:

  | | Note-Start (Press) | Note-Ende (Unpress, Standard) |
  |---|---|---|
  | Top, Go+, Go-, Goto (mit Ziel-Cue), On, Off, Toggle, Pause, Kill | Press | – |
  | Temp, Flash, Swop, Black | Press | Loslassen (Release) |

  Die Unpress-Action lässt sich frei wählen: *–* (nichts), *Loslassen* oder ein anderer Trigger, z. B. Press *Top* und
  Unpress *Go+*, oder Press *Goto* Cue 1 und Unpress *Goto* Cue 2. Ändert jemand die Action eines Events in MA, zeigt
  das Tool die Abweichung: *Übernehmen* oder *In MA* schreiben, auch für alle auf einmal.

- **Eigene Verbindung:** Reaper und MA sprechen über einen eigenen UDP-Socket (JSON), nicht über OSC.
  MA bestätigt jeden Sync, fehlende Pakete werden nachgefordert, und Reaper bekommt die Sequenz- und Timecode-Namen
  aus der Show zur Auswahl.
- **Live:** Jede Änderung in Reaper (Marker, Noten, Zuordnung) ist nach etwa einer halben Sekunde in MA.
- **Follow-Cues:** Ein Marker „Hit++“ wird Cue „Hit“ (z. B. 11) plus Follow-Cue „++Hit“ direkt dahinter (11.1;
  ist 11.1 belegt 11.01, dann 11.001 – immer vor dem nächsten Cue). Verliert der Marker das „++“, bleibt der
  Follow-Cue in MA stehen, und Reaper fragt nach: *Löschen* löscht ihn in MA, *Behalten* lässt ihn stehen
  (bis der Marker wieder „++“ bekommt und erneut verliert).
  Der Schalter **Follow-Cue für alle Marker anlegen** (Tab *Einstellungen*, pro Song, Standard aus) behandelt jeden
  Marker so, als stünde „++“ am Ende. Schaltet man ihn wieder aus, fragt Reaper einmal für alle Follow-Cues in MA:
  *Alle löschen* oder *Alle behalten*.
- **Cue-Zeiten:** Steuerbefehle im Markernamen, Reihenfolge beliebig: `/f` Cue Fade, `/d` Cue Delay, `++` Follow-Cue.
  Einheit `b` = Beats, `t` = Takte, `s` oder keine = Sekunden (Komma oder Punkt). Beispiel: „more /f3t /d2b ++“ ergibt
  Cue „more“ mit Fade 3 Takte, Delay 2 Beats und Follow-Cue; „/f2,6“ sind 2,6 Sekunden. Jeder Befehl ist ein eigenes
  Wort (davor ein Leerzeichen oder der Anfang des Namens). Die ältere Schreibweise mit `=` („/f=3t“) gilt weiter.
  Beats und Takte rechnet Reaper mit Tempo und Taktart an der Stelle des Markers in Sekunden um (6/8: ein Beat ist eine
  Achtel). Fade und Delay lassen sich auch in der Tabelle im Tab *Main* eintragen; das Tool schreibt sie in den
  Markernamen. Ändert jemand eine Zeit in MA, zeigt das Tool die Abweichung: *Übernehmen* oder *In Cue* schreiben.
- **Art-Net-Timecode:** Reaper sendet beim Abspielen Art-Net-Timecode (OpTimeCode) und – optional – im Stopp jede
  Cursor-Position, sodass MA beim Springen in der Timeline mitgeht.
- **Pro Song-Projekt:** Timecode, Main-Sequenz, Bumps, Live und Bildrate werden im jeweiligen Reaper-Projekt gespeichert;
  beim Wechsel zwischen Songs (Projekt-Tabs oder Öffnen) lädt das Skript automatisch die passenden Einstellungen.
- **Projekt-ID und Schutz:** Jedes Projekt hat eine eindeutige ID, die in seinen MA-Objekten hinterlegt ist. Ein Projekt
  kann die Objekte eines anderen nicht verändern, außer man übernimmt sie ausdrücklich.
- **Namen:** Aus dem Projektnamen „Opening“ werden Timecode „Opening“, „Main - Opening“ und „Clap - Opening“; der
  Projektname steht immer hinten.
- **Tag:** Pro Projekt optional ein Tag (z. B. „Opening“), den jede Sequenz des Projekts in MA bekommt.

```
Reaper  MA3_TimecodeSync.lua  ──UDP 9300 (JSON)──▶  grandMA3  Plugin "ReaperSync"
        Marker, Noten, GUI     ◀── Status, Listen ──  Cues, Timecode-Tracks
```

## Installation

### grandMA3 (Konsole oder onPC, getestet mit 2.5.1)

1. `grandma3/ReaperSync.xml` und `grandma3/ReaperSync.lua` nach `gma3_library/datapools/plugins/` kopieren
   (onPC auf dem Mac: `~/MALightingTechnology/gma3_library/datapools/plugins/`; dort liegen sie schon).
   Für die Konsole geht das aus Reaper: Tab **Einstellungen**, *grandMA3-Plugin*:
   - **Auf USB-Stick speichern** schreibt beide Dateien auf den eingesteckten Stick, in
     `grandMA3/gma3_library/datapools/plugins`. Ein Stick zählt, wenn er auf der Hauptebene den Ordner `grandMA3` hat
     (MA legt ihn an). Bei mehreren Sticks fragt das Fenster nach. macOS fragt beim ersten Mal, ob REAPER auf den Stick
     zugreifen darf.
   - **Speichern unter …** öffnet die Ordner-Auswahl. Auf der Hauptebene eines Laufwerks oder in einem MA-Ordner kommt
     das Plugin in den Plugin-Ordner von MA (er wird angelegt), sonst direkt in den gewählten Ordner.
2. In MA importieren: `Import Plugin <Nr> /File "ReaperSync.xml"`
3. `Plugin "ReaperSync"` öffnet den **Netzwerk-Dialog** (eigenes MA-Fenster):
   - **Status:** läuft/gestoppt, gebundene Adresse, letzter Kontakt von Reaper. Aktualisiert sich live.
   - **Interface:** antippen; „Alle Interfaces“ (0.0.0.0), die gefundenen Netzwerk-Adressen oder
     „Nur dieser Rechner“ (127.0.0.1)
   - **Eigene IP (optional):** überschreibt die Auswahl, falls ein Interface nicht in der Liste auftaucht
   - **Port:** Standard 9300
   - **Nur von Reaper-IP (optional):** dann nimmt MA nur Pakete von diesem Rechner an
   - **Schlüssel (optional, 8 bis 64 Zeichen):** gemeinsamer Schlüssel mit Reaper, siehe *Sicherheit und Betrieb*
   - Buttons: *Server starten* / *Nur speichern* bzw. bei laufendem Server *Übernehmen* (bindet sofort neu, ohne
     Neustart) und *Server stoppen*. Fehleingaben werden im Dialog angezeigt; er bleibt dabei offen.

   Die Einstellungen werden in der Show gespeichert (Show-Variablen `ReaperSync_*`). Ist eine neue Adresse belegt,
   bleibt der Server auf der alten, und die alte Einstellung bleibt gespeichert. Lässt sich das eigene Fenster auf einer
   MA-Version nicht aufbauen, erscheint dieselbe Abfrage als MessageBox.

   - **Reaper-Macros:** legt drei Macros an, mit denen MA Reaper fernsteuert:
     *Reaper Play/Pause* (Transport: Play/pause), *Reaper vor* (Fast forward a little bit) und
     *Reaper zurück* (Rewind a little bit). Sie landen im ersten freien Dreierblock des Macro-Pools; gleichnamige
     Macros werden aktualisiert statt doppelt angelegt. Die Befehle gehen an den Reaper-Rechner, der sich zuletzt
     gemeldet hat (das Reaper-Skript muss laufen und verbunden sein).

   Ohne Dialog: `Plugin "ReaperSync" "START"` (z. B. im Startup-Macro), `Plugin "ReaperSync" "STOP"`,
   `Plugin "ReaperSync" "MACROS"` und die Transport-Befehle `"REAPER PLAYPAUSE"`, `"REAPER FORWARD"`, `"REAPER BACK"`.
   Nach einem Show-Load muss der Server neu gestartet werden.
4. **Plugin aktualisieren:** erst `Plugin "ReaperSync" "STOP"`, dann neu importieren.
   Wird eine neue Version importiert, während der Server läuft, hinterlässt MA ein totes Plugin-Objekt: Aufrufe
   bewirken nichts mehr bzw. melden „no reference to main function found“. Dann hilft `Delete Plugin <Nr>` und
   neu importieren. Ab Plugin 2.1.0 beendet sich der alte Server in diesem Fall selbst und gibt den Port frei;
   vorher blieb der Port bis zum Neustart von onPC/Konsole belegt.
5. **onPC:** Unter Menu → Network muss das *MA-Net Interface* gesetzt sein, sonst gibt MA keine Netzwerk-Ports frei.

### Reaper (Mac-Installer)

1. Installiere **ReaImGui** über ReaPack (Extensions → ReaPack → Browse packages → „ReaImGui“).
2. Beende REAPER.
3. Öffne `dist/MA3-Timecode-Sync-<Version>.pkg`.
   - Das Paket ist nicht signiert. Meldet macOS „nicht verifizierter Entwickler“, öffne *Systemeinstellungen →
     Datenschutz & Sicherheit* und klicke **Dennoch öffnen**.
4. Folge dem Installer. Er braucht kein Administrator-Passwort und installiert nur für den angemeldeten Benutzer:
   - Script, Module und **LuaSocket** (Universal-Build für Intel und Apple Silicon) nach
     `~/Library/Application Support/REAPER/Scripts/grandMA3 TimecodeTools/`
   - das grandMA3-Plugin neben das Script (für *Auf USB-Stick speichern*)
   - das grandMA3-Plugin und dieses README nach `~/Library/Application Support/MA3 Timecode Sync/`
   - bei vorhandenem grandMA3 onPC zusätzlich das Plugin nach `~/MALightingTechnology/gma3_library/datapools/plugins/`
   - die REAPER-Aktion „Custom: MA3_TimecodeSync.lua“ (nur wenn REAPER beendet ist; vorher Sicherung von
     `reaper-kb.ini`)
5. Starte REAPER und die Aktion. Fehlt sie, lade das Script über **Actions → New action → Load ReaScript…**.

Das Protokoll steht in `~/Library/Application Support/MA3 Timecode Sync/install.log`.
Den Installer baut `installer/build_pkg.sh` neu (Version aus dem Plugin).

**Ohne Installer:** Script über **Load ReaScript…** laden. LuaSocket sucht das Script in dieser Reihenfolge:
`lib/` neben dem Script, *MA Tools MArkers* (`Scripts/MArkers/v7/requirements`), ReaPack-Paket „Mavriq Lua Sockets“
(`Scripts/Mavriq ReaScript Repository/Various/Mavriq-Lua-Sockets/`).

## Benutzung

Das Fenster hat drei Tabs: **Main** (Marker), **Bumps** (Noten) und **Einstellungen**. Die Einstellungen stehen in zwei
Gruppen: *Dieser Song* (Timecode, Marker und Noten, Executors in MA, Namen in MA; im Reaper-Projekt gespeichert) und
*Alle Songs* (Art-Net Timecode, grandMA3-Plugin, Fenster; auf diesem Mac gespeichert).

0. **Projekt** oben eintragen, z. B. „Opening“. Vorbelegt ist der Dateiname. Neue Projekte haben keinen
   Ziel-Timecode und Live aus; gesendet wird erst, wenn ein Timecode gewählt ist.
1. Verbindungsanzeige oben rechts anklicken und die IP der Konsole eintragen (onPC auf demselben Rechner: `127.0.0.1`).
   Sobald das Plugin läuft, steht dort „MA · <Show>“.
2. **Timecode** wählen: aus der MA-Liste per Suche, oder eine freie Nummer eintippen (dann wird er angelegt).
   Schneller mit **Song-Nr.** unter der Timecode-Zeile (nur sichtbar, solange ein Ziel fehlt): Die Nummer füllt alle
   leeren Ziele nach dem Schema Song n → TC n, Main-Sequenz n·100+1, Bumps ab n·100+2 (nach Tonhöhe), Page n+10.
   Beispiel Song 13: TC 13, Main 1301, Bumps 1302…, Page 23. Gesetzte Ziele bleiben. Die Vorschau zeigt vorher,
   welche Nummern in MA schon zu einem anderen Projekt gehören. Kommen später Noten dazu, füllt **Eintragen** sie.
   Im Tab **Einstellungen** unter *Dieser Song*:
   - **Startzeit:** *Automatisch* (LTC-Item oder Projekt-Offset) oder *Manuell*
   - **Bildrate** des Art-Net Timecodes: *Auto* (aus dem LTC-Item bzw. Projekt) oder fest 24 / 25 / 29,97 DF / 30
   - **TC-Slot:** *Unverändert* (MA-Einstellung bleibt), *Internal*, *Selected* oder *Slot 1–16*
   - **Offset:** *Unverändert*, *Startzeit* (TC-Start aus Reaper: LTC-Item, Projekt-Offset oder manuelle Startzeit)
     oder *Eigener* (hh:mm:ss:ff). Weicht der Offset in MA vom TC-Start in Reaper ab, werden die Event-Zeiten passend
     verschoben. Die Sync-Meldung nennt den gesetzten Slot und Offset; ließ sich etwas nicht setzen, gibt es einen Hinweis.
   - **Executors in MA:** *Page* (0 = aus) und *Wing* (1–6). Darunter steht, wohin Main und Bumps kommen.
     **Bei jedem Sync zuweisen** (Standard aus): Aus ändert ein normaler Sync keine Executors. Der Button
     **Sync + Executors** sendet dann einen Sync und legt Main und Bumps auf die Page. An: jeder Sync weist zu.
3. **Main** (Tab): Sequenz wählen (vorhanden oder neue Nummer) und Trigger Go+ oder Goto.
   **Fade** ist der Standard für jeden Main-Cue: *Unverändert* (MA behält seine Zeiten, nur Marker mit `/f` oder `/d`
   setzen Zeiten) oder ein Wert in *Sekunden*, *Beats* oder *Takte*; das Delay ist dann 0. Marker mit `/f` oder `/d`
   haben eigene Zeiten.
   **Tabelle:** Der *Marker*-Name ist ein Eingabefeld: Klicken, ändern, Enter benennt den Marker in REAPER um; Befehle
   wie `/f2b` und `++` bleiben dabei im Marker. Die Spalten *Fade* und *Delay* sind ebenfalls Eingabefelder. Eine Eingabe wie `2b`, `1t` oder `2,6` (Sekunden)
   schreibt `/f…` bzw. `/d…` in den Markernamen (ein Undo-Schritt in REAPER). Ein leeres Feld entfernt die eigene Zeit,
   dann gilt der Standard. Ohne eigene Zeit steht der Standard grau im Feld, bei *Unverändert* der Wert aus MA. Neben
   Beats und Takten stehen die Sekunden. Die Spalte *Cue* zeigt die Cue-Nummer aus MA (mit Follow-Cue).
   Die Spaltenbreiten lassen sich mit der Maus an den Trennlinien ziehen; ReaImGui merkt sie sich. Rechtsklick auf die
   Kopfzeile bietet „Size column to fit“ und „Reset“. Die Eingabefelder werden mit ihrer Spalte breiter.
   **Änderung in MA:** Das Tool fragt MA alle 2 s nach den Zeiten der Main-Cues. Hat jemand Fade oder Delay eines Cues in
   MA geändert, steht der Wert aus MA orange in der Tabelle („MA 3,00 s“), und der Sync überschreibt ihn nicht. In der
   Zeile: **Übernehmen** schreibt den Wert aus MA in Sekunden in den Marker; **In Cue** schreibt den Wert aus Reaper in
   den Cue. Für alle Cues zugleich stehen dieselben Buttons unter der Statuszeile.
   **Fahnen** (Schalter neben *Fade*, Standard an) zeigt Fade und Delay auch in der Zeitleiste: als Regionen in einer
   eigenen Ruler-Lane „MA3 Fades“. Das Delay beginnt am Marker (dunkelgrau), der Fade folgt danach (türkis bei eigenen
   Zeiten, grau beim Standard). Die Lane ist gesperrt, damit man die Fahnen nicht versehentlich verschiebt. Das Script
   gleicht sie bei jeder Änderung mit den Markern ab; andere Lanes, Marker und Regionen bleiben unberührt. Ist das Lineal
   zu niedrig, klappt REAPER die Lanes zusammen: das Lineal dann höher ziehen. Schalter aus: Lane leer und versteckt.
   Hinweise: Die Fahnen sind echte Regionen im Projekt. Sie bekommen Regionsnummern und erscheinen im Region/Marker
   Manager; beim Rendern mit *All project regions* würden sie mitgerendert. Braucht REAPER mit Ruler-Lanes (7.79 geprüft).
4. **Bumps** (Tab): Pro Note die Sequenz wählen (Suche nach MA-Name oder Nummer). Ganz oben in der Liste steht der
   Vorschlag **Auto**: die nächste freie Nummer im Hunderterblock des Songs. Beispiel: Main 1501, Bumps 1502–1504 →
   1505; ist 1505 in MA schon belegt, 1506. Ohne die Liste aus MA zählen nur die Nummern dieses Songs. Dann **Press** (Note-Start) und
   **Unpress** (Note-Ende). Bei Goto steht daneben die Ziel-Cue-Nummer, für Press und Unpress getrennt. Unpress ohne
   eigene Wahl: *Loslassen* bei Temp, Flash, Swop und Black, sonst *–*. Noten ohne Sequenz oder Press werden ignoriert.
   **Änderung in MA:** Das Tool fragt MA alle 2 s nach den Events der Bump-Tracks. Hat jemand im Timecode die Action
   von Events geändert (z. B. aus „Temp(Release)“ ein Go+ gemacht), steht die Action aus MA orange unter der Auswahl
   („MA Go+“), und der Sync überschreibt sie nicht. **Übernehmen** schreibt sie in den Bump, **In MA** schreibt die
   Action aus Reaper in den Timecode. Ist nur ein Teil der Events geändert, steht die Zahl dabei („MA Go+ (3 von 12)“);
   *Übernehmen* gilt dann für alle Noten. Unter der Statuszeile stehen **Alle übernehmen** und **Alle aus Reaper
   schreiben**: Sie gelten für alle Bumps und für alle Cues mit geändertem Fade/Delay zugleich.
   Grenzen: Das Tool erkennt geänderte Actions von Events, die es selbst geschrieben hat, über deren Zeit. In MA neu
   angelegte oder gelöschte Events erkennt es nicht; der nächste Sync schreibt die Events aus Reaper. Eine Action, die
   Reaper nicht kennt (z. B. Learn), steht als Abweichung da, lässt sich aber nicht übernehmen.
5. **Sync** klicken oder **Live** einschalten. Die Statuszeile darunter zeigt, ob MA aktuell ist; die volle Meldung des
   letzten Syncs erscheint beim Darüberfahren.

**Fenster beim Start von REAPER wieder öffnen:** Im Tab **Einstellungen** unter *Fenster* den Schalter **Dieses
Fenster beim Start von REAPER wieder öffnen** einschalten. War das Fenster beim Beenden von REAPER offen, öffnet es sich beim nächsten Start
wieder; wurde es vorher geschlossen, bleibt es zu. Dafür trägt das Script oben in `Scripts/__startup.lua` (REAPER führt
diese Datei beim Start aus) einen eigenen Abschnitt ein; andere Zeilen der Datei bleiben unverändert. Schalter aus
entfernt den Abschnitt. Position, Größe und Andocken des Fensters merkt sich ReaImGui. Der Schalter braucht das Script
als Aktion (Aktionsliste oder Installer).

Alle Song-Einstellungen werden im Reaper-Projekt gespeichert (Projekt speichern nicht vergessen). IP/Port der MA-Verbindung und die Art-Net-Ziele gelten global für alle Songs.

### Tag

Im Tab **Einstellungen** unter *Namen in MA* einen Tag eintragen (oder mit „= Projektname“ übernehmen). Beim
nächsten Sync legt das Plugin den Tag im Tag-Pool an, falls es ihn noch nicht gibt, und weist ihn der Main-Sequenz und
allen Bump-Sequenzen des Projekts zu. Andere Tags an den Sequenzen bleiben. Wird der Tag geändert oder geleert, entfernt
das Plugin den bisherigen Projekt-Tag von diesen Sequenzen; bei einer Übernahme durch ein anderes Projekt ersetzt dessen
Tag den alten. Der Tag selbst bleibt im Tag-Pool stehen.

### Mehrere Projekte und Tabs

- Es läuft **eine** Skript-Instanz, sie folgt dem aktiven Tab. Hintergrund-Tabs senden nichts, ein reiner Tab-Wechsel
  sendet ebenfalls nichts. Live ist pro Projekt gespeichert und kann also je Tab anders stehen.
- **Fremde Ziele:** Zeigt ein Projekt auf einen Timecode oder eine Sequenz eines anderen Projekts, lehnt das Plugin den
  ganzen Sync ab und ändert nichts, z. B. „Timecode 1 gehört zu Opening“. Live geht dabei aus. Der Button
  **Für „Projekt“ übernehmen** ändert den Besitzer ausdrücklich. Tracks des alten Besitzers im Timecode bleiben stehen.
- Auch ein Timecode mit Events oder eine Main-Sequenz mit Cues, die noch keinem Projekt gehören, werden erst nach dieser
  Übernahme beschrieben. Eine Main-Sequenz, deren Cues schon zu den Markern dieses Projekts gehören, läuft ohne Rückfrage
  durch; das gilt auch für Bump-Sequenzen ohne Besitzer.
- **Eine Bump-Sequenz gehört genau einem Projekt.** Sollen zwei Songs dieselbe Sequenz nutzen, wechselt sie mit jeder
  Übernahme den Besitzer.
- **Ältere Projekte** ohne ID melden „Einstellungen prüfen“ und senden nichts, bis **Einstellungen stimmen** geklickt ist.
- **Kopien:** Liegt die Datei woanders als beim letzten Speichern („Speichern unter“, Finder-Kopie, verschoben), fragt das
  Skript: **Neuer Song** (neue ID, keine Ziele, Bump-Trigger bleiben als Vorlage) oder **Dasselbe Projekt**.
- **Unlesbare Einstellungen** (beschädigter Projekttext) melden „Einstellungen unlesbar“ und senden nichts. Das Skript
  überschreibt den alten Text erst nach **Neu einrichten** (wie ein neuer Song).

### Art-Net-Timecode

Oben mit dem Schalter **Art-Net TC** einschalten. Die Zeile darunter zeigt die Uhr und das Ziel; sie ist immer da, damit
der Schalter nicht wandert.
Im Tab **Einstellungen** unter *Art-Net Timecode* (die Bildrate steht beim Song unter *Timecode*):
- **Ziel** (Port 6454):
  - *MA-IP:* die IP aus der Verbindung
  - *Broadcast:* nur den **Netzwerkadapter** wählen (Name wie in den Systemeinstellungen, dazu seine IP). Die
    Broadcast-Adresse folgt aus dem Adapter, und die Pakete gehen über ihn hinaus. Bekommt er eine neue IP, gilt die
    neue Adresse. Fehlt er, meldet das Fenster „nicht verbunden“ und sendet nichts, auch nicht über einen anderen
    Adapter. Gibt es nur einen Adapter oder passt einer zur Broadcast-Adresse aus Version 4.10, ist er vorgewählt.
  - *Eigene IP:* eine Adresse von Hand
- **Stream ID:** 0 bis 255, Standard 0 (Master-Stream). Steht in jedem Paket in Byte 13 (Art-Net 4, Revision DK).
  Gilt für diesen Rechner, wie das Ziel. Senden mehrere Rechner Timecode an ein MA, braucht jeder eine eigene Stream ID.
- **Im Stopp die Cursor-Position senden:** Jede Cursor-Bewegung im Stopp wird als einzelnes Timecode-Paket gesendet
- Zeit = Reaper-Position + TC-Start (LTC-Item, Projekt-Offset oder manuell). Beim Abspielen geht ein Paket pro Frame
  raus, zusätzlich jede Sekunde ein Lebenszeichen.

In MA (ab 2.4) den Empfang so einrichten (Menü *DMX Protocols* → *Art-Net*):
1. Das richtige Interface wählen und **Enable Input** einschalten.
2. Im Tab **Timecode** eine Zeile mit *Enabled* = Yes und *Mode* = Input anlegen.
3. In dieser Zeile **Stream ID** auf denselben Wert wie in Reaper stellen und den **Timecode Slot** wählen.
4. Den Timecode diesem TC-Slot zuweisen (im Script: *Einstellungen* → *Timecode* → *TC-Slot*).

MA verwirft Art-Net-Timecode mit einer anderen Stream ID.

## Was in MA passiert

**Timecode**
- Gibt es ihn schon, sucht das Plugin pro Sequenz den Track, dessen Target diese Sequenz ist (in beliebiger
  TrackGroup), und ersetzt nur dessen Cmd-Events. Andere TrackGroups, Tracks, Subtracks, Marker, Namen und alle
  Timecode-Einstellungen bleiben unverändert.
- Sequenzen ohne passenden Track bekommen einen neuen Track in der TrackGroup „Reaper“.
- Gibt es den Timecode noch nicht, wird er mit Offset (TC-Start aus dem LTC-Item in Reaper) und Dauer angelegt.
  Alle anderen Einstellungen kommen aus den eigenen MA-Vorgaben (*Preferences and Timing* → *Timecodes*: Auto Stop,
  Switch Off, Loop, Anzeige …). Das Plugin setzt nur Name, Offset, Dauer und, wenn eingestellt, den TC-Slot.
- Weicht der *Offset TC Slot* eines vorhandenen Timecodes von Reaper ab, werden die Zeiten passend verschoben
  (mit Hinweis).
- Fällt eine Sequenz aus der Zuordnung, wird ihr Track beim nächsten Sync geleert, aber nur, wenn der Track die
  Projekt-ID dieses Projekts trägt; der Track selbst bleibt stehen. Tracks älterer Versionen (Notiz `ReaperSync` ohne
  ID) werden nie automatisch geleert, weil sie zu jedem Projekt gehören können.
- Gibt es für eine Sequenz einen eigenen Track und zusätzlich einen von Hand angelegten, wird nur der eigene befüllt.

**Executors** (nur mit *Page* unter *Einstellungen* → *Executors in MA*, bei *Sync + Executors* oder mit *Bei jedem Sync zuweisen*)
- Die Main-Sequenz liegt auf Executor 201 der Page, zwei hoch (belegt auch 301). Die Bumps liegen ab 101 nebeneinander,
  in der Reihenfolge ihrer Sequenznummern. Wing 2 beginnt bei 216/116, Wing 3 bei 231/131 usw. (15 Spalten je Wing).
- Die Taste jedes Bumps bekommt seine Press-Action aus Reaper (Temp, Top, Flash, On, Off, Toggle, Go+, Go-, Goto, Black,
  Pause, Kill; Swop heißt in MA *Swap*). Gibt es die Page noch nicht, legt das Plugin sie an.
- Die Page bekommt den Projektnamen, wenn darauf nur Sequenzen dieses Projekts liegen und sie noch den Namen von MA trägt
  („Page 23“). Einen Namen von Hand ändert nur *Alle Namen neu setzen*. Eine Page mit fremden Executors behält ihren Namen.
- Belegt ein fremdes Objekt einen Platz (auch durch einen breiten oder hohen Executor daneben), bleibt es unverändert.
  Der Bump fehlt dann, die anderen rücken nicht nach, und die Sync-Meldung nennt den Executor. Ist 301 belegt, bleibt
  Main einfach hoch.
- Executors dieses Projekts auf 201 und in der Reihe 1xx ab dem Wing, die nicht mehr gebraucht werden, löst das Plugin
  (die Sequenz bleibt). Andere Executors, andere Pages und ein früherer Wing bleiben, wie sie sind.

**Besitz und Namen**
- Timecode, Sequenzen und Tracks tragen in der Notiz `[ReaperSync:<ID>|<Projekt>|<Name>|<Tag>]`. Eigener Notiztext
  bleibt daneben erhalten. Die Zeile nicht von Hand ändern, sie ist der Schutz.
- MA entfernt beim Benennen still die Zeichen `. ; * , \ | { } & $ ? ~` (aus „Hit 1.5“ wird „Hit 15“). Das Plugin
  bereinigt Namen vorher genauso, damit sie nicht bei jedem Sync erneut gesetzt werden.
- Ein Objekt wird nur umbenannt, solange es den MA-Standardnamen, den früheren reinen Notennamen oder den zuletzt vom
  Projekt vergebenen Namen trägt. So zieht beim Umbenennen des Projekts alles mit, und von Hand vergebene Namen bleiben.
  **Alle Namen neu setzen** (Einstellungen) überschreibt auch diese.
- Ist ein Name in MA schon vergeben, macht MA ihn eindeutig („Laser#2“); die Sync-Meldung weist einmal darauf hin.
  Danach bleibt der Name so, bis **Alle Namen neu setzen** es erneut versucht.
- Beim Umstieg auf das Schema „Name - Projekt“ (Plugin 3.1) ziehen die vom Plugin vergebenen Namen beim nächsten Sync
  von selbst um, z. B. „Opening - Main“ → „Main - Opening“.

**Main-Sequenz**
- Jeder Cue trägt in der ersten Zeile seiner Notiz `RS:<Marker-ID> G<GUID>` und ist so dauerhaft an seinen
  Reaper-Marker gekoppelt. `G` ist die GUID des Cues selbst (die seines Cue-Teils 0, wie im Export). Ab der zweiten
  Zeile ist Platz für eigenen Text: Das Plugin liest ihn nicht und lässt ihn unverändert.
  - Marker **umbenannt** → derselbe Cue wird umbenannt.
  - Marker **verschoben** → nur das Timecode-Event wandert, der Cue bleibt.
  - Marker **neu** → neuer Cue an der passenden Stelle, ohne andere umzunummerieren (z. B. 1.1 zwischen 1 und 2).
  - Marker **gelöscht** → der Cue bleibt stehen (er könnte programmiert sein) und wird als „verwaist“ gemeldet.
  - Reaper merkt sich je Marker die GUID seines Cues (aus der Meldung von MA, im Projekt gespeichert) und sendet sie
    mit. Das Plugin sucht den Cue zuerst über diese GUID, dann über die Notiz.
  - Cue in MA **auf einen vorhandenen Cue kopiert** (`Copy Cue 5 At Cue 8`, *Overwrite*) → MA überschreibt Name und
    Notiz von Cue 8, die GUID bleibt. Das Plugin findet Cue 8 über die GUID aus Reaper wieder für seinen Marker,
    schreibt die Verknüpfung neu und gibt ihm den Markernamen zurück. Ohne GUID in Reaper (vor 4.10.3) verlor der
    Marker seinen Cue und bekam einen neuen, leeren Cue.
  - Cue in MA **auf eine freie Nummer kopiert** (`Copy Cue`) → MA kopiert die Notiz mit, gibt der Kopie aber eine neue
    GUID. Es gilt der Cue, dessen eigene GUID in der Notiz steht. Die Kopie verliert beim nächsten Sync die erste Zeile ihrer Notiz und
    bleibt sonst unverändert; ein Hinweis nennt sie. Ist das Original gelöscht, übernimmt die Kopie den Marker.
  - Cue in MA **verschoben** (`Move Cue`) → die GUID bleibt, der Cue bleibt am Marker.
  - Notiz ohne GUID (von Plugin-Versionen vor 4.10.2) → es gilt der Cue, der zur Reihenfolge der Marker passt: die
    kleinste Nummer über dem Cue des Markers davor. Danach schreibt das Plugin die GUID in die Notiz.
    Bis 4.10.0 galt die Kopie mit der höheren Nummer: Der Timecode feuerte dann z. B. Cue 25 statt Cue 14.
- Cues werden per Lua angelegt, nicht per `Store`. Ein gefüllter Programmer wird also nie in einen Cue gespeichert.
- Neue Sequenzen werden ebenfalls nur per Lua leer angelegt, nie per `Store`. Klappt das nicht, gibt es einen Hinweis.
  Eine Bump-Sequenz heißt „Note - Projekt“ mit dem Notennamen aus dem Skript (Reaper-Notenname, z. B.
  „Boom1-3 - Opening“). Die Sync-Meldung nennt benannte Objekte.
- **Follow-Cues:** Marker „Name++“ → Cue „Name“ + Follow-Cue „++Name“ (Trigger *Follow*), Nummer: Cue + 0.1, sonst
  + 0.01, sonst + 0.001 – frei und vor dem nächsten Cue. Der Follow-Cue ist über die Notiz `RS:<Marker-ID>+F G<GUID>`
  gekoppelt; Umbenennen ändert auch ihn. Fällt das „++“ weg, bleibt er stehen (verwaist). Im Timecode feuert nur der
  Haupt-Cue; der Follow-Cue läuft automatisch danach.
- **Cue-Zeiten:** Fade und Delay gelten für In und Out (`Set Sequence … Cue … Property "CueFade" …`, ebenso
  `"CueDelay"`, ein Befehl je Zeit: MA übernimmt nur das erste Paar eines `Set … Property`).
  Follow-Cues bekommen keine Zeiten aus Reaper. „CueFade x“ setzt `CueInFade` = x und `CueOutFade` = „CueTiming“ (Out
  folgt In), „CueDelay“ ebenso (MA-Systemtest `time_key_auto`, an der Konsole bestätigt). Eine Zeit gilt als gleich,
  wenn In = x ist und Out „CueTiming“ oder ebenfalls x. Eine Warnung nennt die Werte, die MA meldet, wenn MA nicht setzt.
- **Wer hat geändert?** Die Cue-Notiz merkt sich die zuletzt geschriebenen Zeiten: `RS:<Marker-ID> G<GUID> F2.5 D0`. Je Zeit
  entscheidet `protocol.time_action` (Plugin und Script gleich):
  - Wert in MA = Wert aus Reaper: nichts senden, Notiz nachziehen (auch nach *Übernehmen*).
  - Wert in MA = Notiz (nur Reaper hat geändert) oder keine Notiz (neuer Cue, ältere Version): Reaper schreibt.
  - Wert in MA ≠ Notiz (in MA geändert, auch wenn Reaper ebenfalls geändert hat): bleibt stehen, Reaper zeigt die
    Abweichung. *In Cue* sendet den Sync mit `force_times` und schreibt trotzdem.
  Die Sync-Meldung zählt solche Cues („1 Cue in MA geändert, nicht überschrieben“).
- **Bump-Actions:** Jedes Event hat eine Rolle: Press oder Unpress einer Note („60p“, „60u“). MA kann am Event nichts
  speichern (gemessen: die Note eines CmdEvents bleibt leer, der Name folgt dem Token). Darum ordnet
  `protocol.match_events` die Events in MA über ihre Zeit (±2 ms) den Events aus Reaper zu. Die Track-Notiz merkt sich
  die zuletzt geschriebene Action je Rolle: `[ReaperSync-Act:60p=Temp;60u=Temp~]` (`~` = Release, „Goto 2“ mit
  Ziel-Cue). Dann gilt dieselbe Regel wie bei den Cue-Zeiten (`protocol.action_state`); ein Track ohne diese Notiz
  (vor 4.10.0) zählt jede Abweichung als Änderung in MA. Bei einer Änderung in MA behält jedes Event mit Gegenstück
  seine Action aus MA, neue Events bekommen die häufigste geänderte. *In MA* sendet `force_bumps`.
- Marker, deren Name mit `#` beginnt, werden ignoriert (abschaltbar).

## Getestet (grandMA3 onPC 2.5.1, Reaper 7.79)

- Unit-Tests: `lua tests/run.lua` (1085 Checks), einzeln z. B. `lua tests/run.lua plugin_test` (jede Datei läuft auch
  allein). Ein Test soll bei einer Regression scheitern und nur dann: geprüft werden Fakten (Werte in MA, Zahl der
  Schreibvorgänge, Nummern und IDs in Hinweisen), nicht Sätze oder interne Notizen.
  - `core_test`: Marker, Follow-Marker, Steuerbefehle /f /d, Beats und Takte je Tempo, Bumps, Ziele aus der
    Song-Nummer, nächste freie Bump-Sequenz, Follow für alle Marker, Press und Unpress je Note (Rollen, Ziel-Cues, Reihenfolge bei gleicher Zeit), Sync-Dokument (besteht die Prüfung des Plugins), Executor-Aufteilung je Wing, Zeiten aus der Tabelle in den Markernamen schreiben und wieder lesen
  - `artnet_test`: Art-Net-Paket, Stream ID, Ziel, Netzwerkadapter (aus der Ausgabe von `ifconfig` und `networksetup`;
    Wahl, neue IP, Adapter fehlt, Socket je Adapter), Timecode-Rechnung (`tc.lua`): 24/25/30 fps, 29,97 Drop-Frame,
    gebrochene Bildraten aus Reaper; Sender (Fehler verschwindet beim Ausschalten und bei neuem Ziel; ohne LuaSocket
    nur Anzeige, den Hinweis gibt `net.offline`)
  - `field_test`: Eingabefelder gelten erst beim Verlassen (halb getippte Zahl kommt nie an), abgelehnte Eingabe
    verschwindet, Eingabe über einen Projektwechsel hinweg gilt nicht
  - `protocol_test`: SHA-256/HMAC-Prüfvektoren, Schlüssel, Wiederholungsschutz, Teilen und Zusammensetzen, Plugin-Kopie,
    Regel „wer hat die Cue-Zeit geändert“, Bump-Actions (Text, Zuordnung über die Zeit, gemischt, ohne Notiz), die eine Liste abgelehnter Sync-Dokumente, Namen wie MA (UTF-8 nie halb)
  - `plugin_test`: Plugin gegen nachgebaute MA-API (`tests/ma_mock.lua`, mit Schreib-Log und Liste unbekannter
    Befehle); je Abschnitt ein frisch geladenes Plugin, danach kein Befehl, den MA nicht kennt. Cues, Tracks, Namen und
    Tags (Wiederholung schreibt nichts), TC-Slot, Besitz (gelesen aus der list-Antwort wie in Reaper; Konflikt ohne
    Schreibvorgang), abgelehntes Dokument ohne Schreibvorgang, Server über START (Teile, Wiederholung, Ratenbegrenzung),
    Dialog und Show-Variablen, Macros, Transport, leer gebliebene Tracks, abgelehntes Cue-Ziel, Follow-Cue löschen,
    Cue-Zeiten: Reaper ändert, MA ändert, beide ändern, überschreiben, übernehmen, alte Notiz, MA setzt nicht;
    Notizen nach Bedeutung geprüft (anderer Leerraum in MA ist kein Fehler, verlorener eigener Text schon); eigener
    Text ab der zweiten Zeile der Cue-Notiz bleibt und zählt nicht als Fade/Delay; Bump-Actions: Goto mit zwei Ziel-Cues,
    Änderung in MA erkannt und geschützt, verschobene und neue Noten, gemischt, force_bumps, Track ohne Notiz, Swop/Swap
  - `net_test`: Reaper-Netzwerkmodul gegen den laufenden Plugin-Server, mit und ohne Schlüssel (gefälschte Pakete und
    Pakete einer alten Sitzung schreiben nichts), 300 Marker, Listen, falsche Version, Sendefehler, Abfrage der
    Cue-Zeiten und Bump-Actions (alle 2 s, nicht während eines Syncs, veraltete Antwort verworfen), Ersatz ohne LuaSocket
  - `songs_test`: Song-Steuerung mit nachgebauten Reaper-Tabs, je Abschnitt ein neuer Song: Tab-Wechsel, Live, Kopie,
    Altprojekt, unlesbare Einstellungen (nicht überschrieben bis „Neu einrichten“), altes Projekt laden und speichern
    (Bump-Schlüssel als Text), Konflikt, Nachfrage zum Follow-Cue, Abweichung in MA, Übernehmen, In Cue, Tabelle,
    Executors nur mit Button, Ziele aus der Song-Nummer, Bump-Actions (Abweichung, Übernehmen einzeln und alle, In MA); Vertrag mit `net.lua` (`net.new` und `net.offline` bieten, was songs.lua laut Quelltext
    nutzt; Rückrufe kommen an)
  - `flags_test`: Fade-Fahnen gegen nachgebaute Lane- und Regionen-API: Plan aus Markern, eigene Lane, nur Abweichungen
    ändern, Regionen und Marker des Users bleiben, Ausschalten, gelöschte Lane, altes REAPER
  - `autostart_test`: Abschnitt in `__startup.lua` eintragen und entfernen (fremde Zeilen bleiben, leere Datei wird
    gelöscht), Abschnitt ausführen (öffnet nur, wenn das Fenster offen gemerkt ist; Fehler brechen die Datei nicht ab)
  - `plugin_files_test`: MA-Plugin speichern, in einem temporären Ordner: Sticks erkennen, Zielordner, alte Version
    ersetzen, schreibgeschützt, Ergebnis der Ordner-Auswahl
- Installer: `bash tests/postinstall_test.sh` (Dateien wie im Paket, Versionen, Aktion, onPC-Plugin, REAPER läuft,
  veraltete Dateien)
- Oberfläche: `bash tests/ui_smoke.sh` zeichnet alle Tabs in einer eigenen REAPER-Instanz (braucht REAPER und ReaImGui;
  die eigene REAPER-Einrichtung bleibt unberührt). Prüft auch, dass die Uhr bei jeder Zeit gleich breit
  bleibt: Die Schrift hat verschieden breite Ziffern („11“ 12 px, „00“ 16 px), darum steht die Zeit in festen Zellen.
  Prüft auch die Fade-Fahnen im echten REAPER: sechs Fahnen an den erwarteten Stellen (120 BPM 4/4), fünf Marker
  unverändert, kein Undo-Punkt; ausgeschaltet ist die Lane leer und versteckt. Executors aus der echten Analyse
  (Page, Wing, Taste je Bump); Tabelle und *Übernehmen* benennen die echten Marker um (Undo-Schritt); Bumps mit Press
  Goto 1 / Unpress Goto 2, Abweichung in MA im Tab Bumps, *Alle übernehmen*. Der Test klickt den Vorschlag *Auto* und
  *Auf USB-Stick speichern* (nachgebauter Stick) an und liest die Netzwerkadapter des Rechners.
- REAPER 7.79 (isolierte Instanz) mit dem echten Script als Aktion: `Scripts/__startup.lua` läuft beim Start; der Abschnitt
  startet das Script bei `window_open` = 1 (UDP-Sockets offen), bei 0 nicht; ein Fehler weiter unten in der Datei stört
  ihn nicht. Nach regulärem Beenden steht `window_open` = 1 in `reaper-extstate.ini`. `ReverseNamedCommandLookup`
  liefert den Aktionsnamen ohne „_“.
- REAPER 7.79 (isolierte Instanz): `SetProjectMarkerByIndex2` benennt einen Marker um und behält GUID, Position und
  Farbe; im Undo-Block entsteht ein Undo-Schritt.
- REAPER 7.79 (isolierte Instanz), Ruler-Lane-API gemessen: Lanes ab 0, `RULER_LANE_ORDER:<Anzahl>` = -1 hängt eine
  Lane an, `AddRegionOrMarker` + `I_LANENUMBER` legt Regionen hinein (auch in eine gesperrte Lane), kein Undo-Punkt.
- Reaper (isolierte Instanz, AMG-Projekt): Art-Net im Stopp bei Cursor-Sprüngen je ein Paket, beim Abspielen ein Paket
  pro Frame (47 Frames in 1,92 s, EBU 25); Song-Wechsel zwischen zwei Projekt-Tabs ohne Vermischung
- Reaper (isolierte Instanz, 4.3.0), Tempo-Map 120 BPM 4/4, 90 BPM 3/4, 120 BPM 6/8: 2 Beats = 1 s und 1 Takt = 2 s
  (4/4), 1 Takt = 2 s (3/4), 1 Takt = 1,5 s und 2 Beats = 0,5 s (6/8); Standard 1 Takt mit Delay 0
- Reaper (isolierte Instanz, 4.1.0): gespeicherte Stream ID 7 geladen und in Byte 13 jedes Pakets (19 Bytes, OpCode
  0x9700, Protokoll 14); neue Stream ID im Stopp sofort gesendet
- Reaper-Fernsteuerung mit nachgebautem MA-Server: Play/Pause startet, „vor“/„zurück“ springen, Play/Pause pausiert
- Reaper (isolierte Instanz, zwei Tabs): Live je Tab verschieden, Tab-Wechsel sendet nichts, Projekt im vorhandenen Tab
  öffnen übernimmt nichts und ändert nichts, Kopie und Altprojekt sind gesperrt
- onPC 2.5.1.1 (Test-Show) mit Plugin 4.0.0 und dem echten Script (eigene REAPER-Instanz): Listen vollständig, neue
  Sequenzen benannt und getaggt, Live nach Marker-Änderung in 0,03 s, Name mit Punkt („Hit 1.5“) bleibt stabil, Goto ohne
  Cue-Eintrag sendet Cue 1, ungültiges Ziel wird nicht gesendet; mit Schlüssel verbunden, fremde Ziele abgelehnt.
  Gemessen: MA macht doppelte Namen mit „#2“ eindeutig (nie „ 2“); `Macros:Create` legt kein Macro an, daher „Store Macro“.
- onPC 2.5.1.1 (Test-Show, Page 98/99) Executors gemessen: `Store Page` legt die Page an; `ObjectList("Page P.N")` ist
  leer oder liefert den Executor; Object, Key, Width und Height lesen und setzen; Assign über einen belegten Executor
  behält die Taste; `Delete Page P.N /NC` löst den Executor, die Sequenz bleibt; „Swop“ kennt MA als Taste nicht.
  Height 2 wächst nach oben (201 → 301), auch über belegte Felder, und MA legt auf 301 einen leeren Executor an. Danach
  das echte Plugin (apply) in onPC: Main 201 zwei hoch, Tasten Temp/Swap/Flash, fremder Executor bleibt, zweiter Sync
  ohne Änderung, nicht mehr gebrauchter Executor gelöst.
- onPC 2.5.1.1 (Test-Show ReaperSyncOwnerTest, MA-Net nur auf lo0) mit dem echten Plugin 4.6.0 (apply, Sequenz 950):
  Notiz `RS:<ID> F1.5 D0.5`; in MA geändert (nur `CueInFade`, Out bleibt „CueTiming“, und per `CueFade`) erkannt und
  nicht überschrieben („2 Cues in MA geändert“); Abfrage `times` als JSON (311 Bytes) meldet die Abweichung;
  `force_times` schreibt; übernommener Wert ohne Befehl; Executors nur mit `exec`. Gemessen: `Set Sequence 950 Cue 1
  Property "CueFade" 0.7 "CueDelay" 0.3` setzt nur das Fade; zwei vollständige Befehle mit „;“ in einem `Cmd` setzen
  beide. Das Plugin sendet ab 4.6.0 ein `Cmd` je Zeit (vorher fehlte das Delay, wenn Fade und Delay zugleich neu waren).
- onPC 2.5.1.1 (Test-Show ReaperSyncOwnerTest, Timecode 97) Bump-Events gemessen: `Get("Token")` liefert eine Zahl,
  `Get("Token", Enums.Roles.Display)` den Namen; `Status` ist On/Off nur bei Flash, Black, Temp und Swap; mit Token Go+
  wird aus „Temp(Release)“ ein Go+ ohne Status, der Name folgt; `CueDestination` liefert den Cue; die Note eines
  CmdEvents lässt sich nicht setzen; „Swop“ setzt MA nicht. Danach das echte Plugin 4.10.0 (apply): Press Goto Cue 1 und
  Unpress Goto Cue 2; Token in MA auf Top/Go+ geändert: Abfrage meldet „drift“, Sync überschreibt nicht, verschobene
  Noten behalten Top/Go+; `force_bumps` schreibt; Änderung in Reaper wird geschrieben; Tasten Swap, Go-, Black, Pause,
  Kill gesetzt.
- onPC 2.5.1.1 (Test-Show ReaperSyncOwnerTest, Sequenz 950, Timecode 97) kopierte Cues: `Copy Sequence 950 Cue 2 At
  … Cue 25` kopiert die Notiz `RS:{B}` mit (ebenso `RS:{B}+F` des Follow-Cues). Plugin 4.10.1: Marker behalten Cue 1,
  2, 2.1 und 3, Events zeigen auf sie, die Kopien 1.5, 25 und 26 verlieren nur die Verknüpfung, der nächste Sync ist
  ohne Hinweis.
- onPC 2.5.1.1 (Test-Show, Sequenz 950) Cue-GUID gemessen: Nur der Cue-Teil 0 hat eine GUID (im Export
  `<Part Guid="5E 8C …">`); `Get("Guid")` liefert nil, `Get("Guid", Enums.Roles.Display)` die GUID wie im Export.
  `Copy Cue` gibt der Kopie eine neue GUID, `Move Cue` behält sie. Direkt nach `Append`/`Insert` ist der Cue-Teil noch
  kein fertiges Objekt (`Get` fehlt); nach dem nächsten `Cmd` (hier `Label`) ist die GUID lesbar. Plugin 4.10.2: die
  Notizen tragen nach dem ersten Sync ihre GUID; Kopien auf 0.5 und 2.5 (die nach der Reihenfolge passen würden) und
  30 verlieren die Verknüpfung, Events zeigen auf 1, 2 und 3; nach `Move Cue 3 At Cue 3.5` bleibt 3.5 am Marker.
  Nicht gemessen: die GUID nach Speichern und Laden der Show.
- onPC Beta 2.5.74.8 (Show des Users, nicht gespeichert; Testsequenz 9950 und Timecode 997, danach gelöscht):
  Plugin 4.10.3 mit GUIDs aus Reaper; `Copy … Cue 1 At … Cue 2`, *Overwrite* → Name und Notiz von Cue 2 überschrieben,
  GUID bleibt; der nächste Sync findet Cue 2 für seinen Marker, ohne neuen Cue und ohne Hinweis. Gemessen:
  `Sequences:Create(n)` legte zuerst bei 4950 und 9950 keine Sequenz an (Rückgabe nil); das Plugin meldet dann
  „Sequenz n ließ sich nicht anlegen“. Später im selben Showfile (Pool `Count()` = 9999) ging `Create` bei 26, 3418–9999.
  Vermutlich ist der Pool erst nach dem Scrollen in der Pool-Ansicht (oder nach einem Objekt mit hoher Nummer) so groß.
- onPC 2.5.1.1 (Test-Show) mit dem echten Skript über UDP: fremder Timecode, fremde Main und fremder Bump abgelehnt,
  Opening dabei unverändert; Übernahme, Umbenennen des Projekts, „Alle Namen neu setzen“; Follow-Cue
  bekommt Trigger *Follow* (Cue 2.1); Reaper-Macros angelegt
- TC-Slot in onPC 2.5.1.1 an der MA-Oberfläche abgelesen (Wert → Anzeige → gelesener Wert): -2 → No Slot → 254,
  -1 → Internal → 255, 0 → Selected (angezeigt als „<TCSlot 1>“) → 256, n → TCSlot n → n, bis 16. Namen wie „Internal“
  ignoriert MA beim Setzen.
- Netzwerk-Dialog in onPC 2.5.1.1: Interface-Auswahl, Bindung nur an 10.188.194.163:9301 (127.0.0.1 antwortet dann
  nicht), Fehlermeldung bei ungültigem Port, Neu-Binden auf 0.0.0.0:9300 im laufenden Betrieb, Status mit letztem
  Reaper-Kontakt; Import über laufendes Plugin: alter Server beendet sich und gibt den Port frei.
- Live in onPC (Test-Show) mit dem echten AMG-Reveal-Projekt über die Reaper-Oberfläche:
  - 57 Marker → Cues, 13 Bump-Sequenzen, 542 Events, MA bestätigt 542/542 in rund 0,25 s
  - in neue Timecodes (dreimal je 541/541) und in vorhandene Tracks
  - Live-Sync nach Marker-Änderung in 0,4 s: neuer Marker → Cue 1.1, umbenannter und verschobener Marker behalten
    ihre Cues
  - Paketverlust: 3000 Events, zwei Pakete absichtlich verworfen → nachgefordert, vollständig angewendet
  - Cue-Destinations der Main-Events zeigen auf die richtigen Cues
- grandMA3-Konsole mit Plugin über das Netzwerk (Show des Anwenders, onPC Beta 2.5.74.5 im selben Netz): Plugin 4.0.0
  meldete „Cue-Destination nur für 0 von 2 Events gesetzt“, MA meldete dazu „Cannot get ownership for …“. Plugin 4.0.1
  versucht das Cue-Ziel nach kurzen Pausen erneut: Cue-Ziele gesetzt, keine Warnung mehr. Bleibt ein Ziel abgelehnt, nennt
  die Warnung den Grund von MA; `ListOwnership` an der Konsole zeigt, wer das Objekt besitzt.
- grandMA3-Konsole (Show des Anwenders): Neue Timecodes aus Plugin 4.3.2 hatten Auto Stop an und Switch Off
  „Playbacks Off“, nicht die Vorgaben des Anwenders. Ursache: Das Plugin importierte ein XML über den neuen Timecode,
  und MA setzte dabei alle nicht genannten Einstellungen auf seine Grundwerte. Ab 4.3.3 legt nur `Store Timecode` den
  Timecode an, Dauer und Offset setzt das Plugin einzeln.
- Aus Version 1 übertragen: Temp-Release und Top schalten beim Abspielen exakt mit echten Cues
  (Abweichung zur Live-Aufnahme ≤ 60 ms).

## Sicherheit und Betrieb

**Gemeinsamer Schlüssel (ab Plugin 3.3.0)**

1. Lege einen Schlüssel mit 8 bis 64 Zeichen fest.
2. Trage ihn in MA ein: `Plugin "ReaperSync"`, Feld **Schlüssel**, dann *Übernehmen* bzw. *Server starten*.
3. Trage denselben Schlüssel in Reaper ein: Verbindungsanzeige oben rechts anklicken, Feld **Schlüssel**.

- Jedes Paket trägt dann eine Prüfsumme (HMAC-SHA256). Ohne den Schlüssel lässt sich kein gültiges Paket bauen; MA
  verwirft Syncs, Listen-Anfragen und alles andere ohne gültige Prüfsumme still. Reaper führt Antworten und
  Transport-Befehle nur mit gültiger Prüfsumme aus.
- Jedes Paket enthält die Sitzung des Absenders, die Sitzung des Empfängers und einen Zähler. Ein aufgezeichnetes
  Paket wirkt deshalb kein zweites Mal, und nach einem Neustart von Plugin oder Script sind alte Pakete wertlos.
- Passt der Schlüssel nicht, zeigt Reaper „Schlüssel passt nicht zu MA“, „MA verlangt einen Schlüssel“ oder
  „MA hat keinen Schlüssel“.
- Der Schlüssel verschlüsselt nichts: Namen und Zeiten sind im Netz weiter lesbar. Er steht in MA als Show-Variable
  `ReaperSync_Key` in der Show und in Reaper in den globalen Einstellungen.
- Ohne Schlüssel (leeres Feld auf beiden Seiten) arbeitet alles wie bisher ohne Prüfsumme.

- Das Plugin nimmt nur Sync-Daten an, die es prüfen kann: ganze Nummern 1–99999, bekannte Trigger, gültige Zeiten,
  begrenzte Mengen. Alles andere wird abgelehnt, bevor sich in der Show etwas ändert. Namen werden für MA-Befehle
  bereinigt. Reaper prüft mit derselben Regel (`protocol.check_doc`) schon vor dem Senden.
- Ohne **Nur von Reaper-IP** nimmt das Plugin Pakete von jedem Rechner im Netz an. Im Show-Netz die IP des
  Reaper-Rechners eintragen.
- **Live während der Show ausschalten.** Ein Sync schreibt die Events des laufenden Timecodes neu; läuft er gerade,
  kann ein Event im Moment des Schreibens fehlen oder doppelt kommen.
- Reaper führt Transport-Befehle nur von der eingetragenen MA-IP und dem MA-Port aus.
- Das Plugin führt höchstens 5 Syncs am Stück aus, danach einen pro Sekunde. Reaper sendet einen abgewiesenen Sync
  nach 2,5 s erneut. Der normale Betrieb (auch Live) erreicht diese Grenze nicht.
- Kein Paket ist größer als 8000 Bytes. Gemessene Grenzen: LuaSocket liest ohne Größenangabe nur 8192 Bytes (beide
  Seiten lesen deshalb mit 64 KB), macOS sendet höchstens 9216 Bytes je Paket. Sync-Dokumente und große Antworten
  (Ergebnis mit vielen Markern) gehen deshalb in Teilen; getestet mit 230 Markern (17,8 KB) gegen onPC.
- Reaper lädt die Sequenz- und Timecode-Listen nur neu, wenn MA Namen oder Besitzer geändert hat, sonst höchstens alle
  30 s.

## Protokoll (v6)

Eine Quelle für beide Seiten: `reaper/ma3ts/protocol.lua`. Das Plugin enthält diese Datei unverändert;
`lua tools/embed_shared.lua` schreibt sie nach jeder Änderung ins Plugin (`installer/build_pkg.sh` macht das auch),
`protocol_test` prüft die Kopie.

Jede Nachricht ist ein JSON-Objekt in einem UDP-Paket. Ist ein Paket größer als 8000 Bytes, geht die Nachricht in Teilen
`{"t":"part","id":…,"i":k,"n":n,"d":"<Teil k>"}`; der Empfänger setzt sie zusammen und fordert fehlende Teile an.
Unvollständige Nachrichten verwirft er nach 20 s.

| Richtung | Nachricht |
|---|---|
| Mit Schlüssel | jedes Paket als `RS1 <HMAC-SHA256 hex> <JSON>`, im JSON zusätzlich `s` (Sitzung Absender), `c` (Zähler), `p` (Sitzung Empfänger) |
| MA → Reaper | `{"t":"auth","reason":"key_required"\|"bad_key"}` ohne Signatur, nur als Antwort auf ein hello mit falschem oder fehlendem Schlüssel |
| Reaper → MA | `{"t":"hello","v":6}` alle 2 s |
| MA → Reaper | `{"t":"hello","v":6,"show":…,"ma":…,"plugin":…}`; passt `v` nicht, zeigt Reaper „MA-Plugin … passt nicht“ |
| Reaper → MA | `{"t":"list","what":"seq"|"tc","from":n}` |
| MA → Reaper | `{"t":"list","what":…,"items":[[nr,name,projekt-id,projekt],…],"next":n}` (`next` fehlt auf der letzten Seite) |
| Reaper → MA | `{"t":"sync","id":…,"doc":{…}}` (Sync-Dokument unten) |
| MA → Reaper | `{"t":"missing","id":…,"parts":[…]}` oder `{"t":"result","id":…,"ok":…,"msg":…,"times":{…},"warnings":[…],"lists_changed":true}` |
| Reaper → MA | `{"t":"times","id":…,"seq":39,"tc":2,"pid":"{GUID}"}` alle 2 s (nur lesen) |
| MA → Reaper | `{"t":"times","id":…,"seq":39,"cues":{"<Marker-ID>":{"n":"4","fn":"4.1","f":{"i":2,"o":"CueTiming"},"d":{"i":0,"o":"CueTiming"},"b":{"f":2,"d":0}}}}` (`b` = Werte aus der Cue-Notiz), dazu `"tc":2,"off":10800,"bumps":{"25":{"b":{"60p":"Top","60u":"Go+"},"ev":{"Top":[67937],"Go+":[68200]}}}` (Events der eigenen Bump-Tracks in ms im Timecode, `b` = Track-Notiz); dasselbe steht im Ergebnis eines Syncs unter `times` |
| MA → Reaper | `{"t":"transport","cmd":"playpause"|"forward"|"back"}` (aus den Reaper-Macros; Reaper nimmt nur Pakete vom MA-Port an) |

Sync-Dokument:

```json
{ "v": 7,
  "project": { "id": "{GUID}", "name": "Opening" }, "tag": "Opening",
  "tc":   { "no": 2, "name": "Opening", "offset": 10800, "duration": 262 },
  "main": { "seq": 39, "name": "Main - Opening", "trigger": "Go+",
            "markers": [ { "id": "{GUID}", "name": "TC Start", "t": 0.0 } ] },
  "bumps": [ { "seq": 25, "ev": [ [67.937, "Top", 1, "60p"], [68.2, "Go+", 1, "60u"] ] },
             { "seq": 49, "ev": [ [203.342, "Temp", 1, "62p"], [203.787, "Temp", 0, "62u"] ] },
             { "seq": 60, "ev": [ [10.0, "Goto", 1, "64p", 1], [10.5, "Goto", 1, "64u", 2] ] } ] }
```

Marker können `fade` und `delay` (Sekunden) tragen. Für einen Sync kommen dazu: `takeover`, `force_names`,
`drop_follow` (Marker-IDs), `force_times` (Marker-IDs: Zeiten auch über eine Änderung in MA schreiben),
`force_bumps` (Rollen: Bump-Actions auch über eine Änderung in MA schreiben) und
`exec` (`{"page":3,"wing":1}`, nur bei *Sync + Executors* oder *Bei jedem Sync zuweisen*).

## Dateien

```
reaper/MA3_TimecodeSync.lua   Oberfläche und Schleife
reaper/ma3ts/songs.lua        Song im aktiven Tab (Modell der Oberfläche): Einstellungen, Analyse, Fahnen, Sync-Aktionen,
                              Live, Tab-Wechsel
reaper/ma3ts/settings.lua     Einstellungen je Song (im Projekt) und global; Kopie und Altprojekt erkennen
reaper/ma3ts/project.lua      Reaper-Projekt lesen (Marker, Noten, TC-Start) → Sync-Dokument
reaper/ma3ts/core.lua         Song → Sync-Dokument (ohne Reaper-API): Marker-Befehle, Zeitangaben, Bumps, Signatur
reaper/ma3ts/protocol.lua     Protokoll beider Seiten: Nachrichten, Sync-Dokument, Vokabular, Schlüssel, Teilen
                              (Kopie im Plugin)
reaper/ma3ts/net.lua          UDP-Client (Heartbeat, Listen, Sync mit Bestätigung, Abfrage der Cue-Zeiten);
                              Ersatz ohne LuaSocket (net.offline)
reaper/ma3ts/tc.lua           Timecode: Bildraten, Sekunden ↔ hh:mm:ss:ff (29,97 Drop-Frame), Standard-Bildrate
reaper/ma3ts/artnet.lua       Art-Net-Timecode: Ziel, Paket und Sender
reaper/ma3ts/adapters.lua     Netzwerkadapter dieses Macs (Name, IP, Broadcast-Adresse)
reaper/ma3ts/plugin_files.lua MA-Plugin auf einen USB-Stick oder in einen Ordner speichern
reaper/ma3ts/palette.lua      Farben für Oberfläche und Fade-Fahnen
reaper/ma3ts/field.lua        Eingabefelder, die erst beim Verlassen gelten
reaper/ma3ts/flags.lua        Fade-Fahnen als Regionen in der Ruler-Lane „MA3 Fades“
reaper/ma3ts/autostart.lua    Fenster beim Start von REAPER wieder öffnen (Abschnitt in Scripts/__startup.lua)
reaper/ma3ts/json.lua         rxi/json.lua (MIT), identisch mit der MA-Version
grandma3/ReaperSync.xml|.lua  grandMA3-Plugin (UDP-Server, Cues, Tracks)
tools/embed_shared.lua        protocol.lua ins Plugin schreiben
installer/                    Mac-Installer: build_pkg.sh (auch --payload für Tests), Texte, postinstall, LuaSocket
tests/                        run.lua, je Bereich eine Testdatei, ma_mock.lua (nachgebaute MA-API),
                              postinstall_test.sh, ui_smoke.sh/.lua (Oberfläche in eigener REAPER-Instanz)
```
