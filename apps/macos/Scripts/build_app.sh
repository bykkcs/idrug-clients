#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

echo "=== Сборка iDRUG Connections для macOS ==="
cd "${ROOT_DIR}"

APP_NAME="iDRUG Connections"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS="${CONTENTS}/MacOS"
RESOURCES="${CONTENTS}/Resources"

# 1. Компиляция в release режиме
echo "--> Компиляция Swift пакета (release)..."
swift build -c release

# 2. Подготовка директории .app
echo "--> Формирование бандла ${APP_NAME}.app..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS}" "${RESOURCES}"

# 3. Копирование исполняемого файла
cp ".build/release/iDrug" "${MACOS}/${APP_NAME}"
chmod +x "${MACOS}/${APP_NAME}"

# 4. Копирование Info.plist и PkgInfo
cp "Sources/iDrug/Resources/Info.plist" "${CONTENTS}/Info.plist"
echo -n "APPL????" > "${CONTENTS}/PkgInfo"

# 5. Копирование иконки приложения
if [ -f "Sources/iDrug/Resources/AppIcon.icns" ]; then
    cp "Sources/iDrug/Resources/AppIcon.icns" "${RESOURCES}/AppIcon.icns"
fi

# 6. Копирование ресурсов и ассетов
if [ -d "Sources/iDrug/Resources/assets" ]; then
    cp -R "Sources/iDrug/Resources/assets" "${RESOURCES}/"
fi

if [ -d "Sources/iDrug/Resources/cores" ]; then
    cp -R "Sources/iDrug/Resources/cores" "${RESOURCES}/"
    chmod +x "${RESOURCES}/cores/"*
fi

# Копирование привилегированного хелпера и plist для безопасного управления VPN (MAC-03)
mkdir -p "${RESOURCES}/helpers"
if [ -f ".build/release/idrug-vpn-helper" ]; then
    cp ".build/release/idrug-vpn-helper" "${RESOURCES}/helpers/idrug-vpn-helper"
    chmod +x "${RESOURCES}/helpers/idrug-vpn-helper"
fi
if [ -f "Sources/iDrug/Resources/pw.idrug.vpn.helper.plist" ]; then
    cp "Sources/iDrug/Resources/pw.idrug.vpn.helper.plist" "${RESOURCES}/"
fi

# Копирование ресурных бандлов SPM, если сгенерированы
if [ -d ".build/release/iDrug_iDrug.bundle" ]; then
    cp -R ".build/release/iDrug_iDrug.bundle" "${RESOURCES}/"
fi

# 7. Ad-hoc подписание для запуска без предупреждений на любых Mac
echo "--> Подписание приложения (ad-hoc codesign)..."
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --verbose "${APP_BUNDLE}"

# 8. Создание переносимого архива (Portable ZIP)
echo "--> Создание переносимого архива..."
cd "${DIST_DIR}"
ZIP_NAME="iDRUG-Connections-macOS-portable.zip"
rm -f "${ZIP_NAME}"
zip -q -r -y "${ZIP_NAME}" "${APP_NAME}.app"

echo ""
echo "=== Успешно собрано! ==="
echo "Приложение: ${APP_BUNDLE}"
echo "Portable ZIP: ${DIST_DIR}/${ZIP_NAME}"
echo "Для запуска: open \"${APP_BUNDLE}\""
