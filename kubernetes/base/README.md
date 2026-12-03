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
| `redis.yaml` | Service + Deployment `redis` | sessions PHP partagées entre les copies de PHP |
| `backend.yaml` | Service + Deployment `backend` | API FastAPI ; lance seulement l'API et attend que la base soit prête |
| `backend-init-job.yaml` | Job `backend-init` | crée les vues SQL `ExplicitSecondaryKs_*` une seule fois par déploiement |
| `interfaces.yaml` | Services + Deployments `front-php`, `front-nextjs`, `front-dash` | les 3 interfaces web |
| `networkpolicy.yaml` | 4 NetworkPolicy | qui a le droit de parler à qui |
| `kustomization.yaml` | — | liste les fichiers ci-dessus |

Le rendu contient **19 ressources**. Pour le vérifier sans cluster :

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
  - probes : `/health` pour startup et liveness ; readiness = connexion TCP vers MySQL. Une panne de MySQL retire le
    backend du trafic sans le redémarrer.

## Redis : sessions PHP partagées

PHP garde la session de l'utilisateur côté serveur. Avec plusieurs copies de `front-php`, une requête peut arriver
sur une autre copie que la précédente : la session doit donc être lisible par toutes les copies.

- L'image PHP Kubernetes (`docker/kubernetes/front-php/Dockerfile`) installe `phpredis` et règle
  `session.save_handler = redis` et `session.save_path = tcp://redis:6379?prefix=learnagement_sess:`.
  Le code PHP n'est pas modifié : `front_PHP/utils/session.php` appelle simplement `session_start()`.
- Redis `7.4-alpine` : en mémoire uniquement (`--save ""`, `--appendonly no`), `--maxmemory 100mb`,
  `--maxmemory-policy volatile-lru`, utilisateur 999, système de fichiers en lecture seule.
- Un redémarrage de Redis déconnecte les utilisateurs. La durée de vie d'une session est celle de PHP
  (`session.gc_maxlifetime`, 1440 s).

Les autres services n'ont pas besoin de Redis : le backend utilise un JWT, Next.js un cookie signé avec
`NEXTAUTH_SECRET`, Dash un cookie Flask signé avec `JWT_SIGNING_KEY`.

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
| `redis-ingress` | Redis 6379 depuis `front-php` uniquement |
| `backend-ingress` | backend 4000 depuis les 3 interfaces |
| `backend-egress` | backend vers MySQL 3306 et DNS 53 uniquement |

Les interfaces peuvent sortir librement : PHP contacte le CAS externe, Dash le service IA. Ces règles ne
fonctionnent que si le réseau du cluster (CNI) les applique ; **le Kubernetes de Docker Desktop ne les applique
pas**.

## Configurations et Secrets à fournir

Aucune donnée secrète n'est versionnée. À créer dans le namespace `learnagement` avant le déploiement
(`kubernetes/test-local.ps1` les crée avec des valeurs de test jetables) :

1. Secret `learnagement-database-credentials` : `MYSQL_DATABASE`, `MYSQL_USER`, `MYSQL_PASSWORD`,
   `MYSQL_ROOT_PASSWORD`. Le backend et le Job les reçoivent sous les noms lus par le code
   (`MYSQL_DB`, `MYSQL_USER_LOGIN`, `MYSQL_USER_PASSWORD`).
2. Secret `learnagement-auth-secrets` : `JWT_SIGNING_KEY` (32 caractères minimum, exigé par Dash). Utilisé par le
   backend, Next.js (aussi comme `NEXTAUTH_SECRET`) et Dash. **Il doit être identique** à celui du `.env` PHP.
3. ConfigMap `learnagement-app-config` : `SESSION_TIMEOUT`, `INSTANCE_URL`, `FRONT_PHP_PORT`, `FRONT_NEXTAUTH_PORT`.
4. Secret `learnagement-php-runtime`, clé `.env` : configuration PHP **sans identifiants MySQL** (PHP ne parle
   qu'au backend). Variables lues par le code : `ENV`, `INSTANCE_PROTOCOL`, `FRONT_PHP_PROTOCOL`, `INSTANCE_URL`,
   `BACKEND_PYTHON_DOCKER_URL`, `BACKEND_PYTHON_DOCKER_PORT`, `BACKEND_PYTHON_PORT`, `FRONT_PHP_PORT`,
   `FRONT_NEXTAUTH_PORT`, `FRONT_DASH_PORT`, `JWT_SIGNING_KEY`, `CAS_*`.

Ordre de démarrage obtenu automatiquement : MySQL prêt → Job `backend-init` terminé → backend prêt → interfaces.

## Validateur statique (`kubernetes/validate_base.py`)

Il lit le rendu de `kubectl kustomize kubernetes/base` **sans contacter de cluster** et refuse le `base` si un
contrat est cassé :
- la liste exacte des 19 ressources (une ressource ajoutée ou supprimée doit être ajoutée au validateur) ;
- Services ↔ Deployments (sélecteurs, ports), probes, readiness du backend vers MySQL ;
- utilisateurs non-root, capabilities, seccomp, pour tous les conteneurs (y compris Redis, le Job, l'initContainer) ;
- règles réseau (dont : Redis accessible par PHP seul, MySQL accessible par le Job) ;
- commande `uvicorn app:app` du backend, initContainer `wait-for-database`, commande `python init.py` du Job ;
- Redis : version fixée, lecture seule, mémoire bornée, limites de ressources ;
- Secrets externes, tags fictifs `REPLACE_WITH_BUILT_IMAGE`, stratégies `Recreate`/`OnDelete` ;
- cohérence Dockerfile ↔ manifeste (port, utilisateur, commande, sessions Redis dans l'image PHP).

Dépendance : `python -m pip install -r kubernetes/requirements-validation.txt` (PyYAML). Il est aussi lancé par la
CI (`.github/workflows/kubernetes-images.yml`).

## Limites actuelles

- **1 copie par Deployment** dans les manifestes. Plusieurs copies fonctionnent (PHP ×2, backend ×3 testés avec
  `kubectl scale`) ; l'autoscaling (HPA) reste à faire.
- Stratégie **`Recreate`** : courte coupure à chaque mise à jour.
- MySQL : 1 copie, `OnDelete`, PVC 10 Gi sur la StorageClass par défaut ; pas de haute disponibilité ni de
  sauvegarde automatique. L'argument de démarrage MySQL ajouté par Docker Compose n'est pas repris.
- Les scripts SQL d'initialisation ne sont **pas** montés par `base` : l'overlay choisit les données. Ces scripts
  ne s'exécutent que sur un volume vide ; ils ne servent pas à migrer une base existante.
- Requests/limits non mesurées (850m CPU et 1,7 Gi demandés par les services permanents, plus 100m / 128 Mi pour le Job) : à ajuster avant l'autoscaling.
- Pas de TLS, de nom de domaine, de phpMyAdmin, de service IA ni d'Ollama.
