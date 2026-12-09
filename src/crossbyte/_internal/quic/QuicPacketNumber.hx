package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	Packet numbers on the wire: sent truncated to 1 to 4 bytes, recovered by
	the receiver from the largest it has seen (RFC 9000 §17.1, Appendix A).

	Packet numbers are `Float`, exact to 2^53, as `QuicReader` explains.
**/
final class QuicPacketNumber {
	/** No packet number has been seen, or acknowledged, in this space yet. **/
	public static inline var NONE:Float = -1.0;

	/**
		Bytes to send `packetNumber` in, given the largest the peer has
		acknowledged in its space (`NONE` for none yet). Enough to cover twice
		the packets not yet acknowledged, so the receiver can place it whichever
		side of its largest received it falls.
	**/
	public static function encodedLength(packetNumber:Float, largestAcknowledged:Float):Int {
		var unacknowledged:Float = largestAcknowledged < 0 ? packetNumber + 1 : packetNumber - largestAcknowledged;
		// n bytes cover unacknowledged <= 2^(8n - 1).
		return if (unacknowledged <= 128) 1 else if (unacknowledged <= 32768) 2 else if (unacknowledged <= 8388608) 3 else 4;
	}

	/** Writes the low `length` bytes of `packetNumber` at `at`, most significant first. **/
	public static function write(bytes:Bytes, at:Int, packetNumber:Float, length:Int):Void {
		var low:Float = packetNumber % 4294967296.0;
		// Two 16-bit halves, so Std.int never sees 2^31.
		var high16:Int = Std.int(Math.ffloor(low / 65536.0));
		var low16:Int = Std.int(low - high16 * 65536.0);
		switch (length) {
			case 1:
				bytes.set(at, low16 & 0xff);
			case 2:
				bytes.set(at, (low16 >>> 8) & 0xff);
				bytes.set(at + 1, low16 & 0xff);
			case 3:
				bytes.set(at, high16 & 0xff);
				bytes.set(at + 1, (low16 >>> 8) & 0xff);
				bytes.set(at + 2, low16 & 0xff);
			default:
				bytes.set(at, (high16 >>> 8) & 0xff);
				bytes.set(at + 1, high16 & 0xff);
				bytes.set(at + 2, (low16 >>> 8) & 0xff);
				bytes.set(at + 3, low16 & 0xff);
		}
	}

	/** The `length`-byte truncated packet number at `at`. **/
	public static function readTruncated(bytes:Bytes, at:Int, length:Int):Float {
		var value:Float = 0.0;
		for (i in 0...length) {
			value = value * 256.0 + bytes.get(at + i);
		}
		return value;
	}

	/**
		The full packet number a `length`-byte truncated one stands for: the
		one nearest the next expected after `largest`, the largest received in
		its space (`NONE` for none yet).
	**/
	public static function decode(truncated:Float, length:Int, largest:Float):Float {
		var expected:Float = largest + 1;
		var window:Float = switch (length) {
			case 1: 256.0;
			case 2: 65536.0;
			case 3: 16777216.0;
			default: 4294967296.0;
		}
		var half:Float = window / 2;
		var candidate:Float = expected - (expected % window) + truncated;
		if (candidate <= expected - half && candidate < QuicReader.VARINT_BOUND - window) {
			return candidate + window;
		}
		if (candidate > expected + half && candidate >= window) {
			return candidate - window;
		}
		return candidate;
	}
}
