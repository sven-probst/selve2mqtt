FROM python:3.15-slim-trixie AS builder

WORKDIR /app

# OS packages (build-essential is needed to compile any missing binary wheels).
# apt-get upgrade is kept so security fixes land in the final image.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && \
    apt-get upgrade -y && \
    apt-get install -y --no-install-recommends build-essential

# Install Python deps in a separate stage-cached layer so app code changes
# do not re-run pip.
COPY requirements.txt .
RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"

# setuptools/wheel are only needed while building sdist-only dependencies. They
# are not runtime dependencies of this application, but they end up in the venv
# and are reported by image scanners, so purge them once the install is done:
#   CVE-2025-47273  path traversal in PackageIndex.download   (fixed 78.1.1)
#   CVE-2026-59890  MANIFEST.in exclusion bypass via NFC/NFD  (fixed 83.0.0)
RUN --mount=type=cache,target=/root/.cache/pip \
    pip install --upgrade pip && \
    pip install -r requirements.txt && \
    pip uninstall -y setuptools wheel || true

# Prove the purge worked; the build fails if a vulnerable copy is still around.
RUN set -eux; \
    for dist in setuptools wheel; do \
        if pip show "$dist" > /dev/null 2>&1; then \
            echo "ERROR: $dist is still installed in the venv" >&2; \
            exit 1; \
        fi; \
    done; \
    echo "OK: setuptools/wheel purged from the venv"

FROM python:3.15-slim-trixie AS runner

ARG VERSION=dev
ENV APP_VERSION=$VERSION
ENV WEB_PORT=8080
ENV PATH="/opt/venv/bin:$PATH"

WORKDIR /app

# Runner stage: only needs curl for healthcheck; skip build-essential.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && \
    apt-get upgrade -y && \
    apt-get install -y --no-install-recommends curl

COPY --from=builder /opt/venv /opt/venv

# The base image ships its own pip/setuptools/wheel (e.g. setuptools 70.3.0 with
# CVE-2025-47273). They are unused because PATH points at /opt/venv, but scanners
# report them, so drop them. `pip uninstall` alone is not reliable here (the
# distribution may not be pip-managed), hence the direct file removal.
RUN set -eux; \
    /usr/local/bin/python -m pip uninstall -y pip setuptools wheel || true; \
    find / -xdev \
         \( -name 'setuptools' -o -name 'setuptools-*' -o -name 'pkg_resources' \
            -o -name 'pip' -o -name 'pip-*' -o -name 'wheel' -o -name 'wheel-*' \) \
         -not -path '/opt/venv/*' \
         -not -path '/proc/*' \
         -prune -exec rm -rf {} + 2>/dev/null || true; \
    left="$(find / -xdev \( -name 'setuptools-*' -o -name 'pip-*.dist-info' -o -name 'wheel-*.dist-info' \) \
                -not -path '/opt/venv/*' -not -path '/proc/*' 2>/dev/null || true)"; \
    if [ -n "$left" ]; then echo "WARNING: leftovers: $left" >&2; else echo "OK: base image is clean"; fi

COPY . .

RUN cp config.yaml.example config.yaml

RUN groupadd -g 1000 selve && \
    useradd -u 1000 -g selve -m selve && \
    usermod -a -G dialout selve
USER selve

EXPOSE ${WEB_PORT}

HEALTHCHECK --interval=30s --timeout=10s --start-period=15s --retries=3 \
  CMD curl -f http://localhost:${WEB_PORT}/health || exit 1

CMD ["python", "-u", "selve2mqtt.py"]

