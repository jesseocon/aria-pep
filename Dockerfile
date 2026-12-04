# PEP connector image for aria-runner. No browser.
#
#   docker build --build-arg ARIA_RUNNER_IMAGE=aria-runner:latest -t aria-connector-pep .
#
# HARNESS=sdk images install the aria-connector-sdk version aria-connector-sdk.version pins, from its
# wheel in sdk-dist/, and never use the runner image. Fetch the wheel before `gcloud builds submit`
# (.gcloudignore uploads sdk-dist/):
#
#   v=$(cat aria-connector-sdk.version); mkdir -p sdk-dist
#   gcloud storage cp gs://aria-staging-gn-releases/sdk/aria_connector_sdk-$v-py3-none-any.whl sdk-dist/
#
# (aria-runner's deploy/release/sdk.sh fetch does the same), or build it from a checkout:
# `uv build --wheel ../aria-runner/packages/aria-connector-sdk -o sdk-dist`.

ARG ARIA_RUNNER_IMAGE=aria-runner:latest
# What runs the run: "runner" (the default) installs the whole aria-runner (the "runner" extra) from the
# runner image, whose harness runs on the database or the run API as the control plane launches it;
# "sdk" installs the pinned aria-connector-sdk only (the run API harness, no control plane in the image,
# no runner image in the build): only for connectors in the control plane's run_api_connectors.
ARG HARNESS=runner
FROM ${ARIA_RUNNER_IMAGE} AS aria-runner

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

# HARNESS=runner: the whole aria-runner (it ships aria_connector_sdk too), from the runner image, exactly
# as locked (uv.lock). (ENTRYPOINT resets CMD, so each stage sets both.)
FROM build AS harness-runner
COPY --from=aria-runner /app/pyproject.toml /app/README.md /app/aria-runner/
COPY --from=aria-runner /app/src /app/aria-runner/src
COPY --from=aria-runner /app/packages /app/aria-runner/packages
RUN uv sync --frozen --no-dev --extra runner \
    && python -m aria_runner connectors export pep --out /app/pep/connector-manifest.json \
    && chown -R runner:runner /app/pep
USER runner
ENTRYPOINT ["python", "-m", "aria_runner"]
CMD ["execute"]

# HARNESS=sdk: the pinned aria-connector-sdk wheel and nothing from the runner image (so a control
# plane release never changes it). Its dependencies install from uv.lock; --no-install-package skips the
# lock's path source (../aria-runner), which this image doesn't have, and the wheel goes in without
# resolving anything again.
FROM build AS harness-sdk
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

FROM harness-${HARNESS}
