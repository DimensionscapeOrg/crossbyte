package crossbyte._internal.quic;

import haxe.io.Bytes;
#if cpp
import cpp.Pointer;
#end
#if (java || jvm)
import crossbyte._internal.quic.JvmQuicCrypto;
#end

/**
	The hashes and HMACs QUIC's key schedule needs, from whatever each target
	has: mbedTLS natively, `crypto` on Node, the JCE on the jvm.

	`isSupported` is false elsewhere (HashLink, Neko, the interpreter, a
	browser), and there QUIC is not offered: those targets either have no
	UDP, or no certificate verification a QUIC client could rely on.

	These run a few dozen times per handshake, not per packet, so they return
	fresh `Bytes`. Per-packet work is `QuicAead` and `QuicHeaderProtection`,
	which allocate nothing.
**/
final class QuicCrypto {
	public static var isSupported(get, never):Bool;

	@:noCompletion private static var __checked:Bool = false;
	@:noCompletion private static var __supported:Bool = false;

	@:noCompletion private static function get_isSupported():Bool {
		if (!__checked) {
			__checked = true;
			__supported = __probe();
		}
		return __supported;
	}

	@:noCompletion private static function __probe():Bool {
		#if cpp
		return NativeQuicCrypto.isAvailable();
		#elseif nodejs
		try {
			var ciphers:Array<String> = node().getCiphers();
			return ciphers.indexOf("aes-128-gcm") >= 0 && ciphers.indexOf("aes-256-gcm") >= 0 && ciphers.indexOf("chacha20-poly1305") >= 0
				&& ciphers.indexOf("aes-128-ecb") >= 0 && ciphers.indexOf("chacha20") >= 0;
		} catch (_:Dynamic) {
			return false;
		}
		#elseif (java || jvm)
		try {
			QuicJvmCipher.getInstance("AES/GCM/NoPadding");
			QuicJvmCipher.getInstance("AES/ECB/NoPadding");
			QuicJvmMac.getInstance("HmacSHA384");
			return true;
		} catch (_:Dynamic) {
			return false;
		}
		#else
		return false;
		#end
	}

	/** The digest of `length` bytes of `data` from `offset`. **/
	public static function hash(hash:QuicHash, data:Bytes, offset:Int = 0, length:Int = -1):Bytes {
		if (length < 0) {
			length = data.length - offset;
		}
		var out:Bytes = Bytes.alloc(hash.length);
		#if cpp
		var rc:Int = NativeQuicCrypto.hash(hash, __pointer(data, offset, length), length, cast Pointer.arrayElem(out.getData(), 0));
		if (rc != 0) {
			throw 'QUIC hash failed: $rc';
		}
		#elseif nodejs
		var digest:Dynamic = node().createHash(hash == SHA384 ? "sha384" : "sha256").update(view(data, offset, length)).digest();
		__copyOut(digest, out);
		#elseif (java || jvm)
		var digest:QuicJvmDigest = QuicJvmDigest.getInstance(hash == SHA384 ? "SHA-384" : "SHA-256");
		digest.update(data.getData(), offset, length);
		out = Bytes.ofData(digest.digest());
		#else
		__unsupported();
		#end
		return out;
	}

	/** HMAC of `length` bytes of `data` from `offset` under `key`. **/
	public static function hmac(hash:QuicHash, key:Bytes, data:Bytes, offset:Int = 0, length:Int = -1):Bytes {
		if (length < 0) {
			length = data.length - offset;
		}
		var out:Bytes = Bytes.alloc(hash.length);
		#if cpp
		var rc:Int = NativeQuicCrypto.hmac(hash, __pointer(key, 0, key.length), key.length, __pointer(data, offset, length), length,
			cast Pointer.arrayElem(out.getData(), 0));
		if (rc != 0) {
			throw 'QUIC HMAC failed: $rc';
		}
		#elseif nodejs
		var mac:Dynamic = node().createHmac(hash == SHA384 ? "sha384" : "sha256", view(key, 0, key.length));
		var digest:Dynamic = mac.update(view(data, offset, length)).digest();
		__copyOut(digest, out);
		#elseif (java || jvm)
		var name:String = hash == SHA384 ? "HmacSHA384" : "HmacSHA256";
		var mac:QuicJvmMac = QuicJvmMac.getInstance(name);
		// A zero-length key is legal HMAC, and refused by SecretKeySpec; HMAC
		// pads a key to the block with zeros, so one zero byte is the same key.
		mac.init(new QuicJvmSecretKey(key.length == 0 ? Bytes.alloc(1).getData() : key.getData(), name));
		mac.update(data.getData(), offset, length);
		out = Bytes.ofData(mac.doFinal());
		#else
		__unsupported();
		#end
		return out;
	}

	@:noCompletion private static function __unsupported():Void {
		throw "QUIC cryptography is not supported on this target";
	}

	#if cpp
	@:noCompletion private static var __empty:Bytes = Bytes.alloc(1);

	/** A pointer to `bytes[offset]`, or to a byte of its own when there is nothing to point at. **/
	@:noCompletion public static inline function __pointer(bytes:Bytes, offset:Int, length:Int):Pointer<cpp.UInt8> {
		return length > 0 ? Pointer.arrayElem(bytes.getData(), offset) : Pointer.arrayElem(__empty.getData(), 0);
	}
	#end

	#if nodejs
	@:noCompletion private static var __node:Dynamic = null;

	/** Node's `crypto` module. **/
	@:noCompletion public static function node():Dynamic {
		if (__node == null) {
			__node = js.Lib.require("crypto");
		}
		return __node;
	}

	/**
		A `Buffer` over `length` bytes of `bytes` from `offset`: a view, nothing
		copied.

		Not inline: an inlined argument makes Haxe hoist the method of a call
		such as `createHash(...).update(view(...))` into a variable and call it
		without its object, which Node's Hash refuses.
	**/
	@:noCompletion public static function view(bytes:Bytes, offset:Int, length:Int):Dynamic {
		var array:js.lib.Uint8Array = @:privateAccess bytes.b;
		return js.Syntax.code("Buffer.from({0}.buffer, {0}.byteOffset + {1}, {2})", array, offset, length);
	}

	@:noCompletion private static inline function __copyOut(buffer:Dynamic, out:Bytes):Void {
		buffer.copy(view(out, 0, out.length), 0);
	}
	#end
}
