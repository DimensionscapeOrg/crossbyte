package crossbyte._internal.quic.tls;

import haxe.io.Bytes;

/**
	The handshake messages of one encryption level as they arrive, in order,
	split back into whole messages however the CRYPTO frames cut them.
**/
final class TlsMessageBuffer {
	/** The largest message accepted: well past any real certificate chain, and well short of the 16 MiB the length field allows. **/
	public static inline var MAX_MESSAGE:Int = 65536;

	@:noCompletion private var __data:Bytes = Bytes.alloc(0);
	@:noCompletion private var __length:Int = 0;

	public function new() {}

	/** Bytes held that are not yet a whole message. **/
	public var buffered(get, never):Int;

	private inline function get_buffered():Int {
		return __length;
	}

	public function add(data:Bytes, offset:Int, length:Int):Void {
		if (length <= 0) {
			return;
		}
		if (__length + length > __data.length) {
			var grown:Bytes = Bytes.alloc(Std.int(Math.max(__length + length, __data.length * 2)));
			grown.blit(0, __data, 0, __length);
			__data = grown;
		}
		__data.blit(__length, data, offset, length);
		__length += length;
	}

	/** The next whole message, type and body and all as sent, or null while it is incomplete. **/
	public function next():Null<Bytes> {
		if (__length < 4) {
			return null;
		}
		var size:Int = (__data.get(1) << 16) | (__data.get(2) << 8) | __data.get(3);
		if (size > MAX_MESSAGE) {
			throw TlsError.alert(DECODE_ERROR, 'a handshake message of $size bytes');
		}
		if (__length < 4 + size) {
			return null;
		}
		var message:Bytes = __data.sub(0, 4 + size);
		__data.blit(0, __data, 4 + size, __length - 4 - size);
		__length -= 4 + size;
		return message;
	}
}
