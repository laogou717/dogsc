#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// All buffers must hold count bytes. Output must not overlap the inputs.
void DogSCMotionDelta(uint8_t *output, const uint8_t *pixels, const uint8_t *base, size_t count);
// Only for tightly packed BGRA8.
bool DogSCMotionOpaque(const uint8_t *pixels, size_t count);
// Reversible byte rearrangement for lossless compression. The buffers must
// be disjoint, of the same length, and may include row padding.
void DogSCMotionBitPlanes(uint8_t *output, const uint8_t *input, size_t count, bool unpack);
