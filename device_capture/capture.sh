#!/bin/bash
set -eu
set -o pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
export LC_ALL=C
platform="${1:-}"
action="${2:-}"
serial="${3:-}"
name="${4:-}"
destination="${5:-}"
recorder=(aa start -b com.huawei.hmos.screenrecorder -a com.huawei.hmos.screenrecorder.ServiceExtAbility)

fail() { printf '%s\n' "$*" >&2; exit 1; }

case "$platform" in
  Android)
    driver="${DEVICE_CAPTURE_ADB:-$(command -v adb || true)}"
    if [[ -z "$driver" ]]; then driver="$HOME/Library/Android/sdk/platform-tools/adb"; fi
    selector=-s
    ;;
  HarmonyOS)
    driver="${DEVICE_CAPTURE_HDC:-$(command -v hdc || true)}"
    if [[ -z "$driver" ]]; then
      driver=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc
    fi
    if [[ ! -x "$driver" ]]; then driver="$HOME/Library/Huawei/Sdk/openharmony/toolchains/hdc"; fi
    selector=-t
    ;;
  *) fail '未知设备平台。' ;;
esac
[[ -x "$driver" ]] || fail "找不到 $platform 的调试工具。"

if [[ "$action" == list ]]; then
  if [[ "$platform" == Android ]]; then
    rows=$("$driver" devices -l 2>&1) || fail "$rows"
    printf '%s\n' "$rows" | awk '$2=="device" && $1 !~ /^(emulator-|.*:)/ { model=""; for(i=3;i<=NF;i++) if($i ~ /^model:/) model=substr($i,7); print $1 "\t" model }'
  else
    rows=$("$driver" list targets -v 2>&1) || fail "$rows"
    if printf '%s\n' "$rows" | grep -qi 'connect server failed'; then fail "$rows"; fi
    printf '%s\n' "$rows" | tr -d '\r' | awk 'tolower($2)=="usb" && tolower($3)=="connected" {print $1}'
  fi
  exit
fi

[[ "$serial" =~ ^[a-zA-Z0-9._:-]+$ && "$name" =~ ^[a-zA-Z0-9._-]+\.(png|jpeg|mp4)$ ]] || fail '设备或文件名无效。'
[[ "$destination" == /* ]] || fail '本地保存路径无效。'
temp=$(mktemp -d "${TMPDIR:-/tmp}/device-capture.XXXXXXXX")
trap 'rm -f "$temp/$name"; rmdir "$temp" 2>/dev/null || true' EXIT
run() { "$driver" "$selector" "$serial" "$@"; }
keep() {
  [[ -s "$temp/$name" ]] || fail '没有收到有效的采集文件。'
  mkdir -p "$(dirname "$destination")"
  mv "$temp/$name" "$destination"
}
recorder_call() {
  local output
  output=$(run shell "${recorder[@]}" "$@" 2>&1) || fail "$output"
  if printf '%s\n' "$output" | grep -Eqi 'fail|error' && ! printf '%s\n' "$output" | grep -qi 'successfully'; then fail "$output"; fi
}
extract_path() {
  printf '%s\n' "$1" | tr -d '\r' | awk 'match($0,/\/[^[:space:]"]*\.mp4/) {print substr($0,RSTART,RLENGTH); exit}'
}

case "$platform/$action" in
  Android/screenshot)
    run exec-out screencap -p > "$temp/$name"
    keep ;;
  Android/start)
    remote="/data/local/tmp/$name"
    # Keep the recorder alive when the non-interactive adb shell closes.
    pid=$(run shell -T "
      video='$remote'
      log='$remote.log'
      start_recorder() {
        (trap '' HUP; exec screenrecord \"\$@\" \"\$video\") </dev/null >\"\$log\" 2>&1 &
        child=\$!
        sleep 1
        kill -0 \"\$child\" 2>/dev/null
      }
      if start_recorder; then
        echo \"\$child\"
      elif grep -Eqi 'encoder|codec|configure|display|resolution|size' \"\$log\"; then
        rm -f \"\$video\"
        if start_recorder --size 720x1280 --bit-rate 4000000; then
          echo \"\$child\"
        else
          cat \"\$log\" >&2
          exit 1
        fi
      else
        cat \"\$log\" >&2
        exit 1
      fi" | tr -d '\r') || fail 'Android 录屏未启动。'
    [[ "$pid" =~ ^[0-9]+$ ]] || fail '未取得 Android 录屏进程。'
    printf '%s\n' "$pid" ;;
  Android/stop)
    remote="/data/local/tmp/$name"
    pid="${6:-}"
    [[ "$pid" =~ ^[0-9]+$ ]] || fail 'Android 录屏进程无效。'
    result=$(run shell "if tr '\\000' ' ' < /proc/$pid/cmdline 2>/dev/null | grep -Fq '$remote'; then kill -2 $pid || exit 1; fi; echo stopped")
    [[ "$result" == *stopped* ]] || fail "$result"
    ;;
  Android/export)
    remote="/data/local/tmp/$name"
    for attempt in 1 2 3 4 5; do
      if run pull "$remote" "$temp/$name" && [[ -s "$temp/$name" ]] &&
        /usr/bin/grep -aq 'moov' "$temp/$name"; then
        keep
        run shell rm -f "$remote" "$remote.log" >/dev/null 2>&1 || true
        exit
      fi
      sleep 1
    done
    fail '录屏未完成写入，请重新保存。'
    ;;
  HarmonyOS/screenshot)
    remote="/data/local/tmp/$name"
    info=$(run shell snapshot_display -f "$remote" 2>&1) || fail "$info"
    run file recv "$remote" "$temp/$name"
    keep
    run shell rm -f "$remote" >/dev/null 2>&1 || true ;;
  HarmonyOS/start)
    recorder_call --ps CustomizedFileName "$name" ;;
  HarmonyOS/stop)
    recorder_call ;;
  HarmonyOS/export)
    for attempt in 1 2 3 4 5 6 7 8; do
      for candidate in "$name" "${name%.mp4}"; do
        info=$(run shell mediatool query "$candidate" -u 2>&1 || true)
        uri=$(printf '%s\n' "$info" | tr -d '\r' | awk 'match($0,/file:\/\/media\/[^[:space:]"]+/){print substr($0,RSTART,RLENGTH); exit}')
        remote=''
        if [[ -n "$uri" ]]; then
          copied=$(run shell mediatool recv "$uri" /data/local/tmp 2>&1 || true)
          remote=$(extract_path "$copied")
          [[ "$remote" == /data/local/tmp/* ]] || remote=''
        else
          path=$(extract_path "$info")
          [[ -z "$path" ]] || remote="$path"
        fi
        if [[ -n "$remote" ]] && run file recv "$remote" "$temp/$name" && [[ -s "$temp/$name" ]] &&
          /usr/bin/grep -aq 'moov' "$temp/$name"; then
          keep
          if [[ -n "$uri" ]]; then run shell rm -f "$remote" >/dev/null 2>&1 || true; fi
          exit
        fi
      done
      sleep 1
    done
    fail '未能导出录屏，请确认鸿蒙设备已停止录制并点「重新保存」。'
    ;;
  *) fail '未知采集操作。' ;;
esac
