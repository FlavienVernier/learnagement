# Préparation Kubernetes : état par composant

> Où en est chaque composant de Learnagement sous Kubernetes, et ce qui manque avant un déploiement sur un cluster
> partagé ou de production. Démarrage et architecture : [`kubernetes/README.md`](../kubernetes/README.md).
> Gates avant déploiement : [`kubernetes-deployment-checklist.md`](kubernetes-deployment-checklist.md).

## Résumé

L'application complète tourne sur un cluster **local** (Kubernetes de Docker Desktop), déployée par
`kubernetes/test-local.ps1` avec `kubernetes/base` + `kubernetes/overlays/local` :

- les 4 images sont construites (`docker/kubernetes/`), sans root et sans secret embarqué ;
- une Gateway (Envoy Gateway) publie PHP, Next.js et Dash sur `localhost:40080`, `43000` et `48050` ;
- la base est initialisée automatiquement avec des données de test ;
- PHP et le backend fonctionnent avec **plusieurs copies** (sessions PHP partagées dans Redis, vues SQL créées une
  seule fois par un Job) ;
- `kubernetes/validate_base.py` vérifie statiquement les 19 ressources du `base`.

Pas encore fait : autoscaling, mises à jour sans coupure, et tout ce qui est propre à une production (registry,
TLS, vrais secrets, sauvegardes).

## État par composant

| Composant | Ressources Kubernetes | Fonctionne en local | Reste à faire |
|---|---|---|---|
| MySQL 8.4 | StatefulSet (1 copie, `OnDelete`) + PVC 10 Gi + Service interne | ✅ initialisé depuis `db/sql` + `db/freeData/small_set` | StorageClass cible, sauvegarde/restauration, migrations versionnées (les scripts d'init ne s'exécutent que sur un volume vide) |
| Backend (FastAPI) | Deployment + Service ClusterIP + Job `backend-init` | ✅ 3 copies testées, 0 redémarrage | readiness qui vérifie le schéma (aujourd'hui : TCP vers MySQL ; l'initContainer vérifie les vues au démarrage) |
| Redis 7.4 | Deployment + Service interne | ✅ sessions PHP partagées entre 2 copies | aucune persistance (voulu) ; redémarrage = déconnexion des utilisateurs PHP |
| PHP / Apache | Deployment + Service ClusterIP | ✅ connexion via la Gateway | CAS réel, TLS |
| Next.js | Deployment + Service ClusterIP | ✅ connexion (`POST /token` 200) | `/homepage` vide : bug applicatif (voir plus bas) |
| Dash | Deployment + Service ClusterIP | ⚠️ démarre, mais page vide | bug applicatif (voir plus bas) ; données `/data` non fournies |
| Porte d'entrée | Gateway + 3 HTTPRoute (overlay local) | ✅ | nom de domaine, TLS, overlay production |
| phpMyAdmin, service IA, Ollama | — | non déployés | décision d'exposition et d'authentification |

Problèmes de l'application, présents aussi sous Docker Compose (donc pas dus à Kubernetes) :
- **Dash, page vide** : les callbacks sont refusés (401) à cause de `front_DashPlotly/auth.py`
  (`if output == "token.data"`).
- **Next.js `/homepage` sans données** : le front appelle encore les adresses de l'ancien backend PHP, supprimé.

## Ports

| Service | Port conteneur | Service Kubernetes | Accès externe (overlay local) |
|---|---:|---|---|
| MySQL | 3306 | `mysql:3306` | aucun |
| Redis | 6379 | `redis:6379` | aucun |
| Backend | 4000 | `backend:4000` | aucun (test : `kubectl port-forward svc/backend 4000:4000`) |
| PHP | 8080 | `front-php:80` | `localhost:40080` |
| Next.js | 3000 | `front-nextjs:3000` | `localhost:43000` |
| Dash | 8050 | `front-dash:8050` | `localhost:48050` |

Les ports publics sont les mêmes qu'en Docker Compose, car les interfaces se renvoient l'utilisateur en changeant
de port sur la même adresse.

## Probes et ordre de démarrage

| Service | Startup / liveness | Readiness | Ce que ça ne prouve pas |
|---|---|---|---|
| MySQL | `mysqladmin ping` | `mysqladmin ping` | identifiants applicatifs, schéma |
| Redis | `redis-cli ping` | `redis-cli ping` | — |
| Backend | HTTP `/health` | connexion TCP vers MySQL | permissions, schéma (vérifiés seulement au démarrage par l'initContainer) |
| PHP, Next.js, Dash | HTTP `/health` | HTTP `/health` | appel au backend, parcours métier |

Ordre obtenu sans intervention : MySQL prêt → Job `backend-init` terminé (vues créées) → backend prêt
(initContainer `wait-for-database`) → interfaces.

## Sécurité

- Conteneurs applicatifs, Redis et Job : non-root, sans élévation de privilèges, sans capabilities, seccomp
  `RuntimeDefault`. Redis en système de fichiers lecture seule.
- Aucun secret dans git ni dans les images. En local, `test-local.ps1` crée des valeurs de test jetables.
- NetworkPolicy : MySQL ← backend et Job ; Redis ← PHP ; backend ← 3 interfaces ; backend → MySQL et DNS.
  Les interfaces peuvent sortir librement (CAS, service IA). **Non appliquées par Docker Desktop** : à valider sur
  un cluster dont le CNI les applique.

## Avant une production

1. **Montée en charge** : autoscaling (HPA, avec `metrics-server`), `requests` CPU/mémoire mesurées sous charge,
   stratégie `RollingUpdate` (aujourd'hui `Recreate`, avec une courte coupure).
2. **Images** : registry, tags immuables, digests des images de base, analyse de vulnérabilités.
3. **Secrets** : gestionnaire de secrets de l'environnement cible.
4. **Exposition** : nom de domaine, TLS, overlay production.
5. **Données** : StorageClass, sauvegardes testées, procédure de migration du schéma.
6. **Réseau** : CNI appliquant les NetworkPolicy ; liste des destinations externes de PHP et Dash pour pouvoir
   restreindre leur sortie.
7. **Observabilité** : logs centralisés, métriques, alertes.
