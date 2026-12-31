#!/bin/zsh
# 編譯並執行測試，截圖放在 test/shots
set -euo pipefail
cd "${0:A:h}"
[[ -f build/engine/liblocalvqe.dylib ]] || ./setup.sh
mkdir -p test/data test/shots
if [[ ! -f test/data/voice48.wav ]]; then
  say -v Meijia -o test/data/near.wav --data-format=LEI16@48000 "大家好，我現在一邊放音樂一邊講話，你們聽得到我的聲音嗎？等一下我們要開始玩遊戲，記得先把麥克風打開。"
  say -v Samantha -o test/data/far.wav --data-format=LEI16@48000 "Welcome back to the channel. Today we are looking at something completely different, so stay with me until the end of the video."
  uvx --with numpy python test/make_audio.py
fi
swiftc -O -D SNAPSHOT -target arm64-apple-macosx14.4 -import-objc-header vendor/LocalVQE/ggml/localvqe_api.h \
  Sources/{Engine,Route,Samples,AppModel,Views}.swift test/main.swift \
  -L build/engine -llocalvqe -Xlinker -rpath -Xlinker $PWD/build/engine -o build/test
build/test
