# MacGacha — lanceur universel de jeux HoYoverse sur Apple Silicon

[![English](https://img.shields.io/badge/English-555555?style=for-the-badge)](../README.md)
[![Русский](https://img.shields.io/badge/%D0%A0%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9-555555?style=for-the-badge)](README.ru.md)
[![Українська](https://img.shields.io/badge/%D0%A3%D0%BA%D1%80%D0%B0%D1%97%D0%BD%D1%81%D1%8C%D0%BA%D0%B0-555555?style=for-the-badge)](README.uk.md)
[![Deutsch](https://img.shields.io/badge/Deutsch-555555?style=for-the-badge)](README.de.md)
[![Français](https://img.shields.io/badge/Fran%C3%A7ais-0078D4?style=for-the-badge)](README.fr.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-555555?style=for-the-badge)](README.zh-CN.md)
[![日本語](https://img.shields.io/badge/%E6%97%A5%E6%9C%AC%E8%AA%9E-555555?style=for-the-badge)](README.ja.md)

> ✨ **[MacGacha 0.5.2](https://github.com/deruta74/MacGacha/releases/tag/v0.5.2) est disponible.** Un jeu peut se lancer tout seul une fois sa mise à jour terminée, les profils Wine ont un nom et un sélecteur à côté de Jouer, « Signaler un bug… » remplit le formulaire GitHub pour vous, et de nouvelles versions de Wine, DXMT et D3DMetal peuvent arriver sans mise à jour de MacGacha. Vous utilisez déjà la version 0.3.1 ou une version ultérieure ? MacGacha se met à jour automatiquement. Vous avez remarqué un problème ? [Signalez-le](#feedback).

Un lanceur macOS natif pour **Genshin Impact**, **Honkai: Star Rail**, **Zenless Zone Zero**, **Honkai Impact 3rd** et **P'tite Planète** sur Apple Silicon. Il installe, met à jour et vérifie les jeux depuis les serveurs officiels de HoYoverse, gère les environnements Wine / DXMT / D3DMetal et lance chaque jeu en un clic.

- **macOS :** 15.4 ou une version ultérieure.
  - macOS 27 ou une version ultérieure : la version principale, `MacGacha-<version>.dmg`.
  - macOS 15.4 à 26 inclus : la version expérimentale « legacy », `MacGacha-<version>-legacy.dmg`. Le son surround nécessite macOS 26. Genshin Impact fonctionne sous macOS 15.8 avec D3DMetal, y compris le déblocage de la fréquence d’images.
- **Mac :** Apple Silicon avec Rosetta 2. MacGacha propose d’installer Rosetta 2 si nécessaire.

Le code et la documentation de ce dépôt peuvent être rédigés ou modifiés avec l’aide de grands modèles de langage (LLM) et d’agents d’IA. Le logiciel est fourni sous [licence GPL-3.0](../LICENSE), en l’état, sans garantie.

## Installation

1. Téléchargez `MacGacha-<version>.dmg` pour macOS 27 ou ultérieur, ou la version expérimentale `MacGacha-<version>-legacy.dmg` pour macOS 15.4 à 26 depuis les [versions publiées](https://github.com/deruta74/MacGacha/releases), ouvrez le fichier et faites glisser **MacGacha** dans **Applications**. Chaque version reçoit ses propres mises à jour.
2. Ouvrez MacGacha. L’application n’est ni signée ni notariée par Apple. macOS indique donc qu’il ne peut pas vérifier le développeur. Cliquez sur **Terminé**.
3. Ouvrez **Réglages Système → Confidentialité et sécurité**, faites défiler jusqu’au message concernant MacGacha et cliquez sur **Ouvrir quand même**, puis confirmez.

Si le bouton **Ouvrir quand même** n’apparaît pas, ou si macOS refuse toujours d’ouvrir l’application, retirez l’attribut de quarantaine du téléchargement dans Terminal, puis ouvrez à nouveau MacGacha :

```bash
xattr -dr com.apple.quarantine /Applications/MacGacha.app
```

Cette commande ne modifie que MacGacha, aucun réglage système. Le premier lancement peut prendre un peu de temps pendant que macOS vérifie l’application.

Les versions suivantes sont proposées via **Rechercher les mises à jour…** dans le menu MacGacha. Cette procédure n’est donc nécessaire qu’une fois.

## Captures d’écran

![Lanceur avec l’arrière-plan actuel de Genshin Impact, les nouveautés de la version et les événements](../assets/screenshots/launcher.jpg)

| Réglages du jeu | Avertissement sur le déblocage de la fréquence d’images |
|---|---|
| ![Réglages de Genshin Impact avec déblocage de la fréquence d’images et son surround](../assets/screenshots/game-settings.jpg) | ![Avertissement unique avec compte à rebours avant le déblocage de la fréquence d’images dans Genshin Impact](../assets/screenshots/fps-warning.jpg) |

| Installer ensuite | File d’attente |
|---|---|
| ![Fenêtre d’installation avec l’option « Après l’actuel » pendant le téléchargement d’un autre jeu, avec packs de voix et estimation de l’espace disque](../assets/screenshots/install.jpg) | ![Petit Planet en deuxième position de la file, qui démarre d’elle-même une fois les téléchargements précédents terminés](../assets/screenshots/queued.jpg) |

| Téléchargement | Configuration en un clic |
|---|---|
| ![Téléchargement de Zenless Zone Zero en cours, avec vitesse, temps restant et mise en pause](../assets/screenshots/progress.jpg) | ![Fenêtre de configuration indiquant l’environnement nécessaire au jeu et sa taille](../assets/screenshots/setup.jpg) |

| Chine continentale |
|---|
| ![Région Chine continentale avec l’interface en chinois simplifié](../assets/screenshots/region-cn.jpg) |

<p align="center"><img src="../assets/screenshots/settings.jpg" width="360" alt="Réglages de langue, de région, de mises à jour et de mode Jeu"></p>

## Fonctionnalités

- **Cinq jeux sur les serveurs officiels.** Installez, mettez à jour, vérifiez et réparez Genshin Impact, Honkai: Star Rail, Zenless Zone Zero, Honkai Impact 3rd (cinq serveurs mondiaux et la Chine continentale) et P'tite Planète depuis les serveurs de HoYoverse. Selon le jeu, vous pouvez installer des packs de voix, pré-télécharger les mises à jour ou récupérer des correctifs plus légers. Les éditions de Chine continentale sont en bêta. Le lancement de P'tite Planète reste à vérifier.
- **Lancement en un clic.** MacGacha configure Wine avec DXMT ou D3DMetal pour chaque jeu, le lance et rétablit l’état initial à sa fermeture. Le mode Jeu de macOS est activé par défaut pour jouer en plein écran. Les environnements d’exécution se mettent à jour en arrière-plan. Vous pouvez revenir à une version précédente en un clic.
- **Téléchargements à votre rythme.** Mettez les téléchargements en pause, reprenez-les et limitez leur débit. Utilisez **Installer ensuite** pour mettre plusieurs jeux en file d’attente. Choisissez **Installer plus tard** pour planifier une installation. La file d’attente permet de télécharger les mises à jour en silence la nuit. Vous pouvez aussi autoriser les téléchargements pendant que vous jouez.
- **Réglages par jeu.** Limite d’images par seconde, choix de l’écran, Metal HUD, son surround avec audio spatial, Star Rail à 120 FPS et déblocage facultatif de la fréquence d’images dans Genshin Impact.
- **Mode débogage.** Enregistrez un lancement, marquez l’instant où survient un problème et vérifiez la copie expurgée avant de la partager. Vous pouvez aussi tester les options de lancement et Surround 3 pour chaque jeu.
- **Gestion de la bibliothèque.** Déplacez vos jeux d’un disque à l’autre, jouez depuis un disque externe, libérez de l’espace, créez des raccourcis, suivez votre temps de jeu, exportez votre historique des vœux si vous le souhaitez et installez Miliastra Sandbox.
- **L’apparence de HoYoPlay.** Arrière-plans animés, nouveautés de version et événements. L’interface est disponible en 14 langues.
- **Récupération intégrée.** Après un plantage, vous pouvez reprendre vos téléchargements et MacGacha restaure les fichiers du jeu. Si un jeu ne démarre pas, MacGacha affiche les détails du lancement.

<a id="roadmap"></a>
<a id="feuille-de-route"></a>
Retrouvez toutes les fonctionnalités, les résultats des tests manuels et les prochaines étapes dans la [feuille de route](ROADMAP.fr.md).

<a id="feedback"></a>

## Retours

Vous avez trouvé un bug ou avez une idée ? [Ouvrez un ticket](https://github.com/deruta74/MacGacha/issues/new/choose) et remplissez le formulaire. Il demande vos actions et leur résultat, le modèle de Mac, la version de macOS, le jeu et son moteur graphique. Pour un problème d’installation ou de lancement, joignez un paquet de diagnostic : **Diagnostics** dans la barre latérale → **Exporter le paquet de diagnostic…**. Les chemins et les jetons en sont retirés.

Dans **Détails du lancement** ou **Diagnostics**, **Signaler un bug…** permet de relire et de copier un brouillon ou d’ouvrir le formulaire GitHub prérempli. À l’ouverture, le contenu des champs de texte affichés est transmis à GitHub. Sélectionnez les options proposées, ajoutez vos étapes et envoyez vous-même le rapport.

## Est-ce sûr ?

Utilisez ce logiciel à vos propres risques. L’utilisation d’un lanceur tiers peut contrevenir aux conditions d’utilisation de HoYoverse. Sous Wine, l’anti-triche des jeux les empêche de démarrer. MacGacha utilise donc des contournements issus de la communauté. Pour Star Rail, il utilise [jadeite](https://codeberg.org/mkrsym1/jadeite) et bloque également un serveur du jeu via un proxy local pendant la partie. Les autres jeux utilisent un module de substitution du lanceur Steam. Ces contournements peuvent également contrevenir aux conditions d’utilisation. Un bannissement est possible, même s’il est peu probable. Si cela vous inquiète, essayez d’abord avec un nouveau compte gratuit.

Par défaut, MacGacha télécharge les jeux uniquement depuis les serveurs officiels de HoYoverse et vérifie chaque fichier. Il ne modifie pas le processus du jeu, ne modifie jamais `/etc/hosts` et ne demande jamais votre mot de passe. Chaque jeu tourne dans son propre préfixe Wine sans accès au Bureau ni aux Documents.

Les fonctions facultatives qui modifient le processus du jeu, comme le déblocage de la fréquence d’images de Genshin Impact, sont **désactivées par défaut**. Avant leur première activation, MacGacha vous avertit du risque supplémentaire de bannissement.

## Avertissement

MacGacha est un projet communautaire non officiel. Il n’est ni affilié à HoYoverse (COGNOSPHERE) ou Apple Inc., ni approuvé ou pris en charge par ces entreprises. Tous les noms de jeux et marques appartiennent à leurs propriétaires respectifs.

- Le logiciel est fourni en l’état. Les auteurs ne sont pas responsables des bannissements de comptes, pertes de données ou autres dommages.
- D3DMetal et Game Porting Toolkit sont © Apple Inc. et soumis aux conditions d’Apple. Le lanceur vous demandera d’accepter ces conditions avant de télécharger le composant.

## Projets connexes

- [DXMT](https://github.com/3Shain/dxmt) : une couche de traduction Direct3D 11 fondée sur Metal, l’un des deux moteurs graphiques de MacGacha.
- [jadeite](https://codeberg.org/mkrsym1/jadeite) : le contournement de l’anti-triche utilisé par MacGacha pour Star Rail.
- [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock) : l’outil de déblocage de la fréquence d’images dont MacGacha utilise la méthode pour Genshin Impact.

## Remerciements

- Au projet [Wine](https://www.winehq.org) et à CodeWeavers pour le Wine open source de CrossOver.
- À 3Shain pour DXMT et yaagl, dont les recherches sur le lancement des jeux servent de base à MacGacha.
- À dbc-hbin pour le fork de Wine 11.20 sur lequel repose MacGacha Wine, ainsi que pour les builds Wine 11.20 + D3DMetal.
- À HouSisong pour [HDiffPatch](https://github.com/sisong/HDiffPatch), le décodeur de correctifs sous licence MIT.
- À mkrsym1 pour jadeite.
- À 34736384 pour [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock), dont notre déblocage de la fréquence d’images de Genshin Impact utilise la méthode.
- À Valve pour Proton, dont provient le code de notre module de substitution du lanceur Steam.
- À an-anime-team, dont le suivi des bugs a permis d’identifier le plantage de l’édition de Chine continentale ([AAGL #572](https://github.com/an-anime-team/an-anime-game-launcher/issues/572)), et à Michael Nelson pour le correctif dans le projet Wine principal ([MR 11824](https://gitlab.winehq.org/wine/wine/-/merge_requests/11824)).
- À Apple pour D3DMetal et Game Porting Toolkit.

## Licence

Copyright (C) 2026 deruta74. MacGacha est un logiciel libre sous [GNU General Public License v3.0](../LICENSE), avec une condition supplémentaire au titre de la section 7(b) de la GPL (voir [NOTICE](../NOTICE)) : le lien vers le projet d’origine, https://github.com/deruta74/MacGacha, doit être conservé dans chaque copie transmise (distribuée) et chaque œuvre distribuée fondée sur MacGacha, à la fois dans son code source et dans sa fenêtre « À propos ». Les modifications privées qui ne sont pas distribuées ne sont pas concernées. Toute version distribuée, modifiée ou payante, doit rester sous GPL-3.0 et rendre son code source disponible.

Les composants téléchargés par le lanceur à l’exécution (MacGacha Wine et les autres versions de Wine, DXMT, D3DMetal, jadeite, le module de substitution Steam, le module audio surround et le module auxiliaire de fréquence d’images Genshin), ainsi que les jeux eux-mêmes, sont soumis à leurs propres licences et conditions.
