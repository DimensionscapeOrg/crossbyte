#pragma once

// Guarded because this header is pulled into generated code by `@:include`,
// which has already had hxcpp.h through the precompiled header. See NativePk.h.
#ifndef HXCPP_H
#include <hxcpp.h>
#endif

#include <stdint.h>

// QUIC's per-packet cryptography over mbedTLS (RFC 9001 §5): AEAD packet
// protection, header protection masks, and the hashes the key schedule runs
// on.
//
// A key is set up once into a context object the GC owns: AES-GCM builds its
// tables when the key is set, and doing that per packet would cost more than
// the packet. The finalizer frees and wipes the context, or
// crossbyte_quic_dispose does at once.
//
// A context is used by one connection, on that connection's thread; nothing
// here locks.
//
// Return values: 0 on success, negative on failure.

// Whether the backend is compiled in, ChaCha20-Poly1305 included.
bool crossbyte_quic_crypto_available();

// An AEAD context: algorithm 0 is AES-GCM (a 16 or 32-byte key), 1 is
// ChaCha20-Poly1305 (32 bytes). Null for a key or algorithm it cannot take.
::Dynamic crossbyte_quic_aead_create(int algorithm, const uint8_t *key, int keyLength);

// Seals `length` bytes of `source` into `target` under the 12-byte `nonce`,
// the 16-byte tag after them. `source` and `target` may be the same.
int crossbyte_quic_aead_seal(::Dynamic aead, const uint8_t *nonce, const uint8_t *aad, int aadLength, const uint8_t *source, int length,
	uint8_t *target);

// Opens `length` bytes of `source`, the last 16 of them the tag, into
// `target`. 0 only when the tag checks out; `target` is then the plaintext.
// `source` and `target` may be the same.
int crossbyte_quic_aead_open(::Dynamic aead, const uint8_t *nonce, const uint8_t *aad, int aadLength, const uint8_t *source, int length,
	uint8_t *target);

// A header protection context: algorithm 0 is AES-ECB (a 16 or 32-byte key),
// 1 is ChaCha20 (32 bytes).
::Dynamic crossbyte_quic_hp_create(int algorithm, const uint8_t *key, int keyLength);

// The 5-byte mask for a 16-byte `sample` of the protected payload.
int crossbyte_quic_hp_mask(::Dynamic hp, const uint8_t *sample, uint8_t *mask);

// SHA-256 (hash 0, 32 bytes out) or SHA-384 (hash 1, 48 bytes out).
int crossbyte_quic_hash(int hash, const uint8_t *data, int length, uint8_t *out);

// HMAC over SHA-256 (hash 0) or SHA-384 (hash 1).
int crossbyte_quic_hmac(int hash, const uint8_t *key, int keyLength, const uint8_t *data, int length, uint8_t *out);

// Frees and wipes a context now. Later operations on it fail.
void crossbyte_quic_dispose(::Dynamic handle);
