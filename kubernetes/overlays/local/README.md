# Overlay `local` : test sur un cluster de développement

> Ajouts **réservés au test local** (Docker Desktop, kind, minikube). Rien ici ne doit servir en production.
> Utilisé par [`kubernetes/test-local.ps1`](../../test-local.ps1) via `kubectl apply -k kubernetes/overlays/local`.
> Vue d'ensemble de la migration : [`kubernetes/README.md`](../../README.md).

Cet overlay reprend `kubernetes/base` **sans le modifier** et y ajoute ce qui n'a de sens que sur un poste de
développement : images construites localement, données de test, porte d'entrée sur `localhost`.

## Fichiers

| Fichier | Rôle | Appliqué par |
|---|---|---|
| `kustomization.yaml` | assemble `base` + les fichiers ci-dessous, force le namespace `learnagement`, remplace les tags d'images par `ci-local` | `kubectl apply -k` |
| `gateway.yaml` | Gateway `learnagement` (3 ports) + 3 `HTTPRoute` vers PHP, Next.js et Dash | `kubectl apply -k` |
| `envoy-gatewayclass.yaml` | `GatewayClass` `eg` : indique que les Gateways `eg` sont gérées par Envoy Gateway | `test-local.ps1`, **hors Kustomize** |
| `mysql-init-patch.yaml` | monte les scripts SQL d'initialisation dans MySQL | `kubectl apply -k` |
| `nextjs-url-patch.yaml` | ajoute `NEXTAUTH_URL=http://localhost:43000` à Next.js | `kubectl apply -k` |

### `kustomization.yaml`

- `namespace: learnagement` : **obligatoire**. Sans lui, les ressources ajoutées ici (la Gateway et les routes)
  partiraient dans le namespace `default`, où les services n'existent pas (erreur rencontrée pendant la mise au point).
- `images` : les manifestes de `base` contiennent un tag fictif `REPLACE_WITH_BUILT_IMAGE` ; ici, il est remplacé par
  `ci-local`, le tag produit par `test-local.ps1`. Le Kubernetes de Docker Desktop voit directement les images
  construites localement, il n'y a pas de registry.

### `gateway.yaml` : la porte d'entrée

Les trois interfaces se renvoient l'utilisateur **en changeant de port sur la même adresse** :
- `front_PHP/views/dashboard/nextjs.php` : `SERVER_NAME:FRONT_NEXTAUTH_PORT` ;
- `front_PHP/views/dashboard/python.php` : `SERVER_NAME:FRONT_DASH_PORT/...` ;
- `front_DashPlotly/main.py` : `INSTANCE_URL:FRONT_PHP_PORT`.

Une Ingress classique (un seul port, routage par chemin ou par nom) aurait cassé ces liens. La Gateway ouvre donc
**un port par interface**, les mêmes qu'en Docker Compose DEV :

| Listener | Port | Service | Port du Service |
|---|---|---|---|
| `php` | 40080 | `front-php` | 80 |
| `nextjs` | 43000 | `front-nextjs` | 3000 |
| `dash` | 48050 | `front-dash` | 8050 |

Chaque route répartit les requêtes entre **toutes les copies** du service : c'est ce qui rend utiles plusieurs
copies. Envoy Gateway crée un Service `LoadBalancer` dans `envoy-gateway-system`, que Docker Desktop publie sur
`localhost`.

Ces ports doivent rester cohérents avec la configuration créée par `test-local.ps1` :
`FRONT_PHP_PORT=40080` et `FRONT_NEXTAUTH_PORT=43000` (ConfigMap `learnagement-app-config`, lus par Dash),
et `FRONT_PHP_PORT`, `FRONT_NEXTAUTH_PORT`, `FRONT_DASH_PORT` dans le `.env` PHP (Secret `learnagement-php-runtime`).

### `envoy-gatewayclass.yaml`

Une `GatewayClass` est une ressource **de tout le cluster** (sans namespace). Elle ne passe donc pas par
Kustomize, qui lui ajouterait le namespace `learnagement`. Le script l'applique séparément, après avoir installé
Envoy Gateway v1.10.0 si nécessaire.

### `mysql-init-patch.yaml` : base de test automatique

Monte le ConfigMap `learnagement-mysql-init` dans `/docker-entrypoint-initdb.d` du conteneur MySQL. C'est
l'équivalent du montage `../db/docker-entrypoint-initdb.d` de Docker Compose.

- Le ConfigMap est **créé par `test-local.ps1`**, à partir de :
  - `db/sql/*.sql` : le schéma ;
  - `db/freeData/small_set/*.sql` : les données de test, **versionnées dans git**. On n'utilise pas `db/data`, dossier
    local non versionné qui peut être en retard selon les postes. L'option `-DataDir` permet d'en choisir un autre.
- MySQL exécute ces scripts **par ordre alphabétique** et **uniquement si son volume est vide** (premier démarrage).
  Pour recharger : `kubectl delete namespace learnagement`, puis relancer le script.
- Le ConfigMap fait environ 450 Ko. Il est appliqué en *server-side apply* : en apply classique, l'annotation
  `last-applied-configuration` dépasserait la limite de 256 Ko.
- `small_set` contient `V0.3.9__Update_CAS_changes.sql` (`login = mail`) : les comptes de test se connectent
  avec leur **e-mail**.

### `nextjs-url-patch.yaml`

`NEXTAUTH_URL` est l'adresse publique de Next.js vue par le navigateur (à travers la Gateway). next-auth en a
besoin en mode production pour ses redirections. La valeur dépend de l'environnement, c'est pourquoi elle est ici
et pas dans `base`. Le secret `NEXTAUTH_SECRET`, lui, est dans `base` : la production en a aussi besoin.

## Ce que l'overlay ne fait pas

- Pas de TLS, pas de nom de domaine : uniquement `http://localhost`.
- Les secrets sont créés par le script avec des **valeurs de test jetables**, jamais versionnées.
- Pas de phpMyAdmin.
