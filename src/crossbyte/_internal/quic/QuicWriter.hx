package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	Writes QUIC's integers into a byte range, without throwing.

	A write that would pass `limit` writes nothing and sets `failed`. A packet
	builder sizes what it writes before it writes it, so a failed write is a
	defect in the builder, which a test catches through the flag.

	Numbers above 31 bits are `Float`, as `QuicReader` explains.
**/
final class QuicWriter {
	public var bytes:Bytes;
	public var position:Int;
	public var limit:Int;

	/** Set by the first write that did not fit. **/
	public var failed:Bool = false;

	public function new(?bytes:Bytes, position:Int = 0, limit:Int = -1) {
		reset(bytes, position, limit);
	}

	/** Points the writer at `bytes` from `position` to `limit` (the end of `bytes` when negative). **/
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

	@:noCompletion private inline function __room(count:Int):Bool {
		if (limit - position < count) {
			failed = true;
			return false;
		}
		return true;
	}

	public function u8(value:Int):Void {
		if (__room(1)) {
			bytes.set(position++, value & 0xff);
		}
	}

	public function u16(value:Int):Void {
		if (__room(2)) {
			bytes.set(position, (value >>> 8) & 0xff);
			bytes.set(position + 1, value & 0xff);
			position += 2;
		}
	}

	public function u24(value:Int):Void {
		if (__room(3)) {
			bytes.set(position, (value >>> 16) & 0xff);
			bytes.set(position + 1, (value >>> 8) & 0xff);
			bytes.set(position + 2, value & 0xff);
			position += 3;
		}
	}

	/** The low 32 bits of `value`, most significant first. **/
	public function u32(value:Int):Void {
		if (__room(4)) {
			bytes.set(position, (value >>> 24) & 0xff);
			bytes.set(position + 1, (value >>> 16) & 0xff);
			bytes.set(position + 2, (value >>> 8) & 0xff);
			bytes.set(position + 3, value & 0xff);
			position += 4;
		}
	}

	/** A variable-length integer in the fewest bytes. Negative, or 2^62 and above, fails. **/
	public function varint(value:Float):Void {
		varintSized(value, varintSize(value));
	}

	/** A variable-length integer in the fewest bytes. Negative fails. **/
	public function varintInt(value:Int):Void {
		if (value < 0) {
			failed = true;
			return;
		}
		if (value < 64) {
			u8(value);
		} else if (value < 16384) {
			u16(0x4000 | value);
		} else if (value < 1073741824) {
			u32(0x80000000 | value);
		} else {
			varintSized(value * 1.0, 8);
		}
	}

	/**
		A variable-length integer in exactly `size` bytes (1, 2, 4 or 8), as a
		length field reserved before what it measures is written needs. Fails
		if `value` does not fit.
	**/
	public function varintSized(value:Float, size:Int):Void {
		if (size == 0 || value < 0 || value >= maxForSize(size)) {
			failed = true;
			return;
		}
		if (!__room(size)) {
			return;
		}
		var p:Int = position;
		switch (size) {
			case 1:
				bytes.set(p, Std.int(value) & 0xff);
			case 2:
				var v:Int = Std.int(value);
				bytes.set(p, (0x40 | (v >>> 8)) & 0xff);
				bytes.set(p + 1, v & 0xff);
			case 4:
				var v:Int = Std.int(value);
				bytes.set(p, (0x80 | (v >>> 24)) & 0xff);
				bytes.set(p + 1, (v >>> 16) & 0xff);
				bytes.set(p + 2, (v >>> 8) & 0xff);
				bytes.set(p + 3, v & 0xff);
			default:
				var high:Int = Std.int(Math.ffloor(value / 4294967296.0));
				var low:Float = value - high * 4294967296.0;
				// Each half of the low word below 2^16, so Std.int never sees 2^31.
				var lowHigh:Int = Std.int(Math.ffloor(low / 65536.0));
				var lowLow:Int = Std.int(low - lowHigh * 65536.0);
				bytes.set(p, (0xc0 | (high >>> 24)) & 0xff);
				bytes.set(p + 1, (high >>> 16) & 0xff);
				bytes.set(p + 2, (high >>> 8) & 0xff);
				bytes.set(p + 3, high & 0xff);
				bytes.set(p + 4, (lowHigh >>> 8) & 0xff);
				bytes.set(p + 5, lowHigh & 0xff);
				bytes.set(p + 6, (lowLow >>> 8) & 0xff);
				bytes.set(p + 7, lowLow & 0xff);
		}
		position = p + size;
	}

	/** Rewrites the `size`-byte variable-length integer at `at`, leaving `position` where it was. **/
	public function varintSizedAt(at:Int, value:Float, size:Int):Void {
		var saved:Int = position;
		var savedLimit:Int = limit;
		position = at;
		limit = at + size;
		varintSized(value, size);
		position = saved;
		limit = savedLimit;
	}

	/** `length` bytes of `source` from `offset`. **/
	public function bytesFrom(source:Bytes, offset:Int, length:Int):Void {
		if (length > 0 && __room(length)) {
			bytes.blit(position, source, offset, length);
			position += length;
		}
	}

	/** `count` zero bytes: PADDING frames, as many as there are. **/
	public function zeros(count:Int):Void {
		if (count > 0 && __room(count)) {
			bytes.fill(position, count, 0);
			position += count;
		}
	}

	/** Bytes the fewest-byte encoding of `value` takes: 1, 2, 4 or 8, or 0 when it has none. **/
	public static inline function varintSize(value:Float):Int {
		return if (value < 0) 0 else if (value < 64) 1 else if (value < 16384) 2 else if (value < 1073741824) 4 else if (value < QuicReader.VARINT_BOUND)
			8 else 0;
	}

	public static inline function varintSizeInt(value:Int):Int {
		return if (value < 0) 0 else if (value < 64) 1 else if (value < 16384) 2 else if (value < 1073741824) 4 else 8;
	}

	/** One more than the largest value `size` bytes encode. **/
	public static inline function maxForSize(size:Int):Float {
		return switch (size) {
			case 1: 64.0;
			case 2: 16384.0;
			case 4: 1073741824.0;
			case 8: QuicReader.VARINT_BOUND;
			default: 0.0;
		}
	}
}
