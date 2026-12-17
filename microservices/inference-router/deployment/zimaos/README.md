# Inference Router for ZimaOS (`.raw` System Extension)

Native ZimaOS `systemd-sysext` / `zpkg` SquashFS (`.raw`) packaging for
**Inference Router** (FastAPI router + embedded Vue Web UI in a single process
and port, without Docker or dependency on other AI `.raw` packages).

## Architecture & Design

- **Single process, single port**: FastAPI serves both the OpenAI-compatible
  router API (`/v1/*`, `/health`, `/api`) and the built Vue SPA (`/`,
  `/overview`, `/providers`, `/policies`, `/strategies`, `/assets/*`) on port
  `8000` by default — no separate nginx container or process required.
- **Reuses the ZimaOS host environment**:
  - Uses ZimaOS host `glibc` (wheels require `<= GLIBC_2.28`), `libstdc++`,
    `zlib`, `/etc/ssl/certs` CA bundle, `systemd`, host networking, and
    `/dev/dri`.
  - Does **not** depend on Docker or `zimaos_ai_intel.raw`.
  - In `--profile ov`, OpenVINO automatically uses the host Intel GPU OpenCL /
    Level Zero runtime if present and cleanly falls back to CPU otherwise.
  - Defaults to a heavily pruned standalone Linux x86_64 CPython 3.13
    (`~43 MB` uncompressed / `~15 MiB` compressed) so it runs on minimal
    ZimaOS Buildroot images regardless of host Python; pass `--python-mode host`
    if your ZimaOS host already provides a matching Python 3.11–3.13.
- **Read-only `/usr` + persistent writable storage**:
  - All extension files live strictly under `/usr` (`systemd-sysext` compliant).
  - Mutable runtime files are automatically seeded (never overwriting existing
    user edits) into `/DATA/AppData/inference-router` (or
    `/var/lib/inference-router` if `/DATA` is absent):
    - `config.yaml` — router providers, plugins, routing policy
    - `.env` — port/host overrides, `IR_OV_MODEL`, cloud API keys (`chmod 600`)
    - `policy.yaml`, `strategy.yaml` — editable routing policies & strategies
    - `artifacts/router/<backbone>/v1.rcv` — packaged classifier versions
    - `models/` — optional external OpenVINO classifier IR (e.g. `Qwen3.5-2B-FP16`)
    - `logs/`, `cache/tiktoken/`
- **ZimaOS kernel & `zpkg` compatibility**:
  - SquashFS 4.0 compressed with `gzip -Xcompression-level 9 -b 1M -all-root -no-xattrs`.
  - Contains `usr/lib/extension-release.d/extension-release.<module_name>` with
    `ID=_any` and `ARCHITECTURE=x86-64` (survives ZimaOS minor OTA updates).
  - Contains `usr/share/casaos/modules/<module_name>.json` declaring `name`,
    `version`, and `services: [{"name": "inference-router.service"}]` (required
    by ZimaOS `zpkg install` / `zpkg list`).
  - Registers `usr/lib/systemd/system/inference-router.service` and enables it
    via `multi-user.target.wants/`.

## Profiles & Measured `.raw` Footprint

Size optimizations applied automatically during build:
- Removes unused `libpython3.X.so` (verified statically linked in `bin/python3.X`),
  `pip`, `tcl/tk`, `tkinter`, `idlelib`, `ensurepip`, headers, tests, and `.pyc`.
- Removes unused `litellm/proxy/_experimental/out` (~20 MB), proxy swagger/OpenAPI
  snapshots, `hf_xet`, `watchfiles`, duplicate `.gz` UI assets, and ~400 unused
  AWS service schemas from `botocore/data` (keeping `bedrock*`, `sagemaker*`,
  `sts`, `s3`, `kms`).
- In OpenVINO profiles, keeps only the IR frontend + CPU (and GPU for `ov`/`ov-gpu`)
  plugins + `openvino-tokenizers`, stripping ONNX/TF/TFLite/Paddle/PyTorch/JAX
  frontends, NPU/AUTO/HETERO/BATCH plugins, headers, and tools.

| Profile | Python Mode | Capabilities | Measured `.raw` (`gzip`) |
| --- | --- | --- | --- |
| `lite` | `host` | Core router + compressor SDK + Web UI (no OpenVINO) | **~54 MiB** |
| `lite` | `bundled` | Same as above + stripped Python 3.13 | **~69 MiB** |
| `ov-cpu` | `bundled` | Core + pruned OpenVINO (CPU) + Web UI + Python 3.13 | **~97 MiB** |
| `ov` *(default)* | `bundled` | Core + pruned OpenVINO (CPU + host Intel GPU) + Web UI + Python 3.13 | **~115 MiB** |
| `ov-gpu` | `bundled` | Same as `ov` + isolated Intel GPU user-space runtime | Larger (~200+ MiB) |

> **Note:** OpenVINO classifier models (e.g. `Qwen3.5-2B-FP16`, ~4 GB) are never
> baked into `.raw`; place them under `/DATA/AppData/inference-router/models/`
> only if you use the `ModelBased` routing policy.

## Building the `.raw` Package

### Option 1: Direct Native Cross-Build (macOS or Linux, No Docker Needed)

Prerequisites: `uv`, `node`/`npm`, `mksquashfs` + `unsquashfs` (`squashfs-tools`).

```bash
cd microservices/inference-router

# Default: pruned OpenVINO (CPU + host Intel GPU) + embedded Web UI + bundled Python 3.13
bash scripts/build_zimaos_raw.sh --profile ov

# Smallest self-contained build (rule/cost/perf routing, no OpenVINO)
bash scripts/build_zimaos_raw.sh --profile lite

# Smallest build reusing a ZimaOS host Python 3.13
bash scripts/build_zimaos_raw.sh --profile lite --python-mode host --python-version 3.13

# API-only without Web UI
bash scripts/build_zimaos_raw.sh --profile lite --no-ui
```

Outputs are written to `dist/zimaos/inference_router.raw` and
`dist/zimaos/inference_router.raw.sha256`, and verified automatically with
`scripts/verify_zimaos_raw.sh`.

### Option 2: Linux Container Build (CI / `ov-gpu` Profile)

Run from the repository root (`edge-ai-libraries/`):

```bash
docker build \
  -f microservices/inference-router/deployment/zimaos/Dockerfile.builder \
  --build-arg PROFILE=ov \
  --output type=local,dest=./microservices/inference-router/dist/zimaos \
  .
```

### Option 3: GitHub Actions (Automated Build, Live Linux Smoke Test & Release)

The workflow [`.github/workflows/inference-router-zimaos-raw.yml`](../../../../.github/workflows/inference-router-zimaos-raw.yml) automates unit tests, `.raw` packaging, `verify_zimaos_raw.sh` checks, and a **live Linux `x86_64` smoke test** (unpacks the built `.raw`, verifies OpenVINO import, starts `/usr/bin/inference-router`, and probes `/health`, `/v1/*`, and the embedded UI):

- **Manual trigger (`workflow_dispatch`)**: Run from the GitHub **Actions** tab to choose `profile` (`ov`, `lite`, `ov-cpu`, `ov-gpu`, or `all`), `python_mode` (`bundled` / `host`), `with_ui`, and optional GitHub Release creation.
- **Tag release**: Push a tag matching `zimaos-v*` (e.g. `git tag zimaos-v2026.3.0 && git push origin zimaos-v2026.3.0`) to automatically build `inference_router.raw` (`ov`), `inference_router_cpu.raw` (`ov-cpu`), and `inference_router_lite.raw` (`lite`) with matching `extension-release.<name>` files and publish them to GitHub Releases.

## Installing on ZimaOS

Copy `inference_router.raw` (and `.sha256`) to the ZimaOS host (e.g. `/tmp/`).

### Method A: Install with `zpkg` (Recommended)

```bash
sudo zpkg install /tmp/inference_router.raw
sudo systemctl daemon-reload
sudo systemctl enable --now inference-router.service
```

### Method B: Manual `systemd-sysext` Installation

```bash
sudo mkdir -p /var/lib/extensions
sudo install -m 644 /tmp/inference_router.raw /var/lib/extensions/inference_router.raw
sudo systemd-sysext refresh
sudo systemctl daemon-reload
sudo systemctl enable --now inference-router.service
```

### Verify on ZimaOS

```bash
# Inspect resolved paths, Python, GPU device, and build metadata
inference-router --info

# Service status & logs
sudo systemctl status inference-router.service
sudo journalctl -u inference-router.service -n 50 --no-pager

# Health & API check
curl http://127.0.0.1:8000/health
curl http://127.0.0.1:8000/v1/models
```

Open the embedded Web UI directly in your browser at:
`http://<zimaos-ip>:8000`

## Configuration on ZimaOS

All mutable settings live under `/DATA/AppData/inference-router/`:

- Edit providers/policies via the Web UI (`http://<zimaos-ip>:8000/providers`)
  or directly in `/DATA/AppData/inference-router/config.yaml`.
- Edit ports, bind address, API keys, or OpenVINO settings in
  `/DATA/AppData/inference-router/.env`, then restart:
  ```bash
  sudo systemctl restart inference-router.service
  ```
- To disable the embedded Web UI and run API-only, set `GATEWAY_UI_DIR=` (empty)
  in `.env` and restart.
- To enable `ModelBased` routing (`ov` / `ov-cpu` / `ov-gpu` builds):
  1. Download `OpenVINO/Qwen3.5-2B-fp16-ov` into
     `/DATA/AppData/inference-router/models/Qwen3.5-2B-FP16` (auto-detected on
     startup, or set `IR_OV_MODEL=...` in `.env`).
  2. Switch `routing.policy` to `ModelBased` in `config.yaml` (or via Web UI)
     and restart the service.

## Upgrading & Removing

```bash
# Upgrade (preserves /DATA/AppData/inference-router/*)
sudo systemctl stop inference-router.service
sudo zpkg install /tmp/inference_router.raw
sudo systemctl daemon-reload
sudo systemctl start inference-router.service

# Remove extension (user data under /DATA/AppData/inference-router is kept)
sudo systemctl disable --now inference-router.service
sudo zpkg remove inference_router
```
