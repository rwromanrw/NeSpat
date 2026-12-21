#!/bin/bash
# Собирает DMG для передачи другим: NeSpat-<версия>.dmg
# Использование: ./scripts/package-dmg.sh
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - Resources/Info.plist)"
APP_NAME="NeSpat"
DMG_NAME="${APP_NAME}-${VERSION}.dmg"

VOL="${APP_NAME}"

./scripts/build.sh

WORK="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/nespat-dmg.XXXXXXXX")"
trap '/bin/rm -rf "$WORK"' EXIT
STAGING="$WORK/payload"
mkdir -p "$STAGING"
/usr/bin/ditto "build/${APP_NAME}.app" "$STAGING/${APP_NAME}.app"
for attribute in com.apple.FinderInfo com.apple.ResourceFork; do
    /usr/bin/xattr -dr "$attribute" "$STAGING/${APP_NAME}.app" 2>/dev/null || true
done
/usr/bin/codesign --verify --deep --strict "$STAGING/${APP_NAME}.app"
ln -s /Applications "$STAGING/Applications"
# Короткая инструкция рядом
cat > "$STAGING/Установка.txt" <<'EOF'
Не спать — установка

1. При обновлении сначала выключите режим «Не спать» и завершите приложение.
2. Перетащите NeSpat.app в папку Applications (ярлык рядом).
3. Откройте приложение из Finder → Applications.
4. Включение и выключение режима может потребовать пароль администратора.

Сторож и полное удаление:
  Инструкции приведены в README проекта. Для полного удаления используйте
  scripts/uninstall.sh из исходников после выключения режима. Перемещение
  приложения в Корзину само по себе не удаляет сторож или ранее настроенные права.
EOF

rm -f "build/${DMG_NAME}"
hdiutil create \
  -volname "$VOL" \
  -srcfolder "$STAGING" \
  -ov -format UDZO \
  "build/${DMG_NAME}"

echo "Готово: build/${DMG_NAME}"
echo "Можно передать этот файл другому человеку."
