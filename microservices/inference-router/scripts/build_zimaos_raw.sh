#!/usr/bin/env bash
# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Build a ZimaOS systemd-sysext / zpkg .raw SquashFS extension package for
# Intel Inference Router (API + embedded Vue Web UI, single service/port).
#
# Supports cross-building Linux x86_64 .raw images directly on macOS or Linux
# using `uv` + `npm` + `mksquashfs` (no Docker required for lite/ov-cpu/ov).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$PROJECT_ROOT/../.." && pwd)"
ZIMAOS_DIR="$PROJECT_ROOT/deployment/zimaos"

# Defaults
PROFILE="ov"                # lite | ov-cpu | ov | ov-gpu
PYTHON_MODE="bundled"       # bundled | host
PYTHON_VERSION="3.13"       # 3.11 | 3.12 | 3.13
MODULE_NAME="inference_router"
OUT_DIR="$PROJECT_ROOT/dist/zimaos"
WITH_UI=true
SKIP_UI_BUILD=false
KEEP_STAGING=false
VERIFY_AFTER=true
SQUASH_COMP="gzip"
SQUASH_BLOCK_SIZE="1M"
TARGET_PLATFORM="x86_64-unknown-linux-gnu"

# Optional compressor fetch fallback (used only if ../../libraries/adaptive-token-compressor is absent)
COMPRESSOR_REPO="${COMPRESSOR_REPO:-https://github.com/open-edge-platform/edge-ai-libraries.git}"
COMPRESSOR_REF="${COMPRESSOR_REF:-release-2026.3.0}"
COMPRESSOR_SUBDIR="${COMPRESSOR_SUBDIR:-libraries/adaptive-token-compressor}"

# Intel GPU runtime versions (matched to scripts/install_gpu_runtime.sh; used only in --profile ov-gpu)
INTEL_CR_VER="${INTEL_CR_VER:-26.22.38646.4}"
INTEL_GMM_VER="${INTEL_GMM_VER:-22.10.0}"
INTEL_IGC_VER="${INTEL_IGC_VER:-2.36.3}"
INTEL_IGC_BUILD="${INTEL_IGC_BUILD:-21719}"

usage() {
    cat <<EOF
Build a ZimaOS x86_64 .raw package (systemd-sysext / zpkg) for Inference Router.

Usage:
  bash scripts/build_zimaos_raw.sh [OPTIONS]

Options:
  --profile <lite|ov-cpu|ov|ov-gpu>
                        Capability vs size profile (default: ov)
                          lite   : Core router + compressor SDK + Web UI (smallest; no OpenVINO)
                          ov-cpu : Core + pruned OpenVINO (IR + CPU plugin + tokenizers + numpy)
                          ov     : Core + pruned OpenVINO (IR + CPU & GPU plugins + tokenizers + numpy);
                                   reuses host Intel GPU runtime if present, falls back to CPU
                          ov-gpu : Same as ov + isolated Intel GPU user-space runtime
  --python-mode <bundled|host>
                        Python runtime mode (default: bundled)
                          bundled: Embed stripped standalone Linux x86_64 CPython (reuses host glibc/SSL)
                          host   : Omit Python binary and reuse ZimaOS host python3 (smallest; host minor
                                   version must match --python-version)
  --python-version <3.11|3.12|3.13>
                        Target Python minor version (default: 3.13)
  --name <module_name>  Extension module name & .raw filename stem (default: inference_router)
  --out-dir <dir>       Output directory (default: dist/zimaos)
  --no-ui               Exclude the embedded Vue Web UI (API-only)
  --skip-ui-build       Reuse existing ui/dist instead of running npm build
  --comp <gzip|zstd|xz> SquashFS compression (default: gzip, recommended for ZimaOS kernel)
  --block-size <size>   SquashFS block size (default: 1M)
  --keep-staging        Keep the temporary staging directory for inspection
  --no-verify           Skip post-build verify_zimaos_raw.sh check
  -h, --help            Show this help message

Examples:
  bash scripts/build_zimaos_raw.sh --profile lite
  bash scripts/build_zimaos_raw.sh --profile ov
  bash scripts/build_zimaos_raw.sh --profile ov-cpu --python-mode host --python-version 3.12
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)
            PROFILE="$2"; shift 2 ;;
        --python-mode)
            PYTHON_MODE="$2"; shift 2 ;;
        --python-version)
            PYTHON_VERSION="$2"; shift 2 ;;
        --name)
            MODULE_NAME="$2"; shift 2 ;;
        --out-dir)
            OUT_DIR="$2"; shift 2 ;;
        --no-ui)
            WITH_UI=false; shift ;;
        --skip-ui-build)
            SKIP_UI_BUILD=true; shift ;;
        --comp)
            SQUASH_COMP="$2"; shift 2 ;;
        --block-size)
            SQUASH_BLOCK_SIZE="$2"; shift 2 ;;
        --keep-staging)
            KEEP_STAGING=true; shift ;;
        --no-verify)
            VERIFY_AFTER=false; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "Error: unknown option: $1" >&2
            usage >&2
            exit 1 ;;
    esac
done

case "$PROFILE" in
    lite|ov-cpu|ov|ov-gpu) ;;
    *) echo "Error: invalid --profile '$PROFILE' (expected lite|ov-cpu|ov|ov-gpu)" >&2; exit 1 ;;
esac

case "$PYTHON_MODE" in
    bundled|host) ;;
    *) echo "Error: invalid --python-mode '$PYTHON_MODE' (expected bundled|host)" >&2; exit 1 ;;
esac

case "$PYTHON_VERSION" in
    3.11|3.12|3.13) ;;
    *) echo "Error: invalid --python-version '$PYTHON_VERSION' (expected 3.11|3.12|3.13)" >&2; exit 1 ;;
esac

if [[ ! "$MODULE_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Error: invalid --name '$MODULE_NAME' (allowed: letters, digits, ., _, -)" >&2
    exit 1
fi

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "Error: required command '$1' not found in PATH" >&2
        exit 1
    fi
}

require_cmd uv
require_cmd mksquashfs
if [[ "$WITH_UI" == true && "$SKIP_UI_BUILD" == false ]]; then
    require_cmd npm
fi

HOST_PYTHON="${HOST_PYTHON:-$(uv python find "$PYTHON_VERSION" 2>/dev/null || uv python find '>=3.11' 2>/dev/null || command -v python3 || true)}"
if [[ -z "$HOST_PYTHON" || ! -x "$HOST_PYTHON" ]]; then
    echo "Error: Python >=3.11 is required on the build host (for tomllib/xml helpers)" >&2
    exit 1
fi

log() {
    echo "[build-zimaos-raw] $*"
}

STAGING_BASE="$(mktemp -d "${TMPDIR:-/tmp}/zimaos-ir-build.XXXXXX")"
RAW_ROOT="$STAGING_BASE/raw"
TEMP_WORK="$STAGING_BASE/work"
mkdir -p "$RAW_ROOT" "$TEMP_WORK" "$OUT_DIR"

cleanup() {
    if [[ "$KEEP_STAGING" == true ]]; then
        log "Staging directory preserved at: $STAGING_BASE"
    else
        rm -rf "$STAGING_BASE"
    fi
}
trap cleanup EXIT

EXT_LIB="$RAW_ROOT/usr/lib/inference-router"
EXT_SHARE="$RAW_ROOT/usr/share/inference-router"
SITE_PACKAGES="$EXT_LIB/site-packages"

mkdir -p \
    "$RAW_ROOT/usr/bin" \
    "$RAW_ROOT/usr/lib/extension-release.d" \
    "$RAW_ROOT/usr/lib/systemd/system/multi-user.target.wants" \
    "$RAW_ROOT/usr/share/casaos/modules" \
    "$EXT_LIB" \
    "$SITE_PACKAGES" \
    "$EXT_SHARE/defaults/prompts"

log "Configuration:"
log "  Module name:    $MODULE_NAME"
log "  Profile:        $PROFILE"
log "  Python mode:    $PYTHON_MODE (Python $PYTHON_VERSION, $TARGET_PLATFORM)"
log "  Web UI:         $WITH_UI"
log "  Compression:    $SQUASH_COMP (block size: $SQUASH_BLOCK_SIZE)"
log "  Output dir:     $OUT_DIR"

# ---- Step 1: Resolve adaptive-token-compressor source ----
LOCAL_COMPRESSOR="$REPO_ROOT/$COMPRESSOR_SUBDIR"
if [[ -d "$LOCAL_COMPRESSOR" && -f "$LOCAL_COMPRESSOR/pyproject.toml" ]]; then
    COMPRESSOR_SRC="$LOCAL_COMPRESSOR"
    log "Using local adaptive-token-compressor: $COMPRESSOR_SRC"
else
    require_cmd git
    log "Fetching adaptive-token-compressor ($COMPRESSOR_REF) via sparse clone..."
    git clone --depth 1 --branch "$COMPRESSOR_REF" --filter=blob:none --sparse \
        "$COMPRESSOR_REPO" "$TEMP_WORK/edge-ai-libraries"
    git -C "$TEMP_WORK/edge-ai-libraries" sparse-checkout set --no-cone "$COMPRESSOR_SUBDIR"
    COMPRESSOR_SRC="$TEMP_WORK/edge-ai-libraries/$COMPRESSOR_SUBDIR"
fi

# ---- Step 2: Optional stripped standalone Linux x86_64 CPython ----
if [[ "$PYTHON_MODE" == "bundled" ]]; then
    if [[ -n "${IR_LINUX_PYTHON_DIR:-}" && -x "${IR_LINUX_PYTHON_DIR}/bin/python3" ]]; then
        PY_EXTRACTED="$IR_LINUX_PYTHON_DIR"
        log "Using pre-fetched Linux x86_64 CPython from IR_LINUX_PYTHON_DIR: $PY_EXTRACTED"
    else
        log "Installing standalone Linux x86_64 CPython $PYTHON_VERSION via uv..."
        PY_DL_DIR="$TEMP_WORK/uv-python"
        mkdir -p "$PY_DL_DIR"
        uv python install \
            --install-dir "$PY_DL_DIR" \
            --no-bin \
            "cpython-${PYTHON_VERSION}-linux-x86_64-gnu"

        PY_EXTRACTED="$(find "$PY_DL_DIR" -mindepth 1 -maxdepth 1 -type d -name "cpython-${PYTHON_VERSION}*" -print -quit)"
    fi
    if [[ -z "$PY_EXTRACTED" || ! -x "$PY_EXTRACTED/bin/python3" ]]; then
        echo "Error: failed to locate extracted Linux Python" >&2
        exit 1
    fi

    mkdir -p "$EXT_LIB/python"
    cp -a "$PY_EXTRACTED/." "$EXT_LIB/python/"

    log "Pruning unused stdlib, headers, and static archives from bundled Python..."
    PY_STDLIB="$EXT_LIB/python/lib/python${PYTHON_VERSION}"
    rm -rf \
        "$EXT_LIB/python/include" \
        "$EXT_LIB/python/share" \
        "$EXT_LIB/python/lib/pkgconfig" \
        "$EXT_LIB/python/lib"/libtcl* \
        "$EXT_LIB/python/lib"/libtk* \
        "$EXT_LIB/python/lib"/tcl* \
        "$EXT_LIB/python/lib"/tk* \
        "$EXT_LIB/python/lib"/itcl* \
        "$EXT_LIB/python/lib"/tdbc* \
        "$EXT_LIB/python/lib"/thread* \
        "$PY_STDLIB/test" \
        "$PY_STDLIB/idlelib" \
        "$PY_STDLIB/tkinter" \
        "$PY_STDLIB/turtledemo" \
        "$PY_STDLIB/turtle.py" \
        "$PY_STDLIB/ensurepip" \
        "$PY_STDLIB/pydoc_data" \
        "$PY_STDLIB/lib2to3" \
        "$PY_STDLIB/site-packages/pip" \
        "$PY_STDLIB/site-packages"/pip-*.dist-info \
        "$PY_STDLIB"/config-${PYTHON_VERSION}-* \
        "$PY_STDLIB/lib-dynload"/_tkinter*.so \
        "$PY_STDLIB/lib-dynload"/_test*.so \
        "$PY_STDLIB/lib-dynload"/xxlimited*.so \
        "$PY_STDLIB/lib-dynload"/xxsubtype*.so

    # python-build-standalone links bin/python3.X statically against libpython
    # while also shipping a 30+ MB libpython3.X.so for C embedders. Remove the
    # unused shared library only after confirming bin/python3.X does not link it.
    "$HOST_PYTHON" - "$EXT_LIB/python" "$PYTHON_VERSION" <<'PYEOF'
import struct
import sys
from pathlib import Path

py_root = Path(sys.argv[1])
py_ver = sys.argv[2]
py_bin = py_root / "bin" / f"python{py_ver}"
data = py_bin.read_bytes()
needed = []
if data[:4] == b"\x7fELF" and data[4] == 2:
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum, _ = struct.unpack_from("<HHH", data, 58)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    for sh in sections:
        if sh[1] == 6 and sh[9] >= 16:
            strtab = data[sections[sh[6]][4]:sections[sh[6]][4] + sections[sh[6]][5]]
            for pos in range(sh[4], sh[4] + sh[5], sh[9]):
                d_tag, d_val = struct.unpack_from("<qQ", data, pos)
                if d_tag == 0:
                    break
                if d_tag == 1:
                    needed.append(strtab[d_val:strtab.index(b"\x00", d_val)].decode("utf-8", "replace"))
if not any("libpython" in n for n in needed):
    for p in (py_root / "lib").glob("libpython*.so*"):
        p.unlink(missing_ok=True)
PYEOF

    find "$EXT_LIB/python" -type f \( -name '*.a' -o -name '*.pyc' -o -name '*.pyo' \) -delete
    find "$EXT_LIB/python" -type d -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true
    # Remove unused console helpers (pip/2to3/pydoc/idle) while keeping python3 + python3.X
    find "$EXT_LIB/python/bin" -maxdepth 1 \( -name 'pip*' -o -name 'idle*' -o -name 'pydoc*' -o -name '2to3*' -o -name '*-config' \) -delete || true
fi

# ---- Step 3: Cross-install Linux x86_64 Python dependencies into site-packages ----
log "Installing Linux x86_64 Python dependencies (profile=$PROFILE)..."

# Extract runtime dependencies from pyproject.toml (skipping gunicorn which is unused under uvicorn).
REQ_FILE="$TEMP_WORK/requirements.txt"
"$HOST_PYTHON" - "$PROJECT_ROOT/pyproject.toml" "$COMPRESSOR_SRC/pyproject.toml" "$PROFILE" "$REQ_FILE" <<'PYEOF'
import sys
import tomllib
from pathlib import Path

ir_toml = tomllib.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
comp_toml = tomllib.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
profile = sys.argv[3]
out_path = Path(sys.argv[4])

skip_prefixes = ("gunicorn",)
deps = []

for dep in ir_toml["project"]["dependencies"]:
    low = dep.strip().lower()
    if any(low.startswith(p) for p in skip_prefixes):
        continue
    deps.append(dep)

for dep in comp_toml["project"]["dependencies"]:
    deps.append(dep)

# src/rsd/model_based/* imports numpy at startup even when ModelBased routing
# (OpenVINO) is inactive; always include numpy, and only add openvino packages
# for ov-cpu / ov / ov-gpu profiles.
ov_deps = ir_toml["project"]["optional-dependencies"]["ov"]
if profile == "lite":
    deps.extend(d for d in ov_deps if d.strip().lower().startswith("numpy"))
elif profile in ("ov-cpu", "ov", "ov-gpu"):
    deps.extend(ov_deps)

out_path.write_text("\n".join(deps) + "\n", encoding="utf-8")
PYEOF

uv pip install \
    --target "$SITE_PACKAGES" \
    --python-platform "$TARGET_PLATFORM" \
    --python-version "$PYTHON_VERSION" \
    --no-compile \
    -r "$REQ_FILE"

# Install local pure-Python packages (--no-deps so requirements above remain canonical).
uv pip install \
    --target "$SITE_PACKAGES" \
    --python-platform "$TARGET_PLATFORM" \
    --python-version "$PYTHON_VERSION" \
    --no-deps \
    --no-compile \
    "$COMPRESSOR_SRC" \
    "$PROJECT_ROOT"

# ---- Step 4: Footprint pruning (safe, verified-only) ----
log "Pruning caches, tests, type stubs, and unused OpenVINO frontends/plugins..."

# Strip caches, headers, C/Cython sources, type stubs, and unused dev/reload/proxy bloat.
rm -rf \
    "$SITE_PACKAGES/pip" "$SITE_PACKAGES"/pip-*.dist-info \
    "$SITE_PACKAGES/wheel" "$SITE_PACKAGES"/wheel-*.dist-info \
    "$SITE_PACKAGES/watchfiles" "$SITE_PACKAGES"/watchfiles-*.dist-info \
    "$SITE_PACKAGES/hf_xet" "$SITE_PACKAGES"/hf_xet-*.dist-info \
    "$SITE_PACKAGES/litellm/proxy/_experimental/out" \
    "$SITE_PACKAGES/litellm/proxy/swagger" \
    "$SITE_PACKAGES/litellm/proxy/_lazy_openapi_snapshot.json" \
    "$SITE_PACKAGES/botocore/docs" \
    "$SITE_PACKAGES/numpy/doc" \
    "$SITE_PACKAGES/numpy/_core/include" \
    "$SITE_PACKAGES/numpy/testing" \
    "$SITE_PACKAGES/bin"

# Prune non-AI AWS service definitions in botocore/data (keeps Bedrock/SageMaker/S3/STS/KMS,
# cutting ~23 MB uncompressed while keeping AWS Bedrock & S3 LiteLLM providers intact).
if [[ -d "$SITE_PACKAGES/botocore/data" ]]; then
    find "$SITE_PACKAGES/botocore/data" -mindepth 1 -maxdepth 1 -type d \
        ! -name 'bedrock*' \
        ! -name 'sagemaker*' \
        ! -name 'sts' \
        ! -name 's3' \
        ! -name 'kms' \
        -exec rm -rf {} + 2>/dev/null || true
fi

find "$SITE_PACKAGES" -type d \( -name '__pycache__' -o -name 'tests' -o -name 'test' \) -prune -exec rm -rf {} + 2>/dev/null || true
find "$SITE_PACKAGES" -type f \( -name '*.pyc' -o -name '*.pyo' -o -name '*.pyi' -o -name '*.c' -o -name '*.cpp' -o -name '*.h' -o -name '*.hpp' -o -name '*.pyx' -o -name '*.pxd' -o -name '*.a' \) -delete 2>/dev/null || true

# Prune OpenVINO to only what inference-router uses (IR frontend + CPU [+ GPU] + tokenizers).
if [[ "$PROFILE" == "ov-cpu" || "$PROFILE" == "ov" || "$PROFILE" == "ov-gpu" ]]; then
    OV_LIBS_DIR="$SITE_PACKAGES/openvino/libs"
    if [[ -d "$OV_LIBS_DIR" ]]; then
        log "Pruning unused OpenVINO frontends and plugins under openvino/libs..."
        # Unused model format frontends (inference-router only reads OpenVINO IR .xml/.bin)
        rm -f \
            "$OV_LIBS_DIR"/libopenvino_onnx_frontend.so* \
            "$OV_LIBS_DIR"/libopenvino_tensorflow_frontend.so* \
            "$OV_LIBS_DIR"/libopenvino_tensorflow_lite_frontend.so* \
            "$OV_LIBS_DIR"/libopenvino_paddle_frontend.so* \
            "$OV_LIBS_DIR"/libopenvino_pytorch_frontend.so* \
            "$OV_LIBS_DIR"/libopenvino_jax_frontend.so* \
            "$OV_LIBS_DIR"/libopenvino_intel_npu_plugin.so* \
            "$OV_LIBS_DIR"/libopenvino_auto_plugin.so* \
            "$OV_LIBS_DIR"/libopenvino_auto_batch_plugin.so* \
            "$OV_LIBS_DIR"/libopenvino_hetero_plugin.so* \
            "$OV_LIBS_DIR"/libopenvino_template_plugin.so* \
            "$OV_LIBS_DIR"/libopenvino_template_extension.so* \
            "$OV_LIBS_DIR"/libopenvino_proxy_plugin.so* \
            "$OV_LIBS_DIR"/libopenvino_mock_py_frontend.so* \
            "$OV_LIBS_DIR"/tbb.pc

        if [[ "$PROFILE" == "ov-cpu" ]]; then
            # cache.json (~8.4 MB) is OpenVINO's GPU kernel tuning cache; not used on CPU.
            rm -f "$OV_LIBS_DIR"/libopenvino_intel_gpu_plugin.so* "$OV_LIBS_DIR/cache.json"
        fi

        # Prune plugins.xml so OpenVINO Core only registers plugins that exist on disk.
        PLUGINS_XML="$OV_LIBS_DIR/plugins.xml"
        if [[ -f "$PLUGINS_XML" ]]; then
            "$HOST_PYTHON" - "$PLUGINS_XML" "$OV_LIBS_DIR" <<'PYEOF'
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

xml_path = Path(sys.argv[1])
libs_dir = Path(sys.argv[2])
tree = ET.parse(xml_path)
root = tree.getroot()
plugins_el = root.find("plugins")
if plugins_el is not None:
    for plugin in list(plugins_el.findall("plugin")):
        loc = plugin.attrib.get("location", "")
        if loc and not (libs_dir / loc).exists():
            plugins_el.remove(plugin)
tree.write(xml_path, encoding="utf-8", xml_declaration=False)
PYEOF
        fi
    fi

    # Remove OpenVINO offline tools / headers / cmake / docs not needed at runtime.
    rm -rf \
        "$SITE_PACKAGES/openvino/tools" \
        "$SITE_PACKAGES/openvino/include" \
        "$SITE_PACKAGES/openvino/cmake" \
        "$SITE_PACKAGES/openvino/frontend/onnx" \
        "$SITE_PACKAGES/openvino/frontend/tensorflow" \
        "$SITE_PACKAGES/openvino/frontend/paddle" \
        "$SITE_PACKAGES/openvino/frontend/pytorch" \
        "$SITE_PACKAGES/openvino/frontend/jax"
fi

# ---- Step 5: Optional isolated Intel GPU user-space runtime (--profile ov-gpu) ----
if [[ "$PROFILE" == "ov-gpu" ]]; then
    require_cmd curl
    require_cmd ar
    require_cmd tar
    log "Fetching Intel GPU user-space runtime (.deb packages) for isolated ov-gpu profile..."

    GPU_DEB_DIR="$TEMP_WORK/gpu-debs"
    GPU_EXTRACT="$TEMP_WORK/gpu-extract"
    GPU_OUT="$EXT_LIB/gpu-runtime"
    mkdir -p "$GPU_DEB_DIR" "$GPU_EXTRACT" "$GPU_OUT/lib" "$GPU_OUT/OpenCL/vendors"

    CR="https://github.com/intel/compute-runtime/releases/download/${INTEL_CR_VER}"
    IGC="https://github.com/intel/intel-graphics-compiler/releases/download/v${INTEL_IGC_VER}"

    curl -fsSL -o "$GPU_DEB_DIR/igc-core.deb"   "${IGC}/intel-igc-core-2_${INTEL_IGC_VER}%2B${INTEL_IGC_BUILD}_amd64.deb"
    curl -fsSL -o "$GPU_DEB_DIR/igc-opencl.deb" "${IGC}/intel-igc-opencl-2_${INTEL_IGC_VER}%2B${INTEL_IGC_BUILD}_amd64.deb"
    curl -fsSL -o "$GPU_DEB_DIR/gmm.deb"        "${CR}/libigdgmm12_${INTEL_GMM_VER}_amd64.deb"
    curl -fsSL -o "$GPU_DEB_DIR/opencl-icd.deb" "${CR}/intel-opencl-icd_${INTEL_CR_VER}-0_amd64.deb"
    curl -fsSL -o "$GPU_DEB_DIR/ze-gpu.deb"     "${CR}/libze-intel-gpu1_${INTEL_CR_VER}-0_amd64.deb"

    # Also pull libze1 + ocl-icd-libopencl1 when running on Debian/Ubuntu with apt-get.
    if command -v apt-get >/dev/null 2>&1; then
        (cd "$GPU_DEB_DIR" && apt-get download libze1 ocl-icd-libopencl1 >/dev/null 2>&1 || true)
    fi

    for deb in "$GPU_DEB_DIR"/*.deb; do
        [ -f "$deb" ] || continue
        deb_tmp="$TEMP_WORK/deb-$(basename "$deb" .deb)"
        mkdir -p "$deb_tmp"
        (
            cd "$deb_tmp"
            ar x "$deb"
            data_tar="$(ls data.tar.* | head -n 1)"
            tar -xf "$data_tar" -C "$GPU_EXTRACT"
        )
    done

    # Collect shared libraries into isolated /usr/lib/inference-router/gpu-runtime/lib
    find "$GPU_EXTRACT" \( -type f -o -type l \) \( -name '*.so' -o -name '*.so.*' \) -exec cp -a {} "$GPU_OUT/lib/" \;
    # Rewrite intel.icd to point at the isolated OpenCL ICD inside our extension.
    if [[ -e "$GPU_OUT/lib/libigdrcl.so" ]]; then
        printf '/usr/lib/inference-router/gpu-runtime/lib/libigdrcl.so\n' > "$GPU_OUT/OpenCL/vendors/intel.icd"
    fi
fi

# ---- Step 6: Build and stage embedded Vue Web UI ----
if [[ "$WITH_UI" == true ]]; then
    UI_DIST="$PROJECT_ROOT/ui/dist"
    if [[ "$SKIP_UI_BUILD" == false ]]; then
        log "Building Vue Web UI..."
        (
            cd "$PROJECT_ROOT/ui"
            if [[ ! -d node_modules ]]; then
                npm ci --no-audit --no-fund
            fi
            ./node_modules/.bin/vite build
        )
    fi
    if [[ ! -f "$UI_DIST/index.html" ]]; then
        echo "Error: UI build output not found at $UI_DIST/index.html" >&2
        exit 1
    fi
    mkdir -p "$EXT_SHARE/ui"
    cp -a "$UI_DIST/." "$EXT_SHARE/ui/"
    # SquashFS already compresses everything with gzip; remove duplicate .gz files from vite-plugin-compression.
    find "$EXT_SHARE/ui" -type f -name '*.gz' -delete
fi

# ---- Step 7: Stage ZimaOS defaults, launcher, systemd unit, and extension-release ----
log "Staging ZimaOS runtime files and metadata..."

install -m 755 "$ZIMAOS_DIR/inference-router-launcher.sh" "$RAW_ROOT/usr/bin/inference-router"
install -m 644 "$ZIMAOS_DIR/inference-router.service" "$RAW_ROOT/usr/lib/systemd/system/inference-router.service"
ln -sf ../inference-router.service \
    "$RAW_ROOT/usr/lib/systemd/system/multi-user.target.wants/inference-router.service"

install -m 644 "$ZIMAOS_DIR/config.default.yaml" "$EXT_SHARE/defaults/config.yaml"
install -m 644 "$ZIMAOS_DIR/env.default" "$EXT_SHARE/defaults/env.example"
install -m 644 "$PROJECT_ROOT/src/rsd/policy.yaml" "$EXT_SHARE/defaults/policy.yaml"
install -m 644 "$PROJECT_ROOT/src/rsd/strategy.yaml" "$EXT_SHARE/defaults/strategy.yaml"
install -m 644 "$PROJECT_ROOT/third_party_programs.txt" "$EXT_SHARE/third_party_programs.txt"

for rcv in "$PROJECT_ROOT"/src/rsd/model_based/prompts/*/v1.rcv; do
    [ -f "$rcv" ] || continue
    backbone="$(basename "$(dirname "$rcv")")"
    mkdir -p "$EXT_SHARE/defaults/prompts/$backbone"
    install -m 644 "$rcv" "$EXT_SHARE/defaults/prompts/$backbone/v1.rcv"
done

# systemd-sysext / zpkg compatibility metadata (must match <MODULE_NAME>.raw stem)
cat > "$RAW_ROOT/usr/lib/extension-release.d/extension-release.${MODULE_NAME}" <<EOF
ID=_any
ARCHITECTURE=x86-64
EOF

GIT_SHA="$(git -C "$PROJECT_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
APP_VERSION="$("$HOST_PYTHON" -c "import tomllib, pathlib; print(tomllib.loads(pathlib.Path('$PROJECT_ROOT/pyproject.toml').read_text())['project']['version'])")"

# ZimaOS zpkg / AppManagement module descriptor (required by `zpkg install` and `zpkg list`)
cat > "$RAW_ROOT/usr/share/casaos/modules/${MODULE_NAME}.json" <<EOF
{
  "name": "${MODULE_NAME}",
  "version": "${APP_VERSION}",
  "services": [
    {
      "name": "inference-router.service"
    }
  ]
}
EOF
cat > "$EXT_LIB/BUILD_INFO" <<EOF
module=${MODULE_NAME}
version=${APP_VERSION}
profile=${PROFILE}
python_mode=${PYTHON_MODE}
python_version=${PYTHON_VERSION}
with_ui=${WITH_UI}
compression=${SQUASH_COMP}
git_sha=${GIT_SHA}
built_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
EOF

# ---- Step 8: Pack SquashFS .raw image + SHA-256 checksum ----
RAW_OUT="$OUT_DIR/${MODULE_NAME}.raw"
SHA_OUT="${RAW_OUT}.sha256"

log "Packing SquashFS image: $RAW_OUT"
MKSQUASHFS_ARGS=(
    "$RAW_ROOT"
    "$RAW_OUT"
    -noappend
    -all-root
    -no-xattrs
    -b "$SQUASH_BLOCK_SIZE"
    -comp "$SQUASH_COMP"
)
if [[ "$SQUASH_COMP" == "gzip" ]]; then
    MKSQUASHFS_ARGS+=(-Xcompression-level 9)
fi

mksquashfs "${MKSQUASHFS_ARGS[@]}" >/dev/null

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$OUT_DIR" && sha256sum "$(basename "$RAW_OUT")" > "$(basename "$SHA_OUT")")
else
    (cd "$OUT_DIR" && shasum -a 256 "$(basename "$RAW_OUT")" > "$(basename "$SHA_OUT")")
fi

# ---- Step 9: Print size breakdown ----
human_size() {
    du -sh "$1" 2>/dev/null | awk '{print $1}'
}

file_size() {
    "$HOST_PYTHON" - "$1" <<'PYEOF'
import os, sys
sz = os.path.getsize(sys.argv[1])
for unit in ("B", "KiB", "MiB", "GiB"):
    if sz < 1024 or unit == "GiB":
        print(f"{sz:.1f} {unit}")
        break
    sz /= 1024
PYEOF
}

echo ""
echo "=========================================="
echo " ZimaOS .raw Build Summary"
echo "=========================================="
echo "  Output:        $RAW_OUT ($(file_size "$RAW_OUT"))"
echo "  SHA-256:       $(cat "$SHA_OUT")"
echo "  Profile:       $PROFILE"
echo "  Python mode:   $PYTHON_MODE ($PYTHON_VERSION)"
echo "  Uncompressed staging breakdown:"
echo "    Total raw/:        $(human_size "$RAW_ROOT")"
[[ -d "$EXT_LIB/python" ]] && echo "    Bundled Python:    $(human_size "$EXT_LIB/python")"
echo "    site-packages:     $(human_size "$SITE_PACKAGES")"
[[ -d "$EXT_LIB/gpu-runtime" ]] && echo "    Intel GPU runtime: $(human_size "$EXT_LIB/gpu-runtime")"
[[ -d "$EXT_SHARE/ui" ]] && echo "    Web UI static:     $(human_size "$EXT_SHARE/ui")"
echo "=========================================="
echo ""

if [[ "$VERIFY_AFTER" == true && -x "$SCRIPT_DIR/verify_zimaos_raw.sh" ]]; then
    bash "$SCRIPT_DIR/verify_zimaos_raw.sh" "$RAW_OUT"
fi
