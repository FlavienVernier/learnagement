"""Tests de auth/login_throttle.py (règles de blocage, stockage en mémoire) et de auth/login_throttle_redis.py
(stockage partagé dans Redis).

Chaque test charge sa propre instance du module, comme une copie du backend qui démarre. Deux instances reliées au
même faux Redis (fakeredis) représentent deux copies du backend derrière le même Service Kubernetes.

redis et fakeredis ne font pas partie des dépendances de Docker Compose (voir requirements-kubernetes.txt) : sans eux,
ces tests sont ignorés. Pour les lancer :  pip install -r requirements-kubernetes.txt fakeredis
"""
import importlib.util
from pathlib import Path

import pytest
from fastapi import HTTPException

pytest.importorskip("redis")
fakeredis = pytest.importorskip("fakeredis")

from auth import login_throttle_redis  # noqa: E402  (après importorskip : ce module importe redis)

MODULE_PATH = Path(__file__).resolve().parents[1] / "auth" / "login_throttle.py"
USER, IP = "alice@lnm.fr", "192.0.2.10"
_loaded = 0


class Clock:
    """Horloge contrôlée par le test (remplace le module time de login_throttle)."""

    def __init__(self, now: float = 1_000_000.0):
        self.now = now

    def time(self) -> float:
        return self.now


def new_copy(monkeypatch, redis_server=None, clock=None):
    """Démarre une « copie du backend » : nouvelle instance du module, sans Redis ou reliée à redis_server."""
    global _loaded
    _loaded += 1
    monkeypatch.delenv("REDIS_URL", raising=False)
    spec = importlib.util.spec_from_file_location(f"login_throttle_copy_{_loaded}", MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    if redis_server is not None:
        client = fakeredis.FakeRedis(server=redis_server, decode_responses=True)
        module._redis = login_throttle_redis.RedisCounters(client, module.WINDOW_S)
        module._REDIS_ERRORS = login_throttle_redis.ERRORS
    if clock is not None:
        monkeypatch.setattr(module, "time", clock)
    return module


def fail(copy, times: int, user: str = USER, ip: str = IP) -> None:
    for _ in range(times):
        copy.register_failure(user, ip)


def is_blocked(copy, user: str = USER, ip: str = IP) -> bool:
    try:
        copy.check(user, ip)
        return False
    except HTTPException as error:
        assert error.status_code == 429
        return True


# ─────────────────────────────────────────────
# Règles de blocage (identiques quel que soit le stockage)
# ─────────────────────────────────────────────

def test_delay_doubles_after_free_attempts_and_is_capped(monkeypatch):
    copy = new_copy(monkeypatch)
    assert [copy._delay("ui", n) for n in range(1, 5)] == [0.0] * 4
    assert [copy._delay("ui", n) for n in (5, 6, 7, 8, 9)] == [30, 60, 120, 240, 480]
    assert copy._delay("ui", 10) == copy._delay("ui", 50) == 900
    assert copy._delay("ip", 29) == 0.0 and copy._delay("ip", 30) == 30


@pytest.mark.parametrize("shared", [False, True], ids=["memory", "redis"])
def test_fifth_failure_blocks_for_30_seconds(monkeypatch, shared):
    copy = new_copy(monkeypatch, fakeredis.FakeServer() if shared else None)
    fail(copy, 4)
    assert not is_blocked(copy)
    fail(copy, 1)
    with pytest.raises(HTTPException) as blocked:
        copy.check(USER, IP)
    assert 29 <= int(blocked.value.headers["Retry-After"]) <= 31


@pytest.mark.parametrize("shared", [False, True], ids=["memory", "redis"])
def test_success_resets_account_ip_but_not_ip(monkeypatch, shared):
    copy = new_copy(monkeypatch, fakeredis.FakeServer() if shared else None)
    fail(copy, 5)
    copy.reset(USER, IP)
    assert not is_blocked(copy)
    # Le compteur de l'IP seule n'est pas effacé : 25 échecs de plus (30 au total) bloquent l'IP pour tous les comptes.
    fail(copy, 25, user="bob@lnm.fr")
    assert is_blocked(copy, user="carol@lnm.fr")


def test_other_account_and_other_ip_are_not_blocked(monkeypatch):
    copy = new_copy(monkeypatch)
    fail(copy, 5)
    assert is_blocked(copy)
    assert not is_blocked(copy, user="bob@lnm.fr")
    assert not is_blocked(copy, ip="192.0.2.11")


def test_account_name_is_normalised(monkeypatch):
    copy = new_copy(monkeypatch)
    fail(copy, 5, user="  Alice@LNM.fr ")
    assert is_blocked(copy, user="alice@lnm.fr")


def test_lock_ends_and_failures_are_forgotten_after_one_hour(monkeypatch):
    clock = Clock()
    copy = new_copy(monkeypatch, clock=clock)
    fail(copy, 5)
    clock.now += 31
    assert not is_blocked(copy)          # blocage de 30 s terminé
    fail(copy, 1)
    assert is_blocked(copy)              # 6e échec : 60 s
    clock.now += copy.WINDOW_S + 1
    fail(copy, 1)
    assert not is_blocked(copy)          # plus d'1 h sans échec : on repart de zéro


# ─────────────────────────────────────────────
# Plusieurs copies du backend
# ─────────────────────────────────────────────

def test_copies_share_the_limit_through_redis(monkeypatch):
    server = fakeredis.FakeServer()
    copy_1, copy_2, copy_3 = (new_copy(monkeypatch, server) for _ in range(3))
    fail(copy_1, 2)
    fail(copy_2, 2)
    fail(copy_3, 1)
    # 5 échecs au total, répartis sur 3 copies : chaque copie bloque, pas seulement après 15 échecs.
    assert all(is_blocked(copy) for copy in (copy_1, copy_2, copy_3))


def test_without_redis_each_copy_counts_alone(monkeypatch):
    """Comportement de Docker Compose (une seule copie) : compteur propre à chaque processus."""
    copy_1, copy_2 = new_copy(monkeypatch), new_copy(monkeypatch)
    fail(copy_1, 5)
    assert is_blocked(copy_1)
    assert not is_blocked(copy_2)


def test_counters_survive_a_copy_restart(monkeypatch):
    server = fakeredis.FakeServer()
    fail(new_copy(monkeypatch, server), 5)
    assert is_blocked(new_copy(monkeypatch, server))   # la copie redémarrée retrouve le blocage


def test_counters_expire_in_redis_after_the_window(monkeypatch):
    server = fakeredis.FakeServer()
    copy = new_copy(monkeypatch, server)
    fail(copy, 1)
    ttl = copy._redis.client.ttl(login_throttle_redis.PREFIX + f"ui:{USER}|{IP}")
    assert 0 < ttl <= copy.WINDOW_S


def test_account_alert_is_logged_once_across_copies(monkeypatch, caplog):
    server = fakeredis.FakeServer()
    copies = [new_copy(monkeypatch, server) for _ in range(2)]
    for index in range(55):
        copies[index % 2].register_failure(USER, f"198.51.100.{index}")
    alerts = [record for record in caplog.records if "brute force distribué" in record.getMessage()]
    assert len(alerts) == 1


# ─────────────────────────────────────────────
# Configuration et panne de Redis
# ─────────────────────────────────────────────

def test_no_redis_url_means_memory_only(monkeypatch):
    copy = new_copy(monkeypatch)
    assert copy._redis is None


def test_redis_url_selects_the_shared_storage(monkeypatch):
    monkeypatch.setenv("REDIS_URL", "redis://redis:6379/1")
    spec = importlib.util.spec_from_file_location("login_throttle_with_url", MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)   # aucune connexion à ce stade
    assert module._redis is not None
    assert module._redis.client.connection_pool.connection_kwargs["db"] == 1


def test_redis_down_falls_back_to_memory_and_warns(monkeypatch, caplog):
    server = fakeredis.FakeServer()
    server.connected = False
    copy = new_copy(monkeypatch, server)
    fail(copy, 5)
    assert is_blocked(copy)   # protection toujours active, en mémoire
    warnings = [record for record in caplog.records if "Redis injoignable" in record.getMessage()]
    assert len(warnings) == 1   # un seul avertissement par minute, pas un par requête
