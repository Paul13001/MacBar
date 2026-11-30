# MacBar 🌡

L'état de ton Mac en direct sur la **Touch Bar** des MacBook Pro : processeur, mémoire, température, ventilateurs, réseau, batterie et les apps qui consomment le plus.

![Aperçu de MacBar](apercu-macbar.png)

## Ce qu'elle affiche

- **CPU** : pourcentage et courbe des dernières 80 secondes (vert → orange → rouge).
- **Mémoire** : utilisée / totale, calculée comme dans le Moniteur d'activité.
- **Température et ventilateur** : température du processeur en °C et vitesse du ventilateur.
- **Le plus gourmand** : l'app qui consomme le plus. Touche-la pour voir le top 8, puis touche deux fois une app pour la quitter.
- **Réseau** : débit descendant ↓ et montant ↑.
- **Batterie** : pourcentage, charge et temps restant.
- **🔥 Alerte surchauffe** : une notification si le processeur reste au-dessus de 90 °C plus d'une minute, avec l'app responsable.

Le bouton dans la bande de droite de la Touch Bar montre la température et le CPU (`46° · 30 %`) et devient rouge quand le Mac chauffe.

Le **menu 🌡** dans la barre des menus donne le détail : GPU, chaque ventilateur, swap, disque libre, apps gourmandes avec « Quitter », Moniteur d'activité et lancement au démarrage.

Si [ClaudeBar](https://github.com/Paul13001/ClaudeBar) ou MusicBar tournent aussi : macOS n'accepte le bouton que d'une seule app dans la bande de droite, alors MacBar y affiche des boutons côte à côte : ✳︎ (ClaudeBar), ♫ (MusicBar) et la température (MacBar).

## Installation

Il faut un Mac avec Touch Bar, macOS 13 ou plus récent, et les outils en ligne de commande Xcode (`xcode-select --install`).

```bash
git clone https://github.com/Paul13001/MacBar.git
cd MacBar
./build.sh
cp -R MacBar.app /Applications/
open /Applications/MacBar.app
```

Aucune autorisation spéciale n'est nécessaire.

## Comment ça marche

- La température et les ventilateurs sont lus dans le **SMC** (le contrôleur matériel des Mac Intel), via IOKit. Sur les Mac Apple Silicon, cette partie affiche « indisponible ».
- Le CPU, la mémoire, le réseau et la batterie viennent des API système de macOS. La liste des apps vient de `ps`.
- La Touch Bar est affichée avec les API privées de macOS (`DFRFoundation`), comme le font MTMR ou Pock.
- Tout tient dans un seul fichier, `main.swift`, compilé avec `swiftc` sans projet Xcode. L'app se met à jour toutes les 2 secondes et consomme presque rien.

Rien n'est envoyé sur Internet.

Voir aussi [ClaudeBar](https://github.com/Paul13001/ClaudeBar), la même idée pour Claude Code.
