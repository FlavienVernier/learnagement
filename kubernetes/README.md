# Learnagement sur Kubernetes

> Point d'entrée de la migration Docker Compose → Kubernetes (branche `feature/orchestration`).
> Objectif : faire tourner Learnagement sur Kubernetes pour supporter **plusieurs connexions simultanées**
> (plusieurs copies de chaque service, réparties automatiquement).

État au **3 décembre 2026** : l'application complète tourne sur un cluster **local** (Kubernetes de Docker Desktop),
accessible depuis le navigateur, avec sessions partagées et initialisation de la base en un seul Job.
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
           front-php    front-nextjs  front-dash      (Deployments, N copies possibles)
              │   │           │           │
        redis ┘   └───────────┴─────┬─────┘
   (sessions PHP)                   │
                                 backend  (FastAPI, N copies possibles)
                                    │
                                  mysql   (StatefulSet, 1 copie, volume persistant)
                                    ▲
                    Job backend-init (une fois par déploiement : crée les vues SQL)
```

Pourquoi chaque brique :

| Brique | Rôle | Pourquoi |
|---|---|---|
| **Gateway** (Envoy Gateway) | porte d'entrée unique, répartit les visiteurs entre les copies | les 3 interfaces se renvoient l'utilisateur **par numéro de port** (`nextjs.php`, `python.php`, `main.py`) : la Gateway garde les mêmes ports qu'en Compose, donc **aucun code modifié** |
| **Redis** | stocke les sessions PHP | sans lui, avec 2 copies de PHP, un utilisateur serait déconnecté en passant d'une copie à l'autre (sessions en fichiers locaux) |
| **Job `backend-init`** | lance `backend_python/init.py` **une seule fois** | `init.init()` recrée 39 vues SQL ; lancé par chaque copie du backend, cela provoquerait des conflits |
| **Attente `wait-for-database`** | chaque copie du backend attend MySQL **et** la fin du Job | plus de redémarrages en boucle au lancement |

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
| `kubernetes/validate_base.py` | validateur statique du `base` (liste exacte des 19 ressources, sécurité, réseau, images) | [étape 8](#étape-8--validateur-statique-et-documentation) |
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
- Règle réseau : seul PHP peut joindre Redis.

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
    accessible **uniquement** par PHP ;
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
# PASS: 19 resources (exact inventory); ...
```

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
| Backend attend la fin du Job | ✅ `14 → 39 views … Database ready (39 views, stable)` |
| `kubernetes/validate_base.py` (contrôle statique, sans cluster) | ✅ `PASS: 19 resources`, 8 erreurs volontaires détectées |

---

## 6. Problèmes connus

### Dans l'application (présents aussi sous Docker Compose : à corriger par l'équipe, pas par Kubernetes)

La branche `feature/orchestration` contient la `dev` de l'équipe du 27/11/2026. Deux régressions y ont été
identifiées ; elles sont **indépendantes de Kubernetes** (reproduites sous Docker Compose) :

| Symptôme | Cause | Commit d'origine |
|---|---|---|
| **Dash : page vide** (callbacks refusés en 401) | `front_DashPlotly/auth.py` : `if output == "token.data"` au lieu de `"token.data" in output`. Le callback qui enregistre le jeton a 5 sorties, il est donc bloqué | `e878a4ee` « add docker proxy traefik » |
| **Next.js `/homepage` sans données** (404) | le front Next.js appelle encore les adresses de l'ancien backend PHP (`/list/listUserFilieres`, `/select/selectChargeEnseignant`…), supprimé | `b00df00b` « remove deprecated phpbackend » |

Autres comportements de l'application, normaux :
- Next.js a **sa propre connexion** : le jeton `?jwt_token=` envoyé par PHP n'est pas lu, il faut se reconnecter
  sur `/connection`.
- Les sondes de santé (`kube-probe` sur `/health`) créent une petite session PHP vide à chaque appel ; elle expire
  après 24 min. C'était déjà le cas avec les fichiers. C'est sans danger (Redis est limité à 100 Mo).

### Côté Kubernetes

- Les manifestes restent à **1 copie** par service : les tests à 2 ou 3 copies ont été faits à la main
  (`kubectl scale`). L'autoscaling est l'étape suivante.
- `kubernetes/validate_base.py` a été **mis à jour** pour Redis et le Job (voir [étape 8](#étape-8--validateur-statique-et-documentation)).
  Il ne vérifie que les fichiers (contrôle statique) : il ne remplace pas un test sur un cluster.
- Les **NetworkPolicy** sont écrites, mais le Kubernetes de Docker Desktop ne les applique pas par défaut :
  elles ne seront effectives que sur un cluster avec un CNI compatible.
- Les Deployments gardent la stratégie `Recreate` (courte coupure à chaque mise à jour).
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
kubectl -n learnagement scale deployment/front-php --replicas=2   # tester plusieurs copies
```

Sous Windows PowerShell 5.1 : `git` n'est pas forcément dans le PATH (il est disponible via WSL :
`wsl -d Ubuntu -e git ...`), et `Get-Content` ne gère pas les chemins contenant `[...]`
(utiliser `-LiteralPath`).

---

## 8. Prochaines étapes

1. **Autoscaling (HPA)** : installer `metrics-server`, définir des `requests` CPU réalistes, puis laisser Kubernetes
   ajouter/retirer des copies de PHP, Next.js, Dash et du backend selon la charge.
2. **Test de charge** : simuler plusieurs dizaines d'utilisateurs simultanés et vérifier que les copies se multiplient
   sans déconnexion.
3. **Stratégie `RollingUpdate`** : mises à jour sans coupure, une fois plusieurs copies en place.
4. Préparer un overlay **production** : TLS, nom de domaine, vrais secrets, registry d'images, sauvegardes MySQL.
