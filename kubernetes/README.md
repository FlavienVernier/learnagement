# Learnagement sur Kubernetes

> Point d'entrée de la migration Docker Compose → Kubernetes (branche `feature/orchestration`).
> Objectif : faire tourner Learnagement sur Kubernetes pour supporter **plusieurs connexions simultanées**
> (plusieurs copies de chaque service, réparties automatiquement).

État au **7 décembre 2026** : l'application complète tourne sur un cluster **local** (Kubernetes de Docker Desktop),
accessible depuis le navigateur, avec sessions partagées, initialisation de la base en un seul Job et
**autoscaling** : PHP, le backend, Next.js et Dash ajoutent des copies d'eux-mêmes quand la charge monte.
PHP et le backend gardent **toujours au moins 2 copies** : l'arrêt de l'une ne coupe pas le service (test de pannes,
[étape 12](#étape-12--test-de-pannes-et-minimum-de-2-copies)).
Il n'y a pas encore de déploiement sur un vrai serveur.

## Sommaire

1. [Démarrage rapide](#1-démarrage-rapide)
2. [Architecture](#2-architecture)
3. [Organisation des fichiers](#3-organisation-des-fichiers)
4. [Journal : ce qui a été fait](#4-journal--ce-qui-a-été-fait)
5. [Validations effectuées](#5-validations-effectuées)
6. [Problèmes connus](#6-problèmes-connus)
7. [Dépannage](#7-dépannage)
8. [Prochaines étapes](#8-prochaines-étapes)

---

## 1. Démarrage rapide

**Prérequis** : Docker Desktop avec Kubernetes activé (Settings → Kubernetes → *Enable Kubernetes*),
PowerShell, environ 6 Go de RAM disponibles pour Docker. La stack Docker Compose doit être **arrêtée**
(`python Learnagement.py stop`) : elle utilise les mêmes ports.

```powershell
# 1. Vérifier que le cluster local répond (doit afficher "docker-desktop   Ready")
kubectl get nodes

# 2. Construire les 4 images et déployer (premier lancement : long, Dash ~3 Go)
.\kubernetes\test-local.ps1

# Lancements suivants, images déjà construites :
.\kubernetes\test-local.ps1 -SkipBuild
```

Ensuite, dans le navigateur :

| Interface | Adresse |
|---|---|
| PHP (application principale) | http://localhost:40080 |
| Next.js | http://localhost:43000 |
| Dash | http://localhost:48050 |

**Comptes de test** : l'identifiant est **l'adresse e-mail** (données de `db/freeData/small_set`).
Seuls les comptes qui ont un mot de passe dans ce jeu de données peuvent se connecter
(par exemple `pierre.tartampion@truc.com`, `AMELIE.CODRON@truc.com`).

**Repartir de zéro** (base comprise) :

```powershell
kubectl delete namespace learnagement
.\kubernetes\test-local.ps1 -SkipBuild
```

Le script refuse de s'exécuter si le contexte `kubectl` n'est pas un cluster local
(`docker-desktop`, `kind-*`, `minikube`). Les secrets qu'il crée sont des **valeurs de test jetables**.

---

## 2. Architecture

```
                         navigateur
                             │
            ┌────────────────┴────────────────┐
            │  Gateway "learnagement"          │   Envoy Gateway (Gateway API)
            │  :40080      :43000      :48050  │   un port par interface, comme en Compose
            └────┬───────────┬───────────┬─────┘
                 │           │           │
           front-php    front-nextjs  front-dash      (Deployments, 2 à 4 / 1 à 3 / 1 à 2 copies selon la charge)
              │   │           │           │
        redis ┘   └───────────┴─────┬─────┘
   (sessions PHP)                   │
                                 backend  (FastAPI, 2 à 3 copies selon la charge)
                                    │
                                  mysql   (StatefulSet, 1 copie, volume persistant)
                                    ▲
                    Job backend-init (une fois par déploiement : crée les vues SQL)
```

Pourquoi chaque brique :

| Brique | Rôle | Pourquoi |
|---|---|---|
| **Gateway** (Envoy Gateway) | porte d'entrée unique, répartit les visiteurs entre les copies | les 3 interfaces se renvoient l'utilisateur **par numéro de port** (`nextjs.php`, `python.php`, `main.py`) : la Gateway garde les mêmes ports qu'en Compose, donc **aucun code modifié** |
| **Redis** | stocke les sessions PHP (base 0) et les compteurs de mots de passe faux du backend (base 1) | sans lui, avec 2 copies de PHP, un utilisateur serait déconnecté en passant d'une copie à l'autre (sessions en fichiers locaux) ; et chaque copie du backend compterait les échecs de son côté, ce qui multiplierait le nombre d'essais autorisés |
| **Job `backend-init`** | lance `backend_python/init.py` **une seule fois** | `init.init()` recrée 39 vues SQL ; lancé par chaque copie du backend, cela provoquerait des conflits |
| **Attente `wait-for-database`** | chaque copie du backend attend MySQL **et** la fin du Job | plus de redémarrages en boucle au lancement |
| **Autoscalers (HPA)** + **metrics-server** | metrics-server mesure le CPU de chaque pod ; l'HPA ajoute une copie quand le CPU moyen dépasse 70 % de la demande, et en retire après 5 min de calme | supporter plus d'utilisateurs simultanés sans réserver les ressources en permanence |
| **`RollingUpdate`** | une mise à jour démarre une nouvelle copie avant d'arrêter l'ancienne | pas de coupure pendant les mises à jour |
| **Minimum de 2 copies** (PHP, backend) | l'autoscaler ne descend jamais sous 2 copies | si une copie s'arrête (panne, nœud redémarré), l'autre répond pendant que Kubernetes la remplace : mesuré, 0 erreur au lieu de 15 s d'erreurs 503 |

Où vit la session de chaque service (ce qui détermine s'il peut avoir plusieurs copies) :

| Service | Session | Plusieurs copies |
|---|---|---|
| Backend | jeton JWT envoyé à chaque requête | ✅ |
| Next.js | cookie signé (`NEXTAUTH_SECRET`) | ✅ |
| Dash | cookie signé Flask (`JWT_SIGNING_KEY`) | ✅ |
| PHP | **Redis** (avant : fichiers locaux) | ✅ depuis l'ajout de Redis |

---

## 3. Organisation des fichiers

| Chemin | Contenu | Documentation |
|---|---|---|
| `kubernetes/base/` | manifestes communs à tous les environnements (services, Redis, Job, règles réseau) | [base/README.md](base/README.md) |
| `kubernetes/overlays/local/` | ajouts **pour le test local uniquement** (Gateway, données de test, tags `ci-local`) | [overlays/local/README.md](overlays/local/README.md) |
| `kubernetes/test-local.ps1` | script tout-en-un : build, secrets de test, déploiement, attente | ce fichier |
| `kubernetes/validate_base.py` | validateur statique du `base` (liste exacte des 23 ressources, sécurité, réseau, autoscaling, images) | [étape 8](#étape-8--validateur-statique-et-documentation) |
| `kubernetes/load-test.py` | test de charge : N sessions simultanées sur PHP, avec ou sans connexion (Python standard, rien à installer) ; `--events` enregistre chaque requête dans un CSV | [étape 9](#étape-9--autoscaling-et-test-de-charge) |
| `kubernetes/resilience-test.ps1` | test de pannes : supprime des pods un par un (PHP, backend, MySQL, Redis) et note l'heure de chaque panne et de chaque retour | [étape 12](#étape-12--test-de-pannes-et-minimum-de-2-copies) |
| `docker/kubernetes/` | Dockerfiles des 4 images Kubernetes (distincts de ceux de Compose) | [docker/kubernetes/README.md](../docker/kubernetes/README.md) |

Règle suivie : **`base` = ce qui servira aussi en production**, **`overlays/local` = ce qui n'a de sens qu'en test**
(données de test, Gateway sur `localhost`, tags d'images locaux).

---

## 4. Journal : ce qui a été fait

Le socle de départ (base Kustomize, Dockerfiles, script `test-local.ps1`) avait été préparé mais **jamais construit
ni déployé**. Les étapes ci-dessous l'ont rendu fonctionnel.

### Étape 0 : remise en route de Docker Compose (DEV)

- **Problème** : le démarrage dépassait le délai (900 s). Le conteneur Dash téléchargeait PyTorch **avec** les
  librairies NVIDIA CUDA (plusieurs Go), inutiles dans Docker.
- **Correction** : `front_DashPlotly/requirements.txt` utilise l'index PyTorch **CPU**
  (`--extra-index-url https://download.pytorch.org/whl/cpu`). Le délai `DOCKER_STARTING_TIMEOUT` passe à 2400 s
  dans `.env` (fichier local, non versionné).

### Étape 1 : construction des 4 images Kubernetes

| Image | Problème rencontré | Correction |
|---|---|---|
| `backend-k8s` | aucun | — |
| `front-php-k8s` | `docker-php-ext-install dom` échoue en PHP 8.5 (`lexbor/html/parser.h` introuvable) | n'installer que `mysqli` (curl, dom, simplexml, xml sont déjà dans l'image officielle) |
| `front-dash` | un ancien venv Linux (`front_DashPlotly/docker_venv`) cassait le contexte de build | exclusion `front_DashPlotly/**/*venv*/` dans `Dockerfile.dockerignore` |
| `front-nextjs` | 5 erreurs TypeScript + `useSearchParams()` sans `<Suspense>` : erreurs invisibles en `next dev`, bloquantes en `next build` | corrections de typage (voir ci-dessous) + `<Suspense>` dans `app/layout.tsx` |

Corrections Next.js (sans changement de comportement, elles rendent seulement le build de production possible) :
- `app/api/proxy/[...phpPath]/route.ts` : `handleRequest` n'est plus exporté (Next.js n'accepte que les méthodes HTTP en export) ;
- `app/api/auth/[...nextauth]/route.ts` : ajout de `firstname`/`lastname` dans l'objet `User` retourné ;
- `app/filieres/modaleFiliere.tsx` : `axios.get(url, config)` au lieu de `axios.get(url, data, config)` ;
- `app/store/useInfosModuleStore.tsx` : ajout du champ obligatoire `has_learning_unit` ;
- `app/layout.tsx` : `<Suspense>` autour du contenu (pages utilisant `useSearchParams()`).

### Étape 2 : premier déploiement local

- Kubernetes activé dans Docker Desktop, `test-local.ps1 -SkipBuild` lancé.
- **Bug du script** : `kubectl rollout status` ne fonctionne pas avec la stratégie `OnDelete` de MySQL.
  Remplacé par une attente sur `readyReplicas=1`.
- **Base vide** : le backend plantait (`IndexError` dans `init.init()`), car les scripts SQL n'étaient pas montés.
  → l'overlay local monte les scripts d'initialisation dans MySQL (ConfigMap `learnagement-mysql-init`,
  voir [overlays/local/README.md](overlays/local/README.md)).

### Étape 3 : accès depuis le navigateur (Gateway)

- Installation d'**Envoy Gateway v1.10.0** (contrôleur Gateway API, projet CNCF). Le contrôleur Ingress le plus
  répandu, ingress-nginx, n'est plus maintenu depuis 2026.
- Une Gateway avec **3 ports** (40080 / 43000 / 48050) et 3 routes : mêmes adresses qu'en Compose,
  donc les liens entre interfaces fonctionnent sans modifier le code.
- Configuration corrigée pour ces ports publics : `FRONT_PHP_PORT=40080` et `FRONT_NEXTAUTH_PORT=43000` (Dash),
  plus `ENV`, `FRONT_PHP_PORT`, `FRONT_NEXTAUTH_PORT` et `FRONT_DASH_PORT` dans le `.env` PHP (ils manquaient,
  ce qui cassait les boutons PHP → Next.js/Dash).

### Étape 4 : comptes de test utilisables

- **Problème** : « Incorrect login or password » pour tous les comptes. Le backend cherche l'utilisateur par la
  colonne `login` (renommée de `loggin` par `db/sql/V0.3.8_clean_CAS_login.sql`), qui était vide.
- **Cause** : le script prenait les données dans `db/data`, dossier **local et non versionné**, en retard sur le
  dépôt (il lui manquait `V0.3.9__Update_CAS_changes.sql`, qui fait `login = mail`).
- **Correction** (script uniquement, ni l'application ni la production ne changent) : les données de test viennent
  maintenant de **`db/freeData/small_set`**, versionné dans git : tout le monde a les mêmes données, complètes.
  L'option `-DataDir` permet d'en utiliser d'autres.

### Étape 5 : Next.js « Server error »

- **Cause** : le middleware Next.js (`withAuth`) lit `NEXTAUTH_SECRET`, absent des manifestes
  (`[next-auth][error][NO_SECRET]`). En `next dev` (Compose), c'est toléré ; en production, non.
- **Correction** : `base/interfaces.yaml` donne à Next.js `NEXTAUTH_SECRET` = même valeur que `JWT_SIGNING_KEY`
  (même Secret), et l'overlay local ajoute `NEXTAUTH_URL=http://localhost:43000`.

### Étape 6 : sessions PHP partagées (Redis)

- Nouveau `base/redis.yaml` : Redis 7.4, en mémoire uniquement, limité à 100 Mo, utilisateur non-root.
- Image PHP Kubernetes : extension `phpredis` + `session.save_handler = redis`. **Le code PHP n'est pas modifié** :
  `session_start()` utilise simplement ce réglage.
- Règle réseau : PHP peut joindre Redis (le backend aussi, depuis l'étape 11).

### Étape 7 : backend prêt pour plusieurs copies

- Nouveau `base/backend-init-job.yaml` : le **Job** `backend-init` lance `python init.py` une fois par déploiement,
  avec réessais automatiques tant que MySQL n'est pas prêt.
- `base/backend.yaml` : le conteneur lance seulement l'API (`uvicorn app:app`), plus `init.init()`.
  Un conteneur d'attente `wait-for-database` attend que MySQL réponde **et** que le nombre de vues
  `ExplicitSecondaryKs_*` soit stable (le Job a fini).
- `test-local.ps1` supprime le Job avant chaque déploiement (un Job terminé ne se relance pas) et attend sa fin.
- **Le code de l'application n'est pas modifié** : `init.py` était déjà lançable seul.

### Étape 8 : validateur statique et documentation

- **Problème** : `kubernetes/validate_base.py` échouait (« expected 15 rendered resources, got 19 ») après l'ajout
  de Redis et du Job.
- **Correction** : au lieu de compter les ressources, il compare maintenant la **liste exacte** des 19 ressources
  attendues (une ressource ajoutée ou supprimée par erreur est signalée par son nom). Nouveaux contrôles :
  - le Deployment `backend` lance `uvicorn app:app` (pas `python app.py`, qui relancerait `init.init()`) et attend
    les vues avec l'initContainer `wait-for-database` ;
  - le Job `backend-init` lance `python init.py`, réessaie en cas d'échec et utilise la même image que le backend ;
  - Redis : version d'image fixée, système de fichiers en lecture seule, mémoire bornée, limites de ressources,
    accessible **uniquement** par PHP (et par le backend depuis l'étape 11) ;
  - MySQL accepte le Job `backend-init` ;
  - le Dockerfile PHP enregistre bien les sessions dans `redis:6379` ;
  - utilisateurs non-root et capabilities supprimées vérifiés aussi pour Redis, le Job et l'initContainer.
- **Vérification du validateur lui-même** : 8 manifestes volontairement cassés (commande backend, initContainer
  retiré, Redis ouvert à Dash, Job supprimé, ressource en trop, image `redis:latest`…) sont tous refusés.
- Documentation réécrite pour décrire l'état actuel : `kubernetes/base/README.md`, `docker/kubernetes/README.md`,
  `docs/kubernetes-readiness.md`, `docs/kubernetes-deployment-checklist.md` (et la partie Kubernetes de
  `docs/release-delivery-guide.md`).

```powershell
.\venv\Scripts\python.exe kubernetes\validate_base.py
# PASS: 23 resources (exact inventory); ...   (19 à cette étape, 23 depuis l'étape 9)
```

### Étape 9 : autoscaling et test de charge

- **metrics-server v0.8.0** installé par `test-local.ps1` (étape 2c), comme Envoy Gateway : il mesure le CPU et la
  mémoire des pods (`kubectl top pods`).
  - Sur Docker Desktop, il refusait le certificat du kubelet (`x509: … doesn't contain any IP SANs`). Le script
    ajoute `--kubelet-insecure-tls`, **en local uniquement** : le script refuse tout autre cluster.
  - En production : utiliser le metrics-server du fournisseur (souvent déjà installé), ou des certificats kubelet
    signés par le cluster (kubeadm : `serverTLSBootstrap: true`). Jamais cette option.
- Nouveau `base/hpa.yaml` : un autoscaler par service sans état, seuil **70 % du CPU demandé** :

  | Service | Copies min → max | Pourquoi ce maximum |
  |---|---|---|
  | PHP | 2 → 4 | interface principale, la plus utilisée |
  | Backend | 2 → 3 | appelé par les 3 interfaces |
  | Next.js | 1 → 3 | |
  | Dash | 1 → 2 | 512 Mo réservés par copie |

  Le minimum de 2 copies de PHP et du backend est expliqué à l'[étape 12](#étape-12--test-de-pannes-et-minimum-de-2-copies).
  Les maximums tiennent dans la mémoire du nœud Docker Desktop (5,6 Go). MySQL et Redis ne sont pas concernés :
  ils gardent des données et n'existent qu'en un exemplaire.
- `replicas` retiré des 4 Deployments : sinon, chaque `kubectl apply` remettrait 1 copie et annulerait l'autoscaler.
- Stratégie **`RollingUpdate`** (`maxUnavailable: 0`, `maxSurge: 1`) au lieu de `Recreate` : plus de coupure
  pendant les mises à jour. C'est sans risque pour le backend, car ses copies ne modifient plus la structure de la
  base (c'est le Job qui s'en charge).
- **Sonde readiness du backend : toutes les 15 s au lieu de 5 s.** Chaque vérification démarre un interpréteur
  Python (357 ms de CPU mesurés). Toutes les 5 s, cela consommait à lui seul ~70m de CPU au repos, soit 70 % de la
  demande du backend : l'autoscaler aurait ajouté des copies sans aucun utilisateur. Après le changement, le backend
  consomme 17m au repos. Contrepartie : une panne de MySQL est détectée en 45 s au lieu de 15 s, ce qui ne change
  rien pour l'utilisateur, puisque sans MySQL aucune copie du backend ne peut répondre.
- `validate_base.py` : 23 ressources, et nouveaux contrôles (autoscaler de chaque service, min/max, seuil CPU,
  absence de `replicas`, demandes CPU présentes, `RollingUpdate`). 13 manifestes volontairement cassés sont refusés.
- Nouveau `kubernetes/load-test.py` (voir [section 5](#5-validations-effectuées) et le
  [dépannage](#7-dépannage)).

### Étape 10 : secrets partagés entre PHP et le backend

Docker Compose génère dans `env.py` des secrets que PHP **et** le backend lisent dans le même `.env`. Deux d'entre
eux n'étaient pas transmis au backend dans Kubernetes :

| Variable | Rôle | Avant la correction |
|---|---|---|
| `CAS_SERVICE_TOKEN` | le backend vérifie qu'une connexion CAS (`/token-cas`) vient de PHP | toute connexion CAS refusée (500 « CAS service token not configured ») |
| `INTERNAL_PROXY_SECRET` | le backend accepte l'IP du client transmise par PHP (`X-Client-IP`) | tous les utilisateurs vus avec l'IP du pod PHP : 30 mots de passe faux au total bloquaient **tout le monde** de 30 s à 15 min |

- `test-local.ps1` les ajoute au Secret `learnagement-auth-secrets` et met **les mêmes valeurs** dans le `.env` PHP ;
  `base/backend.yaml` les transmet au backend. `validate_base.py` vérifie que le backend reçoit les 3 secrets.
- `TRUSTED_PROXY_IPS` ajouté au `.env` PHP. PHP ne lit l'IP réelle (`X-Forwarded-For`) que si la requête vient
  d'un proxy de confiance. Le proxy Envoy de la Gateway change d'IP à chaque redémarrage, donc le script prend le
  réseau des pods : `podCIDR` du nœud (kind, minikube) ou, sur Docker Desktop qui ne le déclare pas, le /16 de l'IP
  d'un pod (`10.1.0.0/16`).
- Le script **redémarre** les 4 services après chaque déploiement (sans coupure, grâce à `RollingUpdate`) : un pod
  ne relit ses Secrets qu'au démarrage. L'étape 5 attend maintenant la fin de ces redémarrages
  (`rollout status`), et non plus seulement qu'une copie, éventuellement l'ancienne, réponde.
- Vérifié : PHP transmet `192.168.65.3` (l'adresse d'origine vue par la Gateway) au lieu de l'IP d'un pod. Le CAS
  simulé passe le contrôle du secret : le backend répond 403 au lieu de 500.
- Les groupes CAS autorisés (`CAS_ALLOWED_GROUPS_4_*`) sont transmis au backend depuis la ConfigMap
  `learnagement-app-config`, avec **la même valeur que dans Docker Compose** (celle du modèle, encore à remplir).
  Le comportement est donc identique à Compose : 403 « Aucun groupe autorisé » à la première connexion CAS, tant
  que le responsable de la production n'a pas mis les vrais groupes.

### Étape 11 : limite de mots de passe faux partagée entre les copies du backend

- **Problème** : le backend bloque un client après 5 mots de passe faux pour un même compte et une même IP (30 pour
  une IP seule), avec une attente qui double à chaque échec (30 s → 15 min). Ces compteurs étaient gardés dans la
  mémoire de chaque copie : avec 3 copies, un attaquant avait jusqu'à **15 essais au lieu de 5**, et les compteurs
  d'une copie disparaissaient à son redémarrage ou quand l'autoscaler la retirait.
- **Correction** (code de l'application, avec l'accord de l'équipe) : `backend_python/auth/login_throttle.py` contient
  les règles et les compteurs en mémoire ; `backend_python/auth/login_throttle_redis.py` range les compteurs dans
  Redis, et n'est utilisé que si la variable `REDIS_URL` est définie. Toutes les copies partagent alors les mêmes
  compteurs : **5 essais restent 5 essais, quel que soit le nombre de copies**. Les règles (5 / 30 essais, délais,
  oubli après 1 h) ne changent pas, ni l'appel depuis `authenticate_lnm.py`.
  - Sans `REDIS_URL` (**Docker Compose**, une seule copie), le comportement est exactement l'ancien : compteurs en
    mémoire. Aucun fichier Docker Compose n'est modifié, et ses dépendances (`backend_python/requirements.txt`,
    `requirements-dev.txt`) non plus : en développement, Compose installe ses dépendances au démarrage du conteneur,
    et un paquet de plus l'obligerait à le télécharger, donc à avoir internet.
  - Si Redis ne répond pas, le backend revient aux compteurs en mémoire et écrit « Redis injoignable » dans ses logs
    (au plus une fois par minute) : la protection est moins bonne pendant la panne, mais jamais désactivée.
  - Les compteurs sont dans la base Redis **1**, séparée des sessions PHP (base 0), et s'effacent seuls après 1 h
    sans nouvel échec.
- Nouveau `backend_python/requirements-kubernetes.txt` : bibliothèque `redis`, installée **seulement** dans l'image
  Kubernetes (`docker/kubernetes/backend/Dockerfile`), et chargée seulement si `REDIS_URL` est défini.
- Nouveau `backend_python/tests/test_login_throttle.py` (avec `fakeredis`, un faux Redis en mémoire) : règles de
  blocage, partage entre 3 copies, survie au redémarrage d'une copie, comportement Docker Compose, panne de Redis.
  Sans `redis` ni `fakeredis` (cas de Docker Compose), ces tests sont ignorés. Pour les lancer :
  `pip install -r backend_python/requirements-kubernetes.txt fakeredis`.
- Kubernetes : `base/backend.yaml` donne `REDIS_URL=redis://redis:6379/1` au backend ; `base/networkpolicy.yaml`
  autorise le backend à joindre Redis (entrée de Redis et sortie du backend, port 6379). `validate_base.py` vérifie
  ces trois points, ainsi que la présence de `redis` dans l'image Kubernetes et son **absence** de
  `requirements.txt` ; 19 manifestes volontairement cassés sont refusés.

### Étape 12 : test de pannes et minimum de 2 copies

**Question** : que voit un utilisateur connecté quand un morceau de l'application s'arrête ? Pour y répondre, deux
outils tournent en même temps :

- `kubernetes/load-test.py --events events.csv` : 5 utilisateurs connectés ouvrent une page PHP par seconde ; chaque
  requête est écrite dans le CSV (heure, utilisateur, page, résultat, durée) ;
- `kubernetes/resilience-test.ps1` : ramène d'abord PHP et le backend à 1 copie (pour mesurer la situation sans
  2e copie), puis supprime des pods l'un après l'autre (comme une panne), attend que Kubernetes les
  remplace, puis 30 s de calme avant la panne suivante. Il note l'heure de chaque panne et de chaque retour dans
  `resilience-log.csv`, et remet les minimums d'origine de l'autoscaler à la fin. Il refuse tout cluster non local.

En croisant les deux fichiers (5 utilisateurs, 2 610 requêtes) :

| Panne | Copies | Remplaçant prêt en | Ce qu'ont vu les utilisateurs |
|---|---|---|---|
| Aucune (référence, 40 s) | — | — | 162 requêtes, 0 erreur |
| PHP supprimé | **1** | 12 s | **18 erreurs 503 pendant 15 s**, les 5 utilisateurs touchés (sessions conservées) |
| PHP : 1 copie supprimée | **2** | 12 s | **0 erreur** (199 requêtes) |
| Backend supprimé | **1** | **32 s** | pas visible dans ce test (voir ci-dessous) ; pendant 32 s, aucune copie du backend n'était prête |
| Backend : 1 copie supprimée | **2** | 33 s | **0 erreur** (311 requêtes) |
| MySQL redémarré | 1 (seul possible) | 29 s | 3 erreurs 504 (pages bloquées 15 s), 3 utilisateurs sur 5 |
| Redis redémarré | 1 (seul possible) | 7 s | pages bloquées 15 s (5 erreurs 504), puis **les 5 utilisateurs déconnectés** : les sessions PHP étaient dans Redis, en mémoire seulement |

Ce que cela montre :

- **Avec une seule copie, une panne coupe le service** jusqu'à ce que le remplaçant soit prêt : 12 s pour PHP,
  30 s pour le backend (démarrage de Python et vérification des vues SQL). **Avec 2 copies, l'utilisateur ne voit
  rien** : la Gateway envoie les requêtes à la copie restante.
- Les 3 pages du test (`/dashboard`, `/dashboard/annuaire`, `/dashboard/profile`) n'appellent pas le backend avec un
  compte administratif (`profile.php` ne l'appelle que pour un étudiant). La coupure du backend n'apparaît donc pas
  dans le CSV, mais elle touche tout ce qui passe par lui : connexion, Next.js, Dash.
- MySQL et Redis gardent des données et n'existent qu'en un exemplaire (voir [problèmes connus](#côté-kubernetes)).

**Décision** : `base/hpa.yaml` fixe le minimum à **2 copies pour PHP et le backend** (au lieu de 1).
`validate_base.py` vérifie ces valeurs. Next.js et Dash restent à 1 copie minimum : ce sont des interfaces
secondaires, et Dash réserve 512 Mo par copie. Coût : +200m CPU et +384 Mi de mémoire réservés en permanence
(1 050m CPU et ~2,1 Gi au total au repos).

Pour relancer le test (2 terminaux PowerShell, à la racine du dépôt) :

```powershell
# Terminal 1 : 5 utilisateurs connectés (le mot de passe est demandé et n'est jamais affiché)
python kubernetes/load-test.py --email <e-mail du compte de test> --users 5 --think-time 1 --duration 600 --events events.csv
# Terminal 2, dès que le terminal 1 affiche les connexions :
.\kubernetes\resilience-test.ps1 -Log resilience-log.csv
```

Le script attend 40 s avant la première panne (mesure de référence) et dure environ 7 min. Pour savoir ce qu'ont vu
les utilisateurs pendant une panne, chercher dans `events.csv` les lignes dont l'heure (`time`, en secondes depuis
1970) est entre celle de la panne et celle du retour dans `resilience-log.csv`.

---

## 5. Validations effectuées

Toutes faites sur Docker Desktop (Kubernetes v1.32.2), en repartant d'un namespace vide.

| Vérification | Résultat |
|---|---|
| 4 images : utilisateur non-root, pas de `.env` dans l'image, `/health` 200 | ✅ (backend : `/health` testé dans le cluster, il a besoin de MySQL) |
| Base chargée automatiquement (10 scripts de schéma + 5 de données) | ✅ 0 `login` vide sur 175 comptes |
| Connexion PHP via la Gateway | ✅ |
| Connexion Next.js (sa propre page de connexion) | ✅ `POST /token` 200 |
| PHP à **2 copies** : 20 requêtes avec le même cookie réparties sur les 2 copies | ✅ cookie inchangé, session présente dans Redis |
| Job `backend-init` exécuté une seule fois | ✅ `Completed`, 39 vues créées |
| Backend à **3 copies** | ✅ aucune ne relance `init.init()`, 0 redémarrage |
| Limite de mots de passe faux avec le backend à **3 copies** : 8 tentatives depuis le pod PHP (compte inexistant) | ✅ tentatives 1 à 5 → 401, 6 à 8 → **429** (`Retry-After: 30`) ; les 5 échecs sont passés par 2 copies, et la 3e copie, qui n'avait encore reçu aucune tentative, a bloqué elle aussi : un seul compteur dans Redis (`lnm:throttle:…`, base 1) |
| Tests unitaires `backend_python/tests/test_login_throttle.py` | ✅ 16 réussis (règles, partage entre copies, redémarrage, mode Docker Compose sans Redis, panne de Redis) |
| Backend attend la fin du Job | ✅ `14 → 39 views … Database ready (39 views, stable)` |
| `kubernetes/validate_base.py` (contrôle statique, sans cluster) | ✅ `PASS: 23 resources`, 19 erreurs volontaires détectées |
| metrics-server | ✅ `kubectl top pods` affiche le CPU et la mémoire |
| Mise à jour du backend en `RollingUpdate` | ✅ la nouvelle copie a démarré avant l'arrêt de l'ancienne |
| Charge : 60 sessions anonymes simultanées sur PHP pendant 2 min 30, sans connexion (`load-test.py --anonymous --users 60 --think-time 0.05`) | ✅ PHP passe de **1 à 4 copies en moins de 20 s** (CPU à 449 % de la demande) ; 17 439 requêtes, 108/s, médiane 426 ms ; 1 seule erreur 503, au moment de l'ajout des copies |

| Charge **avec connexion** : 30 sessions simultanées ouvertes avec **le même compte de test**, pendant 3 min (`load-test.py --email … --users 30 --duration 180`) | ✅ **30/30 connexions, 8 035 requêtes (~40/s), 100 % OK, 0 session perdue** ; PHP 1 → 4 copies et backend 1 → 3 copies ; médiane 74 ms, p95 902 ms ; débit ~35 → ~52 requêtes/s une fois les copies prêtes |
| Pannes sous charge (`resilience-test.ps1` + `load-test.py --events`, 5 utilisateurs connectés) | ✅ avec **2 copies**, suppression d'une copie de PHP ou du backend : **0 erreur** ; avec 1 copie : 15 s d'erreurs 503 (PHP), 32 s sans backend ; MySQL revient en 29 s, Redis en 7 s mais déconnecte tout le monde ([étape 12](#étape-12--test-de-pannes-et-minimum-de-2-copies)) |

Comment fonctionne le test : le script lance N « utilisateurs virtuels » en parallèle. Chacun a **son propre cookie
de session** (comme un navigateur séparé), se connecte une fois, puis ouvre une page au hasard toutes les ~0,5 s
jusqu'à la fin. `Logins: 30 ok` signifie que les 30 sessions ont été ouvertes et sont restées actives en même temps.

Limites à garder en tête :
- **un seul compte** : les 30 sessions sont au nom du même utilisateur. Pour PHP, Redis et l'autoscaling, ce sont
  bien 30 sessions distinctes, mais le backend lit toujours les mêmes données ; 30 comptes différents donneraient
  une charge un peu plus réaliste sur la base ;
- **une seule machine** : toutes les requêtes viennent du même PC (même adresse IP) ;
- **un rythme de robot** : une page toutes les ~0,5 s, bien plus vite qu'un humain qui lit sa page. 30 utilisateurs
  virtuels représentent donc une charge nettement plus forte que 30 vraies personnes.

Ce que montre le test avec connexion :
- les sessions PHP restent valides quand PHP passe de 1 à 4 copies (Redis) ;
- le **backend est le service le plus sollicité** : à 3 copies (son maximum), il restait
  à 171 % de sa demande CPU. Sur le cluster cible, augmenter sa demande CPU et son maximum de copies ;
- une nouvelle copie du backend met environ 1 minute à être prête quand le nœud est chargé (démarrage de Python et
  vérification des vues). Pendant ce temps, le débit baisse un peu, car tout tourne sur la même machine.

Pour relancer ce test (le mot de passe est demandé et n'est jamais affiché) :

```powershell
python kubernetes/load-test.py --email <e-mail du compte de test> --users 30 --duration 180
# dans un 2e terminal :
kubectl -n learnagement get hpa -w
```

Le résultat indique les connexions réussies, les temps de réponse et les **sessions perdues** (redirection vers
`/login`). Ce dernier chiffre doit rester à 0 : il prouve que les sessions PHP sont bien partagées entre les copies.

---

## 6. Problèmes connus

### Dans l'application (présents aussi sous Docker Compose : à corriger par l'équipe, pas par Kubernetes)

Ces problèmes sont **indépendants de Kubernetes** : ils se reproduisent sous Docker Compose.

| Symptôme | Cause | État |
|---|---|---|
| **Next.js `/homepage` sans données** (404) | le front Next.js appelle encore les adresses de l'ancien backend PHP (`/list/listUserFilieres`, `/select/selectChargeEnseignant`…), supprimé (commit `b00df00b` « remove deprecated phpbackend ») | **hors périmètre pour le moment** (décision du responsable du projet) : les pages concernées attendent les routes équivalentes du backend Python |

Dash : la page n'est plus vide. Le contrôle d'accès de `front_DashPlotly/auth.py` bloquait le callback qui enregistre
le jeton (il a 5 sorties et le contrôle attendait exactement `"token.data"`) ; la correction de la branche `dev`
(commit `6b6e9d6b`), qui vérifie que `token.data` **fait partie** des sorties, a été reprise dans ce fichier.

Autres comportements de l'application, normaux :
- Next.js a **sa propre connexion** : le jeton `?jwt_token=` envoyé par PHP n'est pas lu, il faut se reconnecter
  sur `/connection`.
- Les sondes de santé (`kube-probe` sur `/health`) créent une petite session PHP vide à chaque appel ; elle expire
  après 24 min. C'était déjà le cas avec les fichiers. C'est sans danger (Redis est limité à 100 Mo).

### Côté Kubernetes

- **Groupes CAS autorisés pas encore renseignés** (`CAS_ALLOWED_GROUPS_4_ADMINISTRATIF`, `…_ENSEIGNANT`,
  `…_ETUDIANT`), **comme dans le `.env` de Docker Compose** : ils contiennent encore la valeur du modèle
  `__env_skeleton.env`. À la **première** connexion CAS d'un utilisateur, le backend crée son compte et choisit son
  rôle d'après ses groupes universitaires. Tant que ces listes ne sont pas remplies, il répond 403 « Vous n'avez pas
  accès à cette application ». Les comptes déjà présents en base ne sont pas concernés. Les vrais groupes sont à
  fournir par le responsable de la mise en production (équipe ou DSI de l'université), dans la ConfigMap
  `learnagement-app-config`.
- En local, tous les navigateurs arrivent par la même adresse (`192.168.65.3`, la passerelle de Docker Desktop) :
  la protection contre les mots de passe faux les traite comme un seul client. Sur un vrai cluster, chaque client
  a sa propre IP.
- **Redis sans mot de passe** : seules les règles réseau limitent qui peut le joindre (PHP et le backend). Comme
  elles ne sont pas appliquées par Docker Desktop, c'est acceptable en local ; en production, utiliser un CNI qui les
  applique, ou ajouter un mot de passe Redis (dans `REDIS_URL` et dans la configuration des sessions PHP).
- **MySQL n'existe qu'en un exemplaire** (point unique de défaillance) : s'il tombe, Kubernetes le redémarre et les
  données sont conservées, mais les pages qui lisent la base échouent jusqu'à son retour (mesuré : 29 s, pages
  bloquées jusqu'à 15 s puis erreur 504). Pour la production : base MySQL gérée en haute disponibilité, ou MySQL
  Operator sur un cluster d'au moins 3 nœuds. Ce n'est pas possible sur Docker Desktop (un seul nœud).
- **Redis n'existe qu'en un exemplaire, sans disque** : s'il redémarre (7 s mesurées), toutes les sessions PHP sont
  perdues et **tous les utilisateurs doivent se reconnecter** ; les compteurs de mots de passe faux repartent aussi
  de zéro. Pour la production : Redis géré, ou Redis avec réplique (Sentinel) et sauvegarde sur disque.
- Les **NetworkPolicy** sont écrites, mais le Kubernetes de Docker Desktop ne les applique pas par défaut :
  elles ne seront effectives que sur un cluster avec un CNI compatible.
- metrics-server tourne avec `--kubelet-insecure-tls` : acceptable **uniquement** en local (voir l'étape 9).
- Les demandes CPU/mémoire (`requests`) sont des estimations : PHP a atteint son maximum de 4 copies en restant à
  146 % de sa demande pendant le test de charge. Elles sont à ajuster sur le cluster cible.
- `kubernetes/validate_base.py` ne vérifie que les fichiers : il ne remplace pas un test sur un cluster.
- Rien n'est prévu pour la production : TLS, nom de domaine, vrais secrets, registry d'images, phpMyAdmin.

---

## 7. Dépannage

| Symptôme | Cause probable | Solution |
|---|---|---|
| `Unable to connect to the server … 127.0.0.1:6443` | Docker Desktop ou Kubernetes arrêté (après un redémarrage du PC) | lancer Docker Desktop, attendre « Kubernetes running », puis `kubectl get nodes` |
| `timed out waiting … deployments/envoy-gateway` au 1er lancement | téléchargement lent de l'image Envoy (~77 Mo) | relancer le script : il reprend où il en était |
| La page ne répond pas sur 40080/43000/48050 | Gateway pas encore prête (le proxy Envoy télécharge son image) | `kubectl -n learnagement get gateway` doit afficher `PROGRAMMED True` |
| Ports déjà utilisés | Docker Compose tourne encore | `python Learnagement.py stop` |
| « Incorrect login or password » | mauvais compte, ou compte sans mot de passe dans les données de test | se connecter avec l'e-mail d'un compte qui a un mot de passe |
| Un pod n'est pas `Running` | — | `kubectl -n learnagement describe pod <nom>` puis `kubectl -n learnagement logs <nom>` |
| Après un changement de config, rien ne change | les pods gardent l'ancienne config | `kubectl -n learnagement rollout restart deployment/<nom>` |

Commandes utiles :

```powershell
kubectl -n learnagement get pods                     # état des services
kubectl -n learnagement get gateway,httproute        # état de la porte d'entrée
kubectl -n learnagement logs deploy/backend          # logs d'un service
kubectl -n learnagement logs job/backend-init        # logs de l'initialisation de la base
kubectl -n learnagement get hpa                      # copies actuelles / min / max et CPU de chaque service
kubectl -n learnagement top pods                     # CPU et mémoire de chaque pod
```

| Symptôme | Cause probable | Solution |
|---|---|---|
| `kubectl get hpa` affiche `cpu: <unknown>` | metrics-server pas encore prêt (1 min après le démarrage), ou absent | attendre ; sinon `kubectl -n kube-system logs deploy/metrics-server` |
| `error: Metrics API not available` | metrics-server en cours de démarrage | attendre une minute |
| Les copies ne redescendent pas après un test | normal : l'autoscaler attend 5 min de calme avant de retirer une copie | attendre |
| PHP et le backend ont toujours 2 copies au repos | normal : minimum fixé à 2 dans `base/hpa.yaml` (étape 12) | — |

Sous Windows PowerShell 5.1 : `git` n'est pas forcément dans le PATH (il est disponible via WSL :
`wsl -d Ubuntu -e git ...`), et `Get-Content` ne gère pas les chemins contenant `[...]`
(utiliser `-LiteralPath`).

---

## 8. Prochaines étapes

1. Mise en production : renseigner les vrais groupes CAS de l'université dans `learnagement-app-config`.
2. Ajuster les `requests` CPU/mémoire et les maximums des autoscalers d'après les mesures, sur le cluster cible,
   en commençant par le backend.
3. Préparer un overlay **production** : TLS, nom de domaine, vrais secrets, registry d'images, metrics-server sans
   `--kubelet-insecure-tls`, MySQL haute disponibilité et sauvegardes, Redis avec réplique (les sessions survivent
   à un redémarrage).
