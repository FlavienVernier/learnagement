# auth/login_throttle.py
"""Freine les essais de mots de passe sur la route de connexion (POST /token).

Chaque échec est compté pour le couple compte+IP (strict) et pour l'IP seule (tolérant) ; au-delà des essais
gratuits, la clé est bloquée pendant un délai qui double à chaque nouvel échec.

Où sont rangés les compteurs :
- REDIS_URL défini (Kubernetes, plusieurs copies du backend) : dans Redis, partagés par toutes les copies
  (auth/login_throttle_redis.py).
  La limite reste la même quel que soit le nombre de copies, et survit au redémarrage d'une copie.
- REDIS_URL absent (Docker Compose, une seule copie) : dans la mémoire de ce processus.
Si Redis ne répond pas, les compteurs en mémoire prennent le relais et un avertissement est écrit dans les logs :
la protection est alors moins bonne (non partagée), mais jamais désactivée.
"""
import logging
import os
import time
from threading import Lock
from fastapi import HTTPException, status

logger = logging.getLogger(__name__)

# échecs tolérés avant verrouillage, par type de clé
FREE_ATTEMPTS = {
    "ui": 5,    # couple compte + IP : strict
    "ip": 30,   # IP seule : tolérant (NAT, campus)
}
BASE_DELAY_S  = 30
MAX_DELAY_S   = 900     # plafond : 15 min
WINDOW_S      = 3600    # oubli des échecs après 1 h sans échec
PURGE_EVERY_S = 60
U_ALERT_FAILS = 50      # alerte (log seulement) si un compte reçoit trop d'échecs toutes IP confondues

REDIS_WARN_EVERY_S = 60   # au plus un avertissement « Redis injoignable » par minute

# Compteurs en mémoire : utilisés sans REDIS_URL, ou si Redis ne répond pas.
_lock = Lock()
_state: dict[str, dict] = {}   # clé -> {"fails", "last"}
_u_fails: dict[str, list[float]] = {}   # compte -> horodatages d'échecs, sans aucun blocage
_last_purge = 0.0
_last_redis_warning = 0.0


def _redis_counters():
    """Compteurs partagés dans Redis si REDIS_URL est défini, sinon None ; et les erreurs d'un Redis injoignable."""
    url = os.getenv("REDIS_URL", "").strip()
    if not url:
        return None, ()
    from auth import login_throttle_redis   # seulement si REDIS_URL est défini : Docker Compose n'a pas redis

    client = login_throttle_redis.connect(url)
    return login_throttle_redis.RedisCounters(client, WINDOW_S), login_throttle_redis.ERRORS


_redis, _REDIS_ERRORS = _redis_counters()


def _norm(username: str) -> str:
    return (username or "").strip().lower()[:128]


def _keys(username: str, ip: str) -> list[tuple[str, str]]:
    u = _norm(username)
    return [("ui", f"ui:{u}|{ip}"), ("ip", f"ip:{ip}")]


def _delay(kind: str, fails: int) -> float:
    free = FREE_ATTEMPTS[kind]
    if fails < free:
        return 0.0
    exponent = min(fails - free, 10)   # évite les puissances géantes
    return min(BASE_DELAY_S * 2 ** exponent, MAX_DELAY_S)


def _remaining(kind: str, fails: int, last: float, now: float) -> float:
    """Secondes de blocage restantes : le blocage commence au dernier échec."""
    if not fails or now - last > WINDOW_S:
        return 0.0
    return max(0.0, last + _delay(kind, fails) - now)


def _redis_failed(error: Exception) -> None:
    global _last_redis_warning
    now = time.time()
    if now - _last_redis_warning >= REDIS_WARN_EVERY_S:
        _last_redis_warning = now
        logger.warning(
            "Redis injoignable (%s) : compteurs de connexion en mémoire locale, non partagés entre les copies",
            error,
        )


# ── Stockage en mémoire (une seule copie, ou secours si Redis ne répond pas) ──

def _purge(now: float) -> None:
    """À appeler sous verrou."""
    global _last_purge
    if now - _last_purge < PURGE_EVERY_S:
        return
    _last_purge = now
    for k in [k for k, s in _state.items() if now - s["last"] > WINDOW_S]:
        del _state[k]
    for u in list(_u_fails):
        _u_fails[u] = [t for t in _u_fails[u] if now - t < WINDOW_S]
        if not _u_fails[u]:
            del _u_fails[u]


def _memory_read(key: str, now: float) -> tuple[int, float]:
    with _lock:
        _purge(now)
        s = _state.get(key)
        return (s["fails"], s["last"]) if s else (0, 0.0)


def _memory_add_failure(key: str, now: float) -> None:
    with _lock:
        s = _state.setdefault(key, {"fails": 0, "last": now})
        if now - s["last"] > WINDOW_S:      # entrée périmée : on repart de zéro
            s["fails"] = 0
        s["fails"] += 1
        s["last"] = now


def _memory_add_account_failure(u: str, now: float) -> int:
    with _lock:
        lst = [t for t in _u_fails.get(u, []) if now - t < WINDOW_S]
        lst.append(now)
        _u_fails[u] = lst
        return len(lst)


def _memory_reset(key: str) -> None:
    with _lock:
        _state.pop(key, None)


# ── Choix du stockage ──

def _read(key: str, now: float) -> tuple[int, float]:
    if _redis is not None:
        try:
            return _redis.read(key)
        except _REDIS_ERRORS as error:
            _redis_failed(error)
    return _memory_read(key, now)


def _add_failure(key: str, now: float) -> None:
    if _redis is not None:
        try:
            return _redis.add_failure(key, now)
        except _REDIS_ERRORS as error:
            _redis_failed(error)
    _memory_add_failure(key, now)


def _add_account_failure(u: str, now: float) -> int:
    if _redis is not None:
        try:
            return _redis.add_account_failure(u, now)
        except _REDIS_ERRORS as error:
            _redis_failed(error)
    return _memory_add_account_failure(u, now)


def _reset(key: str) -> None:
    if _redis is not None:
        try:
            _redis.reset(key)
        except _REDIS_ERRORS as error:
            _redis_failed(error)
    _memory_reset(key)   # aussi en mémoire : efface un éventuel compteur noté pendant une panne de Redis


# ── Fonctions utilisées par auth/authenticate_lnm.py ──

def check(username: str, ip: str) -> None:
    """Lève 429 si le couple compte+IP ou l'IP est verrouillé."""
    now = time.time()
    wait = 0.0
    for kind, k in _keys(username, ip):
        fails, last = _read(k, now)
        wait = max(wait, _remaining(kind, fails, last, now))
    if wait > 0:
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Trop de tentatives, réessayez plus tard",
            headers={"Retry-After": str(int(wait) + 1)},
        )


def register_failure(username: str, ip: str) -> None:
    now = time.time()
    for _, k in _keys(username, ip):
        _add_failure(k, now)

    # Compte seul : on compte, on ne bloque jamais.
    u = _norm(username)
    if _add_account_failure(u, now) == U_ALERT_FAILS:
        logger.warning("Possible brute force distribué sur le compte '%s' (%d échecs/h)", u, U_ALERT_FAILS)


def reset(username: str, ip: str) -> None:
    """Après un succès : on efface le couple compte+IP, pas l'IP seule."""
    _reset(f"ui:{_norm(username)}|{ip}")
