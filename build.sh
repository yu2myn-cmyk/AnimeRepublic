#!/usr/bin/env bash
# 一键构建动漫共和国 未签名 IPA（macOS + Xcode 15/16，无需开发者账号）
set -euo pipefail
cd "$(dirname "$0")"

APP="AnimeRepublic"
OUT="AnimeRepublic-unsigned.ipa"
BUILD="build"

rm -rf "$BUILD" "$OUT"
mkdir -p "$BUILD" Vendor

if [ ! -d Vendor/MobileVLCKit.xcframework ]; then
  echo "==> 下载 MobileVLCKit XCFramework"
  curl -fL --retry 2 "https://instaply-public-libs.s3.eu-west-1.amazonaws.com/ios/MobileVLCKit.xcframework.zip" -o "$BUILD/MobileVLCKit.xcframework.zip"
  unzip -q "$BUILD/MobileVLCKit.xcframework.zip" -d "$BUILD/vlc-unzip"
  VLC_XC=$(find "$BUILD/vlc-unzip" -maxdepth 3 -name "MobileVLCKit.xcframework" -type d | head -1)
  if [ -z "$VLC_XC" ]; then
    echo "!! 未找到解压后的 MobileVLCKit.xcframework"
    exit 1
  fi
  rm -rf Vendor/MobileVLCKit.xcframework
  cp -R "$VLC_XC" Vendor/MobileVLCKit.xcframework
fi

echo "==> 编译 (Release, arm64, iPhone+iPad, 不签名)"
xcodebuild \
  -project "$APP.xcodeproj" \
  -target "$APP" \
  -configuration Release \
  -sdk iphoneos \
  -arch arm64 \
  SYMROOT="$BUILD" \
  TARGETED_DEVICE_FAMILY="1,2" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP_PATH="$BUILD/Release-iphoneos/$APP.app"
if [ ! -d "$APP_PATH" ]; then
  echo "!! 没找到产物 $APP_PATH"
  exit 1
fi

echo "==> 强制写入 iPad 支持（UIDeviceFamily 1,2 + iPad 四方向）"
python3 - "$APP_PATH/Info.plist" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    d = plistlib.load(f)
d["UIDeviceFamily"] = [1, 2]
ori = ["UIInterfaceOrientationPortrait",
       "UIInterfaceOrientationPortraitUpsideDown",
       "UIInterfaceOrientationLandscapeLeft",
       "UIInterfaceOrientationLandscapeRight"]
d["UISupportedInterfaceOrientations~ipad"] = ori
d.setdefault("UISupportedInterfaceOrientations", ori[:1] + ori[2:])
d.pop("UIRequiresFullScreen", None)
with open(p, "wb") as f:
    plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
print("Info.plist 已写入 UIDeviceFamily =", d["UIDeviceFamily"])
PY

python3 - "$APP_PATH/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    d = plistlib.load(f)
print("校验:", d.get("UIDeviceFamily"), d.get("UISupportedInterfaceOrientations~ipad"))
PY

mkdir -p "$BUILD/ipa/Payload"
cp -R "$APP_PATH" "$BUILD/ipa/Payload/"
rm -rf "$BUILD/ipa/Payload/$APP.app/_CodeSignature"

echo "==> 打包"
(cd "$BUILD/ipa" && zip -qry "$(cd ../.. && pwd)/$OUT" Payload)

SIZE=$(du -h "$OUT" | cut -f1)
echo "==> 完成：$(pwd)/$OUT ($SIZE)"
