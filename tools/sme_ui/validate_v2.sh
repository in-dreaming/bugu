#!/usr/bin/env bash
# Optional qualification of the explicitly supplied, approved local GPU extension.
# This never updates Bugu's gitlink or fetches/publishes a dependency.
set -euo pipefail
: "${GPU_EXTENSION_ROOT:?Set GPU_EXTENSION_ROOT to the approved local GPU checkout}"
ZIG="${ZIG:-zig}"
expected=0e05a70a81236140fb6dde3804749ab83a8c88d4
actual=$(git -C "$GPU_EXTENSION_ROOT" rev-parse HEAD)
[[ "$actual" == "$expected" ]] || { echo 'Unapproved GPU extension commit' >&2; exit 1; }
if ! git -C "$GPU_EXTENSION_ROOT" diff --quiet HEAD -- src/gpu ||
   [[ -n "$(git -C "$GPU_EXTENSION_ROOT" ls-files --others --exclude-standard -- src/gpu)" ]]; then
    echo 'Unapproved GPU source changes (staged, unstaged, or untracked)' >&2
    exit 1
fi
mkdir -p zig-out/sme-validation/TASK-027
cache=.zig-cache/sme-ui-v2-validation
"$ZIG" test --cache-dir "$cache" \
 --dep sme-ui-platform --dep platform-tests -Mroot=tools/sme_ui/platform_v2_test.zig \
 --dep sme-ui-platform -Mplatform-tests=tests/sme/ui_platform_test.zig \
 --dep gpu_adapter --dep sme-ui -Msme-ui-platform=third_party_adapters/gpu/gpu_ui_adapter.zig \
 -I third_party_adapters/gpu -I "$GPU_EXTENSION_ROOT/src" -Mgpu_adapter=third_party_adapters/gpu/gpu_adapter.zig \
 -Msme-ui=tools/sme_ui/root.zig -lc 2>&1 | tee zig-out/sme-validation/TASK-027/platform-v2-tests.log
"$ZIG" build-lib --cache-dir "$cache" -fno-emit-bin \
 --dep sme-ui-platform --dep sme-ui --dep gpu_adapter -Mroot=tools/sme_ui/platform_check.zig \
 --dep gpu_adapter --dep sme-ui -Msme-ui-platform=third_party_adapters/gpu/gpu_ui_adapter.zig \
 -I third_party_adapters/gpu -I "$GPU_EXTENSION_ROOT/src" -Mgpu_adapter=third_party_adapters/gpu/gpu_adapter.zig \
 -Msme-ui=tools/sme_ui/root.zig -lc 2>&1 | tee zig-out/sme-validation/TASK-027/platform-v2-compile.log
printf '%s\n' 'Approved-extension adapter operations semantic compilation passed; no native invocation.' | tee -a zig-out/sme-validation/TASK-027/platform-v2-compile.log
