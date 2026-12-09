"""Le jeton de connexion n'est écrit dans aucun journal."""
import logging
import os
import sys

os.environ.setdefault("SESSION_TIMEOUT", "3600")
os.environ.setdefault("JWT_SIGNING_KEY", "test-only-key-" + "x" * 32)
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import main  # noqa: E402

SECRET_TOKEN = "eyJ.secret-token-value.sig"


def test_render_page_content_does_not_log_the_token(caplog):
    caplog.set_level(logging.DEBUG)
    caplog.set_level(logging.DEBUG, logger=main.logger.name)

    main.render_page_content("http://x/enseignant/", "/enseignant", SECRET_TOKEN)

    assert SECRET_TOKEN not in caplog.text
