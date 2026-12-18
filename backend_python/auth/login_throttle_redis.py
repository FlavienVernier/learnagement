# auth/login_throttle_redis.py
"""Compteurs d'échecs de connexion rangés dans Redis, partagés par toutes les copies du backend (Kubernetes).

Ce fichier ne fait que lire et écrire les compteurs. Les règles (nombre d'essais, délais) et le retour aux compteurs
en mémoire si Redis ne répond pas sont dans auth/login_throttle.py, qui importe ce fichier seulement si REDIS_URL est
défini : Docker Compose n'a pas besoin de la bibliothèque redis (voir requirements-kubernetes.txt).

Une clé de hachage par compteur {fails, last}, effacée par Redis après window_s secondes sans nouvel échec. Les
commandes d'un même échec sont envoyées en une transaction : deux copies qui comptent en même temps ne perdent aucun
échec.
"""
import secrets

import redis

PREFIX    = "lnm:throttle:"   # toutes les clés de ce module commencent ainsi
TIMEOUT_S = 0.5               # une connexion ne doit jamais attendre Redis plus longtemps

# Erreurs levées par RedisCounters quand Redis ne répond pas.
ERRORS = (redis.RedisError, OSError)


def connect(url: str) -> redis.Redis:
    """Client Redis (la connexion réelle se fait à la première commande)."""
    return redis.Redis.from_url(
        url,
        socket_timeout=TIMEOUT_S,
        socket_connect_timeout=TIMEOUT_S,
        decode_responses=True,
    )


class RedisCounters:
    def __init__(self, client: redis.Redis, window_s: int):
        self.client = client
        self.window_s = window_s

    def read(self, key: str) -> tuple[int, float]:
        """(nombre d'échecs, heure du dernier échec)"""
        fails, last = self.client.hmget(PREFIX + key, "fails", "last")
        return int(fails or 0), float(last or 0.0)

    def add_failure(self, key: str, now: float) -> None:
        k = PREFIX + key
        pipe = self.client.pipeline(transaction=True)
        pipe.hincrby(k, "fails", 1)
        pipe.hset(k, "last", now)
        pipe.expire(k, self.window_s)
        pipe.execute()

    def add_account_failure(self, u: str, now: float) -> int:
        """Ajoute un échec au compte, toutes IP confondues ; renvoie le nombre d'échecs sur la dernière heure."""
        k = f"{PREFIX}u:{u}"
        pipe = self.client.pipeline(transaction=True)
        pipe.zremrangebyscore(k, "-inf", now - self.window_s)
        pipe.zadd(k, {f"{now}:{secrets.token_hex(4)}": now})   # membre unique, même pour deux échecs simultanés
        pipe.zcard(k)
        pipe.expire(k, self.window_s)
        return pipe.execute()[2]

    def reset(self, key: str) -> None:
        self.client.delete(PREFIX + key)
