package crossbyte._internal.http.h3.qpack;

import crossbyte._internal.http.h2.hpack.HpackDecoder;
import crossbyte._internal.http.h2.hpack.HpackError;
import crossbyte._internal.http.h2.hpack.HpackHuffman;
import haxe.io.Bytes;

/**
	Reads QPACK's integers and strings (RFC 9204 §4.1), which are HPACK's,
	from part of a `Bytes`.

	What runs past the end sets `short` and reads as 0 or "": an error in a
	field section, and in an instruction stream the rest of it yet to come.
	What is malformed throws `HpackError`.
**/
@:access(crossbyte._internal.http.h2.hpack.HpackDecoder)
final class QpackReader {
	public var position:Int = 0;
	public var short:Bool = false;

	private var __bytes:Null<Bytes> = null;
	private var __end:Int = 0;

	public function new() {}

	public function reset(bytes:Null<Bytes>, position:Int, end:Int):Void {
		__bytes = bytes;
		this.position = position;
		__end = end;
		short = false;
	}

	public var atEnd(get, never):Bool;

	private inline function get_atEnd():Bool {
		return position >= __end;
	}

	/** The byte about to be read, without reading it. **/
	public inline function peek():Int {
		return __bytes.get(position);
	}

	/** An integer in the low `prefixBits` bits of the byte here and those after it. **/
	public function integer(prefixBits:Int):Int {
		if (position >= __end) {
			short = true;
			return 0;
		}
		var mask:Int = (1 << prefixBits) - 1;
		var value:Int = __bytes.get(position++) & mask;
		if (value < mask) {
			return value;
		}
		var shift:Int = 0;
		while (true) {
			if (position >= __end) {
				short = true;
				return 0;
			}
			var byte:Int = __bytes.get(position++);
			var chunk:Int = byte & 0x7f;
			// Past 25 bits beyond the prefix an Int may not hold it, and
			// nothing numbered here comes near.
			if (shift > 21 || (shift == 21 && chunk > 0x0f)) {
				throw new HpackError("a QPACK integer is too large");
			}
			value += chunk << shift;
			if ((byte & 0x80) == 0) {
				return value;
			}
			shift += 7;
		}
	}

	/**
		A string whose length is in the low `prefixBits` bits of the byte
		here, the bit above them saying whether it is Huffman coded. Longer
		than `limit` bytes as sent throws.
	**/
	public function string(prefixBits:Int, limit:Int):String {
		if (position >= __end) {
			short = true;
			return "";
		}
		var huffman:Bool = (__bytes.get(position) & (1 << prefixBits)) != 0;
		var length:Int = integer(prefixBits);
		if (short) {
			return "";
		}
		if (length > limit) {
			throw new HpackError('a QPACK string of $length bytes is too long');
		}
		if (__end - position < length) {
			short = true;
			return "";
		}
		var raw:Bytes = huffman ? HpackHuffman.decode(__bytes, position, length) : __bytes.sub(position, length);
		position += length;
		#if eval
		try {
			return HpackDecoder.__text(raw);
		} catch (_:Dynamic) {
			// The one target whose strings must be UTF-8.
			throw new HpackError("a QPACK string that is not UTF-8");
		}
		#else
		return HpackDecoder.__text(raw);
		#end
	}
}
