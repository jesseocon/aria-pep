# PEP connector image for aria-runner. No browser.
#
#   docker build --build-arg ARIA_RUNNER_IMAGE=aria-runner:latest -t aria-connector-pep .

ARG ARIA_RUNNER_IMAGE=aria-runner:latest
# What runs the run: "runner" (the default; what cloudbuild.yaml builds) installs the whole aria-runner
# (the "runner" extra), whose harness runs on the database or the run API as the control plane launches
# it; "sdk" installs aria-connector-sdk only (the run API harness, no control plane in the image): only
# for connectors in the control plane's run_api_connectors. Both copy /app/packages from the runner
# image, so it must be aria-runner 0.2.69 or later (aria-runner #260).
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

COPY --from=aria-runner /app/pyproject.toml /app/README.md /app/aria-runner/
COPY --from=aria-runner /app/src /app/aria-runner/src
COPY --from=aria-runner /app/packages /app/aria-runner/packages

WORKDIR /app/pep
COPY pyproject.toml uv.lock README.md ./
COPY packages ./packages
COPY transform ./transform

ARG HARNESS
ENV ARIA_IMAGE_HARNESS=${HARNESS}
# Exactly as locked (uv.lock), so a rebuild cannot pick up a newer library.
RUN harness=aria_runner extra="--extra runner" \
    && if [ "$ARIA_IMAGE_HARNESS" = sdk ]; then harness=aria_connector_sdk extra=""; \
       elif [ "$ARIA_IMAGE_HARNESS" != runner ]; then echo "HARNESS must be runner or sdk" >&2; exit 1; fi \
    && uv sync --frozen --no-dev $extra \
    && python -m $harness connectors export pep --out /app/pep/connector-manifest.json \
    && { [ "$harness" = aria_runner ] || ! python -c "import aria_runner" 2>/dev/null; } \
    && chown -R runner:runner /app/pep

USER runner

# HARNESS=runner: the whole aria-runner. (ENTRYPOINT resets CMD, so each stage sets both.)
FROM build AS harness-runner
ENTRYPOINT ["python", "-m", "aria_runner"]
CMD ["execute"]

# HARNESS=sdk: aria-connector-sdk only (the run API harness).
FROM build AS harness-sdk
ENTRYPOINT ["python", "-m", "aria_connector_sdk"]
CMD ["execute"]

FROM harness-${HARNESS}
