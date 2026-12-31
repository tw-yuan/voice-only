# 只留人聲

Mac 外放音樂時用 Discord 講話，朋友只聽到你的聲音，不用戴耳機。

<img src="docs/live.png" width="420" alt="即時頁：橘色是被去掉的喇叭聲，白色是送給 Discord 的聲音"> <img src="docs/listen.png" width="420" alt="試聽頁：比較消除前後，並調整力道">

它知道電腦正在播放什麼，所以能把那些聲音從麥克風裡扣掉，連歌聲和影片裡的人聲也可以。聲音只在你的 Mac 上處理。

## 安裝

需要：

- Apple 晶片的 Mac，macOS 14.4 以上
- [BlackHole 2ch](https://existential.audio/blackhole/)：`brew install blackhole-2ch`
- Xcode Command Line Tools：`xcode-select --install`
- [uv](https://docs.astral.sh/uv/)：`brew install uv`

```bash
git clone https://github.com/tw-yuan/voice-only.git
cd voice-only
./build.sh
mv 只留人聲.app /Applications/
open /Applications/只留人聲.app
```

這裡不提供編譯好的 App：沒有 Apple 開發者簽章，下載後會被 macOS 擋下。

## 使用

1. 允許麥克風與系統音訊錄製。
2. Discord「使用者設定 → 語音與視訊」的輸入裝置選 **BlackHole 2ch**。
3. 關掉 Discord 的回音消除與降噪，避免重複處理。

App 要一直開著，關掉後 Discord 就收不到你的聲音。移除前，先把 Discord 的輸入裝置改回原本的麥克風。

| 狀況 | 調整 |
|---|---|
| 朋友還聽得到音樂 | 力道往「乾淨」，或把喇叭調小聲 |
| 自己的聲音悶或破碎 | 力道往「自然」 |
| 沒放音樂時聲音也怪 | 確認 Discord 的降噪已關閉 |

「試聽」可以錄 10 秒，邊聽邊調力道，錄音只放在記憶體。「我的聲音」目前只負責錄樣本，「只留本人聲音」的功能還在開發；樣本會存在這台 Mac 的 `~/Library/Application Support/local.voice-only/Samples`，可以在設定裡全部刪除。

## 原理

```
麥克風 ────────┐
               ├─ 聚合裝置（同一時脈）─ LocalVQE ─ BlackHole 2ch ─ Discord
系統音訊 tap ──┘
```

1. 自適應濾波器估算喇叭聲傳到麥克風的樣子，再相減。
2. 神經網路用 mask 壓低剩下的部分。力道決定 mask 最多壓多少。
3. 模型只處理到 8 kHz，更高的頻率取自原始麥克風，音量跟著模型壓低的幅度走。

電腦沒有播放聲音時，輸出和原本的麥克風幾乎相同，高音和房間感都會保留。

這是 masking，不是生成，輸出的聲音都來自你的麥克風。模型是 [LocalVQE](https://github.com/localai-org/LocalVQE) v1.4-AEC，約 20 萬個參數。

## 限制

- 只在 Apple M4、macOS 27.2 上執行過。
- 消除效果只用測試音檔量過，實際結果會受喇叭、音量和房間影響。
- 喇叭太大聲、完全蓋過人聲時，被蓋掉的部分救不回來。
- 只能去掉這台 Mac 播放的聲音，手機或旁人的聲音不行。
- 重新編譯後，要再允許一次權限。

## 開發

`./install.sh` 會編譯並換掉「應用程式」裡的版本。

`./test.sh` 會檢查取樣率轉換、兩路聲音的對齊、消除效果，以及沒有播放聲音時是否保持原音，並把各畫面的截圖存到 `test/shots`。過程不使用麥克風，也不播放聲音。

## 授權

[MIT](LICENSE)。編譯時會下載 LocalVQE 與模型（Apache-2.0）和 ggml（MIT）。BlackHole 是另外安裝的軟體，不包含在內。
