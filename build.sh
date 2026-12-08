#!/bin/zsh
# Builds ArmaMac.app without Xcode, using only the Command Line Tools.
#
#   ./build.sh            -> build/ArmaMac.app
#   ./build.sh --install  -> also copies it to ~/Applications
#
# With full Xcode installed, `xcodegen generate && xcodebuild …` (see README) works too.
set -euo pipefail

ROOT="${0:A:h}"
SRC="$ROOT/Sources/ArmaMac"
OUT="$ROOT/build"
APP="$OUT/ArmaMac.app"
VERSION=$(awk -F'"' '/MARKETING_VERSION/ {print $2; exit}' "$ROOT/project.yml")
BUILD=$(awk -F'"' '/CURRENT_PROJECT_VERSION/ {print $2; exit}' "$ROOT/project.yml")
MIN_MACOS=14.0

# Newer SDKs implement SwiftUI's @State as a macro whose compiler plugin ships only with
# Xcode, and older SDKs are rejected by a newer compiler. Without Xcode, try the SDKs
# newest first and keep the first one that compiles a one-line SwiftUI view.
pick_sdk() {
  local probe="$OUT/obj/probe.swift" sdk
  mkdir -p "$OUT/obj"
  print 'import SwiftUI\nstruct P: View { @State var x = 0; var body: some View { Text("") } }' > "$probe"
  local -a sdks=( "$(xcrun --show-sdk-path)" )
  sdks+=( ${(f)"$(ls -d "$(xcode-select -p)"/SDKs/MacOSX[0-9]*.sdk(N) 2>/dev/null \
    | awk -F'MacOSX' '{print $NF"\t"$0}' | sort -V -r | cut -f2)"} )
  for sdk in $sdks; do
    if swiftc -sdk "$sdk" -target arm64-apple-macos$MIN_MACOS -parse-as-library \
         -typecheck "$probe" >/dev/null 2>&1; then
      echo "$sdk"; return
    fi
  done
  echo "No macOS SDK here can build SwiftUI. Install Xcode or update the Command Line Tools." >&2
  return 1
}

SDK=$(pick_sdk)
echo "SDK: $SDK"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OUT/obj"

clang -isysroot "$SDK" -mmacosx-version-min=$MIN_MACOS -arch arm64 -O2 \
  -c "$SRC/Core/SteamClient/SteamBridge.c" -o "$OUT/obj/SteamBridge.o"

swiftc -sdk "$SDK" -target arm64-apple-macos$MIN_MACOS -swift-version 6 -O \
  -parse-as-library -module-name ArmaMac \
  -import-objc-header "$SRC/Resources/ArmaMac-Bridging-Header.h" \
  -I "$SRC/Core/SteamClient" \
  $(find "$SRC" -name '*.swift') "$OUT/obj/SteamBridge.o" \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -o "$APP/Contents/MacOS/ArmaMac"

sed -e 's/$(EXECUTABLE_NAME)/ArmaMac/' \
    -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.armamac.launcher/' \
    -e 's/$(PRODUCT_NAME)/ArmaMac/' \
    -e "s/\$(MARKETING_VERSION)/$VERSION/" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD/" \
    -e "s/\$(MACOSX_DEPLOYMENT_TARGET)/$MIN_MACOS/" \
    "$SRC/Resources/Info.plist" > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/ArmaMac.app"
  cp -R "$APP" "$HOME/Applications/ArmaMac.app"
  echo "Installed $HOME/Applications/ArmaMac.app"
fi
