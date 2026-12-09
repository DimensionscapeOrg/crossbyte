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
	One ephemeral key pair for TLS 1.3's key exchange (RFC 8446 §4.2.8,
	§7.4.2): the public half a key_share carries, and the shared secret with
	a peer's.

	Natively it is mbedTLS; on Node, `crypto`; on the jvm, the JCE, through
	the standard encodings (an X.509 SubjectPublicKeyInfo around the raw
	public key) so no curve-specific class is needed. Every peer key is
	checked before use: a point off the curve, or an X25519 result of all
	zeros, is a failed exchange, not a secret.
**/
final class TlsKeyShare {
	public final group:Int;

	/**
		The public key as key_share carries it: 32 bytes for X25519, the
		uncompressed point for the NIST curves. On the jvm, null for a key
		made from a given private key, which only the tests do.
	**/
	public final publicKey:Null<Bytes>;

	#if cpp
	@:noCompletion private var __kx:Dynamic;
	#elseif nodejs
	@:noCompletion private var __private:Dynamic = null;
	@:noCompletion private var __ecdh:Dynamic = null;
	#elseif (java || jvm)
	@:noCompletion private var __private:Null<QuicJvmPrivateKey> = null;
	#end

	// SubjectPublicKeyInfo and PKCS#8 prefixes: the DER that goes before a raw
	// key to make the encoding the platforms take.
	@:noCompletion private static inline var SPKI_X25519:String = "302a300506032b656e032100";
	@:noCompletion private static inline var PKCS8_X25519:String = "302e020100300506032b656e04220420";
	@:noCompletion private static inline var SPKI_P256:String = "3059301306072a8648ce3d020106082a8648ce3d030107034200";
	@:noCompletion private static inline var SPKI_P384:String = "3076301006072a8648ce3d020106052b81040022036200";

	/**
		A fresh key pair for `group`, or, for the tests, the pair of the
		private key given. Throws for a group this target cannot compute.
	**/
	public function new(group:Int, ?privateKey:Bytes) {
		this.group = group;
		#if cpp
		// A byte to point at when no private key is given: a length of 0 says so.
		var given:Bytes = privateKey == null ? Bytes.alloc(1) : privateKey;
		__kx = NativeQuicTls.kxCreate(group, Pointer.arrayElem(given.getData(), 0), privateKey == null ? 0 : privateKey.length);
		if (__kx == null) {
			throw 'cannot make a ${TlsNamedGroup.name(group)} key share';
		}
		var out:Bytes = Bytes.alloc(133);
		var length:Int = NativeQuicTls.kxPublic(__kx, cast Pointer.arrayElem(out.getData(), 0), out.length);
		if (length <= 0) {
			throw "cannot write the key share";
		}
		publicKey = out.sub(0, length);
		#elseif nodejs
		var crypto:Dynamic = QuicCrypto.node();
		if (group == TlsNamedGroup.X25519) {
			if (privateKey == null) {
				__private = crypto.generateKeyPairSync("x25519").privateKey;
			} else {
				__private = crypto.createPrivateKey({key: __buffer(Bytes.ofHex(PKCS8_X25519 + privateKey.toHex())), format: "der", type: "pkcs8"});
			}
			var spki:Dynamic = crypto.createPublicKey(__private).export({format: "der", type: "spki"});
			publicKey = __bytes(spki).sub(Std.int(SPKI_X25519.length / 2), 32);
		} else if (group == TlsNamedGroup.SECP256R1 || group == TlsNamedGroup.SECP384R1) {
			__ecdh = crypto.createECDH(group == TlsNamedGroup.SECP256R1 ? "prime256v1" : "secp384r1");
			if (privateKey == null) {
				__ecdh.generateKeys();
			} else {
				__ecdh.setPrivateKey(__buffer(privateKey));
			}
			publicKey = __bytes(__ecdh.getPublicKey());
		} else {
			throw 'cannot make a ${TlsNamedGroup.name(group)} key share';
		}
		#elseif (java || jvm)
		if (group == TlsNamedGroup.X25519) {
			if (privateKey == null) {
				var pair:QuicJvmKeyPair = QuicJvmKeyPairGenerator.getInstance("X25519").generateKeyPair();
				__private = pair.getPrivate();
				var spki:Bytes = Bytes.ofData(pair.getPublic().getEncoded());
				publicKey = spki.sub(spki.length - 32, 32);
			} else {
				var spec:QuicJvmPkcs8KeySpec = new QuicJvmPkcs8KeySpec(Bytes.ofHex(PKCS8_X25519 + privateKey.toHex()).getData());
				__private = QuicJvmKeyFactory.getInstance("X25519").generatePrivate(spec);
				publicKey = null;
			}
		} else if (group == TlsNamedGroup.SECP256R1 || group == TlsNamedGroup.SECP384R1) {
			if (privateKey == null) {
				var generator:QuicJvmKeyPairGenerator = QuicJvmKeyPairGenerator.getInstance("EC");
				generator.initialize(new QuicJvmEcGenSpec(group == TlsNamedGroup.SECP256R1 ? "secp256r1" : "secp384r1"));
				var pair:QuicJvmKeyPair = generator.generateKeyPair();
				__private = pair.getPrivate();
				var spki:Bytes = Bytes.ofData(pair.getPublic().getEncoded());
				var point:Int = group == TlsNamedGroup.SECP256R1 ? 65 : 97;
				publicKey = spki.sub(spki.length - point, point);
			} else {
				__private = QuicJvmKeyFactory.getInstance("EC").generatePrivate(new QuicJvmPkcs8KeySpec(__ecPkcs8(group, privateKey).getData()));
				publicKey = null;
			}
		} else {
			throw 'cannot make a ${TlsNamedGroup.name(group)} key share';
		}
		#else
		publicKey = null;
		throw "TLS key exchange is not supported on this target";
		#end
	}

	/**
		The shared secret with the peer's public key `peer`, or null when the
		peer's key is not a valid one for the group: the handshake then ends
		with illegal_parameter.
	**/
	public function shared(peer:Bytes):Null<Bytes> {
		var expected:Int = group == TlsNamedGroup.X25519 ? 32 : group == TlsNamedGroup.SECP256R1 ? 65 : 97;
		if (peer == null || peer.length != expected) {
			return null;
		}
		#if cpp
		var out:Bytes = Bytes.alloc(48);
		var length:Int = NativeQuicTls.kxShared(__kx, Pointer.arrayElem(peer.getData(), 0), peer.length, cast Pointer.arrayElem(out.getData(), 0),
			out.length);
		return length > 0 ? out.sub(0, length) : null;
		#elseif nodejs
		try {
			var secret:Bytes;
			if (__ecdh != null) {
				secret = __bytes(__ecdh.computeSecret(__buffer(peer)));
			} else {
				var crypto:Dynamic = QuicCrypto.node();
				var key:Dynamic = crypto.createPublicKey({key: __buffer(Bytes.ofHex(SPKI_X25519 + peer.toHex())), format: "der", type: "spki"});
				secret = __bytes(crypto.diffieHellman({privateKey: __private, publicKey: key}));
			}
			return __zero(secret) ? null : secret;
		} catch (_:Dynamic) {
			return null;
		}
		#elseif (java || jvm)
		try {
			var factory:QuicJvmKeyFactory;
			var spki:String;
			var agreement:QuicJvmKeyAgreement;
			if (group == TlsNamedGroup.X25519) {
				factory = QuicJvmKeyFactory.getInstance("X25519");
				spki = SPKI_X25519;
				agreement = QuicJvmKeyAgreement.getInstance("X25519");
			} else {
				if (!__onCurve(group, peer)) {
					return null;
				}
				factory = QuicJvmKeyFactory.getInstance("EC");
				spki = group == TlsNamedGroup.SECP256R1 ? SPKI_P256 : SPKI_P384;
				agreement = QuicJvmKeyAgreement.getInstance("ECDH");
			}
			var key:QuicJvmPublicKey = factory.generatePublic(new QuicJvmX509KeySpec(Bytes.ofHex(spki + peer.toHex()).getData()));
			agreement.init(__private);
			agreement.doPhase(key, true);
			var secret:Bytes = Bytes.ofData(agreement.generateSecret());
			return __zero(secret) ? null : secret;
		} catch (_:Dynamic) {
			return null;
		}
		#else
		return null;
		#end
	}

	/** Forgets the private key now, where the platform allows. **/
	public function dispose():Void {
		#if cpp
		if (__kx != null) {
			NativeQuicTls.kxDispose(__kx);
			__kx = null;
		}
		#elseif nodejs
		__private = null;
		__ecdh = null;
		#elseif (java || jvm)
		__private = null;
		#end
	}

	@:noCompletion private static var __computable:Map<Int, Bool> = new Map();

	/** Whether this target can compute `group`. **/
	public static function canCompute(group:Int):Bool {
		if (!__computable.exists(group)) {
			var ok:Bool = false;
			if (QuicCrypto.isSupported) {
				try {
					var share:TlsKeyShare = new TlsKeyShare(group);
					ok = share.publicKey != null;
					share.dispose();
				} catch (_:Dynamic) {
					ok = false;
				}
			}
			__computable.set(group, ok);
		}
		return __computable.get(group);
	}

	@:noCompletion private static function __zero(secret:Bytes):Bool {
		var any:Int = 0;
		for (i in 0...secret.length) {
			any |= secret.get(i);
		}
		return any == 0;
	}

	#if nodejs
	// Not inline, for the reason QuicCrypto.view is not.
	@:noCompletion private static function __buffer(bytes:Bytes):Dynamic {
		return QuicCrypto.view(bytes, 0, bytes.length);
	}

	@:noCompletion private static function __bytes(buffer:Dynamic):Bytes {
		var length:Int = buffer.length;
		var out:Bytes = Bytes.alloc(length);
		buffer.copy(QuicCrypto.view(out, 0, length), 0);
		return out;
	}
	#end

	#if (java || jvm)
	/** A PKCS#8 EC private key with no public key in it, for the curve `group`: what the JCE reads a bare scalar from. **/
	@:noCompletion private static function __ecPkcs8(group:Int, scalar:Bytes):Bytes {
		var oid:String = group == TlsNamedGroup.SECP256R1 ? "06082a8648ce3d030107" : "06052b81040022";
		var algorithm:String = "06072a8648ce3d0201" + oid;
		var algorithmSeq:String = "30" + __len(algorithm.length >> 1) + algorithm;
		var ecPrivate:String = "020101" + "04" + __len(scalar.length) + scalar.toHex();
		var ecSeq:String = "30" + __len(ecPrivate.length >> 1) + ecPrivate;
		var octets:String = "04" + __len(ecSeq.length >> 1) + ecSeq;
		var body:String = "020100" + algorithmSeq + octets;
		return Bytes.ofHex("30" + __len(body.length >> 1) + body);
	}

	@:noCompletion private static function __len(length:Int):String {
		return length < 128 ? StringTools.hex(length, 2) : "81" + StringTools.hex(length, 2);
	}

	/** Whether the uncompressed point `peer` lies on the curve: y^2 = x^3 - 3x + b (mod p). **/
	@:noCompletion private static function __onCurve(group:Int, peer:Bytes):Bool {
		var size:Int = (peer.length - 1) >> 1;
		if (peer.get(0) != 0x04) {
			return false;
		}
		var p:QuicJvmBigInteger;
		var b:QuicJvmBigInteger;
		if (group == TlsNamedGroup.SECP256R1) {
			p = new QuicJvmBigInteger("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff", 16);
			b = new QuicJvmBigInteger("5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b", 16);
		} else {
			p = new QuicJvmBigInteger("fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffff", 16);
			b = new QuicJvmBigInteger("b3312fa7e23ee7e4988e056be3f82d19181d9c6efe8141120314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef", 16);
		}
		var x:QuicJvmBigInteger = new QuicJvmBigInteger(1, peer.sub(1, size).getData());
		var y:QuicJvmBigInteger = new QuicJvmBigInteger(1, peer.sub(1 + size, size).getData());
		if (x.compareTo(p) >= 0 || y.compareTo(p) >= 0) {
			return false;
		}
		var three:QuicJvmBigInteger = new QuicJvmBigInteger("3", 10);
		var left:QuicJvmBigInteger = y.multiply(y).mod(p);
		var right:QuicJvmBigInteger = x.multiply(x).multiply(x).subtract(three.multiply(x)).add(b).mod(p);
		return left.compareTo(right) == 0;
	}
	#end
}
