#!/bin/zsh
# 編譯 App，第一次會先執行 setup.sh
set -euo pipefail
cd "${0:A:h}"
[[ -f build/engine/liblocalvqe.dylib ]] || ./setup.sh
name="${1:-只留人聲.app}"
app="$name/Contents"
rm -rf "$name"
mkdir -p $app/{MacOS,Frameworks,Resources}
cp build/engine/liblocalvqe.dylib $app/Frameworks/
cp models/localvqe-v1.4-aec-200K-f32.gguf $app/Resources/masked.gguf
cp models/localvqe-v1.4-aec-2.7K-f32.gguf $app/Resources/linear.gguf
[[ -f build/AppIcon.icns ]] || { swift icon.swift build/AppIcon.iconset && iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns; }
cp build/AppIcon.icns $app/Resources/
cp vendor/LocalVQE/LICENSE $app/Resources/LocalVQE-LICENSE
cp vendor/LocalVQE/ggml/vendor/ggml/LICENSE $app/Resources/ggml-LICENSE
install_name_tool -id @rpath/liblocalvqe.dylib $app/Frameworks/liblocalvqe.dylib
cat > $app/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.voice-only</string>
<key>CFBundleName</key><string>只留人聲</string>
<key>CFBundleExecutable</key><string>voice-only</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>2.3</string>
<key>LSMinimumSystemVersion</key><string>14.4</string>
<key>LSUIElement</key><true/>
<key>NSMicrophoneUsageDescription</key><string>收你的聲音，去掉喇叭聲後交給 Discord。聲音只在這台 Mac 上處理。</string>
<key>NSAudioCaptureUsageDescription</key><string>要知道電腦正在播放什麼，才能從麥克風裡扣掉。聲音只在這台 Mac 上處理。</string>
</dict></plist>
PLIST
swiftc -O -target arm64-apple-macosx14.4 -import-objc-header vendor/LocalVQE/ggml/localvqe_api.h Sources/*.swift \
  -L $app/Frameworks -llocalvqe -Xlinker -rpath -Xlinker @executable_path/../Frameworks -o $app/MacOS/voice-only
codesign --force --sign - $app/Frameworks/liblocalvqe.dylib
codesign --force --sign - "$name"
