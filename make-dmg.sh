#!/bin/zsh
# 다른 맥에 설치할 수 있는 dist/SSHDrive.dmg를 만든다 (Apple Silicon + Intel).
set -e
cd "${0:A:h}"
WORK=$(mktemp -d)
LS=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
BUILT="$WORK/dd/Build/Products/Release/SSHDrive.app"
# 빌드 사본이 이 맥의 Finder 확장으로 등록되어 남지 않게 끝날 때 정리한다.
trap '$LS -u "$BUILT" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

xcodebuild -project SSHDrive.xcodeproj -scheme SSHDrive -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$WORK/dd" ONLY_ACTIVE_ARCH=NO ARCHS="arm64 x86_64" -quiet build

mkdir "$WORK/dmg"
# Finder 사이드바의 이름은 앱 파일 이름을 따른다.
ditto "$BUILT" "$WORK/dmg/RS.app"
codesign --verify --deep --strict "$WORK/dmg/RS.app"
ln -s /Applications "$WORK/dmg/Applications"
cat > "$WORK/dmg/설치 방법.txt" <<'EOF'
SSHDrive 설치 (macOS 15 이상)

0. 예전에 SSHDrive라는 이름으로 설치했다면 먼저 종료하고 응용 프로그램 폴더에서 SSHDrive를 지웁니다.
1. RS를 옆의 Applications 폴더로 드래그합니다.
2. 응용 프로그램 폴더에서 RS를 실행합니다. (이 창에서 바로 실행하지 마세요)
3. 차단된다는 창이 뜨면 닫고,
   시스템 설정 > 개인정보 보호 및 보안 > "그래도 열기"를 누릅니다.
4. 메뉴 막대의 외장 디스크 아이콘 > 서버 관리... > 새 서버에서 서버를 등록합니다.
5. "Finder에서 열기"를 누르고, Finder에 "활성화" 버튼이 보이면 누릅니다.

새 버전으로 바꿀 때는 메뉴에서 앱을 종료한 뒤 1번부터 다시 합니다.
등록한 서버는 그대로 유지됩니다.
EOF
mkdir -p dist
rm -f dist/SSHDrive.dmg
hdiutil create -volname SSHDrive -srcfolder "$WORK/dmg" -format UDZO -fs HFS+ -quiet dist/SSHDrive.dmg
echo "완료: $PWD/dist/SSHDrive.dmg"
