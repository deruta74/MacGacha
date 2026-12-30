# MacGacha — universeller Launcher für HoYoverse-Spiele auf Apple Silicon

[![English](https://img.shields.io/badge/English-555555?style=for-the-badge)](../README.md)
[![Русский](https://img.shields.io/badge/%D0%A0%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9-555555?style=for-the-badge)](README.ru.md)
[![Українська](https://img.shields.io/badge/%D0%A3%D0%BA%D1%80%D0%B0%D1%97%D0%BD%D1%81%D1%8C%D0%BA%D0%B0-555555?style=for-the-badge)](README.uk.md)
[![Deutsch](https://img.shields.io/badge/Deutsch-0078D4?style=for-the-badge)](README.de.md)
[![Français](https://img.shields.io/badge/Fran%C3%A7ais-555555?style=for-the-badge)](README.fr.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-555555?style=for-the-badge)](README.zh-CN.md)
[![日本語](https://img.shields.io/badge/%E6%97%A5%E6%9C%AC%E8%AA%9E-555555?style=for-the-badge)](README.ja.md)

> ✨ **[MacGacha 0.5.2](https://github.com/deruta74/MacGacha/releases/tag/v0.5.2) ist da.** Ein Spiel kann nach seinem Update von selbst starten, Wine-Profile haben Namen und einen Umschalter neben „Spielen“, „Fehler melden…“ füllt das GitHub-Formular für dich aus, und neue Versionen von Wine, DXMT und D3DMetal können ohne MacGacha-Update erscheinen. Du nutzt bereits Version 0.3.1 oder neuer? MacGacha aktualisiert sich selbst. Etwas entdeckt? Bitte [melde es](#feedback).

Ein nativer macOS-Launcher für **Genshin Impact**, **Honkai: Star Rail**, **Zenless Zone Zero**, **Honkai Impact 3rd** und **Petit Planet** auf Apple Silicon. Er installiert, aktualisiert und überprüft die Spiele über die offiziellen Server von HoYoverse, verwaltet Wine / DXMT / D3DMetal und startet jedes Spiel mit einem Klick.

- **macOS:** 15.4 oder neuer.
  - macOS 27 oder neuer: die Hauptversion, `MacGacha-<version>.dmg`.
  - macOS 15.4 bis einschließlich 26: die experimentelle Legacy-Version, `MacGacha-<version>-legacy.dmg`. Surround-Sound erfordert macOS 26. Genshin Impact läuft unter macOS 15.8 mit D3DMetal, einschließlich der Bildratenfreigabe.
- **Mac:** Apple Silicon mit Rosetta 2. Bei Bedarf bietet MacGacha an, Rosetta 2 zu installieren.

Code und Dokumentation in diesem Repository können mithilfe großer Sprachmodelle (LLMs) und KI-Agenten geschrieben oder geändert werden. Die Software wird unter der [GPL-3.0-Lizenz](../LICENSE) im vorliegenden Zustand und ohne Gewährleistung bereitgestellt.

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

| Danach installieren | Warteschlange |
|---|---|
| ![Installationsdialog mit der Option „Danach“, während ein anderes Spiel lädt, mit Sprachpaketen und geschätztem Speicherbedarf](../assets/screenshots/install.jpg) | ![Petit Planet an zweiter Stelle der Warteschlange, startet von selbst, sobald die Downloads davor fertig sind](../assets/screenshots/queued.jpg) |

| Download | Einrichtung mit einem Klick |
|---|---|
| ![Laufender Download von Zenless Zone Zero mit Geschwindigkeit, Restzeit und Pausefunktion](../assets/screenshots/progress.jpg) | ![Einrichtungsdialog mit benötigter Laufzeitumgebung und deren Größe](../assets/screenshots/setup.jpg) |

| Festlandchina |
|---|
| ![Region Festlandchina mit Oberfläche auf vereinfachtem Chinesisch](../assets/screenshots/region-cn.jpg) |

<p align="center"><img src="../assets/screenshots/settings.jpg" width="360" alt="Einstellungen für Sprache, Region, Updates und Spielmodus"></p>

## Funktionen

- **Fünf Spiele von offiziellen Servern.** Installiere, aktualisiere, überprüfe und repariere Genshin Impact, Honkai: Star Rail, Zenless Zone Zero, Honkai Impact 3rd (fünf globale Server und Festlandchina) und Petit Planet über die Server von HoYoverse. Je nach Spiel stehen Sprachpakete, vorzeitiges Herunterladen und kleinere Patch-Updates zur Verfügung. Die Versionen für Festlandchina sind in der Beta-Phase. Der Spielstart von Petit Planet wurde noch nicht überprüft.
- **Spielstart mit einem Klick.** MacGacha richtet Wine mit DXMT oder D3DMetal für jedes Spiel ein, startet es und stellt nach dem Beenden den ursprünglichen Zustand wieder her. Beim Spielen im Vollbild ist der macOS-Spielmodus standardmäßig aktiviert. Die Laufzeitumgebungen werden im Hintergrund aktualisiert. Mit einem Klick wechselst du zurück zu einer früheren Version.
- **Downloads nach Bedarf.** Pausiere Downloads, setze sie fort und begrenze die Geschwindigkeit. Mit **Danach installieren** kannst du mehrere Spiele in die Warteschlange stellen. Mit **Später installieren** kannst du Installationen planen. Die Update-Warteschlange ermöglicht leise Downloads über Nacht. Auf Wunsch laufen Downloads auch beim Spielen weiter.
- **Einstellungen pro Spiel.** Bildratenlimit, Bildschirm, Metal HUD, Surround-Sound mit 3D-Audio, 120 FPS in Star Rail und optionale Freischaltung der Bildrate in Genshin Impact.
- **Debug-Modus.** Zeichne einen Spielstart auf, markiere den Zeitpunkt eines Problems und prüfe eine bereinigte Kopie vor dem Teilen. Startoptionen und Surround 3 kannst du für jedes Spiel einzeln testen.
- **Spielebibliothek verwalten.** Verschiebe Spiele zwischen Laufwerken, spiele von einem externen Laufwerk, gib Speicherplatz frei, erstelle Verknüpfungen, erfasse deine Spielzeit, exportiere auf Wunsch den Gebetsverlauf und installiere Miliastra Sandbox.
- **HoYoPlay-Optik.** Animierte Hintergründe, Versionshighlights und Events. Die Oberfläche ist in 14 Sprachen verfügbar.
- **Integrierte Wiederherstellung.** Downloads lassen sich nach einem Absturz fortsetzen, und MacGacha stellt Spieldateien wieder her. Wenn ein Spiel nicht startet, helfen die Startdetails weiter.

<a id="roadmap"></a>
Alle Funktionen im Detail, die Ergebnisse der manuellen Tests und die nächsten Schritte stehen in der [Roadmap](ROADMAP.de.md).

<a id="feedback"></a>

## Feedback

Einen Fehler gefunden oder eine Idee? [Erstelle ein Issue](https://github.com/deruta74/MacGacha/issues/new/choose) und fülle das Formular aus. Es fragt nach deinen Schritten und dem Ergebnis, deinem Mac-Modell, der macOS-Version, dem Spiel und dessen Grafik-Backend. Bei Installations- oder Startproblemen hänge ein Diagnosepaket an: **Diagnose** in der Seitenleiste → **Diagnosepaket exportieren …**. Pfade und Tokens werden daraus entfernt.

Mit **Fehler melden…** unter **Startdetails** oder **Diagnose** kannst du einen Entwurf prüfen und kopieren oder das vorausgefüllte GitHub-Formular öffnen. Beim Öffnen sendet MacGacha die angezeigten Textfelder an GitHub. Wähle die vorgeschlagenen Optionen aus, ergänze deine Schritte und sende den Bericht selbst ab.

## Ist das sicher?

Die Nutzung erfolgt auf eigenes Risiko. Die Nutzung eines Drittanbieter-Launchers kann gegen die Nutzungsbedingungen von HoYoverse verstoßen. Unter Wine verhindert der Anti-Cheat-Schutz den Start der Spiele. MacGacha nutzt deshalb Umgehungslösungen aus der Community. Für Star Rail kommt [jadeite](https://codeberg.org/mkrsym1/jadeite) zum Einsatz. Während das Spiel läuft, wird außerdem ein Spielserver über einen lokalen Proxy gesperrt. Für die anderen Spiele kommt ein Steam-Launcher-Shim zum Einsatz. Auch diese Umgehungslösungen können gegen die Nutzungsbedingungen verstoßen. Eine Kontosperre ist möglich, wenn auch unwahrscheinlich. Wenn du Bedenken hast, teste zuerst mit einem neuen kostenlosen Konto.

Standardmäßig lädt MacGacha Spiele nur von den offiziellen HoYoverse-Servern und überprüft jede Datei. Es verändert den Spielprozess nicht, bearbeitet niemals `/etc/hosts` und fragt nie nach deinem Passwort. Jedes Spiel läuft in einem eigenen Wine-Präfix ohne Zugriff auf Schreibtisch oder Dokumente.

Optionale Funktionen, die den Spielprozess verändern, etwa die Freischaltung der Bildrate in Genshin Impact, sind **standardmäßig deaktiviert**. Vor dem ersten Aktivieren warnt MacGacha vor dem zusätzlichen Sperrrisiko.

## Haftungsausschluss

MacGacha ist ein inoffizielles Community-Projekt. Es ist weder mit HoYoverse (COGNOSPHERE) oder Apple Inc. verbunden noch wird es von diesen unterstützt oder empfohlen. Alle Spielnamen und Marken gehören ihren jeweiligen Eigentümern.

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
