# MacGacha — universeller Launcher für HoYoverse-Spiele auf Apple Silicon

[![English](https://img.shields.io/badge/English-555555?style=for-the-badge)](../README.md)
[![Русский](https://img.shields.io/badge/%D0%A0%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9-555555?style=for-the-badge)](README.ru.md)
[![Українська](https://img.shields.io/badge/%D0%A3%D0%BA%D1%80%D0%B0%D1%97%D0%BD%D1%81%D1%8C%D0%BA%D0%B0-555555?style=for-the-badge)](README.uk.md)
[![Deutsch](https://img.shields.io/badge/Deutsch-0078D4?style=for-the-badge)](README.de.md)
[![Français](https://img.shields.io/badge/Fran%C3%A7ais-555555?style=for-the-badge)](README.fr.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-555555?style=for-the-badge)](README.zh-CN.md)
[![日本語](https://img.shields.io/badge/%E6%97%A5%E6%9C%AC%E8%AA%9E-555555?style=for-the-badge)](README.ja.md)

> ✨ **[MacGacha 0.4.0](https://github.com/deruta74/MacGacha/releases/tag/v0.4.0) ist da**: Honkai Impact 3rd auf fünf Servern, späteres Installieren und leise geplante Downloads, Startdetails, die nach einem fehlgeschlagenen Start zeigen, was sich geändert hat, und ein flüssiger Wechsel zwischen Spielen. Du nutzt bereits 0.3.1? MacGacha aktualisiert sich selbst. Etwas entdeckt? Bitte [melde es](#feedback).

Ein nativer macOS-Launcher für **Genshin Impact**, **Honkai: Star Rail**, **Zenless Zone Zero** und **Honkai Impact 3rd** auf Apple Silicon. Er installiert, aktualisiert und überprüft die Spiele über die offiziellen Server von HoYoverse, verwaltet Wine / DXMT / D3DMetal und startet jedes Spiel mit einem Klick.

- **macOS:** 15.4 oder neuer.
  - macOS 27 oder neuer: die Hauptversion, `MacGacha-<version>.dmg`.
  - macOS 15.4 bis einschließlich 26: die experimentelle Legacy-Version, `MacGacha-<version>-legacy.dmg`. Surround-Sound erfordert macOS 26, und D3DMetal 4.0b3 wurde auf Sequoia noch nicht überprüft.
- **Mac:** Apple Silicon mit Rosetta 2. Bei Bedarf bietet MacGacha an, Rosetta 2 zu installieren.

Code und Dokumentation in diesem Repository können mithilfe großer Sprachmodelle (LLMs) und KI-Agenten geschrieben oder geändert werden. Die Software wird unter der [GPL-3.0-Lizenz](../LICENSE) im vorliegenden Zustand und ohne Gewährleistung bereitgestellt.

Genshin Impact und Zenless Zone Zero verwenden für Global und Festlandchina ein Windows-11-Profil in Wine. Bestehende Präfixe werden vor dem Start automatisch aktualisiert. Die Startkorrektur wurde mit Global Genshin 7.2 unter DXMT und D3DMetal sowie Global ZZZ 3.3 unter D3DMetal geprüft. Ein Tester hat Genshin 7.2 aus Festlandchina mit D3DMetal und einem Festlandkonto gespielt. Das Spielen von ZZZ aus Festlandchina ist noch nicht verifiziert.

## Installation

1. Lade `MacGacha-<version>.dmg` für macOS 27 oder neuer oder die experimentelle Version `MacGacha-<version>-legacy.dmg` für macOS 15.4 bis 26 unter [Releases](https://github.com/deruta74/MacGacha/releases) herunter, öffne die Datei und ziehe **MacGacha** in **Programme**. Jede Version erhält ihre eigenen Updates.
2. Öffne MacGacha. Die App ist nicht von Apple signiert oder notarisiert, daher meldet macOS, dass der Entwickler nicht überprüft werden kann. Klicke auf **Fertig**.
3. Öffne **Systemeinstellungen → Datenschutz & Sicherheit**, scrolle zur Meldung über MacGacha und klicke auf **Dennoch öffnen**. Bestätige anschließend.

Falls **Dennoch öffnen** nicht angezeigt wird oder macOS die App weiterhin nicht öffnet, entferne im Terminal das Quarantäneattribut des Downloads und öffne MacGacha erneut:

```bash
xattr -dr com.apple.quarantine /Applications/MacGacha.app
```

Das ändert nur MacGacha selbst, keine Systemeinstellung. Der erste Start kann etwas dauern, während macOS die App überprüft.

Spätere Versionen erhältst du über **Nach Aktualisierungen suchen …** im MacGacha-Menü. Diese Schritte sind daher nur einmal nötig.

## Screenshots

![Launcher mit dem aktuellen Genshin-Impact-Hintergrund, Versionshighlights und Events](../assets/screenshots/launcher.jpg)

| Spieleinstellungen | Warnung zur Freischaltung der Bildrate |
|---|---|
| ![Genshin-Impact-Einstellungen mit Freischaltung der Bildrate und Surround-Sound](../assets/screenshots/game-settings.jpg) | ![Einmalige Warnung mit Countdown vor der Freischaltung der Bildrate in Genshin Impact](../assets/screenshots/fps-warning.jpg) |

| Installation | Download |
|---|---|
| ![Installationsdialog mit Speicherort, Sprachpaketen und geschätztem Speicherbedarf](../assets/screenshots/install.jpg) | ![Laufender Download mit Pausefunktion](../assets/screenshots/progress.jpg) |

| Einrichtung mit einem Klick | Festlandchina |
|---|---|
| ![Einrichtungsdialog mit benötigter Laufzeitumgebung und deren Größe](../assets/screenshots/setup.jpg) | ![Region Festlandchina mit Oberfläche auf vereinfachtem Chinesisch](../assets/screenshots/region-cn.jpg) |

<p align="center"><img src="../assets/screenshots/settings.jpg" width="360" alt="Einstellungen für Sprache, Region, Updates und Spielmodus"></p>

## Roadmap

**Abgeschlossen**

- **Honkai Impact 3rd Global.** MacGacha installiert, aktualisiert, überprüft, repariert und startet die Windows-Version und kann eine vorhandene Installation übernehmen. Version 9.1.0 startet auf allen fünf Servern mit Wine 11.22, sowohl mit dem empfohlenen D3DMetal-Backend als auch mit DXMT. Im Spiel getestet wurde der Server für Europa und Amerika. Im Servermenü über „Spiel starten“ wechselst du zwischen den fünf HoYoPlay-Servern. Jeder Server hat eine eigene Installation.
- Im globalen Katalog kannst du dich für Petit Planet und Honkai: Nexus Anima vorregistrieren.
- **Startverlauf und Wiederherstellung.** Die Startdetails speichern für jede Edition die letzte normal beendete Sitzung von mindestens zwei Minuten mit Spielbuild, Laufzeitumgebung und Grafik-Backend. Nach einem Startfehler werden belegbare mögliche Ursachen und Konfigurationsänderungen angezeigt. Wenn derselbe Spielbuild und eine kompatible vorherige Konfiguration noch installiert sind, lässt sich diese einmal testen, ohne gespeicherte Einstellungen zu ändern. Unbekannte Ursachen bleiben unbekannt; Spielupdates werden nicht rückgängig gemacht.
- **Spielen mit einem Klick.** Klicke auf „Spiel starten“: Der Launcher bereitet das Wine-Präfix und die Kompatibilitätsumgehung vor, startet das Spiel und minimiert sich ins Dock. Nach dem Beenden des Spiels kehrt er zurück und stellt alle zuvor ausgeblendeten Spieldateien wieder her. Genshin Impact, Honkai: Star Rail und Zenless Zone Zero wurden mit D3DMetal und DXMT erfolgreich getestet.
- **Spielinstallation** über das offizielle Auslieferungssystem von HoYoverse: Installieren, Aktualisieren, Überprüfen und Reparieren, Sprachpakete, Einbinden einer vorhandenen Installation und Deinstallieren. Pausieren und Fortsetzen funktionieren auch über App-Neustarts hinweg. Der freie Speicher wird vor und während des Downloads geprüft. Hält macOS noch Speicher belegt (Time-Machine-Snapshots, Caches), erklärt der Launcher dies, statt nur „Nicht genügend Speicherplatz“ zu melden. **Nach Aktualisierungen suchen** im Spielmenü sucht sofort nach einer neuen Version.
- **Kleinere Updates und vorzeitiges Herunterladen.** Genshin Impact und Honkai: Star Rail werden mit den Patchdateien von HoYoverse aktualisiert, genau wie in HoYoPlay. Das Update von Genshin 7.1 auf 7.2 mit englischer Sprachausgabe ist 8,4 GB statt 22,7 GB groß. Wenn HoYoverse die nächste Version vorab bereitstellt, werden ihre Daten durch **vorzeitiges Herunterladen** schon vor der Veröffentlichung geladen. Die installierte Version bleibt spielbar. Wenn du auf „Spiel starten“ drückst, wird das vorzeitige Herunterladen pausiert, und du setzt es nach dem Spielen fort. Am Veröffentlichungstag wird das Update aus diesen Dateien installiert. Eine Datei, die sich nicht patchen lässt, wird regulär heruntergeladen.
- **Download-Engine.** Fortsetzbare, überprüfte Downloads mit absturzsicherem Journal. Eine Datei gelangt erst nach erfolgreichem Hashvergleich in den Spielordner. Dateien werden parallel heruntergeladen und zusammengesetzt, mit nahezu voller Geschwindigkeit einer 2,5-Gbit/s-Verbindung. Downloads und vollständige Überprüfungen zeigen die Restzeit an. Bei langen Schritten wird die bisherige Dauer angezeigt.
- **Warteschlange für Spiele-Downloads.** Stelle Updates in die Warteschlange oder aktiviere die automatische Suche für ausgewählte Editionen. Mit **Später installieren** legst du Datum und Uhrzeit fest. Die Installation beginnt, sobald der Mac untätig ist. Das tägliche Zeitfenster für Updates und die Leerlaufzeit bestimmen den Start. Der Datensparmodus und eine fehlende erforderliche Stromversorgung können eine Übertragung anhalten. **Leise Downloads** begrenzt parallele Arbeit und erlaubt ein optionales Tempolimit. Am Netzteil kann MacGacha den automatischen Ruhezustand für geplante Downloads verhindern. Nach dem Aufwachen können fällige Downloads starten. Beim Schließen des Fensters bleibt die Arbeit im Hintergrund aktiv. Beim Beenden stoppt sie.
- **Launcher.** Ein Fenster für die gesamte Spielebibliothek mit HoYoPlay-Hintergründen in der Reihenfolge von HoYoPlay. Bei jedem Öffnen von MacGacha erscheint der nächste Hintergrund. Über die Punkte oben wechselst du zwischen ihnen. Animierte Hintergründe laufen im eigenen Videoplayer von MacGacha, der etwa ein Drittel weniger Arbeitsspeicher als eine Webansicht benötigt. Die Versionshighlights jedes Hintergrunds und die aktuellen HoYoPlay-Events öffnen sich im Browser.
- **Freischaltung der Bildrate in Genshin Impact (optional).** Ein standardmäßig deaktivierter Schalter in den Genshin-Einstellungen mit einem Ziel von 120 FPS oder einem eigenen Wert bis 360. MacGacha lädt ein kleines Hilfsmodul in das Spiel, das ausschließlich dessen Bildratenlimit anhebt. Es nutzt die Methode von [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock). Wir erstellen es selbst und reproduzierbar ([Release](https://github.com/deruta74/MacGacha/releases/tag/genshin-fps-unlock-2)). Beim ersten Aktivieren erklärt eine Warnung das Risiko einer Kontosperre. Getestet mit der globalen Version von Genshin 7.1: stabile 120 FPS über eine 3,5-stündige Online-Sitzung.
- **Star Rail mit 120 FPS.** Ein Schalter in den Star-Rail-Einstellungen für Global und Festlandchina setzt vor jedem Start die im Spiel gespeicherte Bildrate auf 120. Ändere nach einer Neuinstallation einmal eine beliebige Grafikoption im Spiel, damit es seine Einstellungen speichert, und starte es danach erneut.
- **Surround-Sound.** Genshin Impact und Zenless Zone Zero können mit D3DMetal Surround-Sound ausgeben, der für AirPods und andere unterstützte Kopfhörer in 3D-Audio gemischt wird. Lautsprecher mit sechs oder mehr Kanälen behalten ihre eigene Kanalbelegung. Standardmäßig deaktiviert, mit einem Schalter pro Spiel.
- **Spielmodus.** macOS aktiviert den Spielmodus für die Spiele, nicht für den Launcher. Jedes Spiel läuft als eigene App mit Namen und Symbol, damit macOS es erkennt. Mit D3DMetal und DXMT bestätigt. In den Einstellungen lässt sich der Modus deaktivieren.
- **Einstellungen pro Spiel:** Grafik-Backend, Bildratenlimit (Aus, 30, 60, 90 oder 120), Bildschirm, Retina-Modus, DirectX 12 für Zenless Zone Zero und ein Schalter für die Kompatibilitätsumgehung.
- **Metal HUD.** Ein Schalter in den Einstellungen jedes Spiels zeigt Bildrate, Frame-Zeit und GPU-Last über dem Spiel an. Mit D3DMetal blendest du es im Spiel mit Umschalt-F9 ein oder aus. Du wählst, was es zeigt, wo es sitzt und wie groß es ist.
- **Spielzeit.** Eine Kapsel über „Spielen“ zeigt, wie lange du jedes Spiel gespielt hast, das Menü des Spiels die letzte Sitzung. Gezählt wird nur die Zeit, in der das Spiel lief. Die Daten bleiben auf deinem Mac und umfassen auch frühere Sitzungen aus dem Protokoll von MacGacha.
- **Externe Laufwerke und Spiele verschieben.** Spiele können auf einem externen Laufwerk liegen. Ist es getrennt, nennt das Spiel das Laufwerk, das du anschließen sollst, und ein Download oder Update darauf pausiert, bis du ihn mit angeschlossenem Laufwerk fortsetzt. **Verschieben…** im Menü des Spiels verschiebt es in einen anderen Ordner oder auf ein anderes Laufwerk: auf demselben Laufwerk sofort, sonst wird jede Datei kopiert und geprüft, bevor der alte Ordner entfernt wird. Ein Vorab-Download zieht mit um. Brichst du ab oder wird ein Laufwerk vor dem Ende des Kopierens getrennt, bleibt das Spiel, wo es war.
- **Download-Tempolimit.** Standardmäßig unbegrenzt, in den Einstellungen ein selbst eingegebener Wert ab 0,1 MB/s für Installationen, Updates und Vorab-Downloads von Spielen. Eine Änderung gilt sofort, auch während eines Downloads. Beim Start eines Spiels pausiert der Download eines anderen Spiels standardmäßig und läuft nach dem Beenden weiter. In den Einstellungen kannst du Downloads während des Spielens erlauben und ihr Tempo festlegen (standardmäßig 10 MB/s). Ein niedrigeres allgemeines Limit gilt weiterhin.
- **Mitteilungen.** Läuft MacGacha im Hintergrund, meldet es, wenn eine Installation, ein Update oder eine Reparatur fertig ist, fehlschlägt oder wegen Speicherplatz anhält, und wenn eine neue Spielversion oder ein Vorab-Download erscheint. Ein Schalter in den Einstellungen schaltet sie ab.
- **Speicher.** Ein Speicher-Bereich zeigt, wie viel Platz jedes Spiel, sein Wine-Präfix und sein Vorab-Download belegen, dazu Wine, Protokolle und Caches, und listet auf, was sich freigeben lässt, etwa alte Laufzeitversionen und Präfixe entfernter Spiele. Jedes Entfernen fragt vorher nach.
- **Export des Gebetsverlaufs (optional).** Ist der Schalter in den Einstellungen an, speichert **Gebetsverlauf exportieren …** im Menü eines Spiels deinen Gebetsverlauf als UIGF-4.2-Datei für andere Tracker. Öffne vorher einmal den Verlauf im Spiel. Solange der Schalter aus ist, liest MacGacha den Verlaufslink nicht.
- **Miliastra Sandbox.** **Miliastra Sandbox installieren** im Menü von Genshin Impact fügt den Editor für Miliastra Wonderland hinzu, für Global und Festlandchina. Das Spiel öffnet ihn, wenn du eine Stage bearbeitest oder probespielst. MacGacha hält ihn auf derselben Version wie das Spiel, aktualisiert ihn im Hintergrund, sobald eine neue Version erscheint, und repariert ihn zusammen mit dem Spiel. Play stoppt eine Hintergrundaktualisierung zuerst. Unter Wine wird das Spiel manchmal grau, wenn sich der Editor öffnet. Ein Neustart des Spiels hilft.
- **Mehr im Spielmenü.** **Screenshots öffnen** öffnet den Screenshot-Ordner des Spiels. **Wine-Präfix zurücksetzen…** in den Spieleinstellungen legt das Präfix beim nächsten Start neu an. Ein Rechtsklick auf MacGacha im Dock startet ein installiertes Spiel.
- **Spiel-Verknüpfungen.** **Verknüpfung erstellen** im Spielmenü legt das Spiel mit seinem Symbol in „Programme“ ab. Die Verknüpfung startet das Spiel über MacGacha, ohne das Launcher-Fenster zu öffnen, funktioniert aus Dock, Launchpad und Spotlight und öffnet den Launcher nur, wenn das Spiel ein Update, eine Einrichtung oder deine Aufmerksamkeit braucht. Ohne sein Fenster braucht MacGacha beim Spielen im Hintergrund deutlich weniger Arbeitsspeicher. Nach dem Spiel beendet sich MacGacha wieder.
- **MacGacha Wine 11.22.** Unser eigenes Wine wird samt allen mitgelieferten Bibliotheken aus dem Quellcode gebaut und wird für DXMT und D3DMetal empfohlen ([Release](https://github.com/deruta74/MacGacha/releases/tag/wine-11.22-macgacha-1.0) mit vollständigem Quellcode). Es enthält den crypt32-Fix aus dem offiziellen Wine, daher brauchen Genshin und ZZZ für Festlandchina unseren separaten Fix nicht mehr. [Wine 11.20](https://github.com/deruta74/MacGacha/releases/tag/wine-11.20-macgacha-1.0) bleibt für ein Zurückwechseln verfügbar. Wine und die Grafikschicht werden getrennt heruntergeladen. D3DMetal erfordert die Annahme der Apple-Bedingungen oder einen Import aus deinem eigenen Game Porting Toolkit.
- **Fenster „Abhängigkeiten“.** Jede Grafikschicht hat eine Liste „Wine-Version“ mit „Automatisch“ und allen kompatiblen Builds, sodass du mit einem Klick zu einer älteren Version zurückkehren kannst. Die von MacGacha heruntergeladene Abhängigkeitsliste ist mit dem Projektschlüssel signiert.
- **Automatische Abhängigkeitsupdates.** Standardmäßig aktiviert, mit einem Schalter in den Einstellungen. Neue empfohlene Versionen werden im Hintergrund neben der verwendeten Version installiert. Der Wechsel erfolgt, sobald weder ein Spiel noch ein Download läuft. Manuell ausgewählte Versionen bleiben unverändert. Die ersetzte Version wird entfernt, nachdem ein Spiel mit der neuen Version mindestens zwei Minuten gelaufen ist und normal beendet wurde. Wenn du D3DMetal selbst importiert hast, wird Wine weiterhin eigenständig aktualisiert und ein neueres D3DMetal als Update angeboten. Der Wechsel zu einem neuen Wine-Build erstellt ein neues Wine-Präfix. Dort gespeicherte Einstellungen wie die Bildrate von Star Rail werden deshalb zurückgesetzt.
- **Einrichtung mit einem Klick.** Benötigt ein Spiel Laufzeitumgebungen, listet „Einrichten …“ die für seine Einstellungen erforderlichen Komponenten auf und installiert alles in einem Durchgang. Die Apple-Bedingungen werden nur abgefragt, wenn D3DMetal dazugehört. Im Bereich „Abhängigkeiten“ können Versionen weiterhin manuell ausgewählt werden.
- **Kompatibilitätskomponenten.** jadeite und ein Steam-Launcher-Shim werden im Fenster „Abhängigkeiten“ installiert und entfernt. Wir bauen den Shim selbst und reproduzierbar aus Valves Proton-Quellcode ([Release](https://github.com/deruta74/MacGacha/releases/tag/steam-shim-proton-10.0-4)).
- **Sprachen.** Die Oberfläche ist auf Englisch, vereinfachtem und traditionellem Chinesisch, Japanisch, Koreanisch, Russisch, Ukrainisch, Deutsch, Französisch, Spanisch, Portugiesisch, Indonesisch, Thai und Vietnamesisch verfügbar. Sie folgt der Sprachreihenfolge deines Mac. Alternativ wählst du eine Sprache in den Einstellungen. Spielnachrichten und Grafiken folgen der Oberflächensprache (Englisch bei Ukrainisch, das HoYoPlay nicht anbietet). Ein Sprachwechsel startet MacGacha neu. Ein laufender Download wird automatisch fortgesetzt.
- **Automatische Updates** (Sparkle). **Nach Aktualisierungen suchen …** im MacGacha-Menü und ein Schalter in den Einstellungen. MacGacha fragt vor dem Herunterladen eines Updates und installiert es nur, wenn weder ein Spiel noch eine Wiederherstellung oder Installation läuft. Das Updatefenster zeigt die Änderungen an.
- **Wiederherstellung.** Stürzt der Launcher ab oder wird er während eines Spiels beendet, findet er das Spiel beim nächsten Start wieder und stellt nach dessen Ende alles wieder her. Beim Beenden während eines laufenden Spiels wird zuvor nachgefragt.
- **Datenschutz.** Spiele laufen in eigenen Wine-Präfixen ohne Verknüpfungen zu Schreibtisch, Dokumenten oder anderen Benutzerordnern. Sitzungsprotokolle bleiben auf deinem Mac und können in den Einstellungen deaktiviert werden. Aus Diagnosepaketen für Fehlerberichte werden Pfade und Tokens entfernt.

**Manuell überprüft (macOS 27.0.1)**

Die drei Spiele in der Tabelle starten und laufen mit einer Anti-Cheat-Umgehung aus der Community. Keines benötigt Änderungen an `/etc/hosts` oder Administratorrechte. Gemessen auf einem MacBook Pro 14″ mit M5 Pro (48 GB) und einem Basismodell mit M5 (16 GB). Zenless Zone Zero verwendete auf beiden dasselbe Grafikpreset.

| Spiel | Standard-Backend | M5 Pro, 48 GB | M5, 16 GB |
|---|---|---|---|
| Honkai: Star Rail 4.6 | D3DMetal, Limit 60 FPS | 60 FPS auf Ultra. Etwa halb so viel CPU-Last wie DXMT, GPU-Zeit etwa 6,5 ms statt 9 ms. | Noch nicht gemessen. |
| Zenless Zone Zero | D3DMetal, DirectX 12 | 120 FPS auf Hoch, Einbrüche im Kampf bleiben über 115. Mit Raytracing auf Niedrig: 70–90 FPS. | 70–110 FPS auf Hoch im Kampf, abhängig von Gegnern und Effekten auf dem Bildschirm. Mit Raytracing auf Niedrig: 50–60 FPS. |
| Genshin Impact 7.1 | D3DMetal, Limit 60 FPS | Stabile 60 FPS auf Ultra bei 1800×1169 und Renderauflösung 1,2, gleichmäßige Framezeiten. Mit freigeschalteter Bildrate: 120 FPS. | 60 FPS bei 1512×982 und Renderauflösung 1,2. |

DXMT funktioniert mit jedem Spiel und bleibt als Open-Source-Alternative verfügbar. Das Limit von 60 FPS beseitigt ungleichmäßige Framezeiten in Star Rail und Genshin und kann pro Spiel geändert werden.

**In Arbeit**

- **Versionen für Festlandchina (Beta).** Ein Regionsschalter in den Einstellungen zeigt 原神, 崩坏：星穹铁道 und 绝区零 mit eigenen Installationen, Präfixen und Einstellungen. 绝区零 lässt sich von den miHoYo-Servern installieren und läuft mit unserem [Wine-crypt32-Fix](https://github.com/deruta74/MacGacha/releases/tag/crypt32-fix-wine-11.20-1) über den Anmeldebildschirm hinaus. Ein Tester hat sich in 原神 7.2 mit D3DMetal angemeldet und gespielt. 崩坏：星穹铁道 muss noch im Spiel getestet werden, und die Anmeldung in 绝区零 wurde nicht geprüft. Tester mit entsprechenden Konten sind willkommen.
- **Neustart nach einem Hotfix innerhalb von Star Rail.** Im bislang einzigen Test startete das Spiel ohne sein Anmeldefenster neu. Nach einem erneuten Start über MacGacha funktionierte die Anmeldung wie gewohnt.
- **Veröffentlichungstag mit vorzeitigem Herunterladen**, der noch mit der nächsten Spielversion von Anfang bis Ende getestet werden muss.

**Als Nächstes**

1. **Head-Tracking für 3D-Audio.** Kopfhörerbewegungen bei räumlicher Wiedergabe berücksichtigen.

<a id="feedback"></a>

## Feedback

Einen Fehler gefunden oder eine Idee? [Erstelle ein Issue](https://github.com/deruta74/MacGacha/issues) und beschreibe deine Schritte und das Ergebnis, dein Mac-Modell, die macOS-Version, das Spiel und dessen Grafik-Backend. Bei Installations- oder Startproblemen hänge ein Diagnosepaket an: **Diagnose** in der Seitenleiste → **Diagnosepaket exportieren …**. Pfade und Tokens werden daraus entfernt.

## Ist das sicher?

Die Nutzung erfolgt auf eigenes Risiko. Damit Spiele unter Wine laufen, verwendet MacGacha Anti-Cheat-Umgehungen aus der Community (jadeite, Steam-Launcher-Shim). Das kann gegen die Nutzungsbedingungen von HoYoverse verstoßen. Eine Kontosperre ist möglich, wenn auch unwahrscheinlich. Wenn du Bedenken hast, teste zuerst mit einem neuen kostenlosen Konto.

Standardmäßig lädt MacGacha Spiele nur von den offiziellen HoYoverse-Servern und überprüft jede Datei. Es verändert den Spielprozess nicht, bearbeitet niemals `/etc/hosts` und fragt nie nach deinem Passwort. Jedes Spiel läuft in einem eigenen Wine-Präfix ohne Zugriff auf Schreibtisch oder Dokumente. Optionale Funktionen, die den Spielprozess verändern, etwa die Freischaltung der Bildrate in Genshin Impact, sind **standardmäßig deaktiviert**. Vor dem ersten Aktivieren warnt MacGacha vor dem zusätzlichen Sperrrisiko.

## Haftungsausschluss

MacGacha ist ein inoffizielles Community-Projekt. Es ist weder mit HoYoverse (COGNOSPHERE) oder Apple Inc. verbunden noch wird es von diesen unterstützt oder empfohlen. Alle Spielnamen und Marken gehören ihren jeweiligen Eigentümern.

- Die Nutzung von Drittanbieter-Launchern kann gegen die Nutzungsbedingungen von HoYoverse verstoßen. Nutzung auf eigenes Risiko.
- Unter Wine verhindert der Anti-Cheat-Schutz den Start der Spiele. MacGacha nutzt dafür Community-Umgehungen: [jadeite](https://codeberg.org/mkrsym1/jadeite) für Star Rail und zusätzlich die Sperrung eines Spielservers über einen lokalen Proxy während des Spiels sowie einen Steam-Launcher-Shim für Genshin Impact und Zenless Zone Zero. Diese Umgehungen können gegen die Nutzungsbedingungen verstoßen und zu einer Kontosperre führen. Standardmäßig verändert MacGacha den Spielprozess nicht. Optionale Funktionen wie die Freischaltung der Bildrate in Genshin Impact tun dies, sind aber standardmäßig deaktiviert. Vor ihrer Aktivierung warnt MacGacha vor dem Sperrrisiko.
- Die Software wird im vorliegenden Zustand bereitgestellt. Die Autoren haften nicht für Kontosperren, Datenverlust oder sonstige Schäden.
- D3DMetal und Game Porting Toolkit sind © Apple Inc. und unterliegen den Bedingungen von Apple. Der Launcher fordert dich vor dem Herunterladen der Komponente auf, diese Bedingungen anzunehmen.

## Verwandte Projekte

- [DXMT](https://github.com/3Shain/dxmt): eine Metal-basierte Übersetzungsschicht für Direct3D 11 und eines der beiden Grafik-Backends von MacGacha.
- [jadeite](https://codeberg.org/mkrsym1/jadeite): die Anti-Cheat-Umgehung, die MacGacha für Star Rail verwendet.
- [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock): ein Werkzeug zum Freischalten der Bildrate, dessen Methode MacGacha für Genshin Impact nutzt.

## Besonderer Dank

- Dem [Wine](https://www.winehq.org)-Projekt und CodeWeavers für den offenen Wine-Quellcode von CrossOver.
- 3Shain für DXMT und yaagl, auf dessen Untersuchungen zum Spielstart MacGacha aufbaut.
- dbc-hbin für den Wine-11.20-Fork, auf dem MacGacha Wine basiert, und für die Builds von Wine 11.20 + D3DMetal.
- HouSisong für [HDiffPatch](https://github.com/sisong/HDiffPatch), den Patch-Decoder unter der MIT-Lizenz.
- mkrsym1 für jadeite.
- 34736384 für [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock), dessen Methode unsere Bildratenfreischaltung für Genshin Impact verwendet.
- Valve für Proton, aus dessen Quellcode unser Steam-Launcher-Shim stammt.
- an-anime-team, über dessen Bugtracker die Ursache des Absturzes der Festlandchina-Version gefunden wurde ([AAGL #572](https://github.com/an-anime-team/an-anime-game-launcher/issues/572)), und Michael Nelson für den Fix im Wine-Hauptprojekt ([MR 11824](https://gitlab.winehq.org/wine/wine/-/merge_requests/11824)).
- Apple für D3DMetal und Game Porting Toolkit.

## Lizenz

Copyright (C) 2026 deruta74. MacGacha ist freie Software unter der [GNU General Public License v3.0](../LICENSE) mit einer zusätzlichen Bedingung gemäß GPL-Abschnitt 7(b) (siehe [NOTICE](../NOTICE)): Der Link zum Originalprojekt, https://github.com/deruta74/MacGacha, muss in jeder weitergegebenen (verbreiteten) Kopie und in jedem verbreiteten Werk auf Grundlage von MacGacha erhalten bleiben, sowohl im Quellcode als auch im Infofenster. Private Änderungen, die nicht verbreitet werden, sind davon nicht betroffen. Jede verbreitete Version, ob verändert oder kostenpflichtig, muss unter GPL-3.0 bleiben und ihren Quellcode zugänglich machen.

Komponenten, die der Launcher zur Laufzeit herunterlädt (MacGacha Wine und andere Wine-Builds, DXMT, D3DMetal, jadeite, der Steam-Shim, das Surround-Audio-Modul und das Genshin-Hilfsmodul für die Bildrate), sowie die Spiele selbst unterliegen ihren eigenen Lizenzen und Bedingungen.
