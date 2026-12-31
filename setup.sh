#!/bin/zsh
# 下載固定版本的模型與執行環境，並編譯推論引擎
set -euo pipefail
cd "${0:A:h}"
commit=cf5bac96b3b1b49d6b0ca2ca2d75534785fc038c

[[ -d vendor/LocalVQE ]] || git clone --quiet --filter=blob:none --no-checkout https://github.com/localai-org/LocalVQE.git vendor/LocalVQE
git -C vendor/LocalVQE checkout --quiet $commit
git -C vendor/LocalVQE submodule --quiet update --init --depth 1 ggml/vendor/ggml

mkdir -p models
while read -r hash name; do
  [[ -f models/$name ]] || curl -fL --progress-bar -o models/$name "https://huggingface.co/LocalAI-io/LocalVQE/resolve/main/$name"
  echo "$hash  models/$name" | shasum -a 256 -c
done <<'MODELS'
b6e43138588a83bfe903ab5e143b4020b91c1e1629f5a575ac5855ff0003c731 localvqe-v1.4-aec-200K-f32.gguf
d79f824f6ee6f58b2a7108d1df90db51c42c15a7400a5addbd3be9972ba657a4 localvqe-v1.4-aec-2.7K-f32.gguf
MODELS

# 只留本人聲音的模型
mkdir -p models/isolator
while read -r hash name file; do
  [[ -f models/isolator/$name ]] || curl -fL --progress-bar -o models/isolator/$name "https://huggingface.co/Scicom-intl/voice-isolator-cpu/resolve/main/$file"
  echo "$hash  models/isolator/$name" | shasum -a 256 -c
done <<'MODELS'
c5c820d8ae51474adca5bbee32e0a6a3f567987af5e0d2f7a4a88125e534d02c step.onnx agent/int8/step.onnx
221dfa6d435d7ec996013a5f3110c6c8e9f59e02bbb7d6831331b36c4ded6029 enroll.onnx agent/int8/enroll.onnx
cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30 LICENSE LICENSE
MODELS

# 刻意停在 1.28.0：1.29 起的官方版會把使用情況回傳給微軟
if [[ ! -f vendor/onnxruntime/lib/libonnxruntime.dylib ]]; then
  mkdir -p build vendor/onnxruntime
  curl -fL --progress-bar -o build/onnxruntime.tgz https://github.com/microsoft/onnxruntime/releases/download/v1.28.0/onnxruntime-osx-arm64-1.28.0.tgz
  echo "1268b359718099bde2cedb55787f182a130067bc4f31e8c88478c445b850d3d8  build/onnxruntime.tgz" | shasum -a 256 -c
  tar -xzf build/onnxruntime.tgz -C vendor/onnxruntime --strip-components 1
fi

uvx cmake -S vendor/LocalVQE/ggml -B build/engine -DCMAKE_BUILD_TYPE=Release -DLOCALVQE_BUILD_SHARED=ON \
  -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_OPENMP=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=14.4
uvx cmake --build build/engine --target localvqe_shared -j "$(sysctl -n hw.ncpu)"
