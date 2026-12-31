#!/bin/zsh
# 編譯並執行測試，截圖放在 test/shots
set -euo pipefail
cd "${0:A:h}"
[[ -f build/engine/liblocalvqe.dylib && -f models/isolator/step.onnx ]] || ./setup.sh
mkdir -p test/data test/shots
if [[ ! -f test/data/other48.wav ]]; then
  say -v Meijia -o test/data/near.wav --data-format=LEI16@48000 "大家好，我現在一邊放音樂一邊講話，你們聽得到我的聲音嗎？等一下我們要開始玩遊戲，記得先把麥克風打開。"
  say -v Samantha -o test/data/far.wav --data-format=LEI16@48000 "Welcome back to the channel. Today we are looking at something completely different, so stay with me until the end of the video."
  say -v Daniel -o test/data/other.wav --data-format=LEI16@48000 "Today I will show you three simple tricks that nobody talks about, so stay until the very end, and do not forget to like and subscribe."
  uvx --with numpy python test/make_audio.py
fi
clang++ -std=c++17 -O2 -Wall -Wextra -c -target arm64-apple-macosx14.4 -isystem vendor/onnxruntime/include Sources/Isolator.cpp -o build/Isolator.o
swiftc -O -D SNAPSHOT -target arm64-apple-macosx14.4 -import-objc-header Sources/Bridge.h build/Isolator.o \
  Sources/{Engine,Route,Samples,AppModel,Views}.swift test/main.swift \
  -L build/engine -llocalvqe -Xlinker -rpath -Xlinker $PWD/build/engine \
  -L vendor/onnxruntime/lib -lonnxruntime -lc++ -Xlinker -rpath -Xlinker $PWD/vendor/onnxruntime/lib -o build/test
build/test
