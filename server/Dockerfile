FROM python:3.15-slim AS python-runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR /app

COPY server/requirements.txt ./requirements.txt
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/* \
    && python -m pip install --upgrade pip setuptools wheel jaraco.context \
    && pip install -r requirements.txt \
    && python -m pip check

COPY server/app ./app

FROM debian:trixie-slim AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        libbz2-1.0 \
        libexpat1 \
        libffi8 \
        libgcc-s1 \
        libgdbm6 \
        liblzma5 \
        libncursesw6 \
        libnsl2 \
        libreadline8 \
        libsqlite3-0 \
        libssl3t64 \
        libstdc++6 \
        libtirpc3 \
        libuuid1 \
        zlib1g \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system cricfy \
    && useradd --system --gid cricfy --home-dir /app cricfy \
    && mkdir -p /data /backups \
    && chown -R cricfy:cricfy /app /data /backups

COPY --from=python-runtime /usr/local /usr/local
COPY --from=python-runtime --chown=cricfy:cricfy /app/app ./app
RUN find /usr/local /usr/lib -iname '*setuptools*' -exec rm -rf {} + \
    && test -z "$(find /usr/local /usr/lib -iname '*setuptools*' -print -quit)"

USER cricfy

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=4).read()" || exit 1

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8080"]
