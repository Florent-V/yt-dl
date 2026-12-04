# syntax=docker/dockerfile:1
#
# yt-dl : image de production (un seul process uvicorn, utilisateur non-root).
#   make build   (ou : docker compose build)

# --- 0. Base commune, épinglée (version exacte + digest ; Dependabot met les deux à jour)
FROM python:3.12.16-slim-trixie@sha256:5e2bdb1b0d542d5039cffb8181c65930093949194a65c365dfb1b0fe13a4fa5b AS base

# --- 1. Dépendances Python, figées par uv.lock -------------------------------
FROM ghcr.io/astral-sh/uv:0.13.10@sha256:a3ea1357342c1a4bf9a0c53a3deb1b55379aefa037338d8113d5771efa01774f AS uv
FROM base AS builder

COPY --from=uv /uv /usr/local/bin/uv
ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    UV_PROJECT_ENVIRONMENT=/opt/venv

WORKDIR /src
COPY pyproject.toml uv.lock ./
# --frozen : échoue si uv.lock ne correspond plus à pyproject.toml
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --frozen --no-dev --no-install-project

# --- 2. Image finale ---------------------------------------------------------
FROM base AS runtime

# ffmpeg : fusion vidéo/audio, sous-titres, conversion audio
# zlib1g : CVE-2026-85091 (HIGH) corrigée en 1.3.1-1+deb13u1, absente de l'image
# de base épinglée. À retirer quand la base l'inclut (le scan Trivy le dira).
# openssl (CVE-2026-107494, CVE-2026-124709) : corrigées en 3.5.10-1~deb13u1.
# libzstd1 (CVE-2026-124851) : corrigée en 1.5.7+dfsg-1+deb13u1. Même condition de retrait.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ffmpeg \
 && apt-get install -y --no-install-recommends --only-upgrade \
      zlib1g openssl libssl3t64 openssl-provider-legacy libzstd1 \
 && rm -rf /var/lib/apt/lists/*

# Même UID que l'utilisateur de l'hôte (make build le passe) : les secrets
# montés en lecture seule restent lisibles sans les ouvrir à tout le monde.
ARG APP_UID=10001
ARG APP_GID=10001
RUN groupadd --system --gid ${APP_GID} app \
 && useradd --system --uid ${APP_UID} --gid app --home-dir /nonexistent --shell /usr/sbin/nologin app \
 && mkdir -p /data/jobs \
 && chown -R app:app /data

COPY --from=builder /opt/venv /opt/venv
WORKDIR /app
COPY app ./app

ENV PATH=/opt/venv/bin:$PATH \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    # Pas d'authentification = refus de démarrer (fail closed)
    REQUIRE_LOGIN=1 \
    OAUTH_STATE_DB=/data/oauth_state.sqlite3 \
    JOBS_DIR=/data/jobs \
    # deno (fourni par le paquet PyPI) écrit son cache ici
    DENO_DIR=/tmp/deno \
    XDG_CACHE_HOME=/tmp/cache \
    # uvicorn ne fait confiance aux en-têtes X-Forwarded-* que de ces adresses
    FORWARDED_ALLOW_IPS=127.0.0.1

USER app
EXPOSE 8765
VOLUME ["/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD ["python", "-c", "import urllib.request,sys; sys.exit(urllib.request.urlopen('http://127.0.0.1:8765/api/health', timeout=4).status != 200)"]

# Un seul worker : l'état des téléchargements vit en mémoire (app/jobs.py).
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8765", \
     "--proxy-headers", "--no-server-header", "--workers", "1"]
