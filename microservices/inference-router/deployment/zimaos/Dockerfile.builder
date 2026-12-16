# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Optional Linux container builder for producing ZimaOS x86_64 .raw packages
# (useful in CI or when building --profile ov-gpu with Debian apt-get access).
#
# Build from the repository root (edge-ai-libraries/):
#   docker build -f microservices/inference-router/deployment/zimaos/Dockerfile.builder \
#     --build-arg PROFILE=ov --output type=local,dest=./dist/zimaos .

FROM debian:bookworm-slim AS builder

ARG PROFILE=ov
ARG PYTHON_MODE=bundled
ARG PYTHON_VERSION=3.13
ARG MODULE_NAME=inference_router
ARG WITH_UI=true
ARG SQUASH_COMP=gzip

RUN apt-get update && apt-get install -y --no-install-recommends \
        bash \
        binutils \
        ca-certificates \
        curl \
        git \
        nodejs \
        npm \
        python3 \
        squashfs-tools \
        tar \
        xz-utils \
    && rm -rf /var/lib/apt/lists/*

# Install uv for fast, reproducible cross/native wheel resolution
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh

WORKDIR /src
COPY libraries/adaptive-token-compressor /src/libraries/adaptive-token-compressor
COPY microservices/inference-router /src/microservices/inference-router

RUN UI_FLAG="" \
    && if [ "$WITH_UI" != "true" ]; then UI_FLAG="--no-ui"; fi \
    && bash /src/microservices/inference-router/scripts/build_zimaos_raw.sh \
        --profile "$PROFILE" \
        --python-mode "$PYTHON_MODE" \
        --python-version "$PYTHON_VERSION" \
        --name "$MODULE_NAME" \
        --comp "$SQUASH_COMP" \
        --out-dir /out \
        $UI_FLAG

FROM scratch AS export
COPY --from=builder /out/ /
