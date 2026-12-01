#!/bin/sh
# Démarrage de ai_service : venv dans le volume, toujours le même Python pour installer, tester et lancer

cd /app
VENV=docker_venv
PY="$VENV/bin/python"

# Venv absent ou incomplet (pas de pip) : on le recrée
if [ ! -x "$PY" ] || ! "$PY" -m pip --version >/dev/null 2>&1; then
    echo "Création du venv ai_service..."
    rm -rf "$VENV"
    python -m venv "$VENV" || { echo "Impossible de créer le venv"; exit 1; }
fi

# Installation si les dépendances manquent ou si requirements a changé
if ! "$PY" -c "import fastapi, uvicorn, httpx, jwt, dotenv" 2>/dev/null \
   || [ ! -f "$VENV/.installed" ] \
   || [ "requirements.txt" -nt "$VENV/.installed" ] \
   || [ "requirements-dev.txt" -nt "$VENV/.installed" ]; then
    echo "Installation des dépendances ai_service..."
    "$PY" -m pip install --upgrade pip
    "$PY" -m pip install -r requirements.txt -r requirements-dev.txt || exit 1
    touch "$VENV/.installed"
else
    echo "Dépendances ai_service déjà installées."
fi

"$PY" -m pytest || echo "Tests ai_service échoués"

exec "$PY" app.py
