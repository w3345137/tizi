#!/bin/bash
set -euo pipefail

action=${1:-}
uid=${2:-}
[[ "$uid" =~ ^[0-9]+$ ]] && [ "$uid" -gt 0 ] || exit 2

label="local.bin.tizi.helper"
dest="/Library/PrivilegedHelperTools/$label"
plist="/Library/LaunchDaemons/$label.plist"
socket="/var/run/$label.sock"
log="/var/log/$label.log"
src=$(cd "$(dirname "$0")" && pwd)

stop_daemon() {
  /bin/launchctl bootout "system/$label" >/dev/null 2>&1 || true
  /bin/rm -f "$socket"
}

uninstall() {
  if [ -x "$dest/network" ]; then
    "$dest/network" release "$uid"
  fi
  if [ -x "$dest/tun.sh" ]; then
    "$dest/tun.sh" stop "$uid"
  fi
  stop_daemon
  /bin/rm -f "$plist" "$log"
  /bin/rm -rf "$dest"
}

case "$action" in
  uninstall)
    uninstall
    exit 0
    ;;
  install) ;;
  *) exit 2 ;;
esac

for file in tizi-helper network tun.sh mihomo-user geoip.dat geosite.dat Country.mmdb; do
  [ -f "$src/$file" ] || { echo "缺少 $file" >&2; exit 1; }
done

/usr/bin/codesign --verify --strict --deep "$src/../.." || exit 1
(cd "$src" && /usr/bin/shasum -a 256 -c helper.sha256 >/dev/null)
stage=$(/usr/bin/mktemp -d "/Library/PrivilegedHelperTools/.tizi-install.XXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
/bin/mkdir -m 755 "$stage/new"
for file in tizi-helper network tun.sh mihomo-user; do
  /usr/bin/install -m 700 "$src/$file" "$stage/new/$file"
done
for file in geoip.dat geosite.dat Country.mmdb; do
  /usr/bin/install -m 600 "$src/$file" "$stage/new/$file"
done
(cd "$stage/new" && /usr/bin/shasum -a 256 -c "$src/helper.sha256" >/dev/null)
printf '%s\n'  "$uid" > "$stage/new/allowed-uid"
/bin/chmod 600 "$stage/new/allowed-uid"
/usr/sbin/chown -R root:wheel "$stage/new"
cat > "$stage/new.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$dest/tizi-helper</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$log</string>
  <key>StandardErrorPath</key><string>$log</string>
</dict>
</plist>
EOF
/usr/sbin/chown root:wheel "$stage/new.plist"
/bin/chmod 644 "$stage/new.plist"
/usr/bin/plutil -lint "$stage/new.plist" >/dev/null
if [ -f "$plist" ]; then /bin/cp -p "$plist" "$stage/old.plist"; fi
was_running=0
if /bin/launchctl print "system/$label" >/dev/null 2>&1; then was_running=1; fi
legacy="/var/run/local.bin.tizi.tun.$uid.sock"
legacy_stat=""
if [ -S "$legacy" ]; then legacy_stat=$(/usr/bin/stat -f '%i %u %g %Lp' "$legacy"); fi
installed=0
restore_helper() {
  code=$?
  if [ "$code" -ne 0 ]; then
    stop_daemon
    if [ "$installed" = 1 ]; then /bin/rm -rf "$dest"; fi
    if [ -d "$stage/old" ]; then /bin/mv "$stage/old" "$dest"; fi
    if [ -f "$stage/old.plist" ]; then /bin/cp -p "$stage/old.plist" "$plist"; else /bin/rm -f "$plist"; fi
    if [ -n "$legacy_stat" ] && [ -S "$legacy" ]; then
      read -r inode owner group perms <<< "$legacy_stat"
      if [ "$inode" = "$(/usr/bin/stat -f %i "$legacy")" ]; then
        /usr/sbin/chown "$owner:$group" "$legacy"
        /bin/chmod "$perms" "$legacy"
      fi
    fi
    if [ "$was_running" = 1 ]; then /bin/launchctl bootstrap system "$plist"; fi
  fi
  /bin/rm -rf "$stage"
  exit "$code"
}
trap restore_helper EXIT
stop_daemon
if [ -d "$dest" ]; then /bin/mv "$dest" "$stage/old"; fi
/bin/mv "$stage/new" "$dest"
installed=1
/bin/mv "$stage/new.plist" "$plist"
/bin/launchctl bootstrap system "$plist"
for _ in {1..50}; do
  [ -S "$socket" ] && break
  /bin/sleep 0.1
done
/usr/bin/ruby -rsocket -rjson -rtimeout -e '
  Timeout.timeout(10) do
    UNIXSocket.open(ARGV[0]) do |socket|
      socket.write(JSON.generate("command" => "ping"))
      socket.close_write
      reply = JSON.parse(socket.read)
      abort "新版特权助手未就绪" unless reply["ok"] && reply["version"] == "7"
    end
  end
' "$socket"
