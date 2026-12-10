package crossbyte._internal.http.h3;

import crossbyte._internal.http.h2.hpack.HpackHeader;
import crossbyte._internal.quic.QuicReader;
import crossbyte._internal.quic.QuicStream;
import haxe.io.Bytes;

/**
	One request stream (RFC 9114 §4.1), read: its frames taken apart, held
	to the order they must come in, and handed to what extends this: the
	head, the body in pieces as it arrives, and the end.

	A body is read only as fast as `dataRoom` says it may be. What is not
	read holds the peer back, by QUIC's flow control.
**/
@:access(crossbyte._internal.http.h3.H3Connection)
abstract class H3Stream {
	public final connection:H3Connection;
	public final quic:QuicStream;
	public var id(get, never):Int;

	private inline function get_id():Int {
		return quic.id;
	}

	/** Whether nothing more will be read: the message ended, or was given up. **/
	public var ended(default, null):Bool = false;

	private final __frames:H3FrameReader = new H3FrameReader();
	private var __inFrame:Bool = false;
	private var __headSeen:Bool = false;
	private var __trailersSeen:Bool = false;
	private var __refused:Bool = false;

	// A HEADERS frame's payload as it arrives; null for one too large to keep.
	private var __section:Null<Bytes> = null;
	private var __filled:Int = 0;

	// Set while a field section waits for entries from the peer's encoder stream.
	private var __waiting:Bool = false;

	public function new(connection:H3Connection, quic:QuicStream) {
		this.connection = connection;
		this.quic = quic;
		quic.onReadable = _ -> connection.pump(this);
	}

	/**
		A field section that begins the message: a request's, or a response's,
		or an interim response's.

		@param truncated It was larger than the connection takes, so `fields`
			is not all of it.
		@return Whether the message's own head this was, so that a body may
			follow: false for an interim response.
	**/
	private abstract function onHead(fields:Array<HpackHeader>, truncated:Bool):Bool;

	/** How much body may be read now, of the `want` bytes there are: none holds the peer back until `resume`. **/
	private abstract function dataRoom(want:Int):Int;

	/** A piece of the body, in bytes that are the connection's again once this returns. **/
	private abstract function onData(bytes:Bytes, offset:Int, length:Int):Void;

	/** The message has all arrived. **/
	private abstract function onEnd():Void;

	/** The peer reset the stream before the message had all arrived. **/
	private abstract function onReset(code:Float):Void;

	/** The stream has been given up, what it carried being malformed: it is reset already. **/
	private abstract function onRefused(code:H3ErrorCode, reason:String):Void;

	/** The connection has ended under it. **/
	public abstract function onConnectionClosed():Void;

	/** Reads on, where `dataRoom` held it. **/
	public inline function resume():Void {
		connection.pump(this);
	}

	/** Reads no more of the stream, telling the peer to stop sending with `code`. **/
	public function stopReading(code:H3ErrorCode):Void {
		if (!ended) {
			ended = true;
			__section = null;
			__cancelDecoding();
		}
		quic.stopSending(code);
	}

	/** Gives the stream up, both ways, with `code`: what it carried was malformed, or too much. **/
	public function refuse(code:H3ErrorCode, reason:String):Void {
		if (!__refused) {
			__refused = true;
			cancel(code);
			onRefused(code, reason);
		}
	}

	/** Ends the stream both ways with `code`, telling no one here. **/
	public function cancel(code:H3ErrorCode):Void {
		stopReading(code);
		quic.reset(code);
	}

	/** A field section may be unread, so the peer's encoder is told not to wait to hear of it (RFC 9204 §2.2.2.2). **/
	private function __cancelDecoding():Void {
		__waiting = false;
		connection.decoder.cancel(id);
		connection.__sendAcknowledgements();
	}

	private function __read():Void {
		var scratch:Bytes = connection.__scratch;
		while (!ended) {
			if (quic.resetByPeer >= 0) {
				ended = true;
				__section = null;
				__cancelDecoding();
				onReset(quic.resetByPeer);
				return;
			}
			if (__waiting) {
				__decode();
				if (__waiting) {
					return;
				}
				continue;
			}
			if (!__inFrame) {
				if (!__frames.header(quic)) {
					if (quic.finished && quic.resetByPeer < 0) {
						__finish();
					}
					return;
				}
				__beginFrame();
			}

			var type:Float = __frames.type;
			if (type == H3FrameType.DATA) {
				while (__frames.remaining > 0) {
					var want:Int = quic.readable;
					if (want > __frames.remaining) {
						want = Std.int(__frames.remaining);
					}
					if (want > scratch.length) {
						want = scratch.length;
					}
					if (want <= 0) {
						break;
					}
					var room:Int = dataRoom(want);
					if (ended) {
						return;
					}
					if (room <= 0) {
						return;
					}
					var n:Int = quic.read(scratch, 0, room < want ? room : want);
					__frames.remaining -= n;
					onData(scratch, 0, n);
					if (ended) {
						return;
					}
				}
			} else if (type == H3FrameType.HEADERS && __section != null) {
				var n:Int = quic.read(__section, __filled, __section.length - __filled);
				__filled += n;
				__frames.remaining -= n;
			} else {
				while (__frames.remaining > 0) {
					var n:Int = quic.read(scratch, 0, __frames.remaining < scratch.length ? Std.int(__frames.remaining) : scratch.length);
					if (n == 0) {
						break;
					}
					__frames.remaining -= n;
				}
			}

			if (__frames.remaining > 0) {
				if (quic.resetByPeer < 0 && quic.finished) {
					throw new H3Error(FRAME_ERROR, "a stream that ends partway through a frame");
				}
				if (quic.resetByPeer < 0) {
					return;
				}
				continue;
			}
			__inFrame = false;
			if (type == H3FrameType.HEADERS) {
				if (__section != null) {
					__decode();
				} else {
					__tooLarge();
				}
			}
		}
	}

	private function __beginFrame():Void {
		var type:Float = __frames.type;
		__inFrame = true;
		__section = null;
		__filled = 0;
		if (type == H3FrameType.DATA) {
			if (!__headSeen || __trailersSeen) {
				throw new H3Error(FRAME_UNEXPECTED, "a DATA frame where none may come");
			}
		} else if (type == H3FrameType.HEADERS) {
			if (__trailersSeen) {
				throw new H3Error(FRAME_UNEXPECTED, "a HEADERS frame after the trailers");
			}
			// Coded, it is nearly always smaller than it counts as.
			if (__frames.length <= connection.decoder.maxFieldSectionSize) {
				__section = Bytes.alloc(Std.int(__frames.length));
			}
		} else if (type == H3FrameType.PUSH_PROMISE) {
			if (connection.quic.isServer) {
				throw new H3Error(FRAME_UNEXPECTED, "a client sent PUSH_PROMISE");
			}
			throw new H3Error(ID_ERROR, "a push that was not allowed");
		} else if (type == H3FrameType.SETTINGS || type == H3FrameType.GOAWAY || type == H3FrameType.MAX_PUSH_ID || type == H3FrameType.CANCEL_PUSH
			|| H3FrameType.isReserved(type)) {
			throw new H3Error(FRAME_UNEXPECTED, 'a frame of type $type on a request stream');
		}
	}

	private function __decode():Void {
		var fields:Null<Array<HpackHeader>> = connection.decoder.decode(id, __section, 0, __section.length);
		if (fields == null) {
			__waiting = true;
			return;
		}
		__waiting = false;
		__section = null;
		__take(fields, connection.decoder.truncated);
	}

	/** A field section too large to keep, its payload having gone by unread. **/
	private function __tooLarge():Void {
		connection.decoder.cancel(id);
		__take([], true);
	}

	private function __take(fields:Array<HpackHeader>, truncated:Bool):Void {
		if (!__headSeen) {
			__headSeen = onHead(fields, truncated);
			return;
		}
		__trailersSeen = true;
		// Trailers: held to the rules, and no one here is told of them.
		for (field in fields) {
			if (field.name.length == 0 || StringTools.fastCodeAt(field.name, 0) == ":".code) {
				throw new H3Error(MESSAGE_ERROR, "a pseudo-header field among the trailers", false);
			}
		}
	}

	private function __finish():Void {
		if (__frames.partial) {
			throw new H3Error(FRAME_ERROR, "a stream that ends partway through a frame");
		}
		if (!__headSeen) {
			throw new H3Error(REQUEST_INCOMPLETE, "a stream that ends before its message begins", false);
		}
		ended = true;
		onEnd();
	}
}
