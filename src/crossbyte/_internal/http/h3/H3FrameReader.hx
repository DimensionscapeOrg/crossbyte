package crossbyte._internal.http.h3;

import crossbyte._internal.quic.QuicReader;
import crossbyte._internal.quic.QuicStream;
import haxe.io.Bytes;

/**
	Reads the frames on one stream (RFC 9114 §7.1): `header` takes a frame's
	type and length, however the two are split across what has arrived, and
	the payload is then its owner's to read, `remaining` bytes of it.
**/
final class H3FrameReader {
	/** The type and length of the frame `header` last read. **/
	public var type(default, null):Float = 0.0;

	public var length(default, null):Float = 0.0;

	/** How much of its payload is still to be read; the owner counts it down. **/
	public var remaining:Float = 0.0;

	// Both, as they arrive: at most 8 bytes each.
	private final __head:Bytes = Bytes.alloc(16);
	private var __have:Int = 0;
	private final __reader:QuicReader = new QuicReader();

	public function new() {}

	/** Whether a frame's header has begun to arrive and not ended. **/
	public var partial(get, never):Bool;

	private inline function get_partial():Bool {
		return __have > 0;
	}

	/** Reads a frame's header from `stream`, or as much as is there; whether it is all read. **/
	public function header(stream:QuicStream):Bool {
		while (true) {
			var need:Int = 2;
			if (__have > 0) {
				var first:Int = QuicReader.varintLengthAt(__head, 0);
				need = __have > first ? first + QuicReader.varintLengthAt(__head, first) : first + 1;
				if (__have == need) {
					break;
				}
			}
			var read:Int = stream.read(__head, __have, need - __have);
			if (read == 0) {
				return false;
			}
			__have += read;
		}
		__reader.reset(__head, 0, __have);
		type = __reader.varint();
		length = __reader.varint();
		remaining = length;
		__have = 0;
		return true;
	}
}
