package crossbyte._internal.quic.tls;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;

/** Builds a message body of a length not known in advance, with the length-prefixed vectors TLS nests. **/
final class TlsBuilder {
	@:noCompletion private var __buffer:BytesBuffer = new BytesBuffer();

	public function new() {}

	public inline function u8(value:Int):TlsBuilder {
		__buffer.addByte(value & 0xff);
		return this;
	}

	public inline function u16(value:Int):TlsBuilder {
		__buffer.addByte((value >>> 8) & 0xff);
		__buffer.addByte(value & 0xff);
		return this;
	}

	public inline function u24(value:Int):TlsBuilder {
		__buffer.addByte((value >>> 16) & 0xff);
		__buffer.addByte((value >>> 8) & 0xff);
		__buffer.addByte(value & 0xff);
		return this;
	}

	public inline function u32(value:Int):TlsBuilder {
		u16(value >>> 16);
		return u16(value & 0xffff);
	}

	public inline function bytes(value:Bytes):TlsBuilder {
		__buffer.addBytes(value, 0, value.length);
		return this;
	}

	/** `value` behind a length of `prefix` bytes (1, 2 or 3). **/
	public function vector(prefix:Int, value:Bytes):TlsBuilder {
		switch (prefix) {
			case 1:
				u8(value.length);
			case 2:
				u16(value.length);
			default:
				u24(value.length);
		}
		return bytes(value);
	}

	/** One extension: its type and its data behind a 2-byte length. **/
	public inline function extension(type:Int, data:Bytes):TlsBuilder {
		u16(type);
		return vector(2, data);
	}

	public inline function length():Int {
		return __buffer.length;
	}

	public function done():Bytes {
		return __buffer.getBytes();
	}
}
