#!/bin/zsh
# SSHDrive를 빌드해서 /Applications/RS.app으로 설치하고 실행한다.
# Finder 사이드바의 이름은 앱 파일 이름을 따르므로 파일 이름을 RS.app으로 둔다.
set -e
cd "${0:A:h}"
DD="$HOME/Library/Developer/Xcode/DerivedData/SSHDrive-install"
APP=/Applications/RS.app
OLD=/Applications/SSHDrive.app
LS=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

xcodebuild -project SSHDrive.xcodeproj -scheme SSHDrive -configuration Release -derivedDataPath "$DD" -quiet build
osascript -e 'tell application id "local.sshdrive" to quit' >/dev/null 2>&1 || true
sleep 2
BUILT="$DD/Build/Products/Release/SSHDrive.app"
rm -rf "$APP"
# 이전 이름으로 설치된 앱이 있으면 지운다.
if [[ "$(plutil -extract CFBundleIdentifier raw "$OLD/Contents/Info.plist" 2>/dev/null)" == local.sshdrive ]]; then
  $LS -u "$OLD" >/dev/null 2>&1 || true
  rm -rf "$OLD"
fi
ditto "$BUILT" "$APP"
# Finder 확장이 빌드 폴더의 사본이 아니라 설치된 앱의 것으로 등록되게 한다.
$LS -u "$BUILT" >/dev/null 2>&1 || true
rm -rf "$BUILT"
$LS -f "$APP"
open "$APP"
echo "설치 완료: $APP"
