# VansonMod

<p align="center">
  <img src="https://repository-images.githubusercontent.com/1109090336/135167c3-e943-48a9-aa0d-67b3c21e844d" alt="VansonMod Social Preview" width="100%"/>
</p>

**iOS-Memory-Editor, Pointer-Analyse, RVA-Patcher und Prozessmanager für TrollStore (Jailbreak optional). Unterstützt Hex-Bearbeitung, Wertesuche und Backup/Wiederherstellung**

[English](../README.md) | [简体中文](./README_CN.md) | [繁體中文](./README_TW.md) | [العربية](./README_AR.md) | **Deutsch** | [Español](./README_ES.md) | [Français](./README_FR.md) | [日本語](./README_JA.md) | [한국어](./README_KO.md) | [Português](./README_PT.md) | [Русский](./README_RU.md) | [ไทย](./README_TH.md) | [Tiếng Việt](./README_VI.md)

![Platform](https://img.shields.io/badge/Platform-iOS%2014.0%2B-black)
![Support](https://img.shields.io/badge/Support-TrollStore-blue)
![License](https://img.shields.io/badge/License-GPL--3.0-green)

> [![Join Telegram](https://img.shields.io/badge/Join-Telegram%20Channel-blue?logo=telegram&logoWidth=20&labelColor=26A5E4&color=white)](https://t.me/VansonMod)

---

## Einführung

**VansonMod** ist ein eigenständiges iOS-Debugging-Tool für die **TrollStore**-Umgebung. Es arbeitet extern und ist nicht auf klassische Tweak-Injektion angewiesen. Dadurch bleiben viele typische Workflows auch auf nicht gejailbreakten Geräten verfügbar: Prozessauswahl, Speicher-Suche, Speicher-Browser, Pointer-Analyse und -Verifikation, Signaturanalyse, Skripte und Backup-Verwaltung.

Auf gejailbreakten Geräten bietet VansonMod zusätzlich tiefere Code-Workflows wie **RVA Patch** und **Hardware-Watchpoint-Monitoring**. Die aktuelle Version ist längst mehr als nur ein Memory-Scanner und entwickelt sich zu einer umfassenderen iOS-Debugging-Workstation.

## Kompatibilität

- **Unter TrollStore / ohne Jailbreak verfügbar**: Prozessauswahl, Memory-Search, Nearby-Search, Ergebnisfilter, Speicher-Browser, Hex-Editor, Pointer-Analyse und -Verifikation, Signaturanalyse, Skript-Tools, Backup-Verwaltung sowie Theme-/Sprach-/Icon-Einstellungen.
- **Funktionen mit Abhängigkeit vom target task port**: einige Runtime-Funktionen benötigen erfolgreichen Zugriff auf den task port des Zielprozesses; das Verhalten kann je nach Umgebung und App-Zustand variieren.
- **Für Jailbreak empfohlen oder darauf beschränkt**: `RVA Patch`, `RVA-Record-Management` und `Hardware-Watchpoints` sind vor allem für Umgebungen wie **Dopamine / palera1n** gedacht.
- **Warum**: auf Geräten ohne Jailbreak erzwingt **AMFI** strikte Code-Signatur-Prüfungen. Direkte Änderungen am ausführbaren Segment (`__TEXT`) führen normalerweise sofort zum Absturz der Ziel-App.

## Sprachunterstützung

- Integrierte Sprachen: 简体中文, 繁體中文, English, العربية, Deutsch, Español, Français, 日本語, 한국어, Português, Русский, ไทย, Tiếng Việt.

## Navigation

- **App Selection**: laufende Prozesse, alle installierten Apps oder Systemprozesse anzeigen; Suche per Name / Bundle ID / PID; direkt anhängen, öffnen, beenden, sichern oder Code-Änderungen prüfen.
- **Memory Debug**: exakte, fuzzy, gruppierte, Bereichs- und Nearby-Suche, Ergebnisfilter, Such-Timeline zur Wiederherstellung früherer Ergebnis-Snapshots, Undo für die letzte manuelle Wertänderung, Batch-Bearbeitung sowie Sprung in Wert- oder Hex-Ansicht.
- **RVA Debug**: Patches nach Modul und Offset anwenden und RVA-Einträge verwalten.
- **Toolbox**: Memory-Locks, Favoriten, Pointer, RVA, Signaturen, Verifier-Dateien und Skripte zentral verwalten.
- **Settings**: Theme, Sprache, Icons, Tab-Reihenfolge, Suchbereiche, Float-Toleranz, Ergebnislimit und Update-Checks konfigurieren; Tabs lassen sich auch per langem Druck auf das untere Menü schnell umsortieren.

## Höhepunkte

- **Prozess- und App-Verwaltung**: `Running / All / System`-Ansichten, lokalisierte App-Namen, Versionsanzeige, Favoriten, PID-/Bundle-ID-Kopie, schneller App-Start und Prozessbeendigung.
- **Speichersuche und Batch-Bearbeitung**: exakte, fuzzy, Gruppen-, Bereichs- und Nearby-Suche, Such-Timeline-Snapshots mit Wiederherstellung, Undo für manuelle Änderungen, größer/kleiner/zwischen-Filter, feste Werte, inkrementelle Bearbeitung, Massen-Lock und Massen-Favoriten.
- **Speicher-Browser und Hex-Editor**: Adresssprung, Auto-Refresh, String-Ansicht, Massenkopie von Adressen; der Hex-Editor unterstützt `Hex / Split / Text`, Zeilenbearbeitung und Offset-Sprünge.
- **Pointer-Analyse und Verifikation**: manuelle oder automatische Pointer-Ketten, statisch / dynamisch / alle / Backtrack, Echtzeit-Verifikation, Snapshot-Vergleich und Import/Export von Verifier-Dateien.
- **Signaturen und Skripte**: Signaturanalyse ab beliebiger Adresse, Modulbereich, globale Suche und Smart Mask; integrierte JavaScript-Laufzeit mit Anleitungen und Beispielen direkt in VM.
- **RVA, Watchpoints und Prozess-Audit**: Modulauswahl, Offset-Patches, ARM64-Presets und RVA-Verwaltung; mit Jailbreak auch Hardware-Watchpoints. Das Prozess-Audit zeigt, welche Code-Positionen oder RVA-Werte sich vor und nach dem Start der Ziel-App geändert haben.
- **Erlebnis und Einstellungen**: Theme-Wechsel, Sprachwechsel, Icon-Wechsel, Tab-Sortierung, Fuzzy-Suchbereich, Lock-Intervall, Ruhezustand verhindern sowie Unterstützung für iPad Split View, Querformat und Stage Manager.

## CE-Debug-Dienst und MCP-Zusammenarbeit

- **CE-Debug-Dienst**: integriertes `ceserver v6` (Standardport `52736`) mit USB-Loopback und optionaler LAN-Bindung; Remote-Schreiben, Hardware-Watchpoints und Debug-Register bleiben hinter Schreib-Gate und Jailbreak-Prüfungen; nicht unterstützte Befehle melden auf Nicht-Jailbreak-Geräten explizite Fehler.
- **MCP-Zusammenarbeit**: integriertes MCP Streamable HTTP mit SSE (Standardport `52737`), Protokollversionen `2024-11-05` / `2025-06-18` / `2025-11-25` und Pro-Toolset (44 Tools im Write Mode, 34 sichtbar im Read Mode); Bearer-Token liegen im Keychain, optionaler LAN-Zugriff mit strenger Origin-Prüfung und unabhängigem Schreib-Gate.
- **Desktop-Kanal & Konfigurationsexport**: CE/MCP-Dienste, Ports, Protokollversion, Bearer-Authentifizierung, LAN-Schalter und Live-Protokolle verwalten; fertige Konfigurationen für Cursor, CodeBuddy, WorkBuddy, Codex, Antigravity, Claude und OpenMinis exportieren.

## Oberflächenvorschau

Im Repository sind keine Vorschaubilder enthalten; siehe die Abschnitte „Höhepunkte“ und „CE-Debug-Dienst und MCP-Zusammenarbeit“ oben für eine textliche Übersicht der Oberfläche.

---

## Verwandtes Projekt

Für eine dylib-Edition für injizierte Runtime-Workflows siehe [VansonLoader](https://github.com/vaenshine/vansonloader), die begleitende dylib-Ableitung von VansonMod.

---

## Änderungsprotokoll

Siehe [Releases](https://github.com/vaenshine/VansonMod/releases).

---

## Installation

1. Lade die neueste `.tipa` von [Releases](https://github.com/vaenshine/VansonMod/releases) herunter.
2. Installiere sie mit **TrollStore**.
3. Starte die App, wähle einen Zielprozess und beginne mit dem Debugging.

---

## Aus dem Quellcode bauen

Voraussetzungen: Theos, Xcode Command Line Tools, Python 3, `ar`, `tar`, `zip` und `unzip`.

```sh
make clean package FINALPACKAGE=1 DEBUG=0
./scripts/release.sh
```

Siehe [CONTRIBUTING](../CONTRIBUTING.md) fuer Beitragsregeln und [SECURITY](../SECURITY.md) fuer private Sicherheitsmeldungen.

---

## Danksagungen

*   Entwickler: **Vaenshine**
*   Besonderer Dank: **Gey1ist**, **Xiczee**, **Zoomin**
*   Community-Unterstützung: [iOSGods.com](https://iosgods.com/)

---

## Haftungsausschluss

Dieses Tool dient der **Sicherheitsforschung, dem Erlernen von Reverse Engineering und autorisierten technischen Tests**. GPL-3.0 erlaubt eine kostenpflichtige Weitergabe bei vollständiger Einhaltung der Lizenz. Verwenden Sie das Tool in rechtmäßigen, autorisierten Umgebungen und beachten Sie die geltenden Regeln der Ziel-Apps und -Systeme. Nutzer tragen die Verantwortung für ihre Handlungen sowie die daraus entstehenden Risiken und rechtlichen Folgen.

---

## Wichtiger Hinweis

Dieses Projekt ist unter GPL-3.0 Open Source. Die Entwicklung basiert auf technischer Forschung und Community-Austausch.

---

## Lizenz

GPL-3.0. Siehe [LICENSE](../LICENSE).

## Weitergabe und Projektidentität

Offizielle VansonMod-Versionen werden kostenlos über die [Releases](https://github.com/vaenshine/VansonMod/releases)-Seite dieses Repositorys veröffentlicht.

Das Projekt fördert kostenlosen Zugang und kostenlose Weitergabe über offizielle Quellen. Der Maintainer unterstützt oder empfiehlt den kostenpflichtigen Weiterverkauf unveränderter offizieller Pakete nicht. Ein solcher Weiterverkauf besitzt weder den Status eines offiziellen Vertriebskanals noch eines Projektpartners. Die von GPL-3.0 gewährten Weitergaberechte bleiben unverändert.

GPL-3.0 erlaubt Dritten die kostenpflichtige Weitergabe unveränderter oder veränderter Kopien. Distributoren müssen alle anwendbaren GPL-3.0-Pflichten erfüllen, einschließlich der Beibehaltung erforderlicher Hinweise, der Beilage der Lizenz, des Zugangs zum vollständigen korrespondierenden Quellcode und der eindeutigen Kennzeichnung veränderter Versionen.

Der Name VansonMod, das Logo, das App-Symbol und die offizielle Projektidentität sind geschützte Projektkennzeichen. Drittanbieter müssen ihren unabhängigen, inoffiziellen Status klar angeben und Darstellungen vermeiden, die eine Autorisierung, Förderung, Empfehlung oder Verbindung mit dem Projekt oder seinem Maintainer nahelegen.

Einzelheiten enthält die [Marken- und Distributionsrichtlinie](../TRADEMARKS.md).

---

## Star-Verlauf

[![Star History Chart](https://api.star-history.com/chart?repos=vaenshine/VansonMod&type=date&legend=bottom-right&sealed_token=7GKlgSNa_RYfyFti6u-PKeTxObIt1P6yp9ExhaBjWXgxI78k9FV3xLprlOPWX_Rx4DkQRZ_ub-lWHoqPsTekAaDxkiZKMUhSqDuSCrqhTDn9cR8jQAE_pQ)](https://www.star-history.com/?repos=vaenshine%2FVansonMod&type=date&legend=bottom-right)
