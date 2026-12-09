package crossbyte._internal.quic.tls;

/**
	The signature schemes (RFC 8446 §4.2.3) a CertificateVerify can be made
	with, by code point.

	TLS 1.3 forbids PKCS#1 v1.5 there, and binds each ECDSA scheme to one
	curve. Ed25519 is checked only where the platform reads Ed25519
	certificates (Node); mbedTLS and the jvm before Java 15 do not.
**/
final class TlsSignatureScheme {
	public static inline var ECDSA_SECP256R1_SHA256:Int = 0x0403;
	public static inline var ECDSA_SECP384R1_SHA384:Int = 0x0503;
	public static inline var RSA_PSS_RSAE_SHA256:Int = 0x0804;
	public static inline var RSA_PSS_RSAE_SHA384:Int = 0x0805;
	public static inline var RSA_PSS_RSAE_SHA512:Int = 0x0806;
	public static inline var ED25519:Int = 0x0807;

	/** The digest the scheme signs, as a name the platforms know: "sha256", "sha384", "sha512", or null for Ed25519's. **/
	public static function digest(scheme:Int):Null<String> {
		return switch (scheme) {
			case ECDSA_SECP256R1_SHA256 | RSA_PSS_RSAE_SHA256: "sha256";
			case ECDSA_SECP384R1_SHA384 | RSA_PSS_RSAE_SHA384: "sha384";
			case RSA_PSS_RSAE_SHA512: "sha512";
			default: null;
		}
	}

	/** Bytes in the scheme's digest: the PSS salt length TLS requires. **/
	public static function digestLength(scheme:Int):Int {
		return switch (digest(scheme)) {
			case "sha256": 32;
			case "sha384": 48;
			case "sha512": 64;
			default: 0;
		}
	}

	public static inline function isEcdsa(scheme:Int):Bool {
		return scheme == ECDSA_SECP256R1_SHA256 || scheme == ECDSA_SECP384R1_SHA384;
	}

	public static inline function isPss(scheme:Int):Bool {
		return scheme == RSA_PSS_RSAE_SHA256 || scheme == RSA_PSS_RSAE_SHA384 || scheme == RSA_PSS_RSAE_SHA512;
	}

	/**
		The schemes this target can check a server's CertificateVerify with,
		in the order a client lists them: ECDSA first, which most QUIC servers
		sign with, then RSA-PSS.
	**/
	public static function verifiable():Array<Int> {
		return TlsSignatures.supportedSchemes();
	}

	/** The content a CertificateVerify signs (RFC 8446 §4.4.3): 64 spaces, the context string, a zero, and the transcript hash. **/
	public static function content(server:Bool, transcriptHash:haxe.io.Bytes):haxe.io.Bytes {
		var context:String = server ? "TLS 1.3, server CertificateVerify" : "TLS 1.3, client CertificateVerify";
		var out:haxe.io.Bytes = haxe.io.Bytes.alloc(64 + context.length + 1 + transcriptHash.length);
		out.fill(0, 64, 0x20);
		out.blit(64, haxe.io.Bytes.ofString(context), 0, context.length);
		out.set(64 + context.length, 0);
		out.blit(64 + context.length + 1, transcriptHash, 0, transcriptHash.length);
		return out;
	}
}
