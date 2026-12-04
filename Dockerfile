# PEP connector image for aria-runner. No browser.
#
#   docker build -t aria-connector-pep .
#
# Cloud Run Job: python -m aria_connector_sdk execute --run-id <id> (the run API harness).
#
# The image installs the aria-connector-sdk version aria-connector-sdk.version pins, from its
# wheel in sdk-dist/, and nothing from aria-runner. Fetch the wheel before `gcloud builds submit`
# (.gcloudignore uploads sdk-dist/):
#
#   v=$(cat aria-connector-sdk.version); mkdir -p sdk-dist
#   gcloud storage cp gs://aria-staging-gn-releases/sdk/aria_connector_sdk-$v-py3-none-any.whl sdk-dist/
#
# (aria-runner's deploy/release/sdk.sh fetch does the same), or build it from a checkout:
# `uv build --wheel ../aria-runner/packages/aria-connector-sdk -o sdk-dist`.

FROM python:3.12-slim-bookworm AS build

ENV PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    UV_LINK_MODE=copy \
    UV_COMPILE_BYTECODE=1 \
    PATH=/app/pep/.venv/bin:$PATH

RUN apt-get update && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && pip install uv==0.13.0 \
    && useradd --create-home --uid 10001 runner

WORKDIR /app/pep
COPY pyproject.toml uv.lock README.md ./
COPY packages ./packages
COPY transform ./transform

# The pinned aria-connector-sdk wheel and nothing from aria-runner (so a control plane release never
# changes the image). Its dependencies install from uv.lock; --no-install-package skips the
# lock's path source (../aria-runner), which this image doesn't have, and the wheel goes in without
# resolving anything again.
COPY aria-connector-sdk.version ./
COPY sdk-dist ./sdk-dist
RUN v=$(tr -d '[:space:]' < aria-connector-sdk.version) \
    && test -f "sdk-dist/aria_connector_sdk-${v}-py3-none-any.whl" \
    && uv sync --frozen --no-dev --no-install-package aria-connector-sdk \
    && uv pip install --python .venv/bin/python --no-deps "sdk-dist/aria_connector_sdk-${v}-py3-none-any.whl" \
    && rm -rf sdk-dist \
    && python -c "import aria_connector_sdk as s, sys; sys.exit(s.__version__ != sys.argv[1])" "$v" \
    && python -c "import pep_connector" \
    && python -m aria_connector_sdk connectors export pep --out /app/pep/connector-manifest.json \
    && ! python -c "import aria_runner" 2>/dev/null \
    && chown -R runner:runner /app/pep
USER runner
ENTRYPOINT ["python", "-m", "aria_connector_sdk"]
CMD ["execute"]
