#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"

LABEL="com.nowaywastaken.csustautologin"
DOMAIN="gui/$(id -u)"
APP_NAME="NetworkAuto"
LEGACY_NAME="CampusAutoLogin"
APP_SOURCE="${APP_SOURCE:-$(pwd)/target/NetworkAuto.app}"
APP_DEST="${APP_DEST:-$HOME/Applications/$APP_NAME.app}"
APP_EXEC="$APP_DEST/Contents/MacOS/$APP_NAME"
DATA_DIR="${DATA_DIR:-$HOME/Library/Application Support/csust-auto-login}"
OLD_PLIST="${OLD_PLIST:-$HOME/Library/LaunchAgents/$LABEL.plist}"
ACTION="${1:-install}"
[[ $# -le 1 ]] || { echo "用法：bash install.sh [install|uninstall|self-test]" >&2; exit 2; }

old_loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
stop_old_service() { old_loaded && launchctl bootout "$DOMAIN/$LABEL" || true; }
app_pids() { ps -axo pid=,command= | awk '{ p=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/,""); if ($0 ~ /\/(NetworkAuto\.app\/Contents\/MacOS\/NetworkAuto|CampusAutoLogin\.app\/Contents\/MacOS\/CampusAutoLogin)$/) print p }'; }
legacy_apps() {
  for app in "$HOME/Applications/$LEGACY_NAME.app" "/Applications/$LEGACY_NAME.app"; do
    [[ -x "$app/Contents/MacOS/$LEGACY_NAME" && "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null)" == "$LABEL" ]] && printf '%s\n' "$app"
  done
}
wait_for_pids() {
  for _ in {1..20}; do
    local alive=false; for pid in $1; do kill -0 "$pid" 2>/dev/null && alive=true; done
    [[ "$alive" == false ]] && return 0; sleep 0.25
  done; return 1
}
quit_app() {
  [[ -x "$APP_EXEC" ]] && "$APP_EXEC" --unregister >/dev/null 2>&1 || true
  while IFS= read -r app; do "$app/Contents/MacOS/$LEGACY_NAME" --unregister >/dev/null 2>&1 || true; done < <(legacy_apps)
  osascript -e "tell application id \"$LABEL\" to quit" >/dev/null 2>&1 || true
  for pid in $1; do kill -TERM "$pid" 2>/dev/null || true; done
}
reopen_installed() {
  if [[ -d "$APP_DEST" ]]; then open "$APP_DEST" >/dev/null 2>&1 || true
  else while IFS= read -r app; do open "$app" >/dev/null 2>&1 || true; done < <(legacy_apps); fi
}
switch_app() {
  rm -rf "$3"
  [[ ! -e "$2" ]] || mv "$2" "$3" || return 1
  if mv "$1" "$2"; then return 0; fi
  rm -rf "$2"; [[ -e "$3" ]] && mv "$3" "$2" || true; return 1
}
run_self_test() {
  local root; root="$(mktemp -d "${TMPDIR:-/tmp}/network-auto-install.XXXXXX")"; trap 'rm -rf "$root"' RETURN
  mkdir -p "$root/destination/Contents" "$root/staged/Contents"
  printf 'old' > "$root/destination/Contents/version"; printf 'new' > "$root/staged/Contents/version"
  switch_app "$root/staged" "$root/destination" "$root/previous"
  [[ "$(<"$root/destination/Contents/version")" == new && "$(<"$root/previous/Contents/version")" == old ]]
  rm -rf "$root/destination"; mkdir -p "$root/destination/Contents"; printf 'old' > "$root/destination/Contents/version"
  if switch_app "$root/missing" "$root/destination" "$root/previous-failed" 2>/dev/null; then
    echo "安装事务 self-test 未捕获 staging 失败。" >&2; return 1
  fi
  [[ "$(<"$root/destination/Contents/version")" == old ]] && echo "install transaction self-test passed"
}

case "$ACTION" in
  self-test) run_self_test; exit 0 ;;
  uninstall)
    stop_old_service; old_pids="$(app_pids)"; quit_app "$old_pids"; wait_for_pids "$old_pids" || true
    rm -rf "$APP_DEST" "$OLD_PLIST"; while IFS= read -r app; do rm -rf "$app"; done < <(legacy_apps)
    echo "已卸载 App 和旧登录启动配置；配置与日志已保留。"; exit 0 ;;
  install) ;;
  *) echo "用法：bash install.sh [install|uninstall|self-test]" >&2; exit 2 ;;
esac

bash build.sh
[[ -x "$APP_SOURCE/Contents/MacOS/$APP_NAME" ]]
install -d -m 700 "$DATA_DIR" "$HOME/Applications"
STAGING_DIR="$(mktemp -d "$DATA_DIR/install.XXXXXX")"
NEW_APP="$STAGING_DIR/new-app"; PREVIOUS_APP="$STAGING_DIR/previous-app"
PREVIOUS_LOADED=false; SWITCH_STARTED=false; STOPPED_APPS=false
old_loaded && PREVIOUS_LOADED=true

cleanup() {
  local result=$?
  if [[ $result -ne 0 && "$SWITCH_STARTED" == true ]]; then
    echo "安装失败，恢复此前的 App 和后台配置..." >&2
    quit_app "$(app_pids)"; wait_for_pids "$(app_pids)" || true
    rm -rf "$APP_DEST"; [[ -d "$PREVIOUS_APP" ]] && mv "$PREVIOUS_APP" "$APP_DEST"
    if [[ -f "$STAGING_DIR/previous.plist" ]]; then
      install -m 600 "$STAGING_DIR/previous.plist" "$OLD_PLIST"
      [[ "$PREVIOUS_LOADED" == true ]] && launchctl bootstrap "$DOMAIN" "$OLD_PLIST" || true
    fi
    reopen_installed
  elif [[ $result -ne 0 && "$STOPPED_APPS" == true ]]; then reopen_installed; fi
  rm -rf "$STAGING_DIR"; return "$result"
}
trap cleanup EXIT

ditto "$APP_SOURCE" "$NEW_APP"
[[ -x "$NEW_APP/Contents/MacOS/$APP_NAME" ]] && codesign --verify --deep --strict "$NEW_APP"
EXPECTED_VERSION="$(plutil -extract CFBundleVersion raw -o - "$NEW_APP/Contents/Info.plist")"
[[ -f "$OLD_PLIST" ]] && cp -p "$OLD_PLIST" "$STAGING_DIR/previous.plist"

stop_old_service; old_pids="$(app_pids)"; STOPPED_APPS=true; quit_app "$old_pids"; wait_for_pids "$old_pids"
if ! switch_app "$NEW_APP" "$APP_DEST" "$PREVIOUS_APP"; then
  echo "无法切换 App，现有安装未改动。" >&2
  [[ "$PREVIOUS_LOADED" == true && -f "$OLD_PLIST" ]] && launchctl bootstrap "$DOMAIN" "$OLD_PLIST" || true; exit 1
fi
SWITCH_STARTED=true

open "$APP_DEST"; new_pid=""
for _ in {1..10}; do
  candidate="$(app_pids | head -n 1)"
  if [[ -n "$candidate" && "$(ps -p "$candidate" -o command= | sed 's/^[[:space:]]*//')" == "$APP_EXEC" && "$(plutil -extract CFBundleVersion raw -o - "$APP_DEST/Contents/Info.plist")" == "$EXPECTED_VERSION" ]]; then
    new_pid="$candidate"; break
  fi
  sleep 0.5
done
[[ -n "$new_pid" ]] || { echo "App 未能启动或版本校验失败，请检查系统日志。" >&2; exit 1; }

rm -f "$OLD_PLIST"; while IFS= read -r app; do rm -rf "$app"; done < <(legacy_apps)
SWITCH_STARTED=false
echo "安装完成（PID ${new_pid}，版本 ${EXPECTED_VERSION}）。配置：菜单栏 → 设置…；卸载：bash install.sh uninstall"
