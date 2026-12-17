#!/usr/bin/env bash
# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Verify a built ZimaOS .raw (systemd-sysext / zpkg) SquashFS package for
# structural compliance, gzip kernel compatibility, extension-release metadata,
# systemd service registration, POSIX launcher syntax, and Linux x86_64 ELFs.

set -euo pipefail

ALLOW_NON_GZIP=false
RAW_FILE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --allow-non-gzip)
            ALLOW_NON_GZIP=true; shift ;;
        -h|--help)
            echo "Usage: bash scripts/verify_zimaos_raw.sh [--allow-non-gzip] <path/to/module.raw>"
            exit 0 ;;
        *)
            RAW_FILE="$1"; shift ;;
    esac
done

if [[ -z "$RAW_FILE" || ! -f "$RAW_FILE" ]]; then
    echo "Error: .raw file not found: '${RAW_FILE}'" >&2
    exit 1
fi

for cmd in unsquashfs sh; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: required command '$cmd' not found" >&2
        exit 1
    fi
done

HOST_PYTHON="${HOST_PYTHON:-$(uv python find '>=3.11' 2>/dev/null || command -v python3 || true)}"
if [[ -z "$HOST_PYTHON" || ! -x "$HOST_PYTHON" ]]; then
    echo "Error: python3 (or uv-managed python) is required for ELF verification" >&2
    exit 1
fi

FILENAME="$(basename "$RAW_FILE")"
if [[ "$FILENAME" != *.raw ]]; then
    echo "Error: file must have .raw extension, got: $FILENAME" >&2
    exit 1
fi
MODULE_NAME="${FILENAME%.raw}"

PASS=0
FAIL=0

ok() {
    echo "  [PASS] $*"
    PASS=$((PASS + 1))
}

fail() {
    echo "  [FAIL] $*" >&2
    FAIL=$((FAIL + 1))
}

echo "Verifying ZimaOS .raw package: $RAW_FILE (module=$MODULE_NAME)"

# 1. Check SHA-256 sidecar if present
SHA_FILE="${RAW_FILE}.sha256"
if [[ -f "$SHA_FILE" ]]; then
    if command -v sha256sum >/dev/null 2>&1; then
        if (cd "$(dirname "$RAW_FILE")" && sha256sum -c "$(basename "$SHA_FILE")" >/dev/null 2>&1); then
            ok "SHA-256 checksum matches $(basename "$SHA_FILE")"
        else
            fail "SHA-256 checksum mismatch for $(basename "$SHA_FILE")"
        fi
    else
        if (cd "$(dirname "$RAW_FILE")" && shasum -a 256 -c "$(basename "$SHA_FILE")" >/dev/null 2>&1); then
            ok "SHA-256 checksum matches $(basename "$SHA_FILE")"
        else
            fail "SHA-256 checksum mismatch for $(basename "$SHA_FILE")"
        fi
    fi
else
    fail "Missing checksum sidecar: $SHA_FILE"
fi

# 2. Check SquashFS superblock & compression
SB_INFO="$(unsquashfs -s "$RAW_FILE" 2>&1)"
COMP="$(printf '%s\n' "$SB_INFO" | awk '/^Compression / {print $2}')"
if [[ "$COMP" == "gzip" ]]; then
    ok "SquashFS compression is gzip (ZimaOS kernel compatible)"
elif [[ "$ALLOW_NON_GZIP" == true && -n "$COMP" ]]; then
    ok "SquashFS compression is $COMP (--allow-non-gzip)"
else
    fail "SquashFS compression is '${COMP:-unknown}'; ZimaOS requires gzip"
fi

# 3. Inspect directory tree
TMP_VERIFY="$(mktemp -d "${TMPDIR:-/tmp}/zimaos-ir-verify.XXXXXX")"
trap 'rm -rf "$TMP_VERIFY"' EXIT

LIST_FILE="$TMP_VERIFY/listing.txt"
unsquashfs -lc "$RAW_FILE" > "$LIST_FILE"

# Every entry under squashfs-root must be under usr/ or opt/ (systemd-sysext rule)
BAD_TOP="$(awk '
    /^squashfs-root$/ { next }
    /^squashfs-root\/(usr|opt)(\/|$)/ { next }
    { print }
' "$LIST_FILE")"
if [[ -z "$BAD_TOP" ]]; then
    ok "All files live under /usr or /opt (systemd-sysext compliant)"
else
    BAD_SAMPLE="$(printf '%s\n' "$BAD_TOP" | awk 'NR<=5 {printf "%s ", $0}')"
    fail "Found files outside /usr or /opt: ${BAD_SAMPLE}"
fi

# Check required paths
REQUIRED_PATHS=(
    "squashfs-root/usr/bin/inference-router"
    "squashfs-root/usr/lib/extension-release.d/extension-release.${MODULE_NAME}"
    "squashfs-root/usr/share/casaos/modules/${MODULE_NAME}.json"
    "squashfs-root/usr/lib/systemd/system/inference-router.service"
    "squashfs-root/usr/lib/systemd/system/multi-user.target.wants/inference-router.service"
    "squashfs-root/usr/lib/inference-router/site-packages/src/main.py"
    "squashfs-root/usr/share/inference-router/defaults/config.yaml"
    "squashfs-root/usr/share/inference-router/defaults/policy.yaml"
    "squashfs-root/usr/share/inference-router/defaults/strategy.yaml"
    "squashfs-root/usr/share/inference-router/defaults/env.example"
)
for req in "${REQUIRED_PATHS[@]}"; do
    if grep -Fxq "$req" "$LIST_FILE"; then
        ok "Present: ${req#squashfs-root/}"
    else
        fail "Missing required entry: ${req#squashfs-root/}"
    fi
done

# 4. Extract key files to verify contents, syntax, and ELF architecture
EXTRACT_DIR="$TMP_VERIFY/ext"
unsquashfs -d "$EXTRACT_DIR" "$RAW_FILE" \
    "usr/lib/extension-release.d/extension-release.${MODULE_NAME}" \
    "usr/share/casaos/modules/${MODULE_NAME}.json" \
    "usr/bin/inference-router" \
    "usr/lib/systemd/system/inference-router.service" \
    "usr/lib/inference-router/BUILD_INFO" >/dev/null 2>&1 || true

EXT_REL="$EXTRACT_DIR/usr/lib/extension-release.d/extension-release.${MODULE_NAME}"
if [[ -f "$EXT_REL" ]] && grep -q '^ID=_any$' "$EXT_REL" && grep -q '^ARCHITECTURE=x86-64$' "$EXT_REL"; then
    ok "extension-release.${MODULE_NAME} declares ID=_any and ARCHITECTURE=x86-64"
else
    fail "extension-release.${MODULE_NAME} missing ID=_any or ARCHITECTURE=x86-64"
fi

MOD_JSON="$EXTRACT_DIR/usr/share/casaos/modules/${MODULE_NAME}.json"
if [[ -f "$MOD_JSON" ]] && "$HOST_PYTHON" -c "import json, sys; d=json.load(open(sys.argv[1])); assert d['name']==sys.argv[2] and any(s['name']=='inference-router.service' for s in d.get('services', []))" "$MOD_JSON" "$MODULE_NAME" 2>/dev/null; then
    ok "zpkg module descriptor ${MODULE_NAME}.json is valid and registers inference-router.service"
else
    fail "zpkg module descriptor ${MODULE_NAME}.json missing or invalid"
fi

LAUNCHER="$EXTRACT_DIR/usr/bin/inference-router"
if [[ -x "$LAUNCHER" ]] && sh -n "$LAUNCHER"; then
    ok "Launcher /usr/bin/inference-router is executable and valid POSIX sh"
else
    fail "Launcher /usr/bin/inference-router failed permission or POSIX sh syntax check"
fi

# 5. Extract and check ELF architecture of native binaries/extensions (Linux x86_64 only!)
# Avoid piping grep into head under `set -o pipefail` (GNU grep exits on SIGPIPE).
ELF_CANDIDATES="$(awk '
    /^squashfs-root\/usr\/lib\/inference-router\/(python\/bin\/python3\.[0-9]+|site-packages\/.*\.so(\.[0-9]+)*)$/ {
        sub(/^squashfs-root\//, "")
        print
        if (++n >= 15) exit
    }
' "$LIST_FILE")"
if [[ -n "$ELF_CANDIDATES" ]]; then
    ELF_DIR="$TMP_VERIFY/elfs"
    # shellcheck disable=SC2086
    unsquashfs -d "$ELF_DIR" "$RAW_FILE" $ELF_CANDIDATES >/dev/null 2>&1 || true
    ELF_RESULT="$("$HOST_PYTHON" - "$ELF_DIR" <<'PYEOF'
import struct
import sys
from pathlib import Path

root = Path(sys.argv[1])
checked = 0
bad = []
for path in root.rglob("*"):
    if not path.is_file() or path.is_symlink():
        continue
    data = path.read_bytes()[:20]
    if len(data) < 20:
        continue
    if data[:4] != b"\x7fELF":
        bad.append(f"{path.relative_to(root)}: not ELF (magic={data[:4]!r})")
        continue
    ei_class = data[4]       # 2 = 64-bit
    ei_data = data[5]        # 1 = little-endian
    e_machine = struct.unpack("<H", data[18:20])[0] if ei_data == 1 else struct.unpack(">H", data[18:20])[0]
    checked += 1
    if ei_class != 2 or ei_data != 1 or e_machine != 62:  # EM_X86_64 = 62
        bad.append(f"{path.relative_to(root)}: class={ei_class} data={ei_data} machine={e_machine}")

if bad:
    print("BAD:" + "; ".join(bad[:5]))
    sys.exit(1)
print(f"OK:{checked}")
PYEOF
    )" || true
    if [[ "$ELF_RESULT" == OK:* ]]; then
        ok "Verified ${ELF_RESULT#OK:} sampled native binaries/extensions are Linux x86_64 ELF"
    else
        fail "Native binary architecture check failed: $ELF_RESULT"
    fi
fi

echo ""
echo "Verification summary: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
