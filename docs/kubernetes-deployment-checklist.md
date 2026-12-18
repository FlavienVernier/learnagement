# Checklist avant un déploiement Kubernetes

> Ce qu'il faut réunir avant de déployer Learnagement sur un cluster **partagé ou de production**.
> Les cases cochées sont démontrées sur le cluster local (Docker Desktop) ; les autres restent à faire.
> État par composant : [`kubernetes-readiness.md`](kubernetes-readiness.md).

Cette checklist n'autorise pas un déploiement : tout `kubectl apply` sur un cluster partagé demande l'accord de son
responsable.

## 1. Images

- [x] Les 4 images se construisent depuis le dépôt (`docker/kubernetes/`, voir son README).
- [x] Chaque image tourne sans root, ne contient pas de `.env` et répond sur `/health`.
- [ ] Faire tourner la CI `.github/workflows/kubernetes-images.yml` sur GitHub (elle construit et teste les
  images sans les publier ; elle n'a pas encore été exécutée).
- [ ] Choisir un registry et des tags immuables ; publier les images après les tests.
- [ ] Remplacer `REPLACE_WITH_BUILT_IMAGE` dans un overlay de production par les références publiées.
- [ ] Analyser les images (vulnérabilités) ; fixer les images de base par digest.

## 2. Configuration et secrets

- [x] Liste des Secrets/ConfigMaps attendus documentée ([`kubernetes/base/README.md`](../kubernetes/base/README.md#configurations-et-secrets-à-fournir)).
- [x] Aucun secret dans git ni dans les images.
- [ ] Créer les Secrets avec le gestionnaire de secrets de l'environnement cible (jamais dans une commande tracée
  ou un log).
- [ ] `JWT_SIGNING_KEY` identique dans `learnagement-auth-secrets` et dans le `.env` PHP.
- [ ] `NEXTAUTH_URL`, `INSTANCE_URL` et les ports publics adaptés à l'adresse de production.
- [x] `CAS_SERVICE_TOKEN` et `INTERNAL_PROXY_SECRET` transmis au backend, avec les mêmes valeurs que dans le `.env`
  PHP ; `TRUSTED_PROXY_IPS` réglé pour que PHP transmette l'IP réelle du client.
- [ ] `TRUSTED_PROXY_IPS` restreint aux adresses du proxy d'entrée du cluster cible (en local : tout le réseau
  des pods).
- [x] Groupes CAS autorisés (`CAS_ALLOWED_GROUPS_4_ADMINISTRATIF`, `…_ENSEIGNANT`, `…_ETUDIANT`) transmis au
  backend depuis `learnagement-app-config` (valeur du modèle, comme dans Docker Compose).
- [ ] Y mettre les **vrais groupes de l'université** (à demander à l'équipe ou à la DSI) : sinon une première
  connexion CAS est refusée (403).

## 3. Base de données et backend

- [x] Les vues `ExplicitSecondaryKs_*` sont créées une seule fois par le Job `backend-init` (39 vues avec les
  données de test).
- [x] Les Pods backend lancent seulement l'API (`uvicorn app:app`) et attendent la fin du Job.
- [x] Le backend fonctionne à plusieurs copies (3 testées).
- [ ] Le propriétaire de la base valide ce mode de création des vues.
- [ ] Procédure de migration du schéma (les scripts d'initialisation ne s'exécutent que sur un volume vide).
- [ ] StorageClass, taille du volume, sauvegarde et restauration testées sur le cluster cible.

## 4. Interfaces et sessions

- [x] Connexion PHP et Next.js à travers la porte d'entrée.
- [x] Sessions PHP partagées dans Redis : un utilisateur reste connecté quelle que soit la copie de PHP qui répond.
- [x] Dash : page affichée après connexion (correction de `front_DashPlotly/auth.py` reprise de la branche `dev`).
- [ ] Next.js : adapter `/homepage` au backend actuel (il appelle encore l'ancien backend PHP). Hors périmètre pour
  le moment (décision du responsable du projet).
- [ ] CAS réel côté PHP (aujourd'hui `CAS_MOCK_ENABLED=true` en local) ; `CAS_MOCK_ENABLED` doit valoir `false`
  en production (aucune garde dans le code).

## 5. Réseau et exposition

- [x] NetworkPolicy écrites (MySQL, Redis, backend).
- [ ] Vérifier que le CNI du cluster cible les applique (ce n'est pas le cas de Docker Desktop).
- [ ] Lister les destinations externes de PHP (CAS) et Dash (service IA) avant de restreindre leur sortie.
- [ ] Nom de domaine et TLS sur la porte d'entrée.

## 6. Charge et disponibilité

- [x] Autoscaling (HPA) de PHP, backend, Next.js et Dash ; PHP est passé de 1 à 4 copies sous 60 sessions anonymes simultanées.
- [x] Stratégie `RollingUpdate` (`maxUnavailable: 0`, `maxSurge: 1`) : mise à jour du backend sans coupure observée.
- [x] Test de charge anonyme (`kubernetes/load-test.py --anonymous`) : 17 439 requêtes, 1 seule erreur 503.
- [x] Test de charge **avec connexion** : 30 sessions simultanées (même compte de test), 8 035 requêtes en 3 min,
  100 % OK, **0 session perdue** pendant que PHP passait de 1 à 4 copies.
- [x] Test de pannes sous charge (`kubernetes/resilience-test.ps1` + `load-test.py --events`) : avec 2 copies, la
  suppression d'une copie de PHP ou du backend ne produit aucune erreur.
- [x] Minimum de **2 copies** pour PHP et le backend (`base/hpa.yaml`, vérifié par `validate_base.py`).
- [ ] Redis en un seul exemplaire, sans disque : un redémarrage déconnecte tous les utilisateurs PHP. En
  production : Redis géré ou avec réplique.
- [ ] Test de charge avec **plusieurs comptes différents**, depuis plusieurs machines, sur le cluster cible.
- [ ] metrics-server sur le cluster cible **sans** `--kubelet-insecure-tls` (`kubectl top nodes` répond).
- [ ] `requests`/`limits` mesurées sous une charge représentative ; maximums des autoscalers adaptés au cluster.
- [ ] MySQL en un seul exemplaire : base gérée haute disponibilité, ou MySQL Operator sur au moins 3 nœuds ; à
  défaut, prévoir une fenêtre de maintenance pour chaque remplacement.
- [x] Compteurs de mots de passe faux du backend partagés entre les copies (Redis, base 1, via `REDIS_URL`) : la
  limite de 5 essais ne dépend pas du nombre de copies.
- [ ] Redis protégé sur le cluster cible : CNI qui applique les NetworkPolicy, ou mot de passe Redis.

## 7. Contrôles avant chaque déploiement

Depuis la racine du dépôt :

```powershell
kubectl kustomize kubernetes/base           # le rendu doit réussir
python kubernetes/validate_base.py          # doit afficher PASS: 23 resources ...
```

Après le déploiement :

```powershell
kubectl -n learnagement get pods                      # tous Running / Completed (Job)
kubectl -n learnagement get gateway,httproute         # Gateway PROGRAMMED True
kubectl -n learnagement get hpa                       # chaque autoscaler affiche un % de CPU (pas <unknown>)
kubectl -n learnagement logs job/backend-init         # initialisation sans erreur
kubectl -n learnagement get events --sort-by=.lastTimestamp
```

Puis tester les connexions PHP et Next.js et noter le résultat.
