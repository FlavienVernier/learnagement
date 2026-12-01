"""Client LLM unique pour tout ai_service (chatbot, RAG, agent doc).

Il parle le protocole OpenAI (/v1/chat/completions), donc il fonctionne
à l'identique avec Ollama sur le PC ou vLLM/Ollama sur le serveur de l'école :
seul LLM_URL change dans le .env.
"""
import logging
import re

import httpx

from core.config import settings

logger = logging.getLogger(__name__)

# Certains modèles renvoient leur raisonnement entre balises <think> : on le retire
_THINK_RE = re.compile(r"<think>.*?</think>", re.DOTALL)


class LLMError(Exception):
    """Le serveur LLM est injoignable ou a répondu une erreur."""


class LLMClient:
    def __init__(self, transport: httpx.AsyncBaseTransport | None = None):
        headers = {"Content-Type": "application/json"}
        if settings.LLM_API_KEY:
            headers["Authorization"] = f"Bearer {settings.LLM_API_KEY}"
        self._client = httpx.AsyncClient(
            base_url=settings.LLM_URL,
            headers=headers,
            timeout=settings.LLM_TIMEOUT,
            transport=transport,
        )

    async def chat(
        self,
        messages: list[dict],
        temperature: float = 0.2,
        max_tokens: int | None = None,
    ) -> str:
        """Envoie une conversation au LLM et renvoie le texte de la réponse."""
        body = {
            "model": settings.LLM_MODEL,
            "messages": messages,
            "temperature": temperature,
            "stream": False,
        }
        if max_tokens:
            body["max_tokens"] = max_tokens
        if not settings.LLM_THINK:
            # Ollama : "none" coupe le mode thinking (qwen3.x...), ignoré sinon
            body["reasoning_effort"] = "none"

        last_error: Exception | None = None
        for attempt in range(1, settings.LLM_MAX_RETRIES + 2):
            try:
                resp = await self._client.post("/chat/completions", json=body)
                resp.raise_for_status()
                content = resp.json()["choices"][0]["message"]["content"] or ""
                return _THINK_RE.sub("", content).strip()
            except (httpx.TransportError, httpx.HTTPStatusError, KeyError) as e:
                last_error = e
                logger.warning("Appel LLM échoué (tentative %s) : %s", attempt, e)
        raise LLMError(f"LLM indisponible : {last_error}")

    async def health(self) -> dict:
        """Vérifie que le serveur répond et que le modèle configuré existe."""
        try:
            resp = await self._client.get("/models")
            resp.raise_for_status()
            models = [m["id"] for m in resp.json().get("data", [])]
            return {
                "reachable": True,
                "model": settings.LLM_MODEL,
                "model_available": settings.LLM_MODEL in models,
                "models": models,
            }
        except (httpx.HTTPError, KeyError, ValueError) as e:
            return {"reachable": False, "model": settings.LLM_MODEL, "error": str(e)}

    async def aclose(self):
        await self._client.aclose()


_llm: LLMClient | None = None


def get_llm() -> LLMClient:
    """Dépendance FastAPI : un seul client partagé par le service."""
    global _llm
    if _llm is None:
        _llm = LLMClient()
    return _llm
