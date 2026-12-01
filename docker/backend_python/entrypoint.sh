#!/bin/sh
# Be careful don't use bash and bash command

cd /app

apt-get update && apt-get install -y \
    libldap2-dev \
    libsasl2-dev \
    libssl-dev

VENV=docker_venv
PY="$VENV/bin/python"

# Venv absent, cassé ou créé avec une autre version de Python : on le recrée
if [ ! -x "$PY" ] || ! "$PY" -c "import sys" 2>/dev/null || ! "$PY" -m pip --version >/dev/null 2>&1; then
    echo "Création du venv backend..."
    rm -rf "$VENV"
    python -m venv "$VENV" || { echo "Impossible de créer le venv"; exit 1; }
fi

# Installation si les dépendances manquent ou si requirements a changé
if ! "$PY" -c "import fastapi, uvicorn, mysql.connector, jwt, pytest" 2>/dev/null \
   || [ ! -f "$VENV/.installed" ] \
   || [ "requirements.txt" -nt "$VENV/.installed" ] \
   || [ "requirements-dev.txt" -nt "$VENV/.installed" ]; then
    echo "Installation des dépendances..."
    "$PY" -m pip install --upgrade pip
    "$PY" -m pip install -r requirements.txt || exit 1
    "$PY" -m pip install -r requirements-dev.txt || exit 1
    touch "$VENV/.installed"
else
    echo "Dépendances déjà installées, on passe..."
fi

if [ "$ENV" = "prod" ]; then
    # Following command must be run only if prod env ans main branch
    # "$PY" -m pytest  || { echo "Tests échoués — arrêt du démarrage."; exit 1; }
    "$PY" -m pytest  || { echo "Tests échoués";}
else
    "$PY" -m pytest  || { echo "Tests échoués";}
fi

exec "$PY" app.py