// The public-key half of QUIC's TLS 1.3 handshake over mbedTLS. See
// NativeQuicTls.h.
//
// Calls that differ between mbedTLS 2.28 (stock hxcpp) and 3.6 (libhxcpp) are
// guarded on MBEDTLS_VERSION_NUMBER; everything else has one signature in
// both.

#include <hxcpp.h>
#include "NativeQuicTls.h"

#if defined(HX_WINDOWS) || defined(HX_MACOS) || defined(HX_LINUX) || defined(__unix__) || defined(_WIN32) || defined(__APPLE__)
#define CROSSBYTE_QUIC_TLS_ENABLED 1
#endif

#ifdef CROSSBYTE_QUIC_TLS_ENABLED

#include <string.h>
#include <stdio.h>
#include <mutex>

#include <mbedtls/version.h>
#include <mbedtls/bignum.h>
#include <mbedtls/ecp.h>
#include <mbedtls/ecdh.h>
#include <mbedtls/md.h>
#include <mbedtls/pk.h>
#include <mbedtls/rsa.h>
#include <mbedtls/oid.h>
#include <mbedtls/x509_crt.h>
#include <mbedtls/platform_util.h>

#if defined(_WIN32)
#include <windows.h>
#include <bcrypt.h>
#endif

// mbedTLS 3 marks most structure fields private, and MBEDTLS_PRIVATE(x) is the
// name each has there; 2.28 has neither the macro nor the renaming.
#ifndef MBEDTLS_PRIVATE
#define MBEDTLS_PRIVATE(member) member
#endif

void _hx_ssl_init();

namespace {
	const int kX25519 = 0x001d;
	const int kSecp256r1 = 0x0017;
	const int kSecp384r1 = 0x0018;

	const int kAlertBadCertificate = 42;
	const int kAlertUnsupportedCertificate = 43;
	const int kAlertCertificateExpired = 45;
	const int kAlertUnknownCa = 48;

	// Randomness straight from the operating system, as NativePk takes it: no
	// generator to seed, share or lock.
	int osRandom(void *context, unsigned char *out, size_t length) {
		(void)context;
		if (out == nullptr) {
			return -1;
		}
		if (length == 0) {
			return 0;
		}
#if defined(_WIN32)
		NTSTATUS status = BCryptGenRandom(nullptr, out, (ULONG)length, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
		return (status == 0) ? 0 : -1;
#else
		FILE *source = fopen("/dev/urandom", "rb");
		if (source == nullptr) {
			return -1;
		}
		size_t read = fread(out, 1, length, source);
		fclose(source);
		return (read == length) ? 0 : -1;
#endif
	}

	// hxcpp wraps sys.ssl's mbedTLS objects in hx::Objects whose definitions
	// live in its SSL.cpp and are not exported. The layouts are mirrored here,
	// as NativeTlsPeer.cpp mirrors the TLS context's, and safe for the same
	// reasons: the pointer is the first data member, and every cast is guarded
	// by `_hx_isInstanceOf` with the class id hxcpp assigns.
	struct HxSslCert : public hx::Object {
		HX_IS_INSTANCE_OF enum { _hx_ClassId = hx::clsIdSslCert };

		mbedtls_x509_crt *c;
	};

	struct HxSslKey : public hx::Object {
		HX_IS_INSTANCE_OF enum { _hx_ClassId = hx::clsIdSslKey };

		mbedtls_pk_context *k;
	};

	mbedtls_pk_context *keyOf(Dynamic key) {
		if (key.mPtr == 0 || !key.mPtr->_hx_isInstanceOf(hx::clsIdSslKey)) {
			return nullptr;
		}
		return reinterpret_cast<HxSslKey *>(key.mPtr)->k;
	}

	mbedtls_x509_crt *certOf(Dynamic cert) {
		if (cert.mPtr == 0 || !cert.mPtr->_hx_isInstanceOf(hx::clsIdSslCert)) {
			return nullptr;
		}
		return reinterpret_cast<HxSslCert *>(cert.mPtr)->c;
	}

	// One sys.ssl.Key may be shared by servers on several threads, and mbedTLS
	// builds an EC key's comb table inside the key's group on first use. A
	// signature is made once per handshake, so one lock costs nothing.
	std::mutex g_signLock;

	struct KxState {
		int group;
		bool live;
		mbedtls_ecp_group grp;
		mbedtls_mpi d;
		mbedtls_ecp_point Q;

		explicit KxState(int namedGroup) : group(namedGroup), live(false) {
			mbedtls_ecp_group_init(&grp);
			mbedtls_mpi_init(&d);
			mbedtls_ecp_point_init(&Q);
		}

		~KxState() {
			release();
		}

		// mbedtls_mpi_free zeroes the limbs it frees: the private key does not
		// outlive the context.
		void release() {
			mbedtls_mpi_free(&d);
			mbedtls_ecp_point_free(&Q);
			mbedtls_ecp_group_free(&grp);
			live = false;
		}
	};

	struct KxHandle : public hx::Object {
		HX_IS_INSTANCE_OF enum { _hx_ClassId = hx::clsIdAbstract };

		KxState *state;

		void create(KxState *kxState) {
			state = kxState;
			_hx_set_finalizer(this, finalize);
		}

		static void finalize(Dynamic obj) {
			KxHandle *handle = (KxHandle *)(obj.mPtr);
			delete handle->state;
			handle->state = nullptr;
		}

		String toString() HXCPP_OVERRIDE {
			return HX_CSTRING("TLS key share");
		}
	};

	KxState *kxOf(Dynamic handle) {
		if (handle.mPtr == 0) {
			return nullptr;
		}
		KxHandle *kx = dynamic_cast<KxHandle *>(handle.mPtr);
		return (kx == nullptr || kx->state == nullptr || !kx->state->live) ? nullptr : kx->state;
	}

	bool isMontgomery(int group) {
		return group == kX25519;
	}

	mbedtls_md_type_t hashOfScheme(int scheme) {
		switch (scheme) {
			case 0x0403:
			case 0x0804:
				return MBEDTLS_MD_SHA256;
			case 0x0503:
			case 0x0805:
				return MBEDTLS_MD_SHA384;
			case 0x0806:
				return MBEDTLS_MD_SHA512;
			default:
				return MBEDTLS_MD_NONE;
		}
	}

	bool isEcdsaScheme(int scheme) {
		return scheme == 0x0403 || scheme == 0x0503;
	}

	bool isPssScheme(int scheme) {
		return scheme == 0x0804 || scheme == 0x0805 || scheme == 0x0806;
	}

	// 1 RSA, 2 EC secp256r1, 3 EC secp384r1, 0 otherwise. The bit length
	// mbedTLS reports for an EC key is its field's, and both accessors are the
	// same in 2.28 and 3.x.
	int kindOf(mbedtls_pk_context *pk) {
		mbedtls_pk_type_t type = mbedtls_pk_get_type(pk);
		if (type == MBEDTLS_PK_RSA) {
			return 1;
		}
		if (type == MBEDTLS_PK_ECKEY || type == MBEDTLS_PK_ECDSA) {
			size_t bits = mbedtls_pk_get_bitlen(pk);
			return bits == 256 ? 2 : bits == 384 ? 3 : 0;
		}
		return 0;
	}

	// Whether a key of `kind` can make or check a signature of `scheme`: TLS
	// 1.3 binds each ECDSA scheme to one curve.
	bool kindFits(int kind, int scheme) {
		if (scheme == 0x0403) {
			return kind == 2;
		}
		if (scheme == 0x0503) {
			return kind == 3;
		}
		return isPssScheme(scheme) && kind == 1;
	}

	// Parses certificates as TLS lists them, each a 3-byte length and its DER,
	// onto `crt`. False when the list is malformed or a certificate does not
	// parse.
	bool parseList(mbedtls_x509_crt *crt, const uint8_t *list, int length) {
		int at = 0;
		while (at < length) {
			if (length - at < 3) {
				return false;
			}
			int size = (list[at] << 16) | (list[at + 1] << 8) | list[at + 2];
			at += 3;
			if (size <= 0 || size > length - at) {
				return false;
			}
			if (mbedtls_x509_crt_parse_der(crt, list + at, (size_t)size) != 0) {
				return false;
			}
			at += size;
		}
		return true;
	}
}

bool crossbyte_quic_tls_available() {
	return true;
}

::Dynamic crossbyte_quic_kx_create(int group, const uint8_t *privateKey, int privateLength) {
	mbedtls_ecp_group_id id = group == kX25519 ? MBEDTLS_ECP_DP_CURVE25519
		: group == kSecp256r1 ? MBEDTLS_ECP_DP_SECP256R1
		: group == kSecp384r1 ? MBEDTLS_ECP_DP_SECP384R1
		: MBEDTLS_ECP_DP_NONE;
	if (id == MBEDTLS_ECP_DP_NONE) {
		return null();
	}
	KxState *state = new KxState(group);
	int rc = mbedtls_ecp_group_load(&state->grp, id);
	if (rc == 0) {
		if (privateKey != nullptr && privateLength > 0) {
			if (isMontgomery(group)) {
				// RFC 7748 §5: the scalar is the key little-endian, clamped.
				rc = privateLength == 32 ? mbedtls_mpi_read_binary_le(&state->d, privateKey, 32) : -1;
				if (rc == 0) {
					rc = mbedtls_mpi_set_bit(&state->d, 0, 0);
					rc |= mbedtls_mpi_set_bit(&state->d, 1, 0);
					rc |= mbedtls_mpi_set_bit(&state->d, 2, 0);
					rc |= mbedtls_mpi_set_bit(&state->d, 255, 0);
					rc |= mbedtls_mpi_set_bit(&state->d, 254, 1);
				}
			} else {
				rc = mbedtls_mpi_read_binary(&state->d, privateKey, (size_t)privateLength);
				if (rc == 0) {
					rc = mbedtls_ecp_check_privkey(&state->grp, &state->d);
				}
			}
			if (rc == 0) {
				rc = mbedtls_ecp_mul(&state->grp, &state->Q, &state->d, &state->grp.G, osRandom, nullptr);
			}
		} else {
			rc = mbedtls_ecp_gen_keypair(&state->grp, &state->d, &state->Q, osRandom, nullptr);
		}
	}
	if (rc != 0) {
		delete state;
		return null();
	}
	state->live = true;
	KxHandle *handle = new KxHandle();
	handle->create(state);
	return handle;
}

int crossbyte_quic_kx_public(::Dynamic kx, uint8_t *out, int capacity) {
	KxState *state = kxOf(kx);
	if (state == nullptr || out == nullptr || capacity <= 0) {
		return -1;
	}
	size_t length = 0;
	// For Curve25519 mbedTLS writes the u-coordinate, 32 bytes little-endian,
	// whatever the format asked for.
	int rc = mbedtls_ecp_point_write_binary(&state->grp, &state->Q, MBEDTLS_ECP_PF_UNCOMPRESSED, &length, out, (size_t)capacity);
	return rc == 0 ? (int)length : -1;
}

int crossbyte_quic_kx_shared(::Dynamic kx, const uint8_t *peer, int peerLength, uint8_t *out, int capacity) {
	KxState *state = kxOf(kx);
	if (state == nullptr || peer == nullptr || out == nullptr || peerLength <= 0) {
		return -1;
	}
	int size = (int)((state->grp.pbits + 7) / 8);
	if (capacity < size) {
		return -1;
	}
	if (isMontgomery(state->group) ? peerLength != 32 : peerLength != 2 * size + 1) {
		return -1;
	}
	mbedtls_ecp_point point;
	mbedtls_mpi z;
	mbedtls_ecp_point_init(&point);
	mbedtls_mpi_init(&z);
	// Reading checks the encoding; check_pubkey that the point is on the curve
	// (for X25519, that the coordinate is below p); compute_shared refuses the
	// point at infinity.
	int rc = mbedtls_ecp_point_read_binary(&state->grp, &point, peer, (size_t)peerLength);
	if (rc == 0) {
		rc = mbedtls_ecp_check_pubkey(&state->grp, &point);
	}
	if (rc == 0) {
		rc = mbedtls_ecdh_compute_shared(&state->grp, &z, &point, &state->d, osRandom, nullptr);
	}
	if (rc == 0) {
		rc = isMontgomery(state->group) ? mbedtls_mpi_write_binary_le(&z, out, (size_t)size) : mbedtls_mpi_write_binary(&z, out, (size_t)size);
	}
	mbedtls_mpi_free(&z);
	mbedtls_ecp_point_free(&point);
	if (rc != 0) {
		return -1;
	}
	if (isMontgomery(state->group)) {
		// RFC 7748 §6.1, RFC 8446 §7.4.2: an all-zero result means a peer
		// sent a point of small order, and the handshake must stop.
		uint8_t any = 0;
		for (int i = 0; i < size; i++) {
			any |= out[i];
		}
		if (any == 0) {
			return -1;
		}
	}
	return size;
}

void crossbyte_quic_kx_dispose(::Dynamic kx) {
	KxState *state = kxOf(kx);
	if (state != nullptr) {
		state->release();
	}
}

int crossbyte_quic_key_kind(::Dynamic key) {
	mbedtls_pk_context *pk = keyOf(key);
	return pk == nullptr ? 0 : kindOf(pk);
}

int crossbyte_quic_key_sign(::Dynamic key, int scheme, const uint8_t *data, int length, uint8_t *out, int capacity) {
	mbedtls_pk_context *pk = keyOf(key);
	mbedtls_md_type_t md = hashOfScheme(scheme);
	if (pk == nullptr || md == MBEDTLS_MD_NONE || data == nullptr || length < 0 || out == nullptr || capacity <= 0) {
		return -1;
	}
	if (!kindFits(kindOf(pk), scheme)) {
		return -2;
	}
	const mbedtls_md_info_t *info = mbedtls_md_info_from_type(md);
	unsigned char hash[64];
	size_t hashLength = mbedtls_md_get_size(info);
	if (mbedtls_md(info, data, (size_t)length, hash) != 0) {
		return -1;
	}

	_hx_ssl_init();
	std::lock_guard<std::mutex> guard(g_signLock);
	size_t signatureLength = 0;
	int rc;
	if (isPssScheme(scheme)) {
		// RSASSA-PSS with MGF1 over the same hash and a salt as long as the
		// hash, as RFC 8446 §4.2.3 requires: mbedTLS takes the hash length
		// whenever the key is large enough, which any key TLS accepts is.
		//
		// The padding is a property of the RSA context, and the context is
		// hxcpp's, which sys.ssl may be signing with on another thread with
		// PKCS#1 v1.5. So a copy is set to PSS and signs, and the key itself
		// is never changed.
		mbedtls_rsa_context rsa;
#if MBEDTLS_VERSION_NUMBER >= 0x03000000
		mbedtls_rsa_init(&rsa);
#else
		mbedtls_rsa_init(&rsa, MBEDTLS_RSA_PKCS_V21, md);
#endif
		rc = mbedtls_rsa_copy(&rsa, mbedtls_pk_rsa(*pk));
		size_t modulus = mbedtls_rsa_get_len(&rsa);
		if (rc == 0 && (size_t)capacity < modulus) {
			rc = -1;
		}
		if (rc == 0) {
			mbedtls_rsa_set_padding(&rsa, MBEDTLS_RSA_PKCS_V21, md);
#if MBEDTLS_VERSION_NUMBER >= 0x03000000
			rc = mbedtls_rsa_rsassa_pss_sign(&rsa, osRandom, nullptr, md, (unsigned int)hashLength, hash, out);
#else
			rc = mbedtls_rsa_rsassa_pss_sign(&rsa, osRandom, nullptr, MBEDTLS_RSA_PRIVATE, md, (unsigned int)hashLength, hash, out);
#endif
			signatureLength = modulus;
		}
		mbedtls_rsa_free(&rsa);
	} else {
#if MBEDTLS_VERSION_NUMBER >= 0x03000000
		rc = mbedtls_pk_sign(pk, md, hash, hashLength, out, (size_t)capacity, &signatureLength, osRandom, nullptr);
#else
		// 2.28 takes no capacity: it writes up to MBEDTLS_PK_SIGNATURE_MAX_SIZE.
		rc = capacity < (int)MBEDTLS_PK_SIGNATURE_MAX_SIZE ? -1
			: mbedtls_pk_sign(pk, md, hash, hashLength, out, &signatureLength, osRandom, nullptr);
#endif
	}
	mbedtls_platform_zeroize(hash, sizeof(hash));
	return rc == 0 ? (int)signatureLength : -1;
}

int crossbyte_quic_cert_verify_signature(const uint8_t *der, int derLength, int scheme, const uint8_t *data, int length,
		const uint8_t *signature, int signatureLength) {
	mbedtls_md_type_t md = hashOfScheme(scheme);
	if (der == nullptr || derLength <= 0 || md == MBEDTLS_MD_NONE || data == nullptr || length < 0 || signature == nullptr
		|| signatureLength <= 0) {
		return -1;
	}
	mbedtls_x509_crt crt;
	mbedtls_x509_crt_init(&crt);
	int result = -1;
	if (mbedtls_x509_crt_parse_der(&crt, der, (size_t)derLength) == 0) {
		mbedtls_pk_context *pk = &crt.pk;
		if (!kindFits(kindOf(pk), scheme)) {
			result = -2;
		} else {
			const mbedtls_md_info_t *info = mbedtls_md_info_from_type(md);
			unsigned char hash[64];
			size_t hashLength = mbedtls_md_get_size(info);
			if (mbedtls_md(info, data, (size_t)length, hash) == 0) {
				int rc;
				if (isEcdsaScheme(scheme)) {
					rc = mbedtls_pk_verify(pk, md, hash, hashLength, signature, (size_t)signatureLength);
				} else {
					mbedtls_pk_rsassa_pss_options options;
					options.mgf1_hash_id = md;
					options.expected_salt_len = (int)hashLength;
					rc = mbedtls_pk_verify_ext(MBEDTLS_PK_RSASSA_PSS, &options, pk, md, hash, hashLength, signature, (size_t)signatureLength);
				}
				result = rc == 0 ? 0 : 1;
			}
		}
	}
	mbedtls_x509_crt_free(&crt);
	return result;
}

int crossbyte_quic_chain_verify(const uint8_t *chain, int chainLength, const uint8_t *roots, int rootsLength, ::Dynamic systemRoots,
		int *flags) {
	if (flags != nullptr) {
		*flags = 0;
	}
	if (chain == nullptr || chainLength <= 0) {
		return kAlertBadCertificate;
	}
	mbedtls_x509_crt crt;
	mbedtls_x509_crt ownRoots;
	mbedtls_x509_crt_init(&crt);
	mbedtls_x509_crt_init(&ownRoots);
	int alert = 0;
	mbedtls_x509_crt *trust = nullptr;
	if (!parseList(&crt, chain, chainLength)) {
		alert = kAlertBadCertificate;
	} else if (roots != nullptr && rootsLength >= 0) {
		if (!parseList(&ownRoots, roots, rootsLength)) {
			alert = kAlertUnknownCa;
		} else {
			trust = &ownRoots;
		}
	} else {
		trust = certOf(systemRoots);
		if (trust == nullptr) {
			alert = kAlertUnknownCa;
		}
	}
	if (alert == 0) {
		uint32_t found = 0;
		int rc = mbedtls_x509_crt_verify(&crt, trust, nullptr, nullptr, &found, nullptr, nullptr);
		if (flags != nullptr) {
			*flags = (int)found;
		}
		if (rc != 0) {
			if ((found & (MBEDTLS_X509_BADCERT_EXPIRED | MBEDTLS_X509_BADCERT_FUTURE)) != 0) {
				alert = kAlertCertificateExpired;
			} else if ((found & MBEDTLS_X509_BADCERT_NOT_TRUSTED) != 0) {
				alert = kAlertUnknownCa;
			} else {
				alert = kAlertBadCertificate;
			}
		} else if (mbedtls_x509_crt_check_extended_key_usage(&crt, MBEDTLS_OID_SERVER_AUTH, MBEDTLS_OID_SIZE(MBEDTLS_OID_SERVER_AUTH)) != 0) {
			// An end entity whose extended key usage leaves out servers.
			alert = kAlertUnsupportedCertificate;
		}
	}
	mbedtls_x509_crt_free(&crt);
	mbedtls_x509_crt_free(&ownRoots);
	return alert;
}

#else

bool crossbyte_quic_tls_available() {
	return false;
}

::Dynamic crossbyte_quic_kx_create(int group, const uint8_t *privateKey, int privateLength) {
	(void)group; (void)privateKey; (void)privateLength;
	return null();
}

int crossbyte_quic_kx_public(::Dynamic kx, uint8_t *out, int capacity) {
	(void)kx; (void)out; (void)capacity;
	return -1;
}

int crossbyte_quic_kx_shared(::Dynamic kx, const uint8_t *peer, int peerLength, uint8_t *out, int capacity) {
	(void)kx; (void)peer; (void)peerLength; (void)out; (void)capacity;
	return -1;
}

void crossbyte_quic_kx_dispose(::Dynamic kx) {
	(void)kx;
}

int crossbyte_quic_key_kind(::Dynamic key) {
	(void)key;
	return 0;
}

int crossbyte_quic_key_sign(::Dynamic key, int scheme, const uint8_t *data, int length, uint8_t *out, int capacity) {
	(void)key; (void)scheme; (void)data; (void)length; (void)out; (void)capacity;
	return -1;
}

int crossbyte_quic_cert_verify_signature(const uint8_t *der, int derLength, int scheme, const uint8_t *data, int length,
		const uint8_t *signature, int signatureLength) {
	(void)der; (void)derLength; (void)scheme; (void)data; (void)length; (void)signature; (void)signatureLength;
	return -1;
}

int crossbyte_quic_chain_verify(const uint8_t *chain, int chainLength, const uint8_t *roots, int rootsLength, ::Dynamic systemRoots,
		int *flags) {
	(void)chain; (void)chainLength; (void)roots; (void)rootsLength; (void)systemRoots;
	if (flags != nullptr) {
		*flags = 0;
	}
	return 48;
}

#endif
