# VansonMod

<p align="center">
  <img src="https://repository-images.githubusercontent.com/1109090336/135167c3-e943-48a9-aa0d-67b3c21e844d" alt="VansonMod Social Preview" width="100%"/>
</p>

**Éditeur mémoire iOS, analyse de pointeurs, patcher RVA et gestionnaire de processus pour TrollStore (jailbreak optionnel). Compatible avec l’édition Hex, le scan de valeurs et la sauvegarde/restauration**

[English](../README.md) | [简体中文](./README_CN.md) | [繁體中文](./README_TW.md) | [العربية](./README_AR.md) | [Deutsch](./README_DE.md) | [Español](./README_ES.md) | **Français** | [日本語](./README_JA.md) | [한국어](./README_KO.md) | [Português](./README_PT.md) | [Русский](./README_RU.md) | [ไทย](./README_TH.md) | [Tiếng Việt](./README_VI.md)

![Platform](https://img.shields.io/badge/Platform-iOS%2014.0%2B-black)
![Support](https://img.shields.io/badge/Support-TrollStore-blue)
![License](https://img.shields.io/badge/License-GPL--3.0-green)

> [![Join Telegram](https://img.shields.io/badge/Join-Telegram%20Channel-blue?logo=telegram&logoWidth=20&labelColor=26A5E4&color=white)](https://t.me/VansonMod)

---

## Introduction

**VansonMod** est un outil indépendant de débogage iOS conçu pour l’environnement **TrollStore**. Il fonctionne en externe, sans dépendre d’une injection tweak classique, ce qui permet de conserver de nombreux flux utiles sur les appareils non jailbreakés : sélection de processus, recherche mémoire, navigation mémoire, analyse et vérification de pointeurs, analyse de signatures, scripts et gestion des sauvegardes.

Sur les appareils jailbreakés, VansonMod ouvre aussi des flux plus profonds au niveau du code, comme **RVA Patch** et la **surveillance par watchpoints matériels**. La version actuelle va bien au-delà d’un simple moteur de recherche mémoire et devient un espace de travail de débogage iOS plus complet.

## Compatibilité

- **Disponible sur TrollStore / sans jailbreak** : sélection de processus, recherche mémoire, recherche de proximité, filtrage des résultats, navigateur mémoire, éditeur Hex, analyse et vérification de pointeurs, analyse de signatures, scripts, gestion des sauvegardes et réglages thème/langue/icône.
- **Fonctions dépendant du task port cible** : certaines fonctions runtime nécessitent l’accès au task port du processus cible ; le comportement réel peut varier selon l’environnement et l’état de l’app.
- **Recommandé ou limité au jailbreak** : `RVA Patch`, `gestion des enregistrements RVA` et `watchpoints matériels` sont plus adaptés à des environnements comme **Dopamine / palera1n**.
- **Pourquoi** : sur un appareil non jailbreaké, **AMFI** applique des vérifications strictes de signature. Modifier directement le segment exécutable (`__TEXT`) provoque généralement un crash immédiat de l’app cible.

## Langues prises en charge

- Langues intégrées : 简体中文, 繁體中文, English, العربية, Deutsch, Español, Français, 日本語, 한국어, Português, Русский, ไทย, Tiếng Việt.

## Navigation

- **App Selection** : afficher les processus en cours, toutes les apps installées ou les processus système ; recherche par nom / Bundle ID / PID ; attacher, ouvrir, tuer, sauvegarder ou inspecter les changements de code.
- **Memory Debug** : recherches exactes, fuzzy, groupées, par intervalle et de proximité, filtrage des résultats, timeline de recherche pour restaurer d’anciens snapshots de résultats, annulation de la dernière écriture manuelle, édition en lot, et saut vers les vues valeur ou Hex.
- **RVA Debug** : appliquer des patchs par module et offset, et gérer les enregistrements RVA.
- **Toolbox** : gérer verrous mémoire, favoris, pointeurs, RVA, signatures, fichiers de vérification et scripts.
- **Settings** : configurer thème, langue, icônes, ordre des onglets, plages de recherche, tolérance float, limite de résultats et mises à jour ; l’ordre des onglets peut aussi être modifié rapidement par un appui long sur le menu du bas.

## Points forts

- **Gestion des processus et applications** : vues `Running / All / System`, noms localisés, affichage de version, favoris, copie de PID / Bundle ID, lancement rapide d’app et arrêt de processus.
- **Recherche mémoire et édition en lot** : modes exact, fuzzy, groupé, intervalle et proximité, snapshots de timeline avec restauration, annulation d’écriture manuelle, filtres supérieur / inférieur / entre, écriture fixe, édition incrémentale, verrouillage massif et favoris massifs.
- **Navigateur mémoire et éditeur Hex** : saut d’adresse, rafraîchissement auto, vue chaîne, copie d’adresses en lot ; l’éditeur Hex propose les modes `Hex / Split / Text`, l’édition par ligne et le saut par offset.
- **Analyse et vérification de pointeurs** : chaînes manuelles ou automatiques, modes statique / dynamique / tous / backtrack, vérification temps réel, comparaison par snapshot et import/export de fichiers de vérification.
- **Signatures et scripts** : analyse de signature depuis n’importe quelle adresse, portée par module, recherche globale, smart mask ; environnement JavaScript intégré avec guides et exemples consultables directement dans VM.
- **RVA, watchpoints et audit de processus** : sélection de module, patch par offset, presets ARM64 et gestion RVA ; les watchpoints matériels sont disponibles en jailbreak. L’audit de processus permet de voir quelles positions de code ou valeurs RVA ont changé avant et après l’exécution de l’app cible.
- **Expérience et réglages** : changement de thème, langue, icônes, ordre des onglets, portée fuzzy, fréquence de verrouillage, anti-veille, prise en charge iPad split view, paysage et Stage Manager.

## Service de débogage CE et collaboration MCP

- **Service de débogage CE** : `ceserver v6` intégré (port par défaut `52736`) avec bouclage USB et liaison LAN optionnelle ; les écritures distantes, points de surveillance matériels et registres de débogage restent soumis au verrou d’écriture et aux conditions de jailbreak ; les commandes non prises en charge renvoient des erreurs explicites sur un appareil non jailbreaké.
- **Collaboration MCP** : MCP Streamable HTTP avec SSE intégré (port par défaut `52737`), versions de protocole `2024-11-05` / `2025-06-18` / `2025-11-25` et jeu d’outils Pro (44 outils en Write Mode, 34 visibles en Read Mode) ; les jetons Bearer sont stockés dans le Keychain, avec accès LAN optionnel, validation Origin stricte et verrou d’écriture indépendant.
- **Canal bureau et export de configuration** : gérez les services CE/MCP, ports, version de protocole, authentification Bearer, interrupteurs LAN et journaux en direct ; exportez des configurations prêtes à l’emploi pour Cursor, CodeBuddy, WorkBuddy, Codex, Antigravity, Claude et OpenMinis.

## Aperçu de l’interface

Le dépôt ne contient plus d’images d’aperçu ; consultez les sections « Points forts » et « Service de débogage CE et collaboration MCP » ci-dessus pour une présentation textuelle de l’interface.

---

## Projet associé

Pour une édition dylib destinée aux flux runtime injectés, consultez [VansonLoader](https://github.com/vaenshine/vansonloader), le dérivé dylib compagnon de VansonMod.

---

## Journal des modifications

Consultez [Releases](https://github.com/vaenshine/VansonMod/releases).

---

## Installation

1. Téléchargez le dernier fichier `.tipa` depuis [Releases](https://github.com/vaenshine/VansonMod/releases).
2. Installez-le avec **TrollStore**.
3. Lancez l’app, choisissez un processus cible et commencez le débogage.

---

## Compiler depuis les sources

Prerequis : Theos, Xcode Command Line Tools, Python 3, `ar`, `tar`, `zip` et `unzip`.

```sh
make clean package FINALPACKAGE=1 DEBUG=0
./scripts/release.sh
```

Consultez [CONTRIBUTING](../CONTRIBUTING.md) pour les regles de contribution et [SECURITY](../SECURITY.md) pour les signalements prives de securite.

---

## Crédits

*   Développeur: **Vaenshine**
*   Remerciements particuliers: **Gey1ist**, **Xiczee**, **Zoomin**
*   Soutien communautaire: [iOSGods.com](https://iosgods.com/)

---

## Avertissement

Cet outil est destiné à la **recherche en sécurité, à l’apprentissage de l’ingénierie inverse et aux tests techniques autorisés**. La GPL-3.0 autorise la redistribution payante lorsque le distributeur respecte intégralement la licence. Utilisez l’outil dans des environnements légaux et autorisés et respectez les règles applicables aux apps et systèmes ciblés. L’utilisateur assume la responsabilité de ses opérations, des risques et des conséquences juridiques associées.

---

## Déclaration importante

Ce projet est open source sous GPL-3.0. Le développement repose sur la recherche technique et les échanges communautaires.

---

## Licence

GPL-3.0. Voir [LICENSE](../LICENSE).

## Distribution et identité du projet

Les versions officielles de VansonMod sont publiées gratuitement sur la page [Releases](https://github.com/vaenshine/VansonMod/releases) de ce dépôt.

Le projet encourage l’accès gratuit et le partage gratuit via les sources officielles. Le mainteneur n’approuve ni ne recommande la revente payante de paquets officiels non modifiés. Cette revente ne bénéficie d’aucun statut de canal officiel ou de partenaire du projet. Les droits de redistribution accordés par la GPL-3.0 restent inchangés.

La GPL-3.0 autorise les tiers à redistribuer des copies originales ou modifiées contre rémunération. Les distributeurs doivent respecter toutes les obligations applicables de la GPL-3.0, notamment conserver les mentions requises, fournir la licence, donner accès au code source correspondant complet et identifier clairement les versions modifiées.

Le nom VansonMod, le logo, l’icône de l’app et l’identité officielle du projet sont des identifiants protégés. Les distributeurs tiers doivent indiquer clairement leur statut indépendant et non officiel et éviter toute présentation suggérant une autorisation, un parrainage, une approbation ou une affiliation avec le projet ou son mainteneur.

Consultez la [Politique relative aux marques et à la distribution](../TRADEMARKS.md) pour plus de détails.

---

## Historique des étoiles

[![Star History Chart](https://api.star-history.com/chart?repos=vaenshine/VansonMod&type=date&legend=bottom-right&sealed_token=7GKlgSNa_RYfyFti6u-PKeTxObIt1P6yp9ExhaBjWXgxI78k9FV3xLprlOPWX_Rx4DkQRZ_ub-lWHoqPsTekAaDxkiZKMUhSqDuSCrqhTDn9cR8jQAE_pQ)](https://www.star-history.com/?repos=vaenshine%2FVansonMod&type=date&legend=bottom-right)
