#!/bin/zsh
# Build AgentBridge as an injectable iOS Simulator dylib (arm64 + x86_64).
# Output: build/AgentBridge.dylib
set -e
ROOT=${0:A:h:h}
PKG=$ROOT/Packages/AgentBridge
OUT=$ROOT/build; mkdir -p $OUT/obj
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
MIN=16.0
SLICES=()
for ARCH in arm64 x86_64; do
  T=$ARCH-apple-ios$MIN-simulator
  xcrun --sdk iphonesimulator clang -c $PKG/Injection/constructor.c -target $T -isysroot $SDK -o $OUT/obj/constructor-$ARCH.o
  xcrun --sdk iphonesimulator swiftc -emit-library -module-name AgentBridge -target $T -sdk $SDK \
    -swift-version 5 -D DEBUG -Onone -g \
    $PKG/Sources/AgentBridge/*.swift $OUT/obj/constructor-$ARCH.o \
    -Xlinker -install_name -Xlinker @rpath/AgentBridge.dylib \
    -o $OUT/obj/AgentBridge-$ARCH.dylib
  SLICES+=$OUT/obj/AgentBridge-$ARCH.dylib
done
lipo -create $SLICES -output $OUT/AgentBridge.dylib
codesign -f -s - $OUT/AgentBridge.dylib >/dev/null 2>&1
echo $OUT/AgentBridge.dylib
