#!/bin/bash
# Сборка «Не спать». Использование: ./scripts/build.sh [--install]
set -euo pipefail
cd "$(dirname "$0")/.."

BUILD_DIR="build"
APP="$BUILD_DIR/NeSpat.app"
# Чтобы Spotlight не плодил копии из папки сборки
mkdir -p "$BUILD_DIR"
touch "$BUILD_DIR/.metadata_never_index"

swift build -c release 2>&1

BIN="$(swift build -c release --show-bin-path)/NeSpat"

# Finder/iCloud может немедленно дописывать FinderInfo в пакеты на Рабочем столе.
# Подписываем вне синхронизируемой папки. Прочие атрибуты, включая quarantine, не снимаем.
clean_finder_metadata() {
    /usr/bin/xattr -dr com.apple.FinderInfo "$1" 2>/dev/null || true
    /usr/bin/xattr -dr com.apple.ResourceFork "$1" 2>/dev/null || true
}
(
    tmp_build="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/nespat-build.XXXXXXXX")"
    trap '/bin/rm -rf "$tmp_build"' EXIT
    signed="$tmp_build/NeSpat.app"
    mkdir -p "$signed/Contents/MacOS" "$signed/Contents/Resources"
    cp "$BIN" "$signed/Contents/MacOS/NeSpat"
    cp Resources/Info.plist "$signed/Contents/Info.plist"
    printf 'APPL????' > "$signed/Contents/PkgInfo"
    if [[ -f Resources/AppIcon.icns ]]; then
        cp Resources/AppIcon.icns "$signed/Contents/Resources/AppIcon.icns"
    fi
    clean_finder_metadata "$signed"
    /usr/bin/codesign --force --deep -s - "$signed"
    /usr/bin/codesign --verify --deep --strict "$signed"
    rm -rf "$APP"
    /usr/bin/ditto "$signed" "$APP"
    /usr/bin/cmp -s "$signed/Contents/MacOS/NeSpat" "$APP/Contents/MacOS/NeSpat"
    clean_finder_metadata "$APP"
)

echo "Готово: $APP"
echo "Проверка без GUI: $APP/Contents/MacOS/NeSpat --print-stats"

if [[ "${1:-}" == "--install" ]]; then
    fail() { printf '%s\n' "$*" >&2; exit 1; }
    require_idle() {
        local procs power session owned
        procs="$(/bin/ps -A -o comm=)" || fail "Не удалось проверить запущенные приложения."
        if /usr/bin/grep -Eq '(^|/)NeSpat[[:space:]]*$' <<< "$procs"; then
            fail "NeSpat запущен. Штатно выключите режим и завершите приложение перед заменой."
        fi
        power="$(/usr/sbin/ioreg -rd1 -c IOPMrootDomain)" || fail "Не удалось проверить состояние сна."
        /usr/bin/grep -Eiq '"SleepDisabled"[[:space:]]*=[[:space:]]*(No|false|0)[[:space:]]*$' <<< "$power" ||
            fail "Сон отключен или состояние не подтверждено. Приложение не заменено."
        session="$HOME/Library/Application Support/NeSpat/session.json"
        if [[ -e "$session" ]]; then
            owned="$(/usr/bin/plutil -extract owned raw -o - "$session")" || fail "Не удалось прочитать состояние сессии."
            [[ "$owned" == "false" || "$owned" == "0" ]] || fail "Сессия удержания сна не завершена."
        fi
    }
    require_idle
    if [[ -e /Applications/NeSpat.app || -L /Applications/NeSpat.app ]]; then
        parent=/Applications
    elif [[ -e "$HOME/Applications/NeSpat.app" || -L "$HOME/Applications/NeSpat.app" || ! -w /Applications ]]; then
        parent="$HOME/Applications"
        mkdir -p "$parent"
    else
        parent=/Applications
    fi
    dest="$parent/NeSpat.app"
    [[ -w "$parent" && ! -L "$dest" ]] || fail "Путь недоступен для безопасной замены: $dest"
    if [[ -e "$dest" ]]; then
        id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$dest/Contents/Info.plist")" || fail "Неизвестный пакет: $dest"
        [[ "$id" == "local.nespat.app" ]] || fail "В $dest находится другое приложение."
    fi

    # Оба перемещения на одном томе; предыдущий пакет остается до конца проверки.
    tmp="$(/usr/bin/mktemp -d "$parent/.nespat-install.XXXXXXXX")"
    staged="$tmp/new.app"
    backup="$tmp/previous.app"
    staged_inode=""
    complete=0
    cleanup() {
        local rc=$? actual
        trap - EXIT INT TERM HUP
        if [[ "$complete" == 0 ]]; then
            if [[ -n "$staged_inode" && -e "$dest" && ! -e "$staged" ]]; then
                actual="$(/usr/bin/stat -f %i "$dest")" || { echo "Проверьте $tmp" >&2; exit 1; }
                [[ "$actual" == "$staged_inode" ]] && /bin/mv "$dest" "$staged" ||
                    { echo "Целевой путь изменился; файлы оставлены в $tmp" >&2; exit 1; }
            fi
            if [[ -e "$backup" ]]; then
                [[ ! -e "$dest" && ! -L "$dest" ]] && /bin/mv "$backup" "$dest" ||
                    { echo "Не удалось вернуть предыдущую копию: $backup" >&2; exit 1; }
            fi
        fi
        /bin/rm -rf "$tmp" || { echo "Не удалось убрать рабочий каталог: $tmp" >&2; exit 1; }
        exit "$rc"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    /usr/bin/ditto "$APP" "$staged"
    clean_finder_metadata "$staged"
    verify_copy() {
        /usr/bin/codesign --verify --deep --strict "$1" &&
            /usr/bin/cmp -s "$APP/Contents/MacOS/NeSpat" "$1/Contents/MacOS/NeSpat"
    }
    verify_copy "$staged" || fail "Подпись или исполняемый файл подготовленной копии не прошли проверку."
    staged_inode="$(/usr/bin/stat -f %i "$staged")"
    require_idle
    if [[ -e "$dest" ]]; then /bin/mv "$dest" "$backup"; fi
    /bin/mv "$staged" "$dest"
    verify_copy "$dest" || fail "Проверка установленной копии не прошла; возвращаю прежнее состояние."
    complete=1
    echo "Установлено: $dest"
fi
