#!/bin/bash
# Сборка и установка «Умной зарядки» (LidCharge.app) в /Applications.
# Запуск: bash build.sh                 — собрать и установить
#         bash build.sh --build-only    — только собрать в ./build (без установки)
set -e
cd "$(dirname "$0")"

INSTALL=1
[[ "$1" == "--build-only" ]] && INSTALL=0

APP="LidCharge.app"

# Проверки
[[ "$(uname -m)" == "arm64" ]] || { echo "❌ Нужен Mac на Apple silicon."; exit 1; }
ver="$(sw_vers -productVersion)"; major="${ver%%.*}"; minor="$(echo "$ver" | cut -d. -f2)"
if (( major < 26 || (major == 26 && minor < 4) )); then
    echo "❌ Нужна macOS Tahoe 26.4 или новее (у вас $ver)."; exit 1
fi
if ! command -v swiftc >/dev/null 2>&1; then
    echo "❌ Нет компилятора Swift. Установите инструменты командой: xcode-select --install"
    exit 1
fi

# Сборка
echo "→ Собираю…"
rm -rf build
mkdir -p "build/$APP/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library \
    -target arm64-apple-macos14.0 \
    LidCharge.swift -o "build/$APP/Contents/MacOS/LidCharge"

cat > "build/$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.lidcharge</string>
    <key>CFBundleName</key><string>LidCharge</string>
    <key>CFBundleDisplayName</key><string>Умная зарядка</string>
    <key>CFBundleExecutable</key><string>LidCharge</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.1</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

xattr -cr "build/$APP" 2>/dev/null || true   # Desktop в iCloud добавляет FinderInfo — codesign его не любит
codesign --force --deep -s - "build/$APP"

if (( ! INSTALL )); then
    echo "✅ Собрано: $PWD/build/$APP (без установки)."
    exit 0
fi

# Убираем старую версию-скрипт, если ставили (приложение её заменяет)
for label in local.lid-charge local.lid-charge.dock; do
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/$label.plist"
done

# Установка
pkill -x LidCharge 2>/dev/null || true
rm -rf "/Applications/$APP"
cp -R "build/$APP" /Applications/
xattr -cr "/Applications/$APP" 2>/dev/null || true
open "/Applications/$APP"

echo "✅ Готово: значок появился в строке меню."
echo "   Включите «Запускать при входе в систему» в его меню, чтобы он стартовал сам."
