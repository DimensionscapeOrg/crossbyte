package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicCrypto;
import haxe.io.Bytes;
#if cpp
import cpp.Pointer;
import crossbyte._internal.quic.NativeQuicTls;
#end
#if (java || jvm)
import crossbyte._internal.quic.JvmQuicCrypto;
#end

/**
	Checks a CertificateVerify's signature with the public key of the
	certificate it came with (RFC 8446 §4.4.3), through each target's own
	code: mbedTLS natively, `crypto` on Node, the JCE on the jvm.

	The key must fit the scheme: an ECDSA scheme names its curve, and RSA-PSS
	needs an RSA key. A key that does not fit fails the check rather than
	being tried another way.
**/
final class TlsSignatures {
	@:noCompletion private static var __schemes:Null<Array<Int>> = null;

	/** The schemes this target can check, in the order a client offers them. **/
	public static function supportedSchemes():Array<Int> {
		if (__schemes == null) {
			var schemes:Array<Int> = [];
			if (QuicCrypto.isSupported) {
				schemes.push(TlsSignatureScheme.ECDSA_SECP256R1_SHA256);
				schemes.push(TlsSignatureScheme.ECDSA_SECP384R1_SHA384);
				if (__pssAvailable()) {
					schemes.push(TlsSignatureScheme.RSA_PSS_RSAE_SHA256);
					schemes.push(TlsSignatureScheme.RSA_PSS_RSAE_SHA384);
					schemes.push(TlsSignatureScheme.RSA_PSS_RSAE_SHA512);
				}
				#if nodejs
				schemes.push(TlsSignatureScheme.ED25519);
				#end
			}
			__schemes = schemes;
		}
		return __schemes;
	}

	/** Whether `signature` over `data` holds for `scheme` under the key of the certificate `der`. **/
	public static function verify(scheme:Int, der:Bytes, data:Bytes, signature:Bytes):Bool {
		if (supportedSchemes().indexOf(scheme) < 0 || der == null || der.length == 0 || signature == null || signature.length == 0) {
			return false;
		}
		#if cpp
		return NativeQuicTls.certVerifySignature(Pointer.arrayElem(der.getData(), 0), der.length, scheme, QuicCrypto.__pointer(data, 0, data.length),
			data.length, Pointer.arrayElem(signature.getData(), 0), signature.length) == 0;
		#elseif nodejs
		try {
			var crypto:Dynamic = QuicCrypto.node();
			var certificate:Dynamic = js.Syntax.code("new ({0}).X509Certificate({1})", crypto, QuicCrypto.view(der, 0, der.length));
			var key:Dynamic = certificate.publicKey;
			if (!keyFits(scheme, key.asymmetricKeyType, key.asymmetricKeyDetails == null ? null : key.asymmetricKeyDetails.namedCurve)) {
				return false;
			}
			var options:Dynamic = {key: key};
			if (TlsSignatureScheme.isEcdsa(scheme)) {
				options.dsaEncoding = "der";
			} else if (TlsSignatureScheme.isPss(scheme)) {
				options.padding = crypto.constants.RSA_PKCS1_PSS_PADDING;
				options.saltLength = TlsSignatureScheme.digestLength(scheme);
			}
			return crypto.verify(TlsSignatureScheme.digest(scheme), QuicCrypto.view(data, 0, data.length), options,
				QuicCrypto.view(signature, 0, signature.length));
		} catch (_:Dynamic) {
			return false;
		}
		#elseif (java || jvm)
		try {
			var certificate:QuicJvmCertificate = QuicJvmCertificateFactory.getInstance("X.509").generateCertificate(new QuicJvmByteInput(der.getData()));
			var key:QuicJvmPublicKey = certificate.getPublicKey();
			if (!keyFits(scheme, key.getAlgorithm() == "EC" ? "ec" : key.getAlgorithm() == "RSA" ? "rsa" : "", curveOf(Bytes.ofData(key.getEncoded())))) {
				return false;
			}
			var signer:QuicJvmSignature = jvmSignature(scheme);
			signer.initVerify(key);
			signer.update(data.getData(), 0, data.length);
			return signer.verify(signature.getData());
		} catch (_:Dynamic) {
			return false;
		}
		#else
		return false;
		#end
	}

	/**
		Whether a key of `type` ("ec", "rsa", "ed25519", as Node names them)
		on `curve` ("prime256v1", "secp384r1") can sign `scheme`.
	**/
	public static function keyFits(scheme:Int, type:Null<String>, curve:Null<String>):Bool {
		return switch (scheme) {
			case TlsSignatureScheme.ECDSA_SECP256R1_SHA256: type == "ec" && curve == "prime256v1";
			case TlsSignatureScheme.ECDSA_SECP384R1_SHA384: type == "ec" && curve == "secp384r1";
			case TlsSignatureScheme.RSA_PSS_RSAE_SHA256 | TlsSignatureScheme.RSA_PSS_RSAE_SHA384 | TlsSignatureScheme.RSA_PSS_RSAE_SHA512: type == "rsa";
			case TlsSignatureScheme.ED25519: type == "ed25519";
			default: false;
		}
	}

	/**
		The named curve an encoded EC key (a SubjectPublicKeyInfo or PKCS#8)
		is on, by the OID in it, as Node names it; null for any other.
	**/
	public static function curveOf(encoded:Bytes):Null<String> {
		var hex:String = encoded.toHex();
		if (hex.indexOf("06082a8648ce3d030107") >= 0) {
			return "prime256v1";
		}
		if (hex.indexOf("06052b81040022") >= 0) {
			return "secp384r1";
		}
		return null;
	}

	@:noCompletion private static function __pssAvailable():Bool {
		#if (java || jvm)
		// RSASSA-PSS reached the JDK in Java 11 and later updates of Java 8.
		try {
			jvmSignature(TlsSignatureScheme.RSA_PSS_RSAE_SHA256);
			return true;
		} catch (_:Dynamic) {
			return false;
		}
		#else
		return true;
		#end
	}

	#if (java || jvm)
	/** A JCE Signature set up for `scheme`. **/
	public static function jvmSignature(scheme:Int):QuicJvmSignature {
		return switch (scheme) {
			case TlsSignatureScheme.ECDSA_SECP256R1_SHA256: QuicJvmSignature.getInstance("SHA256withECDSA");
			case TlsSignatureScheme.ECDSA_SECP384R1_SHA384: QuicJvmSignature.getInstance("SHA384withECDSA");
			case TlsSignatureScheme.RSA_PSS_RSAE_SHA256 | TlsSignatureScheme.RSA_PSS_RSAE_SHA384 | TlsSignatureScheme.RSA_PSS_RSAE_SHA512:
				var signer:QuicJvmSignature = QuicJvmSignature.getInstance("RSASSA-PSS");
				var parameters:QuicJvmPssSpec = switch (scheme) {
					case TlsSignatureScheme.RSA_PSS_RSAE_SHA256: new QuicJvmPssSpec("SHA-256", "MGF1", QuicJvmMgf1Spec.SHA256, 32, 1);
					case TlsSignatureScheme.RSA_PSS_RSAE_SHA384: new QuicJvmPssSpec("SHA-384", "MGF1", QuicJvmMgf1Spec.SHA384, 48, 1);
					default: new QuicJvmPssSpec("SHA-512", "MGF1", QuicJvmMgf1Spec.SHA512, 64, 1);
				}
				signer.setParameter(parameters);
				signer;
			default: throw 'no signature for scheme $scheme';
		}
	}
	#end
}
