#!/bin/zsh
# 編譯並換掉「應用程式」裡的版本。簽章會變，所以要重設並重新允許兩個權限。
set -euo pipefail
cd "${0:A:h}"
./build.sh build/next.app
codesign --verify --deep --strict build/next.app
pkill -f "只留人聲.app/Contents/MacOS/voice-only" || true
while pgrep -qf "只留人聲.app/Contents/MacOS/voice-only"; do sleep 0.2; done
rm -rf /Applications/只留人聲.app
mv build/next.app /Applications/只留人聲.app
tccutil reset Microphone local.voice-only || true   # 從沒允許過時會失敗
tccutil reset AudioCapture local.voice-only || true   # 從沒允許過時會失敗
open /Applications/只留人聲.app
