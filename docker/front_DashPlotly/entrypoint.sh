#!/bin/sh
# Be careful don't use bash and bash command

apt-get update && apt-get install -y graphviz && rm -rf /var/lib/apt/lists/*

cd /app

VENV=docker_venv
PY="$VENV/bin/python"

# Venv absent, cassé, ou créé avec une autre version de Python -> on le recrée
if [ ! -x "$PY" ] || ! "$PY" -m pip --version >/dev/null 2>&1; then
    echo "Création du venv Dash..."
    rm -rf "$VENV"
    python -m venv "$VENV" || { echo "Impossible de créer le venv"; exit 1; }
fi

# Dépendances manquantes ou requirements.txt modifié -> installation
if ! "$PY" -c "import dash, flask, jwt, dotenv, pandas" 2>/dev/null \
   || [ ! -f "$VENV/.installed" ] \
   || [ "requirements.txt" -nt "$VENV/.installed" ]; then
    echo "Installation des dépendances Dash..."
    "$PY" -m pip install --upgrade pip
    "$PY" -m pip install -r requirements.txt || exit 1
    touch "$VENV/.installed"
else
    echo "Dépendances Dash déjà installées."
fi

exec "$PY" main.py
