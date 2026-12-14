#!/bin/bash
# Полное удаление: сначала сон (если сессия наша), потом сторож, права, приложение, файлы.
# Если сон не удалось вернуть — дальше не трогаем (иначе можно остаться без сна и без прав).
set -euo pipefail

FORCE_SLEEP=0
[[ "${1:-}" == "--force-sleep" ]] && FORCE_SLEEP=1

SESSION="$HOME/Library/Application Support/NeSpat/session.json"
OWNED=0
if [[ -f "$SESSION" ]] && grep -q '"owned":true' "$SESSION" 2>/dev/null; then OWNED=1; fi

# 0 = обычный сон, 1 = сон выключен, 2 = статус не прочитался
sleep_status() {
    local out
    out="$(/usr/sbin/ioreg -n IOPMrootDomain -r -d 1 2>/dev/null || true)"
    if [[ -z "$out" ]]; then
        return 2
    fi
    if printf '%s\n' "$out" | /usr/bin/grep -Eqi '"SleepDisabled"[[:space:]]*=[[:space:]]*(Yes|true|1)'; then
        return 1
    fi
    if printf '%s\n' "$out" | /usr/bin/grep -Eqi '"SleepDisabled"[[:space:]]*=[[:space:]]*(No|false|0)'; then
        return 0
    fi
    return 2
}

echo "== Сон =="
if [[ $OWNED == 1 || $FORCE_SLEEP == 1 ]]; then
    if sudo -n /usr/bin/pmset -a disablesleep 0 2>/dev/null \
        || sudo /usr/bin/pmset -a disablesleep 0; then
        set +e
        sleep_status
        st=$?
        set -e
        if [[ $st -eq 0 ]]; then
            echo "сон возвращен"
        elif [[ $st -eq 1 ]]; then
            echo "Команда прошла, но сон все еще выключен. Удаление остановлено."
            echo "Проверьте: sudo /usr/bin/pmset -a disablesleep 0"
            if [[ $FORCE_SLEEP == 1 ]]; then
                echo "Потом снова: $0 --force-sleep"
            else
                echo "Потом снова: $0"
            fi
            exit 1
        else
            echo "Не удалось подтвердить статус сна. Удаление остановлено."
            echo "Проверьте вручную: sudo /usr/bin/pmset -a disablesleep 0"
            if [[ $FORCE_SLEEP == 1 ]]; then
                echo "Потом снова: $0 --force-sleep"
            else
                echo "Потом снова: $0"
            fi
            exit 1
        fi
    else
        echo "Не удалось вернуть обычный сон. Удаление остановлено."
        echo "Верните сон вручную: sudo /usr/bin/pmset -a disablesleep 0"
        if [[ $FORCE_SLEEP == 1 ]]; then
            echo "Потом снова: $0 --force-sleep"
        else
            echo "Потом снова: $0"
        fi
        exit 1
    fi
else
    echo "сессия не наша — флаг сна не трогаем (снять вручную: sudo /usr/bin/pmset -a disablesleep 0)"
fi

echo "== Сторож =="
launchctl bootout "gui/$(id -u)/local.nespat.watchdog" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/local.nespat.watchdog.plist"

echo "== Правило sudoers =="
if [[ -f /etc/sudoers.d/ne-spat ]]; then
    sudo rm -f /etc/sudoers.d/ne-spat
    echo "удалено /etc/sudoers.d/ne-spat"
else
    echo "нет (пароль вводится в системном диалоге)"
fi

echo "== Приложение =="
rm -rf "/Applications/NeSpat.app"
rm -rf "$HOME/Applications/NeSpat.app"
# Сборочная копия — чтобы Spotlight не дублировал
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
rm -rf "$SCRIPT_DIR/../build/NeSpat.app"

echo "== Файлы =="
rm -rf "$HOME/Library/Application Support/NeSpat"
rm -rf "$HOME/Library/Logs/NeSpat"

echo "Готово."
