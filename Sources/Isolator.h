// 只留註冊者的聲音：Scicom voice-isolator-cpu（agent，int8）的即時串流
#pragma once
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { ISOLATOR_HOP = 160 };   // 16 kHz，10 ms；輸出比輸入晚一個 hop

typedef struct Isolator Isolator;

/// 失敗時回傳 NULL。
Isolator *isolator_new(const char *step_path, const char *enroll_path);
void isolator_free(Isolator *isolator);

/// 記住 voice 裡的人並用它暖身，約需即時長度的五分之一時間。voice 要是本人單獨說話。
bool isolator_learn(Isolator *isolator, const float *voice, int count);

/// 回到剛暖身完的狀態。
void isolator_rewind(Isolator *isolator);

/// 失敗時 out 等於 in。
bool isolator_step(Isolator *isolator, const float *in, float *out);

#ifdef __cplusplus
}
#endif
