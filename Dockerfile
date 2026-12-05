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

# setuptools/wheel are pulled in transitively as build dependencies of
# sdist-only packages (pybase64, untangle, ...). They are not used at runtime,
# but a stale copy triggers CVE alerts, so upgrade them explicitly before
# installing the app dependencies to keep the venv free of an old copy:
#   CVE-2025-47273  path traversal in PackageIndex.download   (fixed 78.1.1)
#   CVE-2026-59890  MANIFEST.in exclusion bypass via NFC/NFD  (fixed 83.0.0)
RUN --mount=type=cache,target=/root/.cache/pip \
    pip install --upgrade pip setuptools wheel && \
    pip install -r requirements.txt && \
    pip install --upgrade setuptools wheel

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

# Remove every pip/setuptools/wheel copy outside the venv. These are not used at
# runtime (PATH points at /opt/venv) but they are what image scanners report,
# e.g. CVE-2025-47273 in the setuptools 70.3.0 bundled with the base image.
# `pip uninstall` is not enough here: the interpreter ships dist-info directories
# in several locations and pip only removes what it manages itself, so remove the
# paths directly. Step 3 logs any leftover path, so a regression is visible in the
# build log instead of only reappearing as a CVE alert.
RUN set -eux; \
    # 1) pip-managed uninstall, best effort (covers the normal site-packages case)
    /usr/local/bin/python -m pip uninstall -y pip setuptools wheel || true; \
    # 2) delete the remaining distributions wherever the base image put them.
    #    A whole-filesystem scan is used because the location is not stable across
    #    base image variants (site-packages, dist-packages, python-wheels, ...).
    #    /opt/venv is excluded: those copies are kept and are the ones in use.
    find / -xdev \
         \( -name 'setuptools' -o -name 'setuptools-*' -o -name 'pkg_resources' \
            -o -name 'pip' -o -name 'pip-*' -o -name 'wheel' -o -name 'wheel-*' \) \
         -not -path '/opt/venv/*' \
         -not -path '/proc/*' \
         -prune -exec rm -rf {} + 2>/dev/null || true; \
    # 3) report what is left so a regression is visible in the build log
    remaining="$(find / -xdev \( -name 'setuptools-*' -o -name 'pip-*.dist-info' -o -name 'wheel-*.dist-info' \) \
                     -not -path '/opt/venv/*' -not -path '/proc/*' 2>/dev/null || true)"; \
    if [ -n "$remaining" ]; then \
        echo "WARNING: pip/setuptools/wheel still present outside /opt/venv:" >&2; \
        echo "$remaining" >&2; \
    else \
        echo "OK: no pip/setuptools/wheel outside /opt/venv"; \
    fi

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

