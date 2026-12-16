#include "CWindowsCrypto.h"
#include <windows.h>
#include <bcrypt.h>

// Windows 10+ provides a built-in SHA-256 provider. Only path and variable
// identity data is hashed here. BCryptHash accepts a 32-bit byte count.
bool adi_sha256(const uint8_t *bytes, size_t count, uint8_t digest[32]) {
    return count <= ULONG_MAX &&
        BCRYPT_SUCCESS(BCryptHash(BCRYPT_SHA256_ALG_HANDLE, NULL, 0,
                                  (PUCHAR)bytes, (ULONG)count, digest, 32));
}
