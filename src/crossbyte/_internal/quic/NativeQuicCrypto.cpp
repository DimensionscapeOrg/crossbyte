// QUIC packet protection over mbedTLS.
//
// mbedTLS ships with hxcpp and is already linked for sys.ssl, so this adds
// no dependency. Every primitive is mbedTLS's; this file holds the keyed
// contexts and moves bytes. The calls used here have the same signatures in
// mbedTLS 2.28 (stock hxcpp) and 3.6 (libhxcpp).

#include <hxcpp.h>
#include "NativeQuicCrypto.h"

#if defined(HX_WINDOWS) || defined(HX_MACOS) || defined(HX_LINUX) || defined(__unix__) || defined(_WIN32) || defined(__APPLE__)
#define CROSSBYTE_QUIC_CRYPTO_ENABLED 1
#endif

#ifdef CROSSBYTE_QUIC_CRYPTO_ENABLED

#include <string.h>

#include <mbedtls/version.h>
#include <mbedtls/aes.h>
#include <mbedtls/gcm.h>
#include <mbedtls/md.h>
#include <mbedtls/platform_util.h>
#include <mbedtls/chacha20.h>
#include <mbedtls/chachapoly.h>

#if defined(MBEDTLS_CHACHAPOLY_C) && defined(MBEDTLS_CHACHA20_C)
#define CROSSBYTE_QUIC_CHACHA 1
#endif

namespace {
	const int kAes = 0;
	const int kChaCha = 1;
	const int kTagLength = 16;
	const int kNonceLength = 12;

	// A keyed AEAD context. Native memory, freed by the owning object's
	// finalizer; disposing of it only wipes, so a stale handle finds a dead
	// context rather than freed memory.
	struct AeadState {
		int algorithm;
		bool live;
		mbedtls_gcm_context gcm;
#ifdef CROSSBYTE_QUIC_CHACHA
		mbedtls_chachapoly_context chachapoly;
#endif

		explicit AeadState(int alg) : algorithm(alg), live(false) {
			mbedtls_gcm_init(&gcm);
#ifdef CROSSBYTE_QUIC_CHACHA
			mbedtls_chachapoly_init(&chachapoly);
#endif
		}

		~AeadState() {
			release();
		}

		// Both free functions zero what they free, and both are safe on a
		// context that was only initialised.
		void release() {
			mbedtls_gcm_free(&gcm);
#ifdef CROSSBYTE_QUIC_CHACHA
			mbedtls_chachapoly_free(&chachapoly);
#endif
			live = false;
		}
	};

	struct HpState {
		int algorithm;
		bool live;
		mbedtls_aes_context aes;
		unsigned char key[32];

		explicit HpState(int alg) : algorithm(alg), live(false) {
			mbedtls_aes_init(&aes);
			memset(key, 0, sizeof(key));
		}

		~HpState() {
			release();
		}

		void release() {
			mbedtls_aes_free(&aes);
			mbedtls_platform_zeroize(key, sizeof(key));
			live = false;
		}
	};

	// The GC's handle on a state, after hxcpp's own sslpkey: the finalizer is
	// what frees the native side when the handle is dropped.
	struct AeadHandle : public hx::Object {
		HX_IS_INSTANCE_OF enum { _hx_ClassId = hx::clsIdAbstract };

		AeadState *state;

		void create(AeadState *aeadState) {
			state = aeadState;
			_hx_set_finalizer(this, finalize);
		}

		static void finalize(Dynamic obj) {
			AeadHandle *handle = (AeadHandle *)(obj.mPtr);
			delete handle->state;
			handle->state = nullptr;
		}

		String toString() HXCPP_OVERRIDE {
			return HX_CSTRING("QUIC AEAD context");
		}
	};

	struct HpHandle : public hx::Object {
		HX_IS_INSTANCE_OF enum { _hx_ClassId = hx::clsIdAbstract };

		HpState *state;

		void create(HpState *hpState) {
			state = hpState;
			_hx_set_finalizer(this, finalize);
		}

		static void finalize(Dynamic obj) {
			HpHandle *handle = (HpHandle *)(obj.mPtr);
			delete handle->state;
			handle->state = nullptr;
		}

		String toString() HXCPP_OVERRIDE {
			return HX_CSTRING("QUIC header protection context");
		}
	};

	AeadState *aeadOf(Dynamic handle) {
		if (handle.mPtr == 0) {
			return nullptr;
		}
		AeadHandle *aead = dynamic_cast<AeadHandle *>(handle.mPtr);
		return (aead == nullptr || aead->state == nullptr || !aead->state->live) ? nullptr : aead->state;
	}

	HpState *hpOf(Dynamic handle) {
		if (handle.mPtr == 0) {
			return nullptr;
		}
		HpHandle *hp = dynamic_cast<HpHandle *>(handle.mPtr);
		return (hp == nullptr || hp->state == nullptr || !hp->state->live) ? nullptr : hp->state;
	}

	const mbedtls_md_info_t *mdOf(int hash) {
		return mbedtls_md_info_from_type(hash == 1 ? MBEDTLS_MD_SHA384 : MBEDTLS_MD_SHA256);
	}
}

bool crossbyte_quic_crypto_available() {
#ifdef CROSSBYTE_QUIC_CHACHA
	return true;
#else
	return false;
#endif
}

::Dynamic crossbyte_quic_aead_create(int algorithm, const uint8_t *key, int keyLength) {
	if (key == nullptr) {
		return null();
	}
	AeadState *state = new AeadState(algorithm);
	int rc = -1;
	if (algorithm == kAes && (keyLength == 16 || keyLength == 32)) {
		rc = mbedtls_gcm_setkey(&state->gcm, MBEDTLS_CIPHER_ID_AES, key, (unsigned int)keyLength * 8);
	}
#ifdef CROSSBYTE_QUIC_CHACHA
	else if (algorithm == kChaCha && keyLength == 32) {
		rc = mbedtls_chachapoly_setkey(&state->chachapoly, key);
	}
#endif
	if (rc != 0) {
		delete state;
		return null();
	}
	state->live = true;
	AeadHandle *handle = new AeadHandle();
	handle->create(state);
	return handle;
}

int crossbyte_quic_aead_seal(::Dynamic aead, const uint8_t *nonce, const uint8_t *aad, int aadLength, const uint8_t *source, int length,
		uint8_t *target) {
	AeadState *state = aeadOf(aead);
	if (state == nullptr || nonce == nullptr || target == nullptr || length < 0 || aadLength < 0) {
		return -1;
	}
	if (state->algorithm == kAes) {
		return mbedtls_gcm_crypt_and_tag(&state->gcm, MBEDTLS_GCM_ENCRYPT, (size_t)length, nonce, kNonceLength, aad, (size_t)aadLength, source,
			target, kTagLength, target + length);
	}
#ifdef CROSSBYTE_QUIC_CHACHA
	return mbedtls_chachapoly_encrypt_and_tag(&state->chachapoly, (size_t)length, nonce, aad, (size_t)aadLength, source, target, target + length);
#else
	return -1;
#endif
}

int crossbyte_quic_aead_open(::Dynamic aead, const uint8_t *nonce, const uint8_t *aad, int aadLength, const uint8_t *source, int length,
		uint8_t *target) {
	AeadState *state = aeadOf(aead);
	if (state == nullptr || nonce == nullptr || source == nullptr || target == nullptr || length < kTagLength || aadLength < 0) {
		return -1;
	}
	size_t plain = (size_t)(length - kTagLength);
	// Both decrypt in place safely: each hashes a block of ciphertext before
	// it overwrites that block, and the tag lies after what is written.
	if (state->algorithm == kAes) {
		return mbedtls_gcm_auth_decrypt(&state->gcm, plain, nonce, kNonceLength, aad, (size_t)aadLength, source + plain, kTagLength, source, target);
	}
#ifdef CROSSBYTE_QUIC_CHACHA
	return mbedtls_chachapoly_auth_decrypt(&state->chachapoly, plain, nonce, aad, (size_t)aadLength, source + plain, source, target);
#else
	return -1;
#endif
}

::Dynamic crossbyte_quic_hp_create(int algorithm, const uint8_t *key, int keyLength) {
	if (key == nullptr) {
		return null();
	}
	HpState *state = new HpState(algorithm);
	int rc = -1;
	if (algorithm == kAes && (keyLength == 16 || keyLength == 32)) {
		rc = mbedtls_aes_setkey_enc(&state->aes, key, (unsigned int)keyLength * 8);
	}
#ifdef CROSSBYTE_QUIC_CHACHA
	else if (algorithm == kChaCha && keyLength == 32) {
		memcpy(state->key, key, 32);
		rc = 0;
	}
#endif
	if (rc != 0) {
		delete state;
		return null();
	}
	state->live = true;
	HpHandle *handle = new HpHandle();
	handle->create(state);
	return handle;
}

int crossbyte_quic_hp_mask(::Dynamic hp, const uint8_t *sample, uint8_t *mask) {
	HpState *state = hpOf(hp);
	if (state == nullptr || sample == nullptr || mask == nullptr) {
		return -1;
	}
	if (state->algorithm == kAes) {
		unsigned char block[16];
		int rc = mbedtls_aes_crypt_ecb(&state->aes, MBEDTLS_AES_ENCRYPT, sample, block);
		if (rc == 0) {
			memcpy(mask, block, 5);
		}
		return rc;
	}
#ifdef CROSSBYTE_QUIC_CHACHA
	// RFC 9001 §5.4.4: the sample's first four bytes, little-endian, are the
	// block counter and the other twelve the nonce; the mask is the keystream
	// over five zero bytes.
	uint32_t counter = (uint32_t)sample[0] | ((uint32_t)sample[1] << 8) | ((uint32_t)sample[2] << 16) | ((uint32_t)sample[3] << 24);
	static const unsigned char zeros[5] = {0, 0, 0, 0, 0};
	return mbedtls_chacha20_crypt(state->key, sample + 4, counter, 5, zeros, mask);
#else
	return -1;
#endif
}

int crossbyte_quic_hash(int hash, const uint8_t *data, int length, uint8_t *out) {
	const mbedtls_md_info_t *md = mdOf(hash);
	if (md == nullptr || out == nullptr || length < 0 || (data == nullptr && length > 0)) {
		return -1;
	}
	static const unsigned char empty[1] = {0};
	return mbedtls_md(md, data == nullptr ? empty : data, (size_t)length, out);
}

int crossbyte_quic_hmac(int hash, const uint8_t *key, int keyLength, const uint8_t *data, int length, uint8_t *out) {
	const mbedtls_md_info_t *md = mdOf(hash);
	if (md == nullptr || out == nullptr || length < 0 || keyLength < 0 || (data == nullptr && length > 0) || (key == nullptr && keyLength > 0)) {
		return -1;
	}
	static const unsigned char empty[1] = {0};
	return mbedtls_md_hmac(md, key == nullptr ? empty : key, (size_t)keyLength, data == nullptr ? empty : data, (size_t)length, out);
}

void crossbyte_quic_dispose(::Dynamic handle) {
	AeadState *aead = aeadOf(handle);
	if (aead != nullptr) {
		aead->release();
		return;
	}
	HpState *hp = hpOf(handle);
	if (hp != nullptr) {
		hp->release();
	}
}

#else

bool crossbyte_quic_crypto_available() {
	return false;
}

::Dynamic crossbyte_quic_aead_create(int algorithm, const uint8_t *key, int keyLength) {
	(void)algorithm; (void)key; (void)keyLength;
	return null();
}

int crossbyte_quic_aead_seal(::Dynamic aead, const uint8_t *nonce, const uint8_t *aad, int aadLength, const uint8_t *source, int length,
		uint8_t *target) {
	(void)aead; (void)nonce; (void)aad; (void)aadLength; (void)source; (void)length; (void)target;
	return -1;
}

int crossbyte_quic_aead_open(::Dynamic aead, const uint8_t *nonce, const uint8_t *aad, int aadLength, const uint8_t *source, int length,
		uint8_t *target) {
	(void)aead; (void)nonce; (void)aad; (void)aadLength; (void)source; (void)length; (void)target;
	return -1;
}

::Dynamic crossbyte_quic_hp_create(int algorithm, const uint8_t *key, int keyLength) {
	(void)algorithm; (void)key; (void)keyLength;
	return null();
}

int crossbyte_quic_hp_mask(::Dynamic hp, const uint8_t *sample, uint8_t *mask) {
	(void)hp; (void)sample; (void)mask;
	return -1;
}

int crossbyte_quic_hash(int hash, const uint8_t *data, int length, uint8_t *out) {
	(void)hash; (void)data; (void)length; (void)out;
	return -1;
}

int crossbyte_quic_hmac(int hash, const uint8_t *key, int keyLength, const uint8_t *data, int length, uint8_t *out) {
	(void)hash; (void)key; (void)keyLength; (void)data; (void)length; (void)out;
	return -1;
}

void crossbyte_quic_dispose(::Dynamic handle) {
	(void)handle;
}

#endif
