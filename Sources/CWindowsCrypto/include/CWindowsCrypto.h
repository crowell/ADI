#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

bool adi_sha256(const uint8_t *bytes, size_t count, uint8_t digest[32]);
