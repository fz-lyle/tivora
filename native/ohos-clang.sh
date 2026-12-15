#!/bin/sh
# 用 DevEco Studio 自带的 clang 作为 Rust 的链接器，目标为 HarmonyOS arm64。
# 依赖环境变量 DEVECO_SDK_HOME（默认指向 DevEco Studio 内置 SDK）。
DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-/Applications/DevEco-Studio.app/Contents/sdk}"
exec "$DEVECO_SDK_HOME/default/openharmony/native/llvm/bin/clang" \
  -target aarch64-linux-ohos \
  --sysroot="$DEVECO_SDK_HOME/default/openharmony/native/sysroot" \
  -D__MUSL__ \
  "$@"
