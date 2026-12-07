# Images Kubernetes Learnagement

> Dockerfiles des 4 images utilisées par Kubernetes : ce qu'elles contiennent, comment les construire et les tester.
> Vue d'ensemble : [`kubernetes/README.md`](../../kubernetes/README.md).

Ces Dockerfiles sont **distincts** de ceux de Docker Compose (DEV). Les images Compose montent le code depuis le
disque et lancent des serveurs de développement. Les images Kubernetes, elles, contiennent le code, tournent sans
root et lancent un serveur de production. Chaque image a un fichier `Dockerfile.dockerignore` qui exclut les `.env`,
certificats, dépendances locales et données.

## Les 4 images

| Image | Dockerfile | Port | Utilisateur | Commande par défaut | Taille |
|---|---|---:|---|---|---:|
| `learnagement/backend-k8s` | `backend/` | 4000 | UID/GID 10001 | `python app.py` | ~370 Mo |
| `learnagement/front-php-k8s` | `front-php/` | 8080 | `www-data` (UID 33) | `apache2-foreground` | ~740 Mo |
| `learnagement/front-dash` | `front-dash/` | 8050 | UID/GID 10001 | Gunicorn `main:server` | ~3,3 Go |
| `learnagement/front-nextjs` | `front-nextjs/` | 3000 | `node` (UID 1000) | `npm run start -- --hostname 0.0.0.0` | ~1,4 Go |

Particularités :
- **Backend** : dans Kubernetes, la commande par défaut n'est pas utilisée. Le Deployment lance
  `uvicorn app:app --host 0.0.0.0 --port 4000` (l'API seule) et le Job `backend-init` lance `python init.py`
  (création des vues SQL, une seule fois). Voir [`kubernetes/base/README.md`](../../kubernetes/base/README.md#backend-et-job-backend-init).
  L'image installe `backend_python/requirements.txt` **et** `backend_python/requirements-kubernetes.txt` (client
  `redis` pour les compteurs de mots de passe faux partagés entre les copies). Ce second fichier n'est pas utilisé
  par Docker Compose.
- **PHP** : écoute sur 8080 pour pouvoir tourner sans root. Installe `mysqli` (curl, dom, simplexml et xml sont déjà
  dans l'image officielle `php:8.5`) et l'extension `redis`. Les sessions PHP sont enregistrées dans Redis
  (`session.save_handler = redis`, `session.save_path = tcp://redis:6379?prefix=learnagement_sess:`, fichier
  `zz-session-redis.ini`), pour être partagées entre plusieurs copies.
- **Dash** : Gunicorn au lieu du serveur de développement Flask. PyTorch en version **CPU**
  (`front_DashPlotly/requirements.txt`), sans les librairies CUDA. Le `.dockerignore` exclut aussi les anciens
  environnements virtuels (`front_DashPlotly/**/*venv*/`) et le dossier `data/`.
- **Next.js** : `npm ci`, `next build`, puis `next start`. Le build de production est plus strict que `next dev`
  (typage TypeScript, `<Suspense>` autour des pages qui utilisent `useSearchParams()`, présent dans
  `front_NextJS/app/layout.tsx`). La route `/health` est `front_NextJS/app/health/route.tsx`.

Aucune image ne contient de `.env` ni de secret : la configuration est fournie au démarrage par Kubernetes.

## Construire

Depuis la racine du dépôt, **une image à la fois** (Next.js et Dash demandent beaucoup de mémoire) :

```powershell
docker build -f docker/kubernetes/backend/Dockerfile      -t learnagement/backend-k8s:ci-local .
docker build -f docker/kubernetes/front-php/Dockerfile    -t learnagement/front-php-k8s:ci-local .
docker build -f docker/kubernetes/front-dash/Dockerfile   -t learnagement/front-dash:ci-local .
docker build -f docker/kubernetes/front-nextjs/Dockerfile -t learnagement/front-nextjs:ci-local .
```

`kubernetes/test-local.ps1` (sans `-SkipBuild`) lance ces 4 commandes. Après avoir reconstruit une image dont le
tag ne change pas (`ci-local`), redémarrer le Deployment pour qu'il la prenne :
`kubectl -n learnagement rollout restart deployment/<nom>`.

Si le build Next.js échoue pendant un téléchargement interrompu (compilation de secours de `bcrypt` impossible,
faute de Python dans l'image de build), relancer le build une fois la connexion revenue.

## Tester une image seule

Trois vérifications par image : utilisateur non-root, absence de `.env`, `/health` qui répond `{"status":"ok"}`.
Exemple pour Next.js :

```powershell
docker run --rm --entrypoint node learnagement/front-nextjs:ci-local -e "console.log(process.getuid())"   # 1000
docker run --rm --entrypoint sh   learnagement/front-nextjs:ci-local -c "test ! -e /app/.env && echo ok"
docker run --rm -d --name smoke-next -p 127.0.0.1:43001:3000 learnagement/front-nextjs:ci-local
Invoke-RestMethod http://127.0.0.1:43001/health      # status = ok
docker stop smoke-next
```

Dash a besoin de `-e SESSION_TIMEOUT=900` pour démarrer seul. Le backend a besoin de MySQL : son `/health` se teste
dans le cluster. Ces tests prouvent seulement que l'image démarre, pas les parcours métier.

## CI : `.github/workflows/kubernetes-images.yml`

Lancé manuellement (`workflow_dispatch`) ou par une pull request qui touche les Dockerfiles, les applications ou
`kubernetes/base`. Il :
1. rend le `base` et lance `kubernetes/validate_base.py` ;
2. lance les tests d'intégration isolés et les tests unitaires du backend ;
3. construit les 4 images et fait les mêmes vérifications que ci-dessus (UID, pas de `.env`, `/health`, extensions
   PHP chargées), puis les supprime.

Il n'a que la permission `contents: read`, n'utilise aucun secret et **ne publie aucune image**.

## Avant une mise en production

- Choisir un registry et des tags immuables, publier les images après les tests et remplacer
  `REPLACE_WITH_BUILT_IMAGE` dans un overlay de production.
- Les images de base utilisent des tags, pas des digests, et les dépendances Python transitives ne sont pas toutes
  verrouillées : à fixer pour des builds reproductibles.
- Analyser les images (vulnérabilités).
