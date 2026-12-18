#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != Darwin ]]; then
    echo "This LaunchAgent requires macOS." >&2
    exit 1
fi
uid="$(id -u)"
if [[ "$uid" == 0 ]]; then
    echo "Run as the signed-in desktop user, without sudo or root." >&2
    exit 1
fi

label=dev.nexdesk.twinsill.agent
domain="gui/$uid"
agents="$HOME/Library/LaunchAgents"
logs="$HOME/Library/Logs/Twinsill"
installed="$agents/$label.plist"
app=/Applications/Twinsill.app/Contents/MacOS/Twinsill

unload_if_loaded() {
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
        launchctl bootout "$domain/$label"
    fi
}

case "${1:-}" in
    install)
        if [[ ! -x "$app" ]]; then
            echo "Install Twinsill.app in /Applications first." >&2
            exit 1
        fi
        echo "请先关闭邻窗内的「开机自动启动」(SMAppService) 并退出邻窗，避免重复启动。"
        echo "此操作会立即启动邻窗，并在当前用户登录图形桌面后自动启动。"
        source_dir="$(cd "$(dirname "$0")" && pwd)"
        umask 077
        mkdir -p "$agents" "$logs"
        staged="$(mktemp "$agents/.$label.XXXXXX")"
        trap 'rm -f "$staged"' EXIT
        cp "$source_dir/$label.plist" "$staged"
        # Use a plist editor so spaces and XML metacharacters in HOME are safe.
        plutil -replace StandardOutPath -string "$logs/desktop.log" "$staged"
        plutil -replace StandardErrorPath -string "$logs/desktop-error.log" "$staged"
        plutil -lint "$staged"
        unload_if_loaded
        mv -f "$staged" "$installed"
        launchctl bootstrap "$domain" "$installed"
        echo "Installed $label. Check Screen Recording and Accessibility in System Settings."
        ;;
    uninstall)
        unload_if_loaded
        rm -f "$installed"
        echo "Removed $label. User settings and logs were retained."
        ;;
    status)
        launchctl print "$domain/$label"
        ;;
    *)
        echo "Usage: $0 install|uninstall|status" >&2
        exit 2
        ;;
esac
