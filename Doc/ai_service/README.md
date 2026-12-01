# ai_service — LLM local + base RAG (mise en route pour l'équipe)

`ai_service` est l'API IA de Learnagement (FastAPI). Elle appelle un LLM servi par
Ollama et une base vectorielle Qdrant (RAG), dans Docker. Le code ne change pas
entre dev et prod : seul le `.env` change.

## Installation (recommandé : repartir de zéro)

```
git fetch
git checkout feature/ai-service
python Learnagement.py stop
python Learnagement.py start --from_scratch --rebuild
```

Répondre `YES` deux fois. Cela régénère le `.env` complet (LLM + RAG, clé Qdrant comprise)
et **remet à zéro la base MySQL locale** : notez avant vos ports ou mots de passe modifiés.
Le premier lancement est long (modèle IA ~3 Go + dépendances), les suivants sont rapides.

## Ce qui démarre avec `python Learnagement.py start`

| Conteneur | Rôle |
| --- | --- |
| `learnagement_ollama_<instance>` | Serveur LLM (réseau back, aucun port publié) |
| `learnagement_ollama_init_<instance>` | Télécharge `LLM_MODEL` et `LLM_EMBED_MODEL` s'ils manquent, puis s'arrête (Exited 0 = normal) |
| `learnagement_qdrant_<instance>` | Base vectorielle du RAG (réseau back, aucun port publié, protégée par `QDRANT_API_KEY`) |
| `learnagement_ai_service_<instance>` | API IA, attend Qdrant et les modèles |

Les modèles sont gardés dans le volume `learnagement_ollama_models_<instance>` (téléchargés une
seule fois), l'index RAG dans `learnagement_qdrant_data_<instance>` (conservé entre les redémarrages).

## Sans repartir de zéro : ajouter à la fin de votre `.env`

Une instance créée avant cet ajout n'a pas ces variables (le `.env` n'est généré qu'une fois).
Remplacer `<instance>` et mettre une longue valeur aléatoire pour la clé Qdrant.

```
COMPOSE_PROFILES=local-llm
LLM_URL=http://ollama_<instance>:11434/v1
LLM_MODEL=qwen3.5:4b
LLM_EMBED_MODEL=nomic-embed-text
LLM_API_KEY=
AI_SERVICE_DOCKER_PORT=8000
AI_SERVICE_PORT=45000
QDRANT_URL=http://qdrant_<instance>:6333
QDRANT_API_KEY=<longue-valeur-aléatoire>
RAG_COLLECTION=learnagement_docs
RAG_TOP_K=5
```

Puis : `python Learnagement.py stop`, supprimer `docker/docker-compose.yml`, `python Learnagement.py start`.

## GPU NVIDIA (optionnel, seulement sur votre machine)

Ajouter dans votre `.env` (séparateur `;` sous Windows, `:` sous Linux/Mac) :

```
COMPOSE_FILE=docker-compose.yml;docker-compose.gpu.yml
```

`docker/docker-compose.gpu.yml` est généré automatiquement depuis `docker-compose.gpu.yml.skeleton`.
Sans cette ligne, Ollama tourne sur le processeur (plus lent, mais fonctionne partout).
Si Docker refuse de démarrer à cause du GPU, retirez la ligne.

## Vérifier

```
docker logs -f learnagement_ollama_init_<instance>     # attendre « LLM prêt. »
docker exec -it learnagement_ollama_<instance> ollama ps
```

API : `http://localhost:45000/docs`. Obtenir un jeton sur `http://localhost:44000/docs` (`POST /token`),
cliquer **Authorize** (coller le jeton), puis `GET /llm/health`, `GET /rag/health` et `POST /chat`.
`/rag/health` doit répondre `"reachable": true` (`collection_exists` reste `false` tant que rien n'est indexé).

## Prod (serveur de l'école)

Dans le `.env` de prod : `COMPOSE_PROFILES=` (vide, Ollama local ne démarre pas),
`LLM_URL=https://<serveur>/v1`, `LLM_API_KEY=<clé>`, `LLM_MODEL=qwen3.5:9b`.
Garder le même `LLM_EMBED_MODEL` qu'en dev (sinon l'index Qdrant est incompatible).
Qdrant tourne aussi en prod (il n'est pas dans le profil `local-llm`) : sauvegarder son volume
comme la base MySQL. Les images Qdrant (`v1.20.0`) sont figées : les monter de version volontairement.
