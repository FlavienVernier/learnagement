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
- [ ] Dash : corriger le bug applicatif de `front_DashPlotly/auth.py` (page vide, 401).
- [ ] Next.js : adapter `/homepage` au backend actuel (il appelle encore l'ancien backend PHP).
- [ ] CAS réel côté PHP (aujourd'hui `CAS_MOCK_ENABLED=true` en local).

## 5. Réseau et exposition

- [x] NetworkPolicy écrites (MySQL, Redis, backend).
- [ ] Vérifier que le CNI du cluster cible les applique (ce n'est pas le cas de Docker Desktop).
- [ ] Lister les destinations externes de PHP (CAS) et Dash (service IA) avant de restreindre leur sortie.
- [ ] Nom de domaine et TLS sur la porte d'entrée.

## 6. Charge et disponibilité

- [ ] `metrics-server` + autoscaling (HPA) pour PHP, Next.js, Dash et le backend.
- [ ] `requests`/`limits` mesurées sous une charge représentative.
- [ ] Test de charge : plusieurs dizaines d'utilisateurs simultanés, sans déconnexion.
- [ ] Stratégie `RollingUpdate` (aujourd'hui `Recreate`) pour les mises à jour sans coupure.
- [ ] MySQL reste à 1 copie : son remplacement provoque une coupure ; prévoir une fenêtre de maintenance.

## 7. Contrôles avant chaque déploiement

Depuis la racine du dépôt :

```powershell
kubectl kustomize kubernetes/base           # le rendu doit réussir
python kubernetes/validate_base.py          # doit afficher PASS: 19 resources ...
```

Après le déploiement :

```powershell
kubectl -n learnagement get pods                      # tous Running / Completed (Job)
kubectl -n learnagement get gateway,httproute         # Gateway PROGRAMMED True
kubectl -n learnagement logs job/backend-init         # initialisation sans erreur
kubectl -n learnagement get events --sort-by=.lastTimestamp
```

Puis tester les connexions PHP et Next.js et noter le résultat.
