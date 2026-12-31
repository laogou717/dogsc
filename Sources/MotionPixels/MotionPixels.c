#include "MotionPixels.h"
#include <string.h>

typedef uint8_t Block __attribute__((ext_vector_type(16)));

void DogSCMotionDelta(uint8_t *restrict out, const uint8_t *pixels, const uint8_t *base, size_t count) {
    size_t end = count - count % sizeof(Block);
    for (size_t i = 0; i < end; i += sizeof(Block)) {
        Block a, b;
        memcpy(&a, pixels + i, sizeof a);
        memcpy(&b, base + i, sizeof b);
        Block delta = a ^ b;
        memcpy(out + i, &delta, sizeof delta);
    }
    for (size_t i = end; i < count; ++i) out[i] = pixels[i] ^ base[i];
}

bool DogSCMotionOpaque(const uint8_t *pixels, size_t count) {
    if (!count || count % 4) return false;
    if (pixels[3] != 255 || pixels[count - 1] != 255) return false;
    Block mask = (Block)255;
    size_t end = count - count % sizeof(Block);
    for (size_t i = 0; i < end; i += sizeof(Block)) {
        Block a;
        memcpy(&a, pixels + i, sizeof a);
        mask &= a;
    }
    for (size_t i = 3; i < sizeof(Block); i += 4) if (mask[i] != 255) return false;
    for (size_t i = end; i < count; i += 4) if (pixels[i+3] != 255) return false;
    return true;
}
