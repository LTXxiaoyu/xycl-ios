#!/bin/bash
# 在 macOS 上本地构建 XYCL启动器 (iOS)。用法：./build-xycl.sh [--trollstore]
set -euo pipefail
cd "$(dirname "$0")"

TROLLSTORE=0
if [ "${1:-}" = "--trollstore" ]; then TROLLSTORE=1; fi

if [ -z "${JAVA_HOME:-}" ] || ! "$JAVA_HOME/bin/javac" -version 2>&1 | grep -q "1.8.0"; then
  echo "需要 JDK 8 作为 BOOTJDK，例如: export JAVA_HOME=$(/usr/libexec/java_home -v 1.8)"
  exit 1
fi

JOBS="$(sysctl -n hw.logicalcpu)"
ARGS=(package PLATFORM=2 RELEASE=1 BOOTJDK="$JAVA_HOME/bin")
if [ "$TROLLSTORE" = "1" ]; then ARGS+=(TROLLSTORE_JIT_ENT=1); fi

echo "==> make ${ARGS[*]}"
make -j"$JOBS" "${ARGS[@]}"

mkdir -p out
if [ "$TROLLSTORE" = "1" ]; then
  cp artifacts/*.tipa "out/XYCL-2.0.0-trollstore.tipa"
else
  cp artifacts/*.ipa "out/XYCL-2.0.0.ipa"
fi
cp artifacts/java_runtimes.zip out/ 2>/dev/null || true
echo "==> 产物目录: $(pwd)/out"
ls -la out