#pragma once

// Guarded because this header is pulled into generated code by `@:include`,
// which has already had hxcpp.h through the precompiled header. See NativePk.h.
#ifndef HXCPP_H
#include <hxcpp.h>
#endif

#include <stdint.h>

// The public-key half of QUIC's TLS 1.3 handshake over mbedTLS: ephemeral key
// exchange, CertificateVerify signatures made and checked, and certificate
// chains checked against a set of roots.
//
// The handshake itself is CrossByte's (crossbyte._internal.quic.tls); this is
// only the arithmetic it cannot do in Haxe, and what must agree with the
// platform: the system's trust store, through hxcpp's own sys.ssl.
//
// Return values: 0 or a length on success, negative on failure, except where
// a function says it returns a TLS alert.

// Whether the backend is compiled in.
bool crossbyte_quic_tls_available();

// An ephemeral key pair for a TLS named group: 0x001d (X25519), 0x0017
// (secp256r1) or 0x0018 (secp384r1). A fresh random key, or, for the tests,
// the private key given. Null for a group or key it cannot take.
::Dynamic crossbyte_quic_kx_create(int group, const uint8_t *privateKey, int privateLength);

// The public key as TLS 1.3's key_share carries it: 32 bytes little-endian for
// X25519, the uncompressed point for the NIST curves. Returns its length.
int crossbyte_quic_kx_public(::Dynamic kx, uint8_t *out, int capacity);

// The shared secret with `peer`'s public key, checked first: a point off the
// curve, or an X25519 result of all zeros, fails. Returns its length.
int crossbyte_quic_kx_shared(::Dynamic kx, const uint8_t *peer, int peerLength, uint8_t *out, int capacity);

void crossbyte_quic_kx_dispose(::Dynamic kx);

// What kind of key hxcpp's sys.ssl.Key object `key` holds: 1 RSA, 2 EC on
// secp256r1, 3 EC on secp384r1, 0 anything else or not a key.
int crossbyte_quic_key_kind(::Dynamic key);

// Signs `data` (hashed here) for the TLS signature scheme `scheme` with
// hxcpp's sys.ssl.Key object `key`: ECDSA (0x0403, 0x0503) as DER, or RSA-PSS
// with an RSA key (0x0804 to 0x0806). Returns the signature's length.
int crossbyte_quic_key_sign(::Dynamic key, int scheme, const uint8_t *data, int length, uint8_t *out, int capacity);

// Checks `signature` over `data` for `scheme` with the public key of the
// certificate `der`. 0 when it holds, 1 when it does not, negative when the
// certificate cannot be read or its key does not match the scheme.
int crossbyte_quic_cert_verify_signature(const uint8_t *der, int derLength, int scheme, const uint8_t *data, int length,
	const uint8_t *signature, int signatureLength);

// Checks a certificate chain: `chain` is the certificates as TLS sends them,
// each a 3-byte length then its DER, the end entity first. The roots are
// `roots` in the same form, or, when `rootsLength` is negative, hxcpp's
// sys.ssl.Certificate object `systemRoots` (the system's, from
// Certificate.loadDefaults()). Names are not checked here.
//
// Returns 0, or the TLS alert the chain earns: bad_certificate (42),
// unsupported_certificate (43) for an end entity not for servers,
// certificate_expired (45), unknown_ca (48). mbedTLS's flags go to `flags`.
int crossbyte_quic_chain_verify(const uint8_t *chain, int chainLength, const uint8_t *roots, int rootsLength, ::Dynamic systemRoots,
	int *flags);
