#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

staging_only=0
if [ "${1:-}" = "--staging" ]; then
  staging_only=1
fi

stage_root="build/staging"
stage_app="$stage_root/梯子.app"
app="$stage_app/Contents"
rm -rf "$stage_app"
mkdir -p "$app/MacOS" "$app/Resources"

# External dependencies are supplied by the builder. Never reuse a live installation.
for file in mihomo-user geoip.dat geosite.dat Country.mmdb; do
  [ -s "Vendor/$file" ] || { echo "缺少 Vendor/$file，请按 README 准备构建依赖。" >&2; exit 1; }
done

app_sources=(
  Sources/Models.swift
  Sources/Theme.swift
  Sources/MihomoClient.swift
  Sources/Controller.swift
  Sources/NetworkCard.swift
  Sources/DashboardView.swift
  Sources/main.swift
)

swiftc -O -parse-as-library "${app_sources[@]}" -o "$app/MacOS/Tizi"
swiftc -O Sources/apex.swift -o "$app/Resources/apex-select"
swiftc -O Sources/network.swift -o "$app/Resources/network"
swiftc -O Sources/helper.swift -o "$app/Resources/tizi-helper"

install -m 755 Sources/install-helper.sh "$app/Resources/install-helper.sh"
install -m 755 Sources/tun.sh "$app/Resources/tun.sh"
cp Sources/health.rb Sources/engine.rb Sources/ranking.rb Sources/apex_rank.rb "$app/Resources/"
install -m 755 Vendor/mihomo-user "$app/Resources/mihomo-user"
for file in geoip.dat geosite.dat Country.mmdb; do
  cp "Vendor/$file" "$app/Resources/"
done

cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.bin.tizi</string>
<key>CFBundleName</key><string>梯子</string>
<key>CFBundleDisplayName</key><string>梯子</string>
<key>CFBundleVersion</key><string>6</string>
<key>CFBundleShortVersionString</key><string>2.2.1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>Tizi</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

sign_identity="${TIZI_SIGN_IDENTITY:-}"
if [ -z "$sign_identity" ]; then
  sign_identity=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:|Developer ID Application:/ { print $2; exit }' || true)
fi
if [ -z "$sign_identity" ]; then
  sign_identity="-"
fi

echo "Signing with identity: $sign_identity"
for bin in "$app/Resources/tizi-helper" "$app/Resources/network" "$app/Resources/apex-select" "$app/Resources/mihomo-user"; do
  codesign --force -s "$sign_identity" "$bin"
done
(cd "$app/Resources" && /usr/bin/shasum -a 256 tizi-helper network tun.sh mihomo-user geoip.dat geosite.dat Country.mmdb > helper.sha256)
codesign --force -s "$sign_identity" "$stage_app"

if [ "$staging_only" -eq 1 ]; then
  echo "Staging build ready: $stage_app"
  exit 0
fi

target_app="build/梯子.app"
backup_app="build/.梯子.app.old"
rm -rf "$backup_app"
if [ -d "$target_app" ]; then
  mv "$target_app" "$backup_app"
fi
mv "$stage_app" "$target_app"
rm -rf "$backup_app" "$stage_root"
echo "Build ready: $target_app"
