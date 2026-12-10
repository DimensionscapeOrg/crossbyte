package crossbyte._internal.http.h3;

import crossbyte._internal.http.h3.qpack.QpackDecoder;
import crossbyte._internal.http.h3.qpack.QpackEncoder;
import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicReader;
import crossbyte._internal.quic.QuicStream;
import crossbyte._internal.quic.QuicWriter;
import crossbyte.utils.Logger;
import haxe.io.Bytes;

/**
	One end of HTTP/3 (RFC 9114) on a QUIC connection: the control stream
	each side opens with its SETTINGS, the QPACK streams, and the request
	streams, each an `H3Stream`.

	Made once the QUIC handshake is done. What the peer does against the
	protocol ends the connection with the code RFC 9114 names for it, or the
	one request, when it is only that request that is malformed.
**/
class H3Connection {
	/** What each side offers the other's QPACK encoder: a table of this many bytes, and this many streams that may wait on it. **/
	public static inline var TABLE_CAPACITY:Int = 4096;

	public static inline var BLOCKED_STREAMS:Int = 16;

	static inline var SETTINGS_QPACK_MAX_TABLE_CAPACITY:Int = 0x01;
	static inline var SETTINGS_MAX_FIELD_SECTION_SIZE:Int = 0x06;
	static inline var SETTINGS_QPACK_BLOCKED_STREAMS:Int = 0x07;

	static inline var STREAM_CONTROL:Int = 0x00;
	static inline var STREAM_PUSH:Int = 0x01;
	static inline var STREAM_QPACK_ENCODER:Int = 0x02;
	static inline var STREAM_QPACK_DECODER:Int = 0x03;

	/** The largest frame read whole from a control stream: SETTINGS and GOAWAY come nowhere near. **/
	static inline var MAX_CONTROL_FRAME:Int = 16384;

	public final quic:QuicConnection;
	public final encoder:QpackEncoder = new QpackEncoder();
	public final decoder:QpackDecoder;

	/** A server's: makes the `H3Stream` for a stream its client has opened, or null to refuse it. **/
	public var onRequestStream:Null<QuicStream->Null<H3Stream>> = null;

	/** The peer is going away: it takes no request stream from this ID up. **/
	public var onGoAway:Null<Float->Void> = null;

	/** The connection has ended, whichever side ended it: its `H3Stream`s have been told. **/
	public var onClosed:Null<Void->Void> = null;

	/** The largest field section the peer says it takes; -1 when it has not said. **/
	public var peerMaxFieldSectionSize(default, null):Float = -1.0;

	/** Whether the peer's SETTINGS have arrived. **/
	public var settingsReceived(default, null):Bool = false;

	/** What everything that arrives on this connection's streams is read through. **/
	@:allow(crossbyte._internal.http.h3)
	@:noCompletion private final __scratch:Bytes = Bytes.alloc(16384);

	private var __control:Null<QuicStream> = null;
	private var __decoderStream:Null<QuicStream> = null;
	private final __streams:Map<Int, H3Stream> = new Map();
	private final __blocked:Array<H3Stream> = [];

	// The peer's, each of which it may open once: by type.
	private final __peerCritical:Array<Bool> = [false, false, false, false];

	private var __pumping:Bool = false;
	private final __queue:Array<H3Stream> = [];
	private var __goAwaySent:Float = -1.0;
	private final __head:Bytes = Bytes.alloc(16);
	private final __writer:QuicWriter = new QuicWriter();

	public function new(quic:QuicConnection, maxFieldSectionSize:Int) {
		this.quic = quic;
		decoder = new QpackDecoder(TABLE_CAPACITY, BLOCKED_STREAMS, maxFieldSectionSize);
	}

	/** Opens this side's streams, sends its SETTINGS, and begins to read the peer's. **/
	public function start():Void {
		quic.onStream = __onStream;
		quic.onClosed = __onQuicClosed;

		__control = quic.openStream(false);
		__decoderStream = quic.openStream(false);
		if (__control == null || __decoderStream == null) {
			// RFC 9114 §6.2: a peer lets at least three be opened.
			fail(STREAM_CREATION_ERROR, "the peer allows too few unidirectional streams");
			return;
		}
		var bytes:Bytes = Bytes.alloc(64);
		var w:QuicWriter = new QuicWriter(bytes, 0, bytes.length);
		w.varintInt(STREAM_CONTROL);
		w.varint(H3FrameType.SETTINGS);
		var lengthAt:Int = w.position;
		w.varintInt(0);
		w.varintInt(SETTINGS_QPACK_MAX_TABLE_CAPACITY);
		w.varintInt(decoder.maxTableCapacity);
		w.varintInt(SETTINGS_MAX_FIELD_SECTION_SIZE);
		w.varintInt(decoder.maxFieldSectionSize);
		w.varintInt(SETTINGS_QPACK_BLOCKED_STREAMS);
		w.varintInt(decoder.maxBlockedStreams);
		// Under 64 bytes, so its length is the one byte left for it.
		bytes.set(lengthAt, w.position - lengthAt - 1);
		__watchCritical(__control);
		__control.write(bytes, 0, w.position);

		bytes.set(0, STREAM_QPACK_DECODER);
		__watchCritical(__decoderStream);
		__decoderStream.write(bytes, 0, 1);
	}

	/** Whether the connection has ended, or is ending. **/
	public var closed(get, never):Bool;

	private inline function get_closed():Bool {
		return quic.state >= QuicConnection.CLOSING;
	}

	/** Ends the connection with an HTTP/3 error. **/
	public function fail(code:H3ErrorCode, reason:String):Void {
		if (!closed) {
			quic.close(code, reason);
		}
	}

	/** Ends the connection, nothing being wrong. **/
	public function close():Void {
		if (!closed) {
			quic.close(H3ErrorCode.NO_ERROR, "");
		}
	}

	/** Tells the peer no request stream from `id` up will be taken (a server's GOAWAY, RFC 9114 §5.2). **/
	public function goAway(id:Float):Void {
		if (closed || __control == null || (__goAwaySent >= 0 && id >= __goAwaySent)) {
			return;
		}
		__goAwaySent = id;
		var w:QuicWriter = __writer;
		w.reset(__head, 0);
		w.varint(H3FrameType.GOAWAY);
		w.varintInt(QuicWriter.varintSize(id));
		w.varint(id);
		__control.write(__head, 0, w.position);
	}

	/** Writes a frame's header, for `length` bytes to follow, to `stream`. **/
	@:allow(crossbyte._internal.http.h3)
	@:noCompletion private function __frameHeader(stream:QuicStream, type:Float, length:Int):Void {
		var w:QuicWriter = __writer;
		w.reset(__head, 0);
		w.varint(type);
		w.varintInt(length);
		stream.write(__head, 0, w.position);
	}

	/** Writes the section in `encoder` to `stream` as a HEADERS frame. **/
	public function writeHeaders(stream:QuicStream):Void {
		__frameHeader(stream, H3FrameType.HEADERS, encoder.length);
		stream.write(encoder.block, 0, encoder.length);
	}

	/** Writes `length` bytes of `data` to `stream` as a DATA frame. **/
	public function writeData(stream:QuicStream, data:Bytes, offset:Int, length:Int):Void {
		__frameHeader(stream, H3FrameType.DATA, length);
		stream.write(data, offset, length);
	}

	// ------------------------------------------------------------- streams

	/** Takes a request stream on: its `H3Stream` reads it from here. **/
	public function adopt(stream:H3Stream):Void {
		__streams.set(stream.id, stream);
	}

	/** Lets a request stream go, its owner having done with it. **/
	public function release(stream:H3Stream):Void {
		if (__streams.get(stream.id) == stream) {
			__streams.remove(stream.id);
			__blocked.remove(stream);
		}
	}

	/** The request streams this connection has. **/
	public function streams():Iterator<H3Stream> {
		return __streams.iterator();
	}

	private function __onStream(s:QuicStream):Void {
		if (!s.isBidirectional) {
			var peer:PeerStream = new PeerStream(s);
			s.onReadable = _ -> __guarded(() -> __readPeer(peer));
			return;
		}
		if (!quic.isServer) {
			fail(STREAM_CREATION_ERROR, "the server opened a bidirectional stream");
			return;
		}
		var stream:Null<H3Stream> = onRequestStream == null ? null : onRequestStream(s);
		if (stream == null) {
			s.stopSending(H3ErrorCode.REQUEST_REJECTED);
			s.reset(H3ErrorCode.REQUEST_REJECTED);
			return;
		}
		adopt(stream);
	}

	/**
		Reads what has arrived on `stream`. One at a time: what asks for
		another to be read while one is (a handler letting another request's
		body go on) has it read once that is done.
	**/
	public function pump(stream:H3Stream):Void {
		if (__pumping) {
			if (__queue.indexOf(stream) < 0) {
				__queue.push(stream);
			}
			return;
		}
		__pumping = true;
		__pumpOne(stream);
		while (__queue.length > 0) {
			__pumpOne(__queue.shift());
		}
		__pumping = false;
		__sendAcknowledgements();
	}

	private function __pumpOne(stream:H3Stream):Void {
		if (closed) {
			return;
		}
		try {
			@:privateAccess stream.__read();
		} catch (error:H3Error) {
			if (error.endsConnection) {
				fail(error.code, error.message);
			} else {
				stream.refuse(error.code, error.message);
			}
		} catch (error:Dynamic) {
			Logger.error("HTTP/3 stream failed: " + error);
			stream.refuse(INTERNAL_ERROR, Std.string(error));
		}
		if (@:privateAccess stream.__waiting && __blocked.indexOf(stream) < 0) {
			__blocked.push(stream);
		}
	}

	/** What QPACK has to say back to the peer's encoder. **/
	@:allow(crossbyte._internal.http.h3)
	@:noCompletion private function __sendAcknowledgements():Void {
		if (__pumping || closed) {
			return;
		}
		var bytes:Null<Bytes> = decoder.takeOutput();
		if (bytes != null && __decoderStream != null) {
			__decoderStream.write(bytes);
		}
	}

	private function __guarded(work:Void->Void):Void {
		if (closed) {
			return;
		}
		try {
			work();
		} catch (error:H3Error) {
			fail(error.code, error.message);
		} catch (error:Dynamic) {
			Logger.error("HTTP/3 connection failed: " + error);
			fail(INTERNAL_ERROR, "");
		}
	}

	private function __watchCritical(s:QuicStream):Void {
		s.onStopped = _ -> fail(CLOSED_CRITICAL_STREAM, "the peer stopped a stream the connection needs");
	}

	private function __onQuicClosed():Void {
		for (stream in [for (s in __streams) s]) {
			try {
				stream.onConnectionClosed();
			} catch (error:Dynamic) {
				Logger.error("HTTP/3 stream failed as its connection closed: " + error);
			}
		}
		__blocked.resize(0);
		if (onClosed != null) {
			onClosed();
		}
	}

	// ------------------------------------------- the peer's own streams

	/** Reads one of the peer's unidirectional streams. **/
	private function __readPeer(peer:PeerStream):Void {
		var s:QuicStream = peer.quic;
		if (peer.type < 0) {
			if (!peer.readType()) {
				// One that ends before it says what it is is of no account
				// (RFC 9114 §6.2).
				return;
			}
			var type:Float = peer.type;
			if (type == STREAM_PUSH) {
				// A client pushes nothing, and this client has allowed no push.
				if (quic.isServer) {
					throw new H3Error(STREAM_CREATION_ERROR, "a client opened a push stream");
				}
				throw new H3Error(ID_ERROR, "a push that was not allowed");
			}
			if (type > STREAM_QPACK_DECODER) {
				// Of no type known here, so nothing on it means anything.
				s.onReadable = null;
				s.stopSending(H3ErrorCode.STREAM_CREATION_ERROR);
				return;
			}
			var index:Int = Std.int(type);
			if (__peerCritical[index]) {
				throw new H3Error(STREAM_CREATION_ERROR, 'a second stream of type $index');
			}
			__peerCritical[index] = true;
		}
		switch (Std.int(peer.type)) {
			case STREAM_CONTROL:
				__readControl(peer);
			case STREAM_QPACK_ENCODER:
				var added:Bool = false;
				while (true) {
					var n:Int = s.read(__scratch, 0, __scratch.length);
					if (n == 0) {
						break;
					}
					if (decoder.receive(__scratch, 0, n)) {
						added = true;
					}
				}
				__sendAcknowledgements();
				if (added && __blocked.length > 0) {
					var waiting:Array<H3Stream> = __blocked.copy();
					__blocked.resize(0);
					for (stream in waiting) {
						pump(stream);
					}
				}
			default:
				while (true) {
					var n:Int = s.read(__scratch, 0, __scratch.length);
					if (n == 0) {
						break;
					}
					peer.readDecoderInstructions(__scratch, n);
				}
		}
		if (s.resetByPeer >= 0 || s.finished) {
			throw new H3Error(CLOSED_CRITICAL_STREAM, "the peer closed a stream the connection needs");
		}
	}

	private function __readControl(peer:PeerStream):Void {
		var s:QuicStream = peer.quic;
		var frames:H3FrameReader = peer.frames;
		while (true) {
			if (!peer.inFrame) {
				if (!frames.header(s)) {
					return;
				}
				__beginControlFrame(peer);
			}
			if (peer.payload != null) {
				var n:Int = s.read(peer.payload, peer.filled, peer.payload.length - peer.filled);
				peer.filled += n;
				frames.remaining -= n;
			} else {
				while (frames.remaining > 0) {
					var n:Int = s.read(__scratch, 0, frames.remaining < __scratch.length ? Std.int(frames.remaining) : __scratch.length);
					if (n == 0) {
						break;
					}
					frames.remaining -= n;
				}
			}
			if (frames.remaining > 0) {
				return;
			}
			peer.inFrame = false;
			if (peer.payload != null) {
				__controlFrame(frames.type, peer.payload);
				peer.payload = null;
			}
		}
	}

	/** Weighs a frame of the control stream's by its header. **/
	private function __beginControlFrame(peer:PeerStream):Void {
		var type:Float = peer.frames.type;
		peer.inFrame = true;
		peer.payload = null;
		peer.filled = 0;
		if (type == H3FrameType.SETTINGS) {
			if (settingsReceived || peer.settingsBegun) {
				throw new H3Error(FRAME_UNEXPECTED, "a second SETTINGS");
			}
			peer.settingsBegun = true;
		} else if (!peer.settingsBegun) {
			throw new H3Error(MISSING_SETTINGS, "the control stream did not begin with SETTINGS");
		}
		if (type == H3FrameType.DATA || type == H3FrameType.HEADERS || type == H3FrameType.PUSH_PROMISE || H3FrameType.isReserved(type)
			|| (type == H3FrameType.MAX_PUSH_ID && !quic.isServer)) {
			throw new H3Error(FRAME_UNEXPECTED, 'a frame of type $type on the control stream');
		}
		if (type == H3FrameType.SETTINGS || type == H3FrameType.GOAWAY || type == H3FrameType.MAX_PUSH_ID || type == H3FrameType.CANCEL_PUSH) {
			if (peer.frames.length > MAX_CONTROL_FRAME) {
				throw new H3Error(EXCESSIVE_LOAD, 'a control frame of ${peer.frames.length} bytes');
			}
			peer.payload = Bytes.alloc(Std.int(peer.frames.length));
		}
	}

	private function __controlFrame(type:Float, payload:Bytes):Void {
		var r:QuicReader = new QuicReader(payload, 0, payload.length);
		if (type == H3FrameType.SETTINGS) {
			__settings(r);
			return;
		}
		var id:Float = r.varint();
		if (r.failed || r.remaining > 0) {
			throw new H3Error(FRAME_ERROR, 'a frame of type $type that is not one number');
		}
		if (type == H3FrameType.GOAWAY) {
			if (peerGoAway >= 0 && id > peerGoAway) {
				throw new H3Error(ID_ERROR, "a GOAWAY that takes back an earlier one");
			}
			if (!quic.isServer && id % 4 != 0) {
				throw new H3Error(ID_ERROR, "a GOAWAY that names no request stream");
			}
			peerGoAway = id;
			if (onGoAway != null) {
				onGoAway(id);
			}
		} else if (type == H3FrameType.MAX_PUSH_ID) {
			if (id < __maxPushId) {
				throw new H3Error(ID_ERROR, "a MAX_PUSH_ID below an earlier one");
			}
			__maxPushId = id;
		} else {
			// CANCEL_PUSH, of a push no one promised.
			throw new H3Error(ID_ERROR, "a CANCEL_PUSH of no push there is");
		}
	}

	/** What the peer's last GOAWAY named, or -1. **/
	public var peerGoAway(default, null):Float = -1.0;

	private var __maxPushId:Float = 0.0;

	private function __settings(r:QuicReader):Void {
		var seen:Array<Float> = [];
		while (r.remaining > 0) {
			var id:Float = r.varint();
			var value:Float = r.varint();
			if (r.failed) {
				throw new H3Error(FRAME_ERROR, "a SETTINGS that ends partway through");
			}
			if (seen.indexOf(id) >= 0) {
				throw new H3Error(SETTINGS_ERROR, 'setting $id twice');
			}
			seen.push(id);
			if (id == 0x02 || id == 0x03 || id == 0x04 || id == 0x05) {
				throw new H3Error(SETTINGS_ERROR, "a setting of HTTP/2's");
			}
			if (id == SETTINGS_MAX_FIELD_SECTION_SIZE) {
				peerMaxFieldSectionSize = value;
			}
		}
		settingsReceived = true;
	}
}

/** One of the peer's unidirectional streams, as far as it has been read. **/
private final class PeerStream {
	public final quic:QuicStream;

	/** What it is for, once that has been read; -1 until then. **/
	public var type(default, null):Float = -1.0;

	public final frames:H3FrameReader = new H3FrameReader();
	public var inFrame:Bool = false;
	public var payload:Null<Bytes> = null;
	public var filled:Int = 0;
	public var settingsBegun:Bool = false;

	private var __head:Null<Bytes> = Bytes.alloc(8);
	private var __have:Int = 0;

	// Partway through an instruction's number, in the peer's decoder stream.
	private var __inNumber:Bool = false;

	public function new(quic:QuicStream) {
		this.quic = quic;
	}

	public function readType():Bool {
		while (true) {
			var need:Int = __have == 0 ? 1 : QuicReader.varintLengthAt(__head, 0);
			if (__have > 0 && __have == need) {
				break;
			}
			var n:Int = quic.read(__head, __have, need - __have);
			if (n == 0) {
				return false;
			}
			__have += n;
		}
		type = new QuicReader(__head, 0, __have).varint();
		__head = null;
		return true;
	}

	/**
		The peer's decoder stream. No entry of its table has been filled, so
		there is nothing for it to acknowledge; all it has to say is that it
		gave a stream up.
	**/
	public function readDecoderInstructions(data:Bytes, length:Int):Void {
		for (i in 0...length) {
			var byte:Int = data.get(i);
			if (__inNumber) {
				__inNumber = (byte & 0x80) != 0;
			} else if ((byte & 0xc0) == 0x40) {
				__inNumber = (byte & 0x3f) == 0x3f;
			} else {
				throw new H3Error(QPACK_DECODER_STREAM_ERROR, "an acknowledgement of entries never sent");
			}
		}
	}
}
