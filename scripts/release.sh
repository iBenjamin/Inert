#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:?Usage: release.sh <version>}"

# 确保工作区干净
if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
    echo "Error: working tree not clean. Commit or stash first."
    exit 1
fi

# 更新版本号
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" \
    "$ROOT/macos/InertApp/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" \
    "$ROOT/macos/InertApp/Info.plist"

# 提交版本号变更
git -C "$ROOT" add macos/InertApp/Info.plist
git -C "$ROOT" commit -m "bump version to $VERSION"

# 构建
"$ROOT/build.sh"

# 打包（tar 保留符号链接）
ARCHIVE="Inert-${VERSION}.tar.gz"
cd "$ROOT/build" && tar -czf "$ARCHIVE" Inert.app && cd "$ROOT"

# EdDSA 签名
SIGN_OUTPUT=$("$ROOT/vendor/Sparkle/bin/sign_update" "$ROOT/build/$ARCHIVE")
ED_SIG=$(echo "$SIGN_OUTPUT" | grep -o 'sparkle:edSignature="[^"]*"' | cut -d'"' -f2)
LENGTH=$(echo "$SIGN_OUTPUT" | grep -o 'length="[^"]*"' | cut -d'"' -f2)

# 生成 appcast.xml
DOWNLOAD_URL="https://github.com/iBenjamin/Inert/releases/download/v${VERSION}/${ARCHIVE}"

cat > "$ROOT/build/appcast.xml" << EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Inert Updates</title>
    <item>
      <title>Version ${VERSION}</title>
      <pubDate>$(date -R)</pubDate>
      <sparkle:version>${VERSION}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <enclosure url="${DOWNLOAD_URL}"
                 sparkle:edSignature="${ED_SIG}"
                 length="${LENGTH}"
                 type="application/octet-stream" />
    </item>
  </channel>
</rss>
EOF

# Git tag + push
git -C "$ROOT" tag "v${VERSION}"
git -C "$ROOT" push origin main
git -C "$ROOT" push origin "v${VERSION}"

# GitHub Release
gh release create "v${VERSION}" \
    "$ROOT/build/$ARCHIVE" \
    "$ROOT/build/appcast.xml" \
    --repo iBenjamin/Inert \
    --title "v${VERSION}" \
    --notes "Inert ${VERSION}"

echo ""
echo "==> Release v${VERSION} published!"
echo "    https://github.com/iBenjamin/Inert/releases/tag/v${VERSION}"
