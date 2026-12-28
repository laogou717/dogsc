#include "MotionPixels.h"
#include <string.h>

// Subtle gradients have a lot of low-bit dither. Grouping the same bit
// across adjacent pixels lets LZ4 skip long runs of stable high bits.
// No colour conversion, quantization, alignment or row assumptions.
typedef uint8_t Bytes __attribute__((ext_vector_type(16)));

// Split 4 interleaved channels or 8 consecutive pixels. Reverse with the
// inverse shuffle. Both lengths are compile-time constants at the call site.
static inline void shuffle(Bytes *rows, int count, bool inverse) {
    const int half = count / 2;
    for (int step = 1; step < count; step *= 2) {
        Bytes temp[8];
        for (int i = 0; i < half; i++) {
            if (inverse) {
                Bytes a = rows[i], b = rows[i + half];
                temp[2*i]   = __builtin_shufflevector(a,b, 0,16,1,17,2,18,3,19,4,20,5,21,6,22,7,23);
                temp[2*i+1] = __builtin_shufflevector(a,b, 8,24,9,25,10,26,11,27,12,28,13,29,14,30,15,31);
            } else {
                Bytes a = rows[2*i], b = rows[2*i+1];
                temp[i]      = __builtin_shufflevector(a,b, 0,2,4,6,8,10,12,14,16,18,20,22,24,26,28,30);
                temp[i+half] = __builtin_shufflevector(a,b, 1,3,5,7,9,11,13,15,17,19,21,23,25,27,29,31);
            }
        }
        memcpy(rows, temp, sizeof(Bytes) * count);
    }
}

static inline void exchange(Bytes *a, Bytes *b, int shift, uint8_t mask) {
    Bytes d = ((*a >> shift) ^ *b) & (Bytes)mask;
    *b ^= d;
    *a ^= d << shift;
}

// Transpose sixteen 8 x 8 bit matrices in parallel. Self-inverse. Keep
// shifts constant so the compiler emits immediate vector instructions.
static inline void transpose(Bytes v[8]) {
    for (int i = 0; i < 4; i++) exchange(v+i, v+i+4, 4, 0x0f);
    for (int i = 0; i < 8; i += 4) {
        exchange(v+i, v+i+2, 2, 0x33);
        exchange(v+i+1, v+i+3, 2, 0x33);
    }
    for (int i = 0; i < 8; i += 2) exchange(v+i, v+i+1, 1, 0x55);
}

static inline void rearrange(uint8_t *restrict out, const uint8_t *in, size_t count, bool unpack) {
    const size_t stride = count / 512 * 16;
    for (size_t offset = 0; offset < stride; offset += 16) {
        Bytes pixels[8][4];
        if (!unpack) {
            memcpy(pixels, in + 32 * offset, sizeof pixels);
            for (int i = 0; i < 8; i++) shuffle(pixels[i], 4, false);
        }
        for (int channel = 0; channel < 4; channel++) {
            Bytes rows[8];
            for (int i = 0; i < 8; i++) {
                if (unpack) memcpy(&rows[i], in + offset + (8 * channel + i) * stride, sizeof(Bytes));
                else rows[i] = pixels[i][channel];
            }
            if (!unpack) shuffle(rows, 8, false);
            transpose(rows);
            if (unpack) shuffle(rows, 8, true);
            for (int i = 0; i < 8; i++) {
                if (unpack) pixels[i][channel] = rows[i];
                else memcpy(out + offset + (8 * channel + i) * stride, &rows[i], sizeof(Bytes));
            }
        }
        if (unpack) {
            for (int i = 0; i < 8; i++) shuffle(pixels[i], 4, true);
            memcpy(out + 32 * offset, pixels, sizeof pixels);
        }
    }
    memcpy(out + 32 * stride, in + 32 * stride, count - 32 * stride);
}

void DogSCMotionBitPlanes(uint8_t *restrict out, const uint8_t *in, size_t count, bool unpack) {
    // A little over 1 MiB keeps all 32 streams local and avoids a power-
    // of-two stride mapping the streams onto the same cache lines.
    const size_t block = (1 << 20) + 512;
    while (count) {
        size_t chunk = count < block ? count : block;
        if (unpack) rearrange(out, in, chunk, true);
        else rearrange(out, in, chunk, false);
        in += chunk;
        out += chunk;
        count -= chunk;
    }
}
