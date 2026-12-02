---
projet: Reset_pack
etat: en-cours
---

## 2026-12-02 — Pendant un stream Moonlight, l'écran 34" 21:9 passe en 16:9, puis revient en 21:9 à la fin

### Fait
- **Passage en 16:9 dans les scripts mono-écran.** Au début du stream, l'écran gardé prend la forme de l'écran du
  client. L'ordre d'essai :
  - la résolution demandée par Moonlight (`SUNSHINE_CLIENT_WIDTH/HEIGHT`) ;
  - sinon 2560×1440 ;
  - puis 1920×1080.

  Il garde sa fréquence si le pilote l'accepte. Chaque essai est vérifié en relisant la liste des écrans.
- **À la fin du stream**, l'undo remet le 21:9 par `/LoadConfig`, puis contrôle la résolution et la remet
  explicitement si besoin.
- **Réglage :** `monoEcran.resolution` = `client` | `fixed` | `off` dans `config/remote.json`.
- **`dd_configuration_option = disabled`** est imposé dans `sunshine.conf`.
- **Tests :** 19 nouveaux tests (le fichier Remote passe de 51 à 70). La suite complète donne 319 OK, et PSSA ne fait
  aucune remarque. Le test de bout en bout sous PowerShell 5.1 vérifie que la résolution du client arrive bien par les
  variables d'environnement.
- **Pas encore essayé sur l'OMEN.** Le nom de la colonne « Frequency » de MultiMonitorTool est supposé : sans elle,
  le mode est appliqué sans imposer de fréquence.

### Défis
- **Le 27/11, Moonlight ne joignait pas l'OMEN hors de la maison.** Trois causes s'empilaient, trouvées depuis EXODIUS :
  - l'OMEN était hors ligne dans Tailscale depuis environ 18 h. C'était la cause bloquante, réglée côté OMEN ;
  - Moonlight n'avait enregistré que l'adresse locale, l'IP publique de la box et une IPv6. Aucune ne passe, puisque
    aucun port n'est ouvert et que le pare-feu Sunshine n'accepte que Tailscale. Réglé en ajoutant l'IP Tailscale à la
    main ;
  - le Wi-Fi bloquait l'UDP (`tailscale netcheck` : `UDP: false`). Tailscale passait donc par un relais à Londres,
    à environ 110 ms.
- **Avec le 34" seul branché, le script sortait en « déjà mono-écran » sans rien sauvegarder.** Le 16:9 n'aurait alors
  jamais été défait. L'état mémorise maintenant aussi la résolution d'origine, et un 2ᵉ « do » ne resauvegarde pas
  l'agencement réduit.
- **Le relais par tâche planifiée perd les variables de Sunshine.** Le script lancé par Sunshine dépose donc la
  résolution du client dans `client.json`, que la tâche relit si le fichier a moins de 2 minutes.

### Décisions
- **Les scripts gardent seuls la main sur les écrans,** plutôt que la configuration d'écran intégrée à Sunshine
  (`dd_resolution_option = auto`). Avec deux maîtres, l'agencement sauvegardé au début du stream pourrait figer le
  16:9.
- **Jamais une résolution plus grande que celle de l'écran** (pas de suréchantillonnage), et 3 essais au plus, pour ne
  pas retarder l'ouverture du stream.

### Pour l'article
- **« Le 34 pouces qui rendait le stream illisible » :** une image 21:9 sur un portable 16:9 donne un bandeau. La
  correction tient en quelques secondes au début de chaque stream.
- **Une connexion qui ne marche pas, trois causes empilées :** il a fallu les lever une par une.

## 2026-11-25 — Le pack sait monter le nouveau PC OMEN 35L de bout en bout, sans le resetter

### Fait
- Plan matériel du HP OMEN 35L (Core Ultra 7 270K, RTX 5080 16 Go, 32 Go) : `PLAN-OMEN-35L.md`. Image usine HP gardée,
  Crucial P310 récupéré comme disque jeux, carte 10GbE TP-Link TX401 sur la Livebox 7, accès distant depuis EXODIUS.
- Plan système complet `SYSTEME-OMEN-35L.md`. 6 agents (un par dimension) l'ont conçu, un 7ᵉ l'a critiqué, puis j'ai
  arbitré et vérifié ses affirmations dans le code.
- `reset.ps1 -Profile omen|exodius` : le profil impose la liste ET l'ordre des modules ; `debloat` et `drivers` sont
  interdits sur l'OMEN, verrouillé par un test Pester.
- `config/storage-layout.json` : la source unique des chemins par machine (C: écrit, D: lit, X: sauvegarde).
- `format-ssd-jeux.ps1` : efface et reformate le P310 en `D:` « Jeux » (GPT, NTFS, TRIM). Les garde-fous ne sont pas
  contournables (modèle, NVMe, taille, ni disque système ni pagefile), et il faut taper `EFFACER <n°>`.
- 5 nouveaux modules : `13-code`, `14-ml` (WSL, PyTorch cu128, smoke-test GPU), `15-hp-triage`, `16-gaming` et
  `17-remote` (Tailscale, Sunshine limité à Tailscale, mode mono-écran via MultiMonitorTool).
- `migrate-projets.ps1`, `backup-bundles.ps1` (git bundle quotidien), `backup-datasets.ps1`, `verify-omen.ps1`
  (test d'acceptation en lecture seule) et la feuille de route `OMEN-JOUR-J.md`.
- Commit `236eb27` poussé sur `feat/prep-omen-35l`. Tests : 300 Pester OK, 0 erreur PSSA, et la simulation intégrale du
  profil omen passe 15 modules sur 15 sous Windows PowerShell 5.1, sans aucune écriture réelle.

### Défis
- **Le chemin des projets était codé en dur partout.** La 1ʳᵉ idée était une variable `PROJETS_CODE` ; au codage, le
  dry-run de la migration a trouvé bien plus de consommateurs :
  - 8 hooks Agent Monitor ;
  - les serveurs MCP `atlas` et `tom-lefrere`, cités 77 fois dans `.claude.json` et 115 fois dans
    `claude_desktop_config.json` ;
  - le skill `nouveau-projet` et la commande `write-chapter`.

  Plusieurs de ces fichiers sont partagés entre les deux PC via OneDrive : une variable seule ne les corrige pas.
  Levé par un **chemin canonique identique sur les deux machines** : `C:\Dev\03_Projets_Code` est un vrai dossier sur
  l'OMEN et une jonction vers OneDrive sur EXODIUS.
- **Le switch `-DryRun` des scripts racine était écrasé** par le dot-source de `00-helpers` (même variable de portée
  script). Un « dry-run » de `format-ssd-jeux.ps1` aurait pu devenir réel. Levé en capturant le switch avant le
  dot-source ; un test vérifie l'ordre dans les 4 scripts.
- **`return , $tableau` + `@(...)`** donnait un tableau imbriqué : le comptage des dépôts valait toujours 1. Les tests
  l'ont attrapé, et les fonctions émettent maintenant normalement.
- **`git status` sur des dépôts OneDrive « à la demande »** : l'index venu d'EXODIUS ferait re-hacher, donc
  télécharger, chaque fichier suivi (des dizaines de Go). La migration ne lit donc plus que `.git/config`.
- **`05-vscode` ignorait le dry-run.** La simulation a réellement installé une extension sur EXODIUS
  (`anthropic.claude-code`, déjà dans la liste voulue). Et sous PS 5.1 + `ErrorActionPreference=Stop`, un warning node
  sur stderr le faisait planter dès la 1ʳᵉ extension. Corrigé, avec un test de non-régression.

### Idées testées
- **Agents en parallèle pour le code** (ML, tri HP/jeu, remote), chacun avec ses fichiers et ses tests. Gardée :
  60, 61 et 51 tests, 0 remarque PSSA. Chaque agent a trouvé un vrai bug dans son lot ou signalé un manque ailleurs
  (le Game Mode recoupé par `06-tweaks`, Ubuntu sans compte après `wsl --install --no-launch`).
- **Plan d'alimentation « Performances optimales »** : abandonné au profit de Balanced. Intel le recommande pour Arrow
  Lake, et la machine reste allumée 24/7.
- **`HF_HUB_ENABLE_HF_TRANSFER=1`** : retiré. Sans le paquet `hf_transfer`, un `huggingface_hub` ancien échoue ;
  `hf_xet` suffit.

### Décisions
- Projets dans `C:\Dev\03_Projets_Code` hors OneDrive, plutôt qu'un modèle hybride qui obligerait à gérer deux racines
  à vie. La sauvegarde passe par GitHub et des bundles git quotidiens dans OneDrive.
- Docker Desktop plutôt que Docker Engine dans WSL : déjà en place, et le GPU marche directement.
- Sunshine + Moonlight en voie principale, Parsec en secours, sans aucun port ouvert sur la box. Le pare-feu Sunshine
  est limité à `100.64.0.0/10`.
- D: (P310 QLC sans DRAM) ne reçoit que des jeux et des données froides ; Docker, WSL et le deep learning restent sur C:.

### Pour l'article
- « Le dry-run qui n'en était pas un » : deux bugs de dry-run trouvés le même jour, dont un sur un script qui formate un
  disque.
- Le chiffre : 192 occurrences du chemin OneDrive dans les configs Claude, et une jonction qui les rend toutes justes.
- 300 tests et une simulation complète avant de toucher la vraie machine.
