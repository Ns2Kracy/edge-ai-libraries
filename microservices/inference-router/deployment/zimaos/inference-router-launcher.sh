#!/bin/sh
# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# ZimaOS native launcher for Inference Router (systemd-sysext / zpkg .raw).
# Runs inside the host OS environment (no Docker), keeping all read-only code
# under /usr and all mutable config/logs/models/cache under persistent storage.

set -eu

EXT_LIB_DIR="${IR_EXT_LIB_DIR:-/usr/lib/inference-router}"
EXT_SHARE_DIR="${IR_EXT_SHARE_DIR:-/usr/share/inference-router}"
DEFAULTS_DIR="$EXT_SHARE_DIR/defaults"
UI_DIR_DEFAULT="$EXT_SHARE_DIR/ui"
SITE_PACKAGES="$EXT_LIB_DIR/site-packages"
BUNDLED_PYTHON="$EXT_LIB_DIR/python/bin/python3"
BUNDLED_GPU_DIR="$EXT_LIB_DIR/gpu-runtime"

log() {
    printf '[inference-router] %s\n' "$*" >&2
}

# ---- Resolve persistent writable workspace ----
if [ -n "${GATEWAY_WORKSPACE:-}" ]; then
    WORKSPACE="$GATEWAY_WORKSPACE"
elif [ -d /DATA ] && [ -w /DATA ]; then
    WORKSPACE="/DATA/AppData/inference-router"
else
    WORKSPACE="/var/lib/inference-router"
fi

# ---- Load workspace .env safely (POSIX sh, CRLF-tolerant, no eval) ----
# Precedence: caller / systemd Environment= > workspace .env > script defaults.
# Later lines inside .env override earlier lines of .env.
load_env_file() {
    env_file="$1"
    [ -f "$env_file" ] || return 0
    caller_keys=" $(env | awk -F= '{print $1}' | tr '\n' ' ') "
    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        # Strip trailing CR from Windows/SMB edits.
        line="$(printf '%s' "$raw_line" | tr -d '\r')"
        # Trim leading whitespace.
        line="${line#"${line%%[![:space:]]*}"}"
        # Skip empty lines and comments.
        case "$line" in
            '' | \#*) continue ;;
            export\ *) line="${line#export }" ;;
        esac
        case "$line" in
            *=*) ;;
            *) continue ;;
        esac
        key="${line%%=*}"
        val="${line#*=}"
        # Trim whitespace around key.
        key="${key%"${key##*[![:space:]]}"}"
        # Validate POSIX identifier.
        case "$key" in
            '' | [0-9]* | *[!A-Za-z0-9_]*) continue ;;
        esac
        # Preserve variables already set by the caller / systemd unit.
        case "$caller_keys" in
            *" $key "*) continue ;;
        esac
        # Strip matching outer single or double quotes.
        case "$val" in
            \"*\")
                val="${val#\"}"
                val="${val%\"}"
                ;;
            \'*\')
                val="${val#\'}"
                val="${val%\'}"
                ;;
        esac
        export "${key}=${val}"
    done < "$env_file"
}

# ---- Seed persistent writable workspace (never overwrite user files) ----
seed_workspace() {
    mkdir -p \
        "$WORKSPACE" \
        "$WORKSPACE/logs" \
        "$WORKSPACE/artifacts/router" \
        "$WORKSPACE/models" \
        "$WORKSPACE/cache/tiktoken"

    if [ ! -f "$WORKSPACE/config.yaml" ] && [ -f "$DEFAULTS_DIR/config.yaml" ]; then
        cp "$DEFAULTS_DIR/config.yaml" "$WORKSPACE/config.yaml"
        log "Seeded default config: $WORKSPACE/config.yaml"
    fi

    if [ ! -f "$WORKSPACE/.env" ] && [ -f "$DEFAULTS_DIR/env.example" ]; then
        cp "$DEFAULTS_DIR/env.example" "$WORKSPACE/.env"
        chmod 600 "$WORKSPACE/.env" 2>/dev/null || true
        log "Seeded default env file: $WORKSPACE/.env"
    fi

    for yaml_file in policy.yaml strategy.yaml; do
        if [ ! -f "$WORKSPACE/$yaml_file" ] && [ -f "$DEFAULTS_DIR/$yaml_file" ]; then
            cp "$DEFAULTS_DIR/$yaml_file" "$WORKSPACE/$yaml_file"
            log "Seeded default $yaml_file: $WORKSPACE/$yaml_file"
        fi
    done

    # Seed packaged classifier v1.rcv files unless IR_ARTIFACTS_DIR overrides location.
    if [ -z "${IR_ARTIFACTS_DIR:-}" ] && [ -d "$DEFAULTS_DIR/prompts" ]; then
        for src in "$DEFAULTS_DIR"/prompts/*/v1.rcv; do
            [ -f "$src" ] || continue
            backbone="$(basename "$(dirname "$src")")"
            dest="$WORKSPACE/artifacts/router/$backbone/v1.rcv"
            if [ ! -f "$dest" ]; then
                mkdir -p "$(dirname "$dest")"
                cp "$src" "$dest"
            fi
        done
    fi
}

# ---- Resolve Python interpreter (bundled stripped Python or host Python) ----
resolve_python() {
    if [ -n "${IR_PYTHON:-}" ] && [ -x "$IR_PYTHON" ]; then
        printf '%s' "$IR_PYTHON"
        return 0
    fi
    if [ -x "$BUNDLED_PYTHON" ]; then
        printf '%s' "$BUNDLED_PYTHON"
        return 0
    fi
    for cand in python3.13 python3.12 python3.11 python3; do
        found="$(command -v "$cand" 2>/dev/null || true)"
        if [ -n "$found" ] && [ -x "$found" ]; then
            printf '%s' "$found"
            return 0
        fi
    done
    log "Error: no suitable Python 3.11-3.13 runtime found (checked $BUNDLED_PYTHON and host PATH)"
    exit 1
}

# ---- Configure host/bundled Intel GPU runtime without polluting host ----
configure_gpu_runtime() {
    [ -d "$BUNDLED_GPU_DIR/lib" ] || return 0

    host_has_gpu_rt=0
    if [ -f /etc/OpenCL/vendors/intel.icd ] || [ -f /usr/lib/libze_intel_gpu.so.1 ] || [ -f /usr/lib/x86_64-linux-gnu/libze_intel_gpu.so.1 ]; then
        host_has_gpu_rt=1
    fi

    if [ "${IR_USE_BUNDLED_GPU_RUNTIME:-0}" = "1" ] || [ "$host_has_gpu_rt" -eq 0 ]; then
        LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$BUNDLED_GPU_DIR/lib"
        export LD_LIBRARY_PATH
        if [ -z "${OCL_ICD_VENDORS:-}" ] && [ -d "$BUNDLED_GPU_DIR/OpenCL/vendors" ]; then
            export OCL_ICD_VENDORS="$BUNDLED_GPU_DIR/OpenCL/vendors"
        fi
    fi
}

# ---- Configure SSL CA certificates (prefer ZimaOS host CA bundle) ----
configure_ssl_certs() {
    python_bin="$1"
    [ -z "${SSL_CERT_FILE:-}" ] || return 0

    for ca in \
        /etc/ssl/certs/ca-certificates.crt \
        /etc/pki/tls/certs/ca-bundle.crt \
        /etc/ssl/ca-bundle.pem \
        /etc/ssl/cert.pem; do
        if [ -r "$ca" ]; then
            export SSL_CERT_FILE="$ca"
            return 0
        fi
    done

    # Fallback to certifi shipped inside site-packages.
    certifi_ca="$("$python_bin" -c 'import certifi; print(certifi.where())' 2>/dev/null || true)"
    if [ -n "$certifi_ca" ] && [ -r "$certifi_ca" ]; then
        export SSL_CERT_FILE="$certifi_ca"
    fi
}

# ---- Auto-detect OpenVINO classifier model placed under persistent workspace ----
autodetect_ov_model() {
    [ -z "${IR_OV_MODEL:-}" ] || return 0
    for candidate in \
        "$WORKSPACE/models/Qwen3.5-2B-FP16" \
        "$WORKSPACE/models/Qwen3-0.6B-FP16" \
        "$WORKSPACE/models/Llama-3.2-1B-Instruct"; do
        if [ -f "$candidate/openvino_language_model.xml" ] || [ -f "$candidate/openvino_model.xml" ]; then
            export IR_OV_MODEL="$candidate"
            log "Auto-detected OpenVINO classifier model: $IR_OV_MODEL"
            return 0
        fi
    done
}

# ---- Bootstrap runtime environment ----
seed_workspace
load_env_file "$WORKSPACE/.env"

# Re-resolve workspace if .env explicitly changed GATEWAY_WORKSPACE.
if [ -n "${GATEWAY_WORKSPACE:-}" ] && [ "$GATEWAY_WORKSPACE" != "$WORKSPACE" ]; then
    WORKSPACE="$GATEWAY_WORKSPACE"
    seed_workspace
fi

PYTHON_BIN="$(resolve_python)"

export PYTHONPATH="$SITE_PACKAGES${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONNOUSERSITE=1
export PYTHONDONTWRITEBYTECODE=1
export PYTHONUNBUFFERED=1

export HOME="$WORKSPACE"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$WORKSPACE/cache}"
export TIKTOKEN_CACHE_DIR="${TIKTOKEN_CACHE_DIR:-$WORKSPACE/cache/tiktoken}"
export LITELLM_LOCAL_MODEL_COST_MAP="${LITELLM_LOCAL_MODEL_COST_MAP:-True}"

export GATEWAY_WORKSPACE="$WORKSPACE"
export GATEWAY_CONFIG="${GATEWAY_CONFIG:-$WORKSPACE/config.yaml}"
export GATEWAY_LOG_DIR="${GATEWAY_LOG_DIR:-$WORKSPACE/logs}"
export IR_ARTIFACTS_DIR="${IR_ARTIFACTS_DIR:-$WORKSPACE/artifacts/router}"
export IR_BIND_HOST="${IR_BIND_HOST:-0.0.0.0}"
export ROUTER_PORT="${ROUTER_PORT:-8000}"
export IR_BACKBONE="${IR_BACKBONE:-qwen35-2b}"
export IR_DEVICE="${IR_DEVICE:-GPU}"

# Enable embedded Web UI by default unless explicitly overridden (e.g. GATEWAY_UI_DIR=).
if [ -z "${GATEWAY_UI_DIR+set}" ] && [ -f "$UI_DIR_DEFAULT/index.html" ]; then
    export GATEWAY_UI_DIR="$UI_DIR_DEFAULT"
fi

configure_ssl_certs "$PYTHON_BIN"
configure_gpu_runtime
autodetect_ov_model

if [ "${1:-}" = "--info" ]; then
    printf 'Inference Router (ZimaOS .raw)\n'
    printf '  Python:       %s\n' "$PYTHON_BIN"
    printf '  SitePackages: %s\n' "$SITE_PACKAGES"
    printf '  Workspace:    %s\n' "$GATEWAY_WORKSPACE"
    printf '  Config:       %s\n' "$GATEWAY_CONFIG"
    printf '  UI Dir:       %s\n' "${GATEWAY_UI_DIR:-disabled}"
    printf '  Bind:         %s:%s\n' "$IR_BIND_HOST" "$ROUTER_PORT"
    printf '  OV Model:     %s\n' "${IR_OV_MODEL:-not set}"
    printf '  OV Device:    %s\n' "$IR_DEVICE"
    printf '  SSL Certs:    %s\n' "${SSL_CERT_FILE:-default}"
    printf '  /dev/dri:     %s\n' "$([ -d /dev/dri ] && echo present || echo absent)"
    if [ -f "$EXT_LIB_DIR/BUILD_INFO" ]; then
        printf 'Build Info:\n'
        sed 's/^/  /' "$EXT_LIB_DIR/BUILD_INFO"
    fi
    exit 0
fi

cd "$WORKSPACE"
exec "$PYTHON_BIN" -m uvicorn src.main:app --host "$IR_BIND_HOST" --port "$ROUTER_PORT" "$@"
