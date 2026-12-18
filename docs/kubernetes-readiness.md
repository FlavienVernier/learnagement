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
- PHP et le backend fonctionnent avec **plusieurs copies** (sessions PHP et limite de mots de passe faux partagées
  dans Redis, vues SQL créées une seule fois par un Job) ;
- **tolérance aux pannes** : PHP et le backend gardent toujours au moins 2 copies. Test de pannes sous charge : la
  suppression d'une copie ne produit **aucune erreur** (contre 15 s d'erreurs 503 avec une seule copie de PHP).
  MySQL et Redis restent en un exemplaire : MySQL revient en ~30 s ; un redémarrage de Redis déconnecte tous les
  utilisateurs PHP ;
- **autoscaling** : PHP (2→4 copies), backend (2→3), Next.js (1→3) et Dash (1→2) suivent la charge CPU
  (metrics-server + HorizontalPodAutoscaler). Avec 30 sessions simultanées ouvertes avec le même compte de
  test, PHP est passé de 1 à 4 copies et le backend de 1 à 3, avec 100 % de requêtes réussies et **aucune session
  perdue** ;
- mises à jour **sans coupure** (`RollingUpdate`) ;
- `kubernetes/validate_base.py` vérifie statiquement les 23 ressources du `base`.

Pas encore fait : tout ce qui est propre à une production (registry, TLS, vrais secrets, sauvegardes, MySQL haute
disponibilité). Les groupes CAS autorisés ne sont pas encore renseignés, comme dans Docker Compose : une première
connexion CAS est refusée jusqu'à ce que le responsable de la production y mette les vrais groupes. Voir
[`kubernetes/README.md`](../kubernetes/README.md#côté-kubernetes).

## État par composant

| Composant | Ressources Kubernetes | Fonctionne en local | Reste à faire |
|---|---|---|---|
| MySQL 8.4 | StatefulSet (1 copie, `OnDelete`) + PVC 10 Gi + Service interne | ✅ initialisé depuis `db/sql` + `db/freeData/small_set` | point unique de défaillance : base gérée haute disponibilité ou MySQL Operator (≥ 3 nœuds) ; sauvegarde/restauration ; migrations versionnées (les scripts d'init ne s'exécutent que sur un volume vide) |
| Backend (FastAPI) | Deployment + HPA (2→3) + Service ClusterIP + Job `backend-init` | ✅ 3 copies testées, 0 redémarrage ; limite de mots de passe faux partagée entre les copies (Redis) ; perte d'une copie sans erreur | vrais groupes CAS à renseigner |
| Redis 7.4 | Deployment + Service interne | ✅ sessions PHP (base 0) et compteurs de mots de passe faux du backend (base 1) | aucune persistance (voulu) : un redémarrage déconnecte les utilisateurs PHP et remet les compteurs à zéro ; pas de mot de passe (protégé par les NetworkPolicy seulement) |
| PHP / Apache | Deployment + HPA (2→4) + Service ClusterIP | ✅ connexion via la Gateway ; jusqu'à 4 copies sous charge ; perte d'une copie sans erreur | CAS réel (vrais groupes à renseigner, voir plus haut), TLS |
| Next.js | Deployment + HPA (1→3) + Service ClusterIP | ✅ connexion (`POST /token` 200) | `/homepage` vide : bug applicatif, hors périmètre pour le moment (voir plus bas) |
| Dash | Deployment + HPA (1→2) + Service ClusterIP | ✅ page affichée après connexion depuis PHP | données `/data` non fournies |
| metrics-server | installé une fois par cluster (`test-local.ps1` en local) | ✅ `kubectl top pods` | en production : celui du fournisseur, **sans** `--kubelet-insecure-tls` (option locale uniquement) |
| Porte d'entrée | Gateway + 3 HTTPRoute (overlay local) | ✅ | nom de domaine, TLS, overlay production |
| phpMyAdmin, service IA, Ollama | — | non déployés | décision d'exposition et d'authentification |

Problème de l'application, présent aussi sous Docker Compose (donc pas dû à Kubernetes) :
- **Next.js `/homepage` sans données** : le front appelle encore les adresses de l'ancien backend PHP, supprimé.
  Hors périmètre pour le moment (décision du responsable du projet).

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
| Backend | HTTP `/health` | connexion TCP vers MySQL, toutes les 15 s | permissions, schéma (vérifiés seulement au démarrage par l'initContainer) |
| PHP, Next.js, Dash | HTTP `/health` | HTTP `/health` | appel au backend, parcours métier |

Ordre obtenu sans intervention : MySQL prêt → Job `backend-init` terminé (vues créées) → backend prêt
(initContainer `wait-for-database`) → interfaces.

## Sécurité

- Conteneurs applicatifs, Redis et Job : non-root, sans élévation de privilèges, sans capabilities, seccomp
  `RuntimeDefault`. Redis en système de fichiers lecture seule.
- Aucun secret dans git ni dans les images. En local, `test-local.ps1` crée des valeurs de test jetables.
- Limite de mots de passe faux (5 par compte et IP, 30 par IP) identique quel que soit le nombre de copies du
  backend : compteurs dans Redis (`REDIS_URL`), avec retour aux compteurs en mémoire si Redis ne répond pas.
- NetworkPolicy : MySQL ← backend et Job ; Redis ← PHP et backend ; backend ← 3 interfaces ; backend → MySQL,
  Redis et DNS.
  Les interfaces peuvent sortir librement (CAS, service IA). **Non appliquées par Docker Desktop** : à valider sur
  un cluster dont le CNI les applique.

## Avant une production

1. **Montée en charge** : `requests` CPU/mémoire mesurées sur le cluster cible (PHP était encore à 146 % de sa
   demande avec 4 copies) ; maximums des autoscalers adaptés à la taille du cluster ; metrics-server du fournisseur.
   Haute disponibilité de MySQL et de Redis (sessions conservées si Redis redémarre).
2. **Images** : registry, tags immuables, digests des images de base, analyse de vulnérabilités.
3. **Secrets** : gestionnaire de secrets de l'environnement cible.
4. **Exposition** : nom de domaine, TLS, overlay production.
5. **Données** : StorageClass, sauvegardes testées, procédure de migration du schéma.
6. **Réseau** : CNI appliquant les NetworkPolicy ; liste des destinations externes de PHP et Dash pour pouvoir
   restreindre leur sortie.
7. **Observabilité** : logs centralisés, métriques, alertes.
