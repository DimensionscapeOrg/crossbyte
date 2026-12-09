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
	Header protection (RFC 9001 §5.4): a mask made from a 16-byte sample of
	the protected payload hides the first byte's low bits and the packet
	number, so the network sees neither.

	The sample starts four bytes after where the packet number starts,
	whatever the packet number's length, which is why a packet must carry at
	least four bytes of packet number and payload before its tag: a short one
	is padded.

	The key outlives key updates: a 1-RTT key update replaces the packet
	protection key, never this one.
**/
final class QuicHeaderProtection {
	public static inline var SAMPLE_LENGTH:Int = 16;

	/** How far past the start of the packet number the sample starts. **/
	public static inline var SAMPLE_OFFSET:Int = 4;

	public final suite:QuicCipherSuite;

	@:noCompletion private final __mask:Bytes = Bytes.alloc(16);

	#if cpp
	@:noCompletion private var __context:Dynamic;
	#elseif nodejs
	@:noCompletion private final __key:Dynamic;

	/** An AES-ECB cipher, kept: without padding and never finalised, each 16 bytes in gives 16 out. **/
	@:noCompletion private var __ecb:Dynamic = null;
	#elseif (java || jvm)
	@:noCompletion private var __cipher:Null<QuicJvmCipher> = null;
	@:noCompletion private var __chacha:Null<ChaCha20Poly1305> = null;
	#end

	public function new(suite:QuicCipherSuite, key:Bytes) {
		this.suite = suite;
		if (key.length != suite.keyLength) {
			throw 'a ${suite.keyLength}-byte key is needed, not ${key.length}';
		}
		#if cpp
		__context = NativeQuicCrypto.hpCreate(suite.isChaCha ? 1 : 0, Pointer.arrayElem(key.getData(), 0), key.length);
		if (__context == null) {
			throw "QUIC header protection key setup failed";
		}
		#elseif nodejs
		__key = js.Syntax.code("Buffer.from({0})", QuicCrypto.view(key, 0, key.length));
		if (!suite.isChaCha) {
			__ecb = QuicCrypto.node().createCipheriv(key.length == 16 ? "aes-128-ecb" : "aes-256-ecb", __key, null);
			__ecb.setAutoPadding(false);
		}
		#elseif (java || jvm)
		if (suite.isChaCha) {
			__chacha = new ChaCha20Poly1305(key);
		} else {
			__cipher = QuicJvmCipher.getInstance("AES/ECB/NoPadding");
			__cipher.init(QuicJvmCipher.ENCRYPT_MODE, new QuicJvmSecretKey(key.getData(), "AES"));
		}
		#else
		throw "QUIC cryptography is not supported on this target";
		#end
	}

	/** The five mask bytes for the sample at `sampleOffset`, into the start of the returned scratch buffer. **/
	public function mask(bytes:Bytes, sampleOffset:Int):Bytes {
		var out:Bytes = __mask;
		#if cpp
		var rc:Int = NativeQuicCrypto.hpMask(__context, Pointer.arrayElem(bytes.getData(), sampleOffset), cast Pointer.arrayElem(out.getData(), 0));
		if (rc != 0) {
			throw 'QUIC header protection failed: $rc';
		}
		#elseif nodejs
		var made:Dynamic;
		if (__ecb != null) {
			made = __ecb.update(QuicCrypto.view(bytes, sampleOffset, SAMPLE_LENGTH));
		} else {
			// Node's (OpenSSL's) ChaCha20 IV is a little-endian 32-bit block
			// counter and a 12-byte nonce: exactly the sample.
			var chacha:Dynamic = QuicCrypto.node().createCipheriv("chacha20", __key, QuicCrypto.view(bytes, sampleOffset, SAMPLE_LENGTH));
			made = chacha.update(js.Syntax.code("Buffer.alloc(5)"));
		}
		made.copy(QuicCrypto.view(out, 0, 5), 0, 0, 5);
		#elseif (java || jvm)
		if (__chacha != null) {
			var counter:Int = bytes.get(sampleOffset) | (bytes.get(sampleOffset + 1) << 8) | (bytes.get(sampleOffset + 2) << 16)
				| (bytes.get(sampleOffset + 3) << 24);
			@:privateAccess __chacha.__block(counter, ChaCha20Poly1305.__word(bytes, sampleOffset + 4), ChaCha20Poly1305.__word(bytes, sampleOffset + 8),
				ChaCha20Poly1305.__word(bytes, sampleOffset + 12));
			var word0:Int = @:privateAccess __chacha.__ks[0];
			var word1:Int = @:privateAccess __chacha.__ks[1];
			out.set(0, word0 & 0xff);
			out.set(1, (word0 >>> 8) & 0xff);
			out.set(2, (word0 >>> 16) & 0xff);
			out.set(3, (word0 >>> 24) & 0xff);
			out.set(4, word1 & 0xff);
		} else {
			__cipher.doFinal(bytes.getData(), sampleOffset, SAMPLE_LENGTH, out.getData(), 0);
		}
		#end
		return out;
	}

	/**
		Protects the header of the packet whose first byte is at `start` and
		whose packet number, `pnLength` bytes, starts at `pnOffset`: the
		payload after it must already be sealed, since the sample is taken
		from it.
	**/
	public function apply(bytes:Bytes, start:Int, pnOffset:Int, pnLength:Int):Void {
		var m:Bytes = mask(bytes, pnOffset + SAMPLE_OFFSET);
		var first:Int = bytes.get(start);
		var bits:Int = (first & 0x80) != 0 ? QuicPacketHeader.LONG_PROTECTED_BITS : QuicPacketHeader.SHORT_PROTECTED_BITS;
		bytes.set(start, first ^ (m.get(0) & bits));
		for (i in 0...pnLength) {
			bytes.set(pnOffset + i, bytes.get(pnOffset + i) ^ m.get(1 + i));
		}
	}

	/**
		Takes header protection off the packet at `start`, whose protected
		packet number starts at `pnOffset` and which ends at `end`. Returns
		the packet number's length (1 to 4), the first byte and the packet
		number then readable in place; or 0 when the packet is too short to
		hold a sample, and is to be dropped.
	**/
	public function remove(bytes:Bytes, start:Int, pnOffset:Int, end:Int):Int {
		if (pnOffset + SAMPLE_OFFSET + SAMPLE_LENGTH > end) {
			return 0;
		}
		var m:Bytes = mask(bytes, pnOffset + SAMPLE_OFFSET);
		var first:Int = bytes.get(start);
		var bits:Int = (first & 0x80) != 0 ? QuicPacketHeader.LONG_PROTECTED_BITS : QuicPacketHeader.SHORT_PROTECTED_BITS;
		first ^= m.get(0) & bits;
		bytes.set(start, first);
		var pnLength:Int = (first & 0x03) + 1;
		for (i in 0...pnLength) {
			bytes.set(pnOffset + i, bytes.get(pnOffset + i) ^ m.get(1 + i));
		}
		return pnLength;
	}

	public function dispose():Void {
		#if cpp
		if (__context != null) {
			NativeQuicCrypto.dispose(__context);
			__context = null;
		}
		#elseif nodejs
		__ecb = null;
		#elseif (java || jvm)
		__cipher = null;
		__chacha = null;
		#end
	}
}
