#!/bin/sh
# 把 Rust 原生模块交叉编译为 libclash_core.so，并复制到 entry 模块中随 HAP 打包。
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET=aarch64-unknown-linux-ohos

cd "$ROOT/native/clash-core"
# aws-lc（rustls 的加密后端）用 CMake 编译，需要鸿蒙的工具链文件；本机未安装 make，改用 ninja。
export OHOS_NDK_HOME="$DEVECO_SDK_HOME/default/openharmony"
export CMAKE_GENERATOR=Ninja
# 使用 cc crate 编译的 C 代码（如 zstd）也使用鸿蒙的工具链，否则找不到系统头文件。
export CC_aarch64_unknown_linux_ohos="$ROOT/native/ohos-clang.sh"
# macOS 的 ar 可能生成空的 ELF 归档。使用与目标编译器配套的 LLVM 工具。
LLVM="$OHOS_NDK_HOME/native/llvm/bin"
export AR_aarch64_unknown_linux_ohos="$LLVM/llvm-ar"
export RANLIB_aarch64_unknown_linux_ohos="$LLVM/llvm-ranlib"
cargo build --release --target "$TARGET"

CORE="target/$TARGET/release/libclash_core.so"
symbols=$("$LLVM/llvm-readelf" --dyn-syms --wide "$CORE")
if printf '%s\n' "$symbols" | grep -Eq 'GLOBAL .*UND (ZSTD_|ZDICT_)'; then
    echo "libclash_core.so 缺少 Zstd 静态链接符号，停止打包" >&2
    exit 1
fi

mkdir -p "$ROOT/entry/libs/arm64-v8a"
cp "$CORE" "$ROOT/entry/libs/arm64-v8a/libclash_core.so"
echo "built entry/libs/arm64-v8a/libclash_core.so"
