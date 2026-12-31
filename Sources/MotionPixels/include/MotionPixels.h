#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

void DogSCMotionDelta(uint8_t *output, const uint8_t *pixels, const uint8_t *base, size_t count);
bool DogSCMotionOpaque(const uint8_t *pixels, size_t count);
void DogSCMotionBitPlanes(uint8_t *output, const uint8_t *input, size_t count, bool unpack);
