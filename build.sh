#!/bin/bash
# 无 Theos 的纯 clang 编译脚本（在装有 Xcode 的 Mac / 云 Mac 上执行）
# 产出：AdBlocker.dylib  （arm64 + arm64e 通用二进制，裸 dylib）
set -euo pipefail

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC="xcrun -sdk iphoneos clang"
MINOS="13.0"   # 兼容新版 Xcode（Xcode 16 最低部署目标为 iOS 13，仍覆盖巨魔的 iOS 14~17）
OUT="AdBlocker.dylib"

echo "SDK = $SDK"
rm -f "$OUT" AdBlocker_arm64.dylib AdBlocker_arm64e.dylib

# 分别编译两个架构再合并（cmd 工程的惯例做法）
for ARCH in arm64 arm64e; do
  echo ">>> 编译 $ARCH ..."
  $CC -dynamiclib \
      -arch "$ARCH" \
      -fobjc-arc \
      -miphoneos-version-min="$MINOS" \
      -isysroot "$SDK" \
      -framework Foundation \
      -framework UIKit \
      -Wno-unused-parameter \
      -o "AdBlocker_${ARCH}.dylib" \
      AdBlocker.m
done

echo ">>> 合并架构 ..."
lipo -create AdBlocker_arm64.dylib AdBlocker_arm64e.dylib -output "$OUT"
rm -f AdBlocker_arm64.dylib AdBlocker_arm64e.dylib

# ad-hoc 签名（TrollFools 注入时会自己重签，这里签一下更稳妥）
codesign -f -s - "$OUT" 2>/dev/null || true

echo "完成：$OUT"
lipo -info "$OUT"
