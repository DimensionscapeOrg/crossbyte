package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	One direction's packet protection at one encryption level: an AEAD key
	and the IV each packet's nonce is made from (RFC 9001 §5.3).

	The nonce is the IV with the packet number XORed into its last eight
	bytes, so no two packets under one key share one. It is built in a
	scratch buffer of this key's, so sealing and opening allocate nothing.
**/
final class QuicPacketKey {
	public final aead:QuicAead;

	@:noCompletion private final __iv:Bytes;
	@:noCompletion private final __nonce:Bytes = Bytes.alloc(QuicAead.NONCE_LENGTH);

	public function new(aead:QuicAead, iv:Bytes) {
		if (iv.length != QuicAead.NONCE_LENGTH) {
			throw 'a ${QuicAead.NONCE_LENGTH}-byte IV is needed, not ${iv.length}';
		}
		this.aead = aead;
		__iv = iv;
	}

	/** The nonce for `packetNumber`, in a buffer reused by the next call. **/
	public function nonce(packetNumber:Float):Bytes {
		var n:Bytes = __nonce;
		n.blit(0, __iv, 0, QuicAead.NONCE_LENGTH);
		var high:Float = Math.ffloor(packetNumber / 4294967296.0);
		var low:Float = packetNumber - high * 4294967296.0;
		__xorWord(n, 4, high);
		__xorWord(n, 8, low);
		return n;
	}

	/**
		Seals the packet starting at `start`: its header runs to
		`payloadOffset` and is the associated data, and its `payloadLength`
		bytes of payload are encrypted in place with the tag after them.
	**/
	public inline function seal(bytes:Bytes, start:Int, payloadOffset:Int, payloadLength:Int, packetNumber:Float):Void {
		aead.seal(nonce(packetNumber), bytes, start, payloadOffset - start, payloadOffset, payloadLength);
	}

	/**
		Opens the packet starting at `start`, its header (header protection
		already removed) running to `payloadOffset`, and `length` bytes of
		ciphertext and tag after that. True when it authenticates.
	**/
	public inline function open(bytes:Bytes, start:Int, payloadOffset:Int, length:Int, packetNumber:Float):Bool {
		return aead.open(nonce(packetNumber), bytes, start, payloadOffset - start, payloadOffset, length);
	}

	public function dispose():Void {
		aead.dispose();
		__iv.fill(0, __iv.length, 0);
	}

	/** XORs a 32-bit `value` (a whole number below 2^32, as a Float) into four bytes at `at`, most significant first. **/
	@:noCompletion private static inline function __xorWord(bytes:Bytes, at:Int, value:Float):Void {
		var high16:Int = Std.int(Math.ffloor(value / 65536.0));
		var low16:Int = Std.int(value - high16 * 65536.0);
		bytes.set(at, bytes.get(at) ^ ((high16 >>> 8) & 0xff));
		bytes.set(at + 1, bytes.get(at + 1) ^ (high16 & 0xff));
		bytes.set(at + 2, bytes.get(at + 2) ^ ((low16 >>> 8) & 0xff));
		bytes.set(at + 3, bytes.get(at + 3) ^ (low16 & 0xff));
	}
}
