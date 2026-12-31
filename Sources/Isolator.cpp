// 依 Scicom voice-isolator-cpu 的 onnx_stream.py（Apache-2.0）改寫，每次處理一個 10 ms 的 hop。
#include "Isolator.h"

#include <Accelerate/Accelerate.h>
#include <onnxruntime_cxx_api.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

namespace {

constexpr int HOP = ISOLATOR_HOP, WIN = 2 * HOP, BINS = HOP + 1;
constexpr int LAYERS = 8, HEADS = 6, DIM = 64, RING = 999, EMBEDDING = 256;

// 模型 config.json 裡 "serve" 的設定
constexpr float GATE_OPEN = 0.9f, GATE_STAY = 0.2f, KEEP_DB = 1;
constexpr int GATE_HOLD = 30;

// 本人停止說話 30 秒後回到暖身狀態。模型只記得 10 秒，太久沒聽到本人會認錯
constexpr int FORGET = 3000;

struct Shape { const char *in, *out; std::array<int64_t, 3> size; };
constexpr Shape STATES[] = {
    {"hb0", "hb0_out", {1, 32, 128}}, {"cb0", "cb0_out", {1, 32, 128}}, {"hb1", "hb1_out", {1, 32, 128}},
    {"cb1", "cb1_out", {1, 32, 128}}, {"hm0", "hm0_out", {1, 1, 384}}, {"cm0", "cm0_out", {1, 1, 384}},
};

using Floats = std::vector<float>;

/// 一通電話要記住的所有東西，複製它就能回到當時。
struct Memory {
    std::array<Floats, LAYERS> keys, values;
    std::array<Floats, std::size(STATES)> states;
    std::array<float, HOP> input{}, output{};
    std::vector<int64_t> positions = std::vector<int64_t>(RING, -1);
    int64_t time = 0;
    int silent = 1 << 30;   // 距離上次聽到本人的 hop 數
    float gate = 0;

    Memory() {
        for (auto &k : keys) k.assign(HEADS * RING * DIM, 0);
        for (auto &v : values) v.assign(HEADS * RING * DIM, 0);
        for (size_t i = 0; i < states.size(); i++) {
            auto &s = STATES[i].size;
            states[i].assign(s[0] * s[1] * s[2], 0);
        }
    }
};

float energy(const float *x, int count) {
    float sum;
    vDSP_svesq(x, 1, &sum, count);
    return sum / count;
}

}  // namespace

struct Isolator {
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR, "voice-only"};
    Ort::Session step{nullptr}, enroll{nullptr};
    Ort::MemoryInfo cpu = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
    vDSP_DFT_Setup forward = vDSP_DFT_zrop_CreateSetup(nullptr, WIN, vDSP_DFT_FORWARD);
    vDSP_DFT_Setup inverse = vDSP_DFT_zrop_CreateSetup(forward, WIN, vDSP_DFT_INVERSE);
    std::array<float, WIN> window;
    std::array<double, DIM / 2> frequencies;
    std::array<float, EMBEDDING> person{};
    float gain = 1;
    Memory now, warm;

    Isolator(const char *step_path, const char *enroll_path) {
        Ort::SessionOptions options;
        options.SetIntraOpNumThreads(1);
        options.SetInterOpNumThreads(1);
        step = Ort::Session(env, step_path, options);
        enroll = Ort::Session(env, enroll_path, options);
        for (int i = 0; i < WIN; i++) window[i] = std::sqrt(0.5 - 0.5 * std::cos(2 * M_PI * i / WIN));
        for (int i = 0; i < DIM / 2; i++) frequencies[i] = std::pow(10000.0, -2.0 * i / DIM);
    }

    ~Isolator() {
        vDSP_DFT_DestroySetup(forward);
        vDSP_DFT_DestroySetup(inverse);
    }

    template <size_t Rank>
    Ort::Value tensor(float *data, const std::array<int64_t, Rank> &shape) {
        size_t count = 1;
        for (auto n : shape) count *= n;
        return Ort::Value::CreateTensor<float>(cpu, data, count, shape.data(), Rank);
    }

    /// frame 是 WIN 個取樣；re、im 各 BINS 個。
    void spectrum(const float *frame, float *re, float *im) {
        float even[HOP], odd[HOP], a[HOP], b[HOP];
        for (int i = 0; i < HOP; i++) {
            even[i] = frame[2 * i] * window[2 * i];
            odd[i] = frame[2 * i + 1] * window[2 * i + 1];
        }
        vDSP_DFT_Execute(forward, even, odd, a, b);
        for (int i = 1; i < HOP; i++) { re[i] = a[i] / 2; im[i] = b[i] / 2; }   // vDSP 的實數轉換是兩倍
        re[0] = a[0] / 2; re[HOP] = b[0] / 2;
        im[0] = im[HOP] = 0;
    }

    void waveform(const float *re, const float *im, float *frame) {
        float a[HOP], b[HOP], even[HOP], odd[HOP];
        std::copy(re, re + HOP, a);
        std::copy(im, im + HOP, b);
        b[0] = re[HOP];
        vDSP_DFT_Execute(inverse, a, b, even, odd);
        for (int i = 0; i < HOP; i++) {
            frame[2 * i] = even[i] / WIN * window[2 * i];
            frame[2 * i + 1] = odd[i] / WIN * window[2 * i + 1];
        }
    }

    void embed(const Floats &voice) {
        Floats padded(HOP, 0);
        padded.insert(padded.end(), voice.begin(), voice.end());
        padded.resize(padded.size() + HOP + (HOP - voice.size() % HOP) % HOP, 0);
        int64_t frames = (int64_t(padded.size()) - WIN) / HOP + 1, spoken = std::max<int64_t>(1, voice.size() / HOP);
        Floats power(frames * BINS), mask(frames, 0);
        float re[BINS], im[BINS];
        for (int64_t t = 0; t < frames; t++) {
            spectrum(&padded[t * HOP], re, im);
            for (int f = 0; f < BINS; f++) power[t * BINS + f] = std::log(re[f] * re[f] + im[f] * im[f] + 1e-8f);
            mask[t] = t < spoken;
        }
        const char *in[] = {"logpow", "mask"}, *out[] = {"emb"};
        Ort::Value inputs[] = {tensor<3>(power.data(), {1, frames, BINS}), tensor<2>(mask.data(), {1, frames})};
        auto result = enroll.Run(Ort::RunOptions{nullptr}, in, inputs, 2, out, 1);
        std::copy_n(result[0].GetTensorData<float>(), EMBEDDING, person.begin());
    }

    void run(const float *in, float *out) {
        std::array<float, WIN> frame;
        std::copy(now.input.begin(), now.input.end(), frame.begin());
        vDSP_vsmul(in, 1, &gain, &frame[HOP], 1, HOP);
        float re[BINS], im[BINS], cosine[DIM / 2], sine[DIM / 2], bias[RING + 1];
        spectrum(frame.data(), re, im);
        for (int i = 0; i < DIM / 2; i++) {
            double angle = std::fmod(double(now.time) * frequencies[i], 2 * M_PI);
            cosine[i] = std::cos(angle);
            sine[i] = std::sin(angle);
        }
        for (int i = 0; i < RING; i++) bias[i] = now.positions[i] >= 0 && now.positions[i] > now.time - RING - 1 ? 0 : -1e9f;
        bias[RING] = 0;

        static const std::vector<std::string> ring_names = [] {
            std::vector<std::string> names;
            for (int i = 0; i < LAYERS; i++) { names.push_back("k" + std::to_string(i)); names.push_back("v" + std::to_string(i)); }
            return names;
        }();
        std::vector<const char *> in_names = {"re", "im", "emb", "cos", "sin", "bias"};
        std::vector<const char *> out_names = {"yre", "yim", "knew", "vnew"};
        std::vector<Ort::Value> inputs;
        inputs.push_back(tensor<3>(re, {1, 1, BINS}));
        inputs.push_back(tensor<3>(im, {1, 1, BINS}));
        inputs.push_back(tensor<2>(person.data(), {1, EMBEDDING}));
        inputs.push_back(tensor<2>(cosine, {1, DIM / 2}));
        inputs.push_back(tensor<2>(sine, {1, DIM / 2}));
        inputs.push_back(tensor<4>(bias, {1, 1, 1, RING + 1}));
        for (int i = 0; i < LAYERS; i++) {
            in_names.push_back(ring_names[2 * i].c_str());
            in_names.push_back(ring_names[2 * i + 1].c_str());
            inputs.push_back(tensor<4>(now.keys[i].data(), {1, HEADS, RING, DIM}));
            inputs.push_back(tensor<4>(now.values[i].data(), {1, HEADS, RING, DIM}));
        }
        for (size_t i = 0; i < std::size(STATES); i++) {
            in_names.push_back(STATES[i].in);
            out_names.push_back(STATES[i].out);
            inputs.push_back(tensor<3>(now.states[i].data(), STATES[i].size));
        }
        out_names.push_back("gate");
        auto result = step.Run(Ort::RunOptions{nullptr}, in_names.data(), inputs.data(), inputs.size(), out_names.data(), out_names.size());

        // knew、vnew 是 [層, 1, 頭, 1, DIM]，寫回環狀緩衝的一格
        const float *keys = result[2].GetTensorData<float>(), *values = result[3].GetTensorData<float>();
        const int slot = now.time % RING;
        for (int l = 0; l < LAYERS; l++)
            for (int h = 0; h < HEADS; h++) {
                std::copy_n(keys + (l * HEADS + h) * DIM, DIM, &now.keys[l][(h * RING + slot) * DIM]);
                std::copy_n(values + (l * HEADS + h) * DIM, DIM, &now.values[l][(h * RING + slot) * DIM]);
            }
        for (size_t i = 0; i < std::size(STATES); i++)
            std::copy_n(result[4 + i].GetTensorData<float>(), now.states[i].size(), now.states[i].begin());
        now.positions[slot] = now.time++;

        std::array<float, WIN> voice;
        waveform(result[0].GetTensorData<float>(), result[1].GetTensorData<float>(), voice.data());
        for (int i = 0; i < HOP; i++) out[i] = now.output[i] + voice[i];
        std::copy_n(&voice[HOP], HOP, now.output.begin());

        // 閘門：確定是本人才打開，之後保持 GATE_HOLD 個 hop
        const float quiet = 1.0f / (32768.0f * 32768.0f), tiny = 1e-3f * quiet;
        const float before = energy(now.input.data(), HOP), after = energy(out, HOP);
        const bool kept = before > quiet && 10 * std::log10((after + tiny) / (before + tiny)) >= -KEEP_DB;
        const float present = 1 / (1 + std::exp(-*result[4 + std::size(STATES)].GetTensorData<float>()));
        const bool heard = kept || present >= (now.silent <= GATE_HOLD ? GATE_STAY : GATE_OPEN);
        now.silent = heard ? 0 : std::min(now.silent + 1, 1 << 30);
        const float gate = now.silent <= GATE_HOLD;
        for (int i = 0; i < HOP; i++) {
            const float rise = window[i] * window[i], fall = window[HOP + i] * window[HOP + i];
            out[i] *= (now.gate * fall + gate * rise) / gain;
        }
        now.gate = gate;
        std::copy_n(&frame[HOP], HOP, now.input.begin());
    }
};

Isolator *isolator_new(const char *step_path, const char *enroll_path) {
    try {
        return new Isolator(step_path, enroll_path);
    } catch (const std::exception &error) {
        fprintf(stderr, "載入辨識聲音的模型失敗：%s\n", error.what());
        return nullptr;
    }
}

void isolator_free(Isolator *isolator) { delete isolator; }

bool isolator_learn(Isolator *isolator, const float *voice, int count) {
    try {
        // 模型習慣約 -26 dBFS 的語音，MacBook 麥克風通常小得多
        isolator->gain = std::clamp(0.05f / std::sqrt(energy(voice, count) + 1e-12f), 0.25f, 30.0f);
        Floats scaled(count);
        vDSP_vsmul(voice, 1, &isolator->gain, scaled.data(), 1, count);
        isolator->embed(scaled);
        isolator->now = Memory();
        float unused[HOP];
        for (int i = 0; i + HOP <= count; i += HOP) isolator->run(voice + i, unused);
        isolator->now.silent = GATE_HOLD + 1;
        isolator->now.gate = 0;
        isolator->now.input.fill(0);
        isolator->now.output.fill(0);
        isolator->warm = isolator->now;
        return true;
    } catch (const std::exception &error) {
        fprintf(stderr, "學習聲音失敗：%s\n", error.what());
        return false;
    }
}

void isolator_rewind(Isolator *isolator) { isolator->now = isolator->warm; }

bool isolator_step(Isolator *isolator, const float *in, float *out) {
    try {
        isolator->run(in, out);
        if (isolator->now.silent > FORGET) isolator_rewind(isolator);
        return true;
    } catch (const std::exception &) {
        std::copy(in, in + HOP, out);
        return false;
    }
}
