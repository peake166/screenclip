#!/bin/zsh
set -eu
cd "${0:A:h}"
rm -rf .build/App
mkdir -p .build/App/Contents/MacOS .build/App/Contents/Resources .build/AppIcon.iconset
if [[ "${SCREENCLIP_UNIVERSAL:-0}" == "1" ]]; then
  screenclip_architectures=(arm64 x86_64)
else
  screenclip_architectures=("$(uname -m)")
fi

screenclip_remote_enabled=0
if [[ "${SCREENCLIP_REMOTE:-0}" == "1" ]]; then
  screenclip_remote_enabled=1
fi

screenclip_binaries=()
for screenclip_arch in "${screenclip_architectures[@]}"; do
  screenclip_binary=".build/ScreenClip-${screenclip_arch}"
  if [[ "$screenclip_remote_enabled" == "1" ]]; then
    xcrun swiftc -O -swift-version 5 -target "${screenclip_arch}-apple-macos14.0" \
      -DSCREENCLIP_REMOTE \
      -file-prefix-map "$PWD=." -debug-prefix-map "$PWD=." \
      -framework AppKit -framework ScreenCaptureKit -framework Carbon -framework SwiftUI -framework Translation -framework Vision -framework NaturalLanguage -framework Security -framework ServiceManagement -framework IOKit -framework CoreAudio -framework Speech \
      Sources/*.swift RemoteControl/HostSources/*.swift -o "$screenclip_binary"
  else
    xcrun swiftc -O -swift-version 5 -target "${screenclip_arch}-apple-macos14.0" \
      -file-prefix-map "$PWD=." -debug-prefix-map "$PWD=." \
      -framework AppKit -framework ScreenCaptureKit -framework Carbon -framework SwiftUI -framework Translation -framework Vision -framework NaturalLanguage -framework Security -framework ServiceManagement -framework IOKit -framework CoreAudio \
      Sources/*.swift -o "$screenclip_binary"
  fi
  screenclip_binaries+=("$screenclip_binary")
done
xcrun lipo -create "${screenclip_binaries[@]}" -output .build/App/Contents/MacOS/ScreenClip

if [[ "$screenclip_remote_enabled" == "1" ]]; then
  mkdir -p .build/App/Contents/Helpers
  cat > .build/HelperInfo.plist <<'HELPER_PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.local.screenclip.remote-helper</string>
<key>NSSpeechRecognitionUsageDescription</key><string>用于将手机远程语音音频在本机离线转写为中文并直接输入到焦点文本框。</string>
</dict></plist>
HELPER_PLIST
  plutil -lint .build/HelperInfo.plist
  helper_binaries=()
  for screenclip_arch in "${screenclip_architectures[@]}"; do
    bridge_obj=".build/VirtualDisplayBridge-${screenclip_arch}.o"
    helper_binary=".build/ScreenClipRemoteHelper-${screenclip_arch}"
    xcrun clang -O2 -fobjc-arc -arch "${screenclip_arch}" -mmacosx-version-min=14.0 \
      -c RemoteControl/Helper/VirtualDisplayBridge.m -o "$bridge_obj"
    xcrun swiftc -O -swift-version 5 -target "${screenclip_arch}-apple-macos14.0" \
      -file-prefix-map "$PWD=." -debug-prefix-map "$PWD=." \
      -import-objc-header RemoteControl/Helper/VirtualDisplayBridge.h \
      -framework AppKit -framework ApplicationServices -framework AVFoundation -framework CoreGraphics -framework IOKit -framework Network -framework Security -framework Speech \
      -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker .build/HelperInfo.plist \
      RemoteControl/Helper/*.swift "$bridge_obj" -o "$helper_binary"
    helper_binaries+=("$helper_binary")
  done
  xcrun lipo -create "${helper_binaries[@]}" -output .build/App/Contents/Helpers/ScreenClipRemoteHelper
  chmod +x .build/App/Contents/Helpers/ScreenClipRemoteHelper
fi

for icon_size in 16 32 128 256 512; do
  sips -z "$icon_size" "$icon_size" Assets/AppIcon-Blue.png --out ".build/AppIcon.iconset/icon_${icon_size}x${icon_size}.png" >/dev/null
  icon_retina=$((icon_size * 2))
  sips -z "$icon_retina" "$icon_retina" Assets/AppIcon-Blue.png --out ".build/AppIcon.iconset/icon_${icon_size}x${icon_size}@2x.png" >/dev/null
done
iconutil -c icns .build/AppIcon.iconset -o .build/App/Contents/Resources/AppIcon.icns
ditto Resources/ThirdPartyLicenses .build/App/Contents/Resources/ThirdPartyLicenses
cp LICENSE NOTICE.md .build/App/Contents/Resources/
cat > .build/App/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ScreenClip</string>
<key>CFBundleIdentifier</key><string>com.local.screenclip</string>
<key>CFBundleName</key><string>截图助手</string>
<key>CFBundleDisplayName</key><string>截图助手</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.12.0</string>
<key>CFBundleVersion</key><string>32</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
if [[ "$screenclip_remote_enabled" == "1" ]]; then
  plutil -insert NSSpeechRecognitionUsageDescription -string '用于将手机远程语音音频在本机离线转写为中文并直接输入到焦点文本框。' .build/App/Contents/Info.plist
fi
plutil -lint .build/App/Contents/Info.plist
screenclip_identity="${SCREENCLIP_SIGN_IDENTITY:-}"
if [[ -z "$screenclip_identity" ]]; then
  screenclip_identity=$(security find-identity -v -p codesigning | sed -nE '/"(Apple Development|Developer ID Application):/s/^[[:space:]]*[0-9]+\) ([A-F0-9]{40}).*/\1/p' | head -n 1)
fi
if [[ -z "$screenclip_identity" ]]; then
  print -u2 "No development signing identity found; ad hoc builds require new screen permission after updates."
  screenclip_identity="-"
fi
if [[ "$screenclip_remote_enabled" == "1" ]]; then
  # 严格按由内向外顺序执行 Hardened Runtime 签名：ScreenClipRemoteHelper -> .app
  codesign --force --options runtime --timestamp=none --sign "$screenclip_identity" .build/App/Contents/Helpers/ScreenClipRemoteHelper
fi
codesign --force --options runtime --timestamp=none --sign "$screenclip_identity" .build/App
destination="${1:-dist/截图助手.app}"
rm -rf "$destination"
ditto .build/App "$destination"
codesign --verify --deep --strict "$destination"
