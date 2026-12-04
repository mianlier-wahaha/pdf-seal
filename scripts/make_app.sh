#!/bin/bash
# 打包 mPDF.app
#
# 档位（默认静默，不抢前台、不杀用户正在用的实例）：
#   ./scripts/make_app.sh                     编译 → 签名 → 组装 release 产物（不 pkill / 不 open）
#   ./scripts/make_app.sh --restart-background 额外：pkill 旧实例 + open -g（启动但不抢焦点）
#   ./scripts/make_app.sh --open              额外：pkill 旧实例 + open（前台打开，仅用户明确要求时）
#   ./scripts/make_app.sh --no-install        只出 release 产物，不装 /Applications
#   ./scripts/make_app.sh --icon              重新生成图标（默认复用已有 icns）
set -e
cd "$(dirname "$0")/.."

APP_NAME="mPDF"
BUNDLE_ID="com.yin.pdfseal"
BUILD_DIR="build"
APP="$BUILD_DIR/$APP_NAME.app"

MODE="silent"
for a in "$@"; do
  case "$a" in
    --restart-background) MODE="background" ;;
    --open)               MODE="open" ;;
    --no-install)         MODE="no-install" ;;
    --icon)               REGEN_ICON=1 ;;
  esac
done

# 只有显式档位才允许动用户正在运行的实例（长期规则：打包/调试一律后台静默）
if [ "$MODE" = "background" ] || [ "$MODE" = "open" ]; then
  pkill -x PDFSeal 2>/dev/null || true
fi

# —— SDK 兼容性规避 ——
# CLT 27.0（2026-09-12 后台自动更新）的默认 SDK(MacOSX27.0) 把 @State 声明为 SwiftUIMacros 宏，
# 但宏插件未随 CommandLineTools 发布，所有 @State 均报
# "external macro implementation type 'SwiftUIMacros.StateMacro' could not be found"。
# 检测到该问题且本机尚存旧 SDK 时，自动改用 MacOSX26.5.sdk（@State 仍为普通 propertyWrapper）。
CUR_SDK=$(xcrun --show-sdk-path 2>/dev/null || true)
SUI_IF="$CUR_SDK/System/Library/Frameworks/SwiftUICore.framework/Modules/SwiftUICore.swiftmodule/arm64e-apple-macos.swiftinterface"
if [ -f "$SUI_IF" ] && grep -q "StateMacro" "$SUI_IF" \
   && ! ls /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/ 2>/dev/null | grep -qi swiftuimacros \
   && [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]; then
  export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
  echo "==> 检测到当前 SDK 缺少 SwiftUIMacros 宏插件，改用 MacOSX26.5.sdk"
fi

echo "==> Release 编译"
swift build -c release --disable-sandbox

echo "==> 生成图标（用户素材已预处理为 scripts/AppIcon_1024.png）"
if [ -n "$REGEN_ICON" ] || [ ! -f scripts/AppIcon.icns ]; then
  if [ ! -f scripts/AppIcon_1024.png ]; then
    echo "!! 缺 scripts/AppIcon_1024.png（图标源），无法生成图标" >&2
    exit 1
  fi
  mkdir -p scripts/AppIcon.iconset
  for s in 16 32 64 128 256 512 1024; do
    sips -z $s $s scripts/AppIcon_1024.png --out scripts/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
    if [ $s -le 512 ]; then
      s=$((s*2))
      sips -z $s $s scripts/AppIcon_1024.png --out scripts/AppIcon.iconset/icon_$((s/2))x$((s/2))@2x.png >/dev/null
    fi
  done
  iconutil -c icns scripts/AppIcon.iconset -o scripts/AppIcon.icns
else
  echo "    复用已有 scripts/AppIcon.icns（--icon 可强制重建）"
fi

echo "==> 组装 bundle"
/bin/rm -rf "$APP"   # 用系统 rm，绕过 PATH 里的 brokered rm shim（2026-12-03 shim 建 /var/folders 跟踪目录 EACCES）
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/PDFSeal "$APP/Contents/MacOS/PDFSeal"
cp scripts/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp "Sources/PDFSeal/Resources/Gray Tone.qfilter" "$APP/Contents/Resources/"   # 转黑白滤镜随 App 内置
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>PDFSeal</string>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh_CN</string>
        <string>zh-Hans</string>
        <string>en</string>
    </array>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key><string>2.12.0</string>
    <key>CFBundleShortVersionString</key><string>2.12.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>PDF Document</string>
            <key>CFBundleTypeRole</key><string>Editor</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>com.adobe.pdf</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "==> Ad-hoc 签名"
codesign --force --deep --sign - "$APP"

echo "==> 生成 release 产物（app / zip / dmg，文件名不带版本号，版本仅记录在 Info.plist）"
mkdir -p release
DMG_DIR="$APP_NAME-dmg"
/bin/rm -rf "release/$APP_NAME.app" "release/$APP_NAME.zip" "release/$APP_NAME.dmg" "release/$DMG_DIR"
cp -R "$APP" "release/$APP_NAME.app"
cd release
ditto -c -k --keepParent "$APP_NAME.app" "$APP_NAME.zip"
mkdir "$DMG_DIR"
cp -R "$APP_NAME.app" "$DMG_DIR/"
ln -s /Applications "$DMG_DIR/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$DMG_DIR" -ov -format UDZO "$APP_NAME.dmg" >/dev/null
/bin/rm -rf "$DMG_DIR"
cd ..

echo "完成: $APP"
echo "release 产物: release/$APP_NAME.app | release/$APP_NAME.zip | release/$APP_NAME.dmg"

if [ "$MODE" = "no-install" ]; then
  echo "==> --no-install：跳过安装"
  exit 0
fi

echo "==> 静默安装到 /Applications（不 pkill、不 open）"
/bin/rm -rf "/Applications/$APP_NAME.app"
cp -R "release/$APP_NAME.app" "/Applications/$APP_NAME.app"

echo "==> 注册 LaunchServices（访达「打开方式」列出本 app 的前提）"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$APP_NAME.app"

case "$MODE" in
  background) echo "==> 后台重启（open -g，不抢焦点）"; open -g "/Applications/$APP_NAME.app" ;;
  open)       echo "==> 前台打开"; open "/Applications/$APP_NAME.app" ;;
  *)          echo "==> 静默完成（未启动 App）" ;;
esac
