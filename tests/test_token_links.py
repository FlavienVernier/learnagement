"""Le front PHP ne met plus le jeton dans une URL ; il le pose en cookie HttpOnly, sans Domain."""
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PHP = os.path.join(ROOT, "front_PHP")
LINK_VIEWS = ("views/dashboard/python.php", "views/dashboard/nextjs.php")


def _read(*path):
    with open(os.path.join(ROOT, *path), encoding="utf-8") as source:
        return source.read()


def _cookie_options():
    auth = _read("front_PHP", "utils", "auth.php")
    block = re.search(r"function setTokenCookie.*?\]\);", auth, re.S)
    assert block, "setTokenCookie introuvable"
    return block.group(0)


def test_links_to_dash_and_next_carry_no_token():
    for view in LINK_VIEWS:
        source = _read("front_PHP", view)
        assert "jwt_token" not in source
        assert not re.search(r"[?&](jwt_)?token=", source)


def test_no_php_view_puts_a_token_in_a_url():
    for folder, _, files in os.walk(PHP):
        for name in files:
            if name.endswith(".php"):
                source = _read(os.path.relpath(os.path.join(folder, name), ROOT))
                assert not re.search(r"[?&](jwt_)?token=", source), name


def test_token_cookie_is_httponly_strict_and_host_only():
    options = _cookie_options()
    assert "'httponly' => true" in options
    assert "'samesite' => 'Strict'" in options
    assert "'secure' => isHttpsRequest()" in options
    # sans Domain, le cookie ne part pas vers les sous-domaines (projets des étudiants)
    assert "'domain'" not in options


def test_login_sets_and_logout_clears_the_cookie():
    auth = _read("front_PHP", "utils", "auth.php")
    assert "setTokenCookie($jwt, 0);" in auth
    assert "setTokenCookie('', time() - 3600);" in auth


def test_no_php_view_prints_the_token_in_the_page():
    # PHP exécute aussi une balise <?= ... ?> placée dans un commentaire JavaScript
    printed = re.compile(r"<\?(?:=|php\s+echo)(?:(?!\?>).)*(?:jwt_token|\$token\s*\)?\s*\?>)", re.S)
    for folder, _, files in os.walk(os.path.join(PHP, "views")):
        for name in files:
            if name.endswith(".php"):
                source = _read(os.path.relpath(os.path.join(folder, name), ROOT))
                assert not printed.search(source), name


def test_module_page_script_does_not_use_the_token():
    source = _read(PHP, "scripts", "dependance_module.js")
    assert not re.search(r"\btoken\b", source)
