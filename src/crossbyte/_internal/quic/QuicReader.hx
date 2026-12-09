package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	Reads QUIC's integers out of a byte range, without throwing.

	A read past `limit` returns 0 and sets `failed`, so a parser reads a whole
	structure and asks once at the end. Malformed packets are routine on a UDP
	port anyone can send to; an exception for each would make them expensive
	to drop.

	**Numbers above 31 bits are `Float`.** QUIC's variable-length integers run
	to 2^62 - 1: packet numbers, stream offsets, flow control limits. A `Float`
	holds every integer to 2^53 exactly on every target and allocates nothing,
	where `haxe.Int64` is an object on JavaScript. Nothing reaches 2^53 in
	practice (a petabyte of stream offset, centuries of packets); a peer's
	larger value is a limit, read as near-infinite, or an unknown type, which
	is refused or skipped by its length either way.
**/
final class QuicReader {
	/** 2^62, one more than the largest variable-length integer. **/
	public static inline var VARINT_BOUND:Float = 4611686018427387904.0;

	public var bytes:Bytes;
	public var position:Int;
	public var limit:Int;

	/** Set by the first read that ran past `limit`; every read after it returns 0. **/
	public var failed:Bool = false;

	public function new(?bytes:Bytes, position:Int = 0, limit:Int = -1) {
		reset(bytes, position, limit);
	}

	/** Points the reader at `bytes` from `position` to `limit` (the end of `bytes` when negative). **/
	public inline function reset(bytes:Null<Bytes>, position:Int, limit:Int = -1):Void {
		this.bytes = bytes;
		this.position = position;
		this.limit = limit < 0 ? (bytes == null ? 0 : bytes.length) : limit;
		this.failed = false;
	}

	public var remaining(get, never):Int;

	private inline function get_remaining():Int {
		return limit - position;
	}

	public function u8():Int {
		if (position >= limit) {
			failed = true;
			return 0;
		}
		return bytes.get(position++);
	}

	public function u16():Int {
		if (limit - position < 2) {
			failed = true;
			position = limit;
			return 0;
		}
		var p:Int = position;
		position += 2;
		return (bytes.get(p) << 8) | bytes.get(p + 1);
	}

	public function u24():Int {
		if (limit - position < 3) {
			failed = true;
			position = limit;
			return 0;
		}
		var p:Int = position;
		position += 3;
		return (bytes.get(p) << 16) | (bytes.get(p + 1) << 8) | bytes.get(p + 2);
	}

	/** Four bytes as a 32-bit pattern: negative where the top bit is set, as a version number may be. **/
	public function u32():Int {
		if (limit - position < 4) {
			failed = true;
			position = limit;
			return 0;
		}
		var p:Int = position;
		position += 4;
		return (bytes.get(p) << 24) | (bytes.get(p + 1) << 16) | (bytes.get(p + 2) << 8) | bytes.get(p + 3);
	}

	/** A variable-length integer (RFC 9000 §16). **/
	public function varint():Float {
		if (position >= limit) {
			failed = true;
			return 0.0;
		}
		var p:Int = position;
		var first:Int = bytes.get(p);
		var size:Int = 1 << (first >>> 6);
		if (limit - p < size) {
			failed = true;
			position = limit;
			return 0.0;
		}
		position = p + size;
		var top:Int = first & 0x3f;
		switch (size) {
			case 1:
				return top * 1.0;
			case 2:
				return ((top << 8) | bytes.get(p + 1)) * 1.0;
			case 4:
				return ((top << 24) | (bytes.get(p + 1) << 16) | (bytes.get(p + 2) << 8) | bytes.get(p + 3)) * 1.0;
			default:
				var high:Int = (top << 24) | (bytes.get(p + 1) << 16) | (bytes.get(p + 2) << 8) | bytes.get(p + 3);
				// The low word as a Float: on a 32-bit Int its top bit is the sign.
				var low:Float = bytes.get(p + 4) * 16777216.0 + ((bytes.get(p + 5) << 16) | (bytes.get(p + 6) << 8) | bytes.get(p + 7));
				return high * 4294967296.0 + low;
		}
	}

	/**
		A variable-length integer that must fit an `Int`: a length, a count, a
		type. One above 2^31 - 1 fails the read, since no length that large can
		be honoured by a packet and no type that large is known.
	**/
	public function varintInt():Int {
		if (position >= limit) {
			failed = true;
			return 0;
		}
		var p:Int = position;
		var first:Int = bytes.get(p);
		var size:Int = 1 << (first >>> 6);
		if (limit - p < size) {
			failed = true;
			position = limit;
			return 0;
		}
		position = p + size;
		var top:Int = first & 0x3f;
		switch (size) {
			case 1:
				return top;
			case 2:
				return (top << 8) | bytes.get(p + 1);
			case 4:
				return (top << 24) | (bytes.get(p + 1) << 16) | (bytes.get(p + 2) << 8) | bytes.get(p + 3);
			default:
				if (top != 0 || bytes.get(p + 1) != 0 || bytes.get(p + 2) != 0 || bytes.get(p + 3) != 0 || bytes.get(p + 4) > 0x7f) {
					failed = true;
					return 0;
				}
				return (bytes.get(p + 4) << 24) | (bytes.get(p + 5) << 16) | (bytes.get(p + 6) << 8) | bytes.get(p + 7);
		}
	}

	/** Steps over `count` bytes, returning where they start; fails when fewer remain. **/
	public function take(count:Int):Int {
		var start:Int = position;
		if (count < 0 || limit - position < count) {
			failed = true;
			position = limit;
			return start;
		}
		position += count;
		return start;
	}

	/** How many bytes the variable-length integer starting at `bytes[at]` takes. **/
	public static inline function varintLengthAt(bytes:Bytes, at:Int):Int {
		return 1 << (bytes.get(at) >>> 6);
	}
}
