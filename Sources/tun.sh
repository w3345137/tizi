#!/bin/bash
set -euo pipefail
umask 077
action=$1
uid=$2
[[ "$uid" =~ ^[0-9]+$ ]] && [ "$uid" -gt 0 ] || exit 2
label="local.bin.tizi.tun.$uid"
base="/Library/Application Support/local.bin.tizi/$uid/tun"
legacy="/var/run/local.bin.tizi.tun.$uid.sock"
private="$base/control.sock"
resources=$(cd "$(dirname "$0")" && pwd)

running() { /bin/launchctl print "system/$label" >/dev/null 2>&1; }
has_ipv6_listener() {
  /usr/bin/ruby -rjson -e 'exit(Array(JSON.parse(File.read(ARGV[0]))["listeners"]).any? { |l| l["name"] == "tizi-ipv6" } ? 0 : 1)' "$1"
}
ipv6_ready() {
  if has_ipv6_listener "$1"; then
    /sbin/ifconfig utun479 2>/dev/null | /usr/bin/grep -q 'inet6 fdfe:dcba:9876::1 ' &&
      /sbin/route -n get -inet6 2001:db8::1 2>/dev/null | /usr/bin/grep -Eq 'interface: utun479$'
  else
    ! /sbin/ifconfig utun479 >/dev/null 2>&1 &&
      ! /sbin/route -n get -inet6 2001:db8::1 2>/dev/null | /usr/bin/grep -Eq 'interface: utun479$'
  fi
}
entries_ready() {
  /sbin/ifconfig utun478 2>/dev/null | /usr/bin/grep -q 'inet ' &&
    /sbin/route -n get -inet 192.0.2.1 2>/dev/null | /usr/bin/grep -Eq 'interface: utun478$' &&
    ipv6_ready "$1"
}
wait_entries_ready() {
  for _ in {1..25}; do
    if entries_ready "$1"; then return 0; fi
    /bin/sleep 0.1
  done
  return 1
}
stop() {
  if running; then /bin/launchctl bootout "system/$label" || return 1; fi
  for _ in {1..30}; do
    if ! /sbin/ifconfig utun478 >/dev/null 2>&1; then
      /bin/rm -f "$private" "$legacy"
      return 0
    fi
    /bin/sleep 0.1
  done
  return 1
}

if [ "$action" = stop ]; then stop; exit; fi
/bin/mkdir -p "$base"
/bin/chmod 700 "$base"
stage=$(/usr/bin/mktemp -d "$base/build.XXXXXX")
trap '/bin/rm -rf "$stage"' EXIT

if [[ "$action" == reload || "$action" == geo || "$action" == rollback ]]; then
  running || { echo 'TUN 服务未运行' >&2; exit 1; }
  sock="$private"
  if [ ! -S "$sock" ]; then sock="$legacy"; fi
  [ -S "$sock" ] || { echo 'TUN 控制通道不可用' >&2; exit 1; }
  cfg="$base/current/config.json"
  reload_current() {
    /usr/bin/curl -qfsS --max-time 25 --noproxy '*' --unix-socket "$sock" -X PUT \
      -H 'Content-Type: application/json' --data-binary "{\"path\":\"$cfg\"}" 'http://localhost/configs?force=true'
  }
  if [ "$action" = geo ]; then
    # Only the core's built-in updater downloads resources. No caller file path
    # or URL crosses the helper boundary.
    files=(geoip.dat geosite.dat Country.mmdb)
    expected=("$3" "$4" "$5")
    for file in "${files[@]}"; do /bin/cp "$base/current/$file" "$stage/$file"; done
    verify_geo() {
      for i in 0 1 2; do
        actual=$(/usr/bin/shasum -a 256 "$base/current/${files[$i]}" | /usr/bin/awk '{print $1}')
        [ "$actual" = "${expected[$i]}" ] || return 1
      done
    }
    if /usr/bin/curl -qfsS --max-time 100 --noproxy '*' --unix-socket "$sock" -X POST http://localhost/configs/geo &&
       verify_geo && reload_current && wait_entries_ready "$cfg"; then exit 0; fi
    for file in "${files[@]}"; do /bin/mv "$stage/$file" "$base/current/$file"; done
    reload_current && wait_entries_ready "$cfg" || { echo 'Geo 恢复未完成' >&2; exit 1; }
    exit 1
  fi
  candidate=${3:-"$base/previous-config.json"}
  if has_ipv6_listener "$candidate" && ! has_ipv6_listener "$cfg" && /sbin/ifconfig utun479 >/dev/null 2>&1; then
    echo 'IPv6 TUN 设备 utun479 已被占用' >&2
    exit 1
  fi
  /usr/bin/install -m 600 "$candidate" "$stage/new"
  /bin/cp "$cfg" "$stage/original"
  /bin/mv "$stage/new" "$cfg"
  if reload_current && wait_entries_ready "$cfg" && /bin/mv "$stage/original" "$base/previous-config.json"; then exit 0; fi
  /bin/mv "$stage/original" "$cfg"
  reload_current && wait_entries_ready "$cfg" || { echo 'TUN 热更新失败，旧配置恢复失败' >&2; exit 1; }
  echo 'TUN 热更新失败，已恢复旧配置' >&2
  exit 1
fi

[ "$action" = start ] || exit 2
if running || /sbin/ifconfig utun478 >/dev/null 2>&1 || { has_ipv6_listener "$3" && /sbin/ifconfig utun479 >/dev/null 2>&1; }; then
  echo 'TUN 已在运行或设备被占用' >&2
  exit 1
fi
/bin/mkdir "$stage/new"
/usr/bin/install -m 700 "$resources/mihomo-user" "$stage/new/mihomo-tun"
/usr/bin/install -m 600 "$3" "$stage/new/config.json"
for file in geoip.dat geosite.dat Country.mmdb; do
  src="$resources/$file"
  if [ -s "$base/current/$file" ]; then src="$base/current/$file"; fi
  /usr/bin/install -m 600 "$src" "$stage/new/$file"
done
"$stage/new/mihomo-tun" -t -d "$stage/new" -f "$stage/new/config.json" >/dev/null
cat > "$stage/service.plist" <<EOF
<plist version="1.0"><dict><key>Label</key><string>$label</string><key>ProgramArguments</key><array><string>$base/current/mihomo-tun</string><string>-d</string><string>$base/current</string><string>-f</string><string>$base/current/config.json</string></array><key>RunAtLoad</key><true/></dict></plist>
EOF
rollback_start() {
  code=$?
  if [ "$code" -ne 0 ]; then
    if ! stop; then
      echo "无法停止未就绪的 TUN，恢复文件保留在 $stage" >&2
      exit 1
    fi
    if [ -d "$stage/previous" ]; then
      /bin/rm -rf "$base/current"
      /bin/mv "$stage/previous" "$base/current"
    fi
  fi
  /bin/rm -rf "$stage"
  exit "$code"
}
trap rollback_start EXIT
if [ -d "$base/current" ]; then /bin/mv "$base/current" "$stage/previous"; fi
/bin/mv "$stage/new" "$base/current"
/bin/mv "$stage/service.plist" "$base/service.plist"
/bin/launchctl bootstrap system "$base/service.plist"
for _ in {1..50}; do
  if [ -S "$private" ] && /sbin/ifconfig utun478 2>/dev/null | /usr/bin/grep -q 'inet ' && entries_ready "$base/current/config.json"; then
    /usr/bin/curl -qfsS --max-time 3 --noproxy '*' --unix-socket "$private" http://localhost/version >/dev/null
    /usr/bin/curl -qfsS --max-time 12 --noproxy '*' -o /dev/null https://example.com/
    exit 0
  fi
  /bin/sleep 0.1
done
echo 'TUN 设备或受限控制通道未就绪。' >&2
exit 1
