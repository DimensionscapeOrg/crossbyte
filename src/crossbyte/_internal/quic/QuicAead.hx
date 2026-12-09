package crossbyte._internal.quic;

import haxe.io.Bytes;
#if cpp
import cpp.Pointer;
#end
#if (java || jvm)
import crossbyte._internal.quic.JvmQuicCrypto;
import crossbyte.net._internal.reliable.ChaCha20Poly1305;
#end

/**
	One packet protection key: the AEAD a cipher suite names, keyed once,
	sealing and opening packets in place (RFC 9001 §5.3).

	The associated data is the packet's header, which lies in front of the
	payload in the same buffer, so both are given as ranges of one `Bytes`.
	The 16-byte tag follows the payload.

	Natively the key lives in an mbedTLS context set up once; on Node and the
	jvm the platform's cipher is set up per packet, as their APIs require.
	The jvm's Java 8 has no ChaCha20-Poly1305, so there it is reliable UDP's
	own.
**/
final class QuicAead {
	public static inline var TAG_LENGTH:Int = 16;
	public static inline var NONCE_LENGTH:Int = 12;

	public final suite:QuicCipherSuite;

	#if cpp
	@:noCompletion private var __context:Dynamic;
	#elseif nodejs
	@:noCompletion private final __key:Dynamic;
	@:noCompletion private final __algorithm:String;
	#elseif (java || jvm)
	@:noCompletion private var __cipher:Null<QuicJvmCipher> = null;
	@:noCompletion private var __key:Null<QuicJvmSecretKey> = null;
	@:noCompletion private var __chacha:Null<ChaCha20Poly1305> = null;
	#end

	public function new(suite:QuicCipherSuite, key:Bytes) {
		this.suite = suite;
		if (key.length != suite.keyLength) {
			throw 'a ${suite.keyLength}-byte key is needed, not ${key.length}';
		}
		#if cpp
		__context = NativeQuicCrypto.aeadCreate(suite.isChaCha ? 1 : 0, Pointer.arrayElem(key.getData(), 0), key.length);
		if (__context == null) {
			throw "QUIC AEAD key setup failed";
		}
		#elseif nodejs
		__algorithm = switch (suite) {
			case AES_128_GCM_SHA256: "aes-128-gcm";
			case AES_256_GCM_SHA384: "aes-256-gcm";
			default: "chacha20-poly1305";
		}
		// A copy: the caller wipes its own.
		__key = js.Syntax.code("Buffer.from({0})", QuicCrypto.view(key, 0, key.length));
		#elseif (java || jvm)
		if (suite.isChaCha) {
			__chacha = new ChaCha20Poly1305(key);
		} else {
			__cipher = QuicJvmCipher.getInstance("AES/GCM/NoPadding");
			__key = new QuicJvmSecretKey(key.getData(), "AES");
		}
		#else
		throw "QUIC cryptography is not supported on this target";
		#end
	}

	/**
		Seals `length` bytes of `bytes` from `offset` in place under the
		12-byte `nonce`, and writes the tag after them; the associated data is
		`aadLength` bytes from `aadOffset`. `bytes` must have room for the tag.
	**/
	public function seal(nonce:Bytes, bytes:Bytes, aadOffset:Int, aadLength:Int, offset:Int, length:Int):Void {
		#if cpp
		var data = bytes.getData();
		var rc:Int = NativeQuicCrypto.aeadSeal(__context, Pointer.arrayElem(nonce.getData(), 0), QuicCrypto.__pointer(bytes, aadOffset, aadLength),
			aadLength, QuicCrypto.__pointer(bytes, offset, length), length, cast Pointer.arrayElem(data, offset));
		if (rc != 0) {
			throw 'QUIC AEAD seal failed: $rc';
		}
		#elseif nodejs
		var cipher:Dynamic = QuicCrypto.node().createCipheriv(__algorithm, __key, QuicCrypto.view(nonce, 0, NONCE_LENGTH), {authTagLength: TAG_LENGTH});
		cipher.setAAD(QuicCrypto.view(bytes, aadOffset, aadLength), {plaintextLength: length});
		var sealed:Dynamic = cipher.update(QuicCrypto.view(bytes, offset, length));
		js.Syntax.code("{0}.final()", cipher);
		var target:Dynamic = QuicCrypto.view(bytes, offset, length + TAG_LENGTH);
		sealed.copy(target, 0);
		cipher.getAuthTag().copy(target, length);
		#elseif (java || jvm)
		if (__chacha != null) {
			__chacha.seal(nonce, 0, bytes, aadOffset, aadLength, bytes, offset, length, bytes, offset);
			return;
		}
		var data = bytes.getData();
		__cipher.init(QuicJvmCipher.ENCRYPT_MODE, __key, new QuicJvmGcmSpec(TAG_LENGTH * 8, nonce.getData()));
		if (aadLength > 0) {
			__cipher.updateAAD(data, aadOffset, aadLength);
		}
		__cipher.doFinal(data, offset, length, data, offset);
		#end
	}

	/**
		Opens `length` bytes of `bytes` from `offset`, the last 16 the tag, in
		place. True when the tag checks out, the plaintext then where the
		ciphertext was; false otherwise, and what was there is not to be
		trusted.
	**/
	public function open(nonce:Bytes, bytes:Bytes, aadOffset:Int, aadLength:Int, offset:Int, length:Int):Bool {
		if (length < TAG_LENGTH) {
			return false;
		}
		#if cpp
		var data = bytes.getData();
		return NativeQuicCrypto.aeadOpen(__context, Pointer.arrayElem(nonce.getData(), 0), QuicCrypto.__pointer(bytes, aadOffset, aadLength), aadLength,
			Pointer.arrayElem(data, offset), length, cast Pointer.arrayElem(data, offset)) == 0;
		#elseif nodejs
		var plain:Int = length - TAG_LENGTH;
		try {
			var decipher:Dynamic = QuicCrypto.node()
				.createDecipheriv(__algorithm, __key, QuicCrypto.view(nonce, 0, NONCE_LENGTH), {authTagLength: TAG_LENGTH});
			decipher.setAAD(QuicCrypto.view(bytes, aadOffset, aadLength), {plaintextLength: plain});
			decipher.setAuthTag(QuicCrypto.view(bytes, offset + plain, TAG_LENGTH));
			var opened:Dynamic = decipher.update(QuicCrypto.view(bytes, offset, plain));
			// Throws for a tag that does not check out, before anything is
			// copied back.
			js.Syntax.code("{0}.final()", decipher);
			opened.copy(QuicCrypto.view(bytes, offset, plain), 0);
			return true;
		} catch (_:Dynamic) {
			return false;
		}
		#elseif (java || jvm)
		if (__chacha != null) {
			return __chacha.open(nonce, 0, bytes, aadOffset, aadLength, bytes, offset, length - TAG_LENGTH, bytes, offset);
		}
		var data = bytes.getData();
		try {
			__cipher.init(QuicJvmCipher.DECRYPT_MODE, __key, new QuicJvmGcmSpec(TAG_LENGTH * 8, nonce.getData()));
			if (aadLength > 0) {
				__cipher.updateAAD(data, aadOffset, aadLength);
			}
			// Copy-safe by the JCE's contract: the tag is checked before
			// anything is written over the input.
			__cipher.doFinal(data, offset, length, data, offset);
			return true;
		} catch (_:Dynamic) {
			return false;
		}
		#else
		return false;
		#end
	}

	/** Wipes the key now, where the platform allows; the key cannot be used after. **/
	public function dispose():Void {
		#if cpp
		if (__context != null) {
			NativeQuicCrypto.dispose(__context);
			__context = null;
		}
		#elseif (java || jvm)
		__cipher = null;
		__key = null;
		__chacha = null;
		#end
	}
}
