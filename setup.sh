#!/bin/zsh
# 下載固定版本的 LocalVQE 與模型，並編譯推論引擎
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

uvx cmake -S vendor/LocalVQE/ggml -B build/engine -DCMAKE_BUILD_TYPE=Release -DLOCALVQE_BUILD_SHARED=ON \
  -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_OPENMP=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=14.4
uvx cmake --build build/engine --target localvqe_shared -j "$(sysctl -n hw.ncpu)"
