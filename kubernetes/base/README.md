# Learnagement Kubernetes base

> Ressources Kustomize communes à tous les environnements (local, futur cluster partagé ou production).
> Vue d'ensemble et démarrage rapide : [`kubernetes/README.md`](../README.md).

Ce dossier ne contient **que ce qui est valable partout**. Ce qui dépend de l'environnement (tags d'images, données
de test, porte d'entrée, URL publiques) est ajouté par un overlay, par exemple [`overlays/local`](../overlays/local/README.md).

- Les images utilisent le tag fictif `REPLACE_WITH_BUILT_IMAGE` : chaque overlay le remplace (`ci-local` en local).
- Les Secrets et la ConfigMap d'environnement ne sont **pas** versionnés : ils sont fournis par l'environnement
  (voir [Configurations et Secrets à fournir](#configurations-et-secrets-à-fournir)).

## Ressources

| Fichier | Ressources | Rôle |
|---|---|---|
| `namespace.yaml` | `Namespace/learnagement` | isole les ressources |
| `configmap.yaml` | `learnagement-network-config` | adresses internes des services (MySQL, backend), `ENV`, protocole |
| `mysql.yaml` | Service + StatefulSet `mysql` | MySQL 8.4, 1 copie, PVC 10 Gi, mise à jour manuelle `OnDelete` |
| `redis.yaml` | Service + Deployment `redis` | sessions PHP partagées entre les copies de PHP ; compteurs de mots de passe faux partagés entre les copies du backend |
| `backend.yaml` | Service + Deployment `backend` | API FastAPI ; lance seulement l'API et attend que la base soit prête |
| `backend-init-job.yaml` | Job `backend-init` | crée les vues SQL `ExplicitSecondaryKs_*` une seule fois par déploiement |
| `interfaces.yaml` | Services + Deployments `front-php`, `front-nextjs`, `front-dash` | les 3 interfaces web |
| `networkpolicy.yaml` | 4 NetworkPolicy | qui a le droit de parler à qui |
| `hpa.yaml` | 4 HorizontalPodAutoscaler | nombre de copies de PHP, backend, Next.js et Dash selon le CPU |
| `kustomization.yaml` | — | liste les fichiers ci-dessus |

Le rendu contient **23 ressources**. Pour le vérifier sans cluster :

```powershell
kubectl kustomize kubernetes/base                 # affiche le YAML final
python kubernetes/validate_base.py                # contrôle statique (voir plus bas)
```

## Backend et Job `backend-init`

`backend_python/app.py`, lancé par `python app.py`, exécute d'abord `init.init()` puis démarre Uvicorn.
`init.init()` fait des `CREATE OR REPLACE VIEW ExplicitSecondaryKs_*` (39 vues avec les données de test). Si chaque
copie du backend le faisait, plusieurs copies réécriraient les mêmes vues en même temps. Le `base` sépare donc les
deux, **sans modifier le code de l'application** :

- **Job `backend-init`** : lance `python init.py` une fois.
  - `restartPolicy: OnFailure` et `backoffLimit: 10` : il réessaie tant que MySQL n'est pas prêt.
  - `ttlSecondsAfterFinished: 3600` : le Job terminé est supprimé au bout d'une heure.
  - Un Job terminé ne se relance pas avec `kubectl apply` : l'outil de déploiement doit le **supprimer avant chaque
    `apply`** (c'est ce que fait `test-local.ps1`).
- **Deployment `backend`** :
  - commande `uvicorn app:app --host 0.0.0.0 --port 4000` : le bloc `__main__` de `app.py` n'est pas exécuté, donc
    ni `init.init()` ni la branche TLS (le TLS relève de la porte d'entrée) ;
  - initContainer `wait-for-database` : se connecte à MySQL avec le compte applicatif et attend que le nombre de vues
    `ExplicitSecondaryKs_*` soit non nul et **identique sur deux contrôles à 5 s d'intervalle** (le Job a fini) ;
  - probes : `/health` pour startup et liveness ; readiness = connexion TCP vers MySQL **toutes les 15 s**. Une panne
    de MySQL retire le backend du trafic (en 45 s) sans le redémarrer. La readiness n'est pas plus fréquente, car
    chaque vérification démarre un interpréteur Python (~360 ms de CPU). Toutes les 5 s, elle consommait 70 % de la
    demande CPU du backend au repos et aurait déclenché l'autoscaler sans aucun utilisateur.

## Autoscaling et mises à jour

`hpa.yaml` : un HorizontalPodAutoscaler par service **sans état**. Il ajoute une copie quand le CPU moyen dépasse
**70 % de la demande** (`resources.requests.cpu`), et en retire une après 5 minutes sous ce seuil.

| Service | Copies min → max |
|---|---|
| `front-php` | **2** → 4 |
| `backend` | **2** → 3 |
| `front-nextjs` | 1 → 3 |
| `front-dash` | 1 → 2 (512 Mi réservés par copie) |

- **Minimum de 2 copies pour PHP et le backend** : si une copie s'arrête, l'autre répond pendant que Kubernetes la
  remplace (12 s pour PHP, ~30 s pour le backend). Test de pannes : 0 erreur avec 2 copies, 15 s d'erreurs 503 avec
  une seule copie de PHP (voir [kubernetes/README.md, étape 12](../README.md#étape-12--test-de-pannes-et-minimum-de-2-copies)).
  Next.js et Dash restent à 1 pour économiser la mémoire du nœud.
- Les maximums sont dimensionnés pour un cluster à un seul nœud (Docker Desktop, 5,6 Gi). Sur un cluster plus grand,
  les augmenter dans un overlay.
- Il faut **metrics-server** dans le cluster (`kubectl top pods` doit répondre). Il n'est pas dans `base` : il
  s'installe une fois par cluster (`test-local.ps1` le fait en local).
- Les Deployments n'ont **pas de champ `replicas`** : sinon chaque `kubectl apply` remettrait 1 copie.
- Stratégie **`RollingUpdate`** (`maxUnavailable: 0`, `maxSurge: 1`) : une nouvelle copie démarre et devient prête
  avant l'arrêt d'une ancienne, donc pas de coupure.
- MySQL et Redis ne sont pas autoscalés : ils gardent des données et n'existent qu'en un exemplaire (Redis reste en
  `Recreate`, MySQL en `OnDelete`).

## Redis : données partagées entre les copies

Redis contient deux choses, dans deux bases séparées : les sessions PHP (base 0) et les compteurs de mots de passe
faux du backend (base 1).

### Sessions PHP (base 0)

PHP garde la session de l'utilisateur côté serveur. Avec plusieurs copies de `front-php`, une requête peut arriver
sur une autre copie que la précédente : la session doit donc être lisible par toutes les copies.

- L'image PHP Kubernetes (`docker/kubernetes/front-php/Dockerfile`) installe `phpredis` et règle
  `session.save_handler = redis` et `session.save_path = tcp://redis:6379?prefix=learnagement_sess:`.
  Le code PHP n'est pas modifié : `front_PHP/utils/session.php` appelle simplement `session_start()`.
- Redis `7.4-alpine` : en mémoire uniquement (`--save ""`, `--appendonly no`), `--maxmemory 100mb`,
  `--maxmemory-policy volatile-lru`, utilisateur 999, système de fichiers en lecture seule.
- Un redémarrage de Redis déconnecte les utilisateurs. La durée de vie d'une session est celle de PHP
  (`session.gc_maxlifetime`, 1440 s).

Les autres interfaces n'ont pas besoin de Redis pour leurs sessions : Next.js utilise un cookie signé avec
`NEXTAUTH_SECRET`, Dash un cookie Flask signé avec `JWT_SIGNING_KEY`, et le backend un JWT.

### Compteurs de mots de passe faux du backend (base 1)

Le backend bloque un client après 5 mots de passe faux pour un même compte et une même IP (30 pour une IP seule),
avec une attente qui double à chaque échec, de 30 s à 15 min (`backend_python/auth/login_throttle.py`). Pour que
cette limite ne grandisse pas avec le nombre de copies, les compteurs doivent être communs à toutes les copies :
- `backend.yaml` donne `REDIS_URL=redis://redis:6379/1` au backend, qui range alors ses compteurs dans Redis
  (`backend_python/auth/login_throttle_redis.py`).
  Chaque compteur s'efface seul après 1 h sans nouvel échec.
- Sans `REDIS_URL` (Docker Compose, une seule copie), les compteurs restent dans la mémoire du backend.
- Si Redis ne répond pas, le backend revient aux compteurs en mémoire et écrit « Redis injoignable » dans ses logs :
  la protection est moins bonne pendant la panne, mais reste active.
- Un redémarrage de Redis remet les compteurs à zéro.

## Interfaces

| Interface | Port conteneur | Utilisateur | Configuration reçue |
|---|---:|---|---|
| PHP | 8080 | `www-data` (33) | fichier `.env` par le Secret `learnagement-php-runtime` |
| Next.js | 3000 | `node` (1000) | `JWT_SIGNING_KEY` et `NEXTAUTH_SECRET` (même valeur, même Secret) ; `NEXTAUTH_URL` vient de l'overlay |
| Dash | 8050 | 10001 | `SESSION_TIMEOUT`, `INSTANCE_URL`, `FRONT_PHP_PORT`, `FRONT_NEXTAUTH_PORT` |

- Next.js : le middleware `front_NextJS/middleware.ts` (`withAuth`) lit `NEXTAUTH_SECRET`. Sans lui, l'image de
  production répond « Server error » (`[next-auth][error][NO_SECRET]`).
- Dash : `FRONT_PHP_PORT` et `FRONT_NEXTAUTH_PORT` servent aux liens vers les autres interfaces ; ce sont les
  **ports publics** (ceux de la porte d'entrée), pas les ports internes.
- Dash n'a pas de volume `/data` : le code essaie de lire `/data/data_reseau_polytech.json` et fonctionne sans.
  Ce fichier n'est pas dans le dépôt.

Toutes les images applicatives, Redis et le Job tournent sans root, sans élévation de privilèges, sans capabilities
Linux, avec seccomp `RuntimeDefault`. MySQL garde le comportement de l'image officielle.

## Règles réseau (`networkpolicy.yaml`)

| Politique | Autorise |
|---|---|
| `mysql-ingress` | MySQL 3306 depuis `backend` et `backend-init` |
| `redis-ingress` | Redis 6379 depuis `front-php` (sessions) et `backend` (compteurs) uniquement |
| `backend-ingress` | backend 4000 depuis les 3 interfaces |
| `backend-egress` | backend vers MySQL 3306, Redis 6379 et DNS 53 uniquement |

Les interfaces peuvent sortir librement : PHP contacte le CAS externe, Dash le service IA. Ces règles ne
fonctionnent que si le réseau du cluster (CNI) les applique ; **le Kubernetes de Docker Desktop ne les applique
pas**.

## Configurations et Secrets à fournir

Aucune donnée secrète n'est versionnée. À créer dans le namespace `learnagement` avant le déploiement
(`kubernetes/test-local.ps1` les crée avec des valeurs de test jetables) :

1. Secret `learnagement-database-credentials` : `MYSQL_DATABASE`, `MYSQL_USER`, `MYSQL_PASSWORD`,
   `MYSQL_ROOT_PASSWORD`. Le backend et le Job les reçoivent sous les noms lus par le code
   (`MYSQL_DB`, `MYSQL_USER_LOGIN`, `MYSQL_USER_PASSWORD`).
2. Secret `learnagement-auth-secrets`, 3 clés. **Chacune doit être identique** à la même variable du `.env` PHP
   (Docker Compose les génère dans `env.py` et les partage par son `.env`) :
   - `JWT_SIGNING_KEY` (32 caractères minimum, exigé par Dash) : signe les jetons. Utilisé par le backend, Next.js
     (aussi comme `NEXTAUTH_SECRET`) et Dash ;
   - `CAS_SERVICE_TOKEN` : prouve au backend qu'une connexion CAS (`/token-cas`) vient bien de PHP. Sans lui, le
     backend refuse toute connexion CAS ;
   - `INTERNAL_PROXY_SECRET` : autorise le backend à croire l'IP du client transmise par PHP (`X-Client-IP`). Sans
     lui, le backend voit tous les utilisateurs avec l'IP du pod PHP et sa protection contre les mots de passe faux
     bloque tout le monde en même temps.
3. ConfigMap `learnagement-app-config` : `SESSION_TIMEOUT`, `INSTANCE_URL`, `FRONT_PHP_PORT`, `FRONT_NEXTAUTH_PORT`,
   et pour le backend `CAS_ALLOWED_GROUPS_4_ADMINISTRATIF`, `CAS_ALLOWED_GROUPS_4_ENSEIGNANT`,
   `CAS_ALLOWED_GROUPS_4_ETUDIANT`. Ces trois listes contiennent les groupes de l'université (le nom après `cn=`,
   séparés par des espaces) qui donnent le rôle d'un utilisateur à sa **première** connexion CAS. Comme dans le
   `.env` de Docker Compose, elles contiennent pour l'instant la valeur du modèle (`__env_skeleton.env`). **Le
   responsable de la mise en production doit y mettre les vrais groupes**, sinon une première connexion CAS est
   refusée (403).
4. Secret `learnagement-php-runtime`, clé `.env` : configuration PHP **sans identifiants MySQL** (PHP ne parle
   qu'au backend). Variables lues par le code : `ENV`, `INSTANCE_PROTOCOL`, `FRONT_PHP_PROTOCOL`, `INSTANCE_URL`,
   `BACKEND_PYTHON_DOCKER_URL`, `BACKEND_PYTHON_DOCKER_PORT`, `BACKEND_PYTHON_PORT`, `FRONT_PHP_PORT`,
   `FRONT_NEXTAUTH_PORT`, `FRONT_DASH_PORT`, `JWT_SIGNING_KEY`, `CAS_*` (dont `CAS_SERVICE_TOKEN`),
   `INTERNAL_PROXY_SECRET` et `TRUSTED_PROXY_IPS`.
   `TRUSTED_PROXY_IPS` liste les proxys dont PHP accepte l'en-tête `X-Forwarded-For` (sinon il prend l'IP de la
   connexion, c'est-à-dire celle de la porte d'entrée). Ici, c'est le réseau des pods, car le proxy Envoy de la
   Gateway change d'IP à chaque redémarrage ; `test-local.ps1` le détecte (`10.1.0.0/16` sur Docker Desktop).

Ordre de démarrage obtenu automatiquement : MySQL prêt → Job `backend-init` terminé → backend prêt → interfaces.

## Validateur statique (`kubernetes/validate_base.py`)

Il lit le rendu de `kubectl kustomize kubernetes/base` **sans contacter de cluster** et refuse le `base` si un
contrat est cassé :
- la liste exacte des 23 ressources (une ressource ajoutée ou supprimée doit être ajoutée au validateur) ;
- un autoscaler par service (cible, min/max, seuil CPU), pas de `replicas`, demande CPU présente, `RollingUpdate` ;
- Services ↔ Deployments (sélecteurs, ports), probes, readiness du backend vers MySQL ;
- utilisateurs non-root, capabilities, seccomp, pour tous les conteneurs (y compris Redis, le Job, l'initContainer) ;
- règles réseau (dont : Redis accessible par PHP et le backend seuls, MySQL accessible par le Job, sortie du backend
  limitée à MySQL, Redis et DNS) ;
- variables du backend : les 3 secrets partagés avec PHP, les groupes CAS, `REDIS_URL` (base Redis 1) ;
- commande `uvicorn app:app` du backend, initContainer `wait-for-database`, commande `python init.py` du Job ;
- Redis : version fixée, lecture seule, mémoire bornée, limites de ressources ;
- Secrets externes, tags fictifs `REPLACE_WITH_BUILT_IMAGE`, stratégie `OnDelete` de MySQL ;
- cohérence Dockerfile ↔ manifeste (port, utilisateur, commande, sessions Redis dans l'image PHP).

Dépendance : `python -m pip install -r kubernetes/requirements-validation.txt` (PyYAML). Il est aussi lancé par la
CI (`.github/workflows/kubernetes-images.yml`).

## Limites actuelles

- Groupes CAS autorisés (`CAS_ALLOWED_GROUPS_4_*`) pas encore renseignés, comme sous Docker Compose : une
  **première** connexion CAS est refusée (403) tant que le responsable de la production n'a pas mis les vrais groupes.
- MySQL : 1 copie (point unique de défaillance), `OnDelete`, PVC 10 Gi sur la StorageClass par défaut ; pas de
  haute disponibilité ni de sauvegarde automatique. L'argument de démarrage MySQL ajouté par Docker Compose n'est
  pas repris.
- Les scripts SQL d'initialisation ne sont **pas** montés par `base` : l'overlay choisit les données. Ces scripts
  ne s'exécutent que sur un volume vide ; ils ne servent pas à migrer une base existante.
- Requests/limits estimées, pas encore mesurées sur un cluster cible : 1 050m CPU et ~2,1 Gi demandés au minimum
  (2 copies de PHP et du backend, 1 de chaque autre service), plus 100m / 128 Mi pour le Job. Au maximum des autoscalers : 1,8 CPU et 3,6 Gi.
- Pas de TLS, de nom de domaine, de phpMyAdmin, de service IA ni d'Ollama.
