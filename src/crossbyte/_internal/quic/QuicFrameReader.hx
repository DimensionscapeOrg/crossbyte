package crossbyte._internal.quic;

/**
	Decodes QUIC frames (RFC 9000 §19, RFC 9221) out of a packet's decrypted
	payload, one at a time, into a reused `QuicFrame`.

	It checks what a frame's encoding alone can show is wrong (a length past
	the packet, an acknowledged range below zero, a connection ID of the wrong
	length, a stream offset past 2^62) and answers FRAME_ENCODING_ERROR for
	it, as it does for a frame type it does not know. Whether a frame is
	allowed in its packet, and what it means for the connection, is the
	connection's to judge.
**/
final class QuicFrameReader {
	@:noCompletion private static inline var FRAME_ENCODING_ERROR:Int = QuicTransportError.FRAME_ENCODING_ERROR;

	/** 2^60, past which MAX_STREAMS and STREAMS_BLOCKED name streams that cannot exist. **/
	public static inline var MAX_STREAM_COUNT:Float = 1152921504606846976.0;

	/**
		Reads the frame at `r.position` into `frame`, leaving `r` after it.
		Returns 0, or the transport error the frame is (always
		FRAME_ENCODING_ERROR): the connection then closes with it, so nothing
		after the frame is read.

		A run of PADDING reads as one frame.
	**/
	public static function read(r:QuicReader, frame:QuicFrame):Int {
		var type:Int = r.varintInt();
		if (r.failed) {
			return FRAME_ENCODING_ERROR;
		}
		frame.rawType = type;
		switch (type) {
			case QuicFrameType.PADDING:
				frame.type = QuicFrameType.PADDING;
				var bytes = r.bytes;
				var at:Int = r.position;
				var limit:Int = r.limit;
				while (at < limit && bytes.get(at) == 0) {
					at++;
				}
				r.position = at;
			case QuicFrameType.PING:
				frame.type = QuicFrameType.PING;
			case QuicFrameType.ACK | QuicFrameType.ACK_ECN:
				frame.type = QuicFrameType.ACK;
				if (!__ack(r, frame, type == QuicFrameType.ACK_ECN)) {
					return FRAME_ENCODING_ERROR;
				}
			case QuicFrameType.RESET_STREAM:
				frame.type = type;
				frame.streamId = r.varint();
				frame.errorCode = r.varint();
				frame.finalSize = r.varint();
			case QuicFrameType.STOP_SENDING:
				frame.type = type;
				frame.streamId = r.varint();
				frame.errorCode = r.varint();
			case QuicFrameType.CRYPTO:
				frame.type = type;
				frame.offset = r.varint();
				frame.dataLength = r.varintInt();
				frame.dataOffset = r.take(frame.dataLength);
				if (frame.offset + frame.dataLength >= QuicReader.VARINT_BOUND) {
					return FRAME_ENCODING_ERROR;
				}
			case QuicFrameType.NEW_TOKEN:
				frame.type = type;
				frame.dataLength = r.varintInt();
				frame.dataOffset = r.take(frame.dataLength);
				if (frame.dataLength == 0) {
					return FRAME_ENCODING_ERROR;
				}
			case 0x08 | 0x09 | 0x0a | 0x0b | 0x0c | 0x0d | 0x0e | 0x0f:
				frame.type = QuicFrameType.STREAM;
				frame.streamId = r.varint();
				frame.offset = (type & QuicFrameType.STREAM_OFF) != 0 ? r.varint() : 0.0;
				frame.dataLength = (type & QuicFrameType.STREAM_LEN) != 0 ? r.varintInt() : r.remaining;
				frame.dataOffset = r.take(frame.dataLength);
				frame.fin = (type & QuicFrameType.STREAM_FIN) != 0;
				if (frame.offset + frame.dataLength >= QuicReader.VARINT_BOUND) {
					return FRAME_ENCODING_ERROR;
				}
			case QuicFrameType.MAX_DATA | QuicFrameType.DATA_BLOCKED:
				frame.type = type;
				frame.maximum = r.varint();
			case QuicFrameType.MAX_STREAM_DATA | QuicFrameType.STREAM_DATA_BLOCKED:
				frame.type = type;
				frame.streamId = r.varint();
				frame.maximum = r.varint();
			case 0x12 | 0x13 | 0x16 | 0x17:
				frame.type = type & ~1;
				frame.bidirectional = (type & 1) == 0;
				frame.maximum = r.varint();
				if (frame.maximum > MAX_STREAM_COUNT) {
					return FRAME_ENCODING_ERROR;
				}
			case QuicFrameType.NEW_CONNECTION_ID:
				frame.type = type;
				frame.sequence = r.varint();
				frame.retirePriorTo = r.varint();
				frame.cidLength = r.u8();
				frame.cidOffset = r.take(frame.cidLength);
				frame.resetTokenOffset = r.take(16);
				if (frame.cidLength < 1 || frame.cidLength > QuicPacketHeader.MAX_CID_LENGTH || frame.retirePriorTo > frame.sequence) {
					return FRAME_ENCODING_ERROR;
				}
			case QuicFrameType.RETIRE_CONNECTION_ID:
				frame.type = type;
				frame.sequence = r.varint();
			case QuicFrameType.PATH_CHALLENGE | QuicFrameType.PATH_RESPONSE:
				frame.type = type;
				frame.dataLength = 8;
				frame.dataOffset = r.take(8);
			case QuicFrameType.CONNECTION_CLOSE | QuicFrameType.CONNECTION_CLOSE_APPLICATION:
				frame.type = QuicFrameType.CONNECTION_CLOSE;
				frame.application = type == QuicFrameType.CONNECTION_CLOSE_APPLICATION;
				frame.errorCode = r.varint();
				frame.frameType = frame.application ? 0.0 : r.varint();
				frame.dataLength = r.varintInt();
				frame.dataOffset = r.take(frame.dataLength);
			case QuicFrameType.HANDSHAKE_DONE:
				frame.type = type;
			case QuicFrameType.DATAGRAM | QuicFrameType.DATAGRAM_LEN:
				frame.type = QuicFrameType.DATAGRAM;
				frame.dataLength = type == QuicFrameType.DATAGRAM_LEN ? r.varintInt() : r.remaining;
				frame.dataOffset = r.take(frame.dataLength);
			default:
				return FRAME_ENCODING_ERROR;
		}
		return r.failed ? FRAME_ENCODING_ERROR : 0;
	}

	@:noCompletion private static function __ack(r:QuicReader, frame:QuicFrame, ecn:Bool):Bool {
		var largest:Float = r.varint();
		frame.largestAcknowledged = largest;
		frame.ackDelay = r.varint();
		var count:Float = r.varint();
		var first:Float = r.varint();
		// Every range after the first takes at least two bytes, so a count the
		// packet cannot hold is refused before anything loops over it.
		if (r.failed || first > largest || count > r.remaining / 2) {
			return false;
		}
		var ranges:Array<Float> = frame.ackRanges;
		var smallest:Float = largest - first;
		ranges[0] = largest;
		ranges[1] = smallest;
		var n:Int = Std.int(count);
		for (i in 0...n) {
			var gap:Float = r.varint();
			var length:Float = r.varint();
			var nextLargest:Float = smallest - gap - 2;
			var nextSmallest:Float = nextLargest - length;
			if (r.failed || nextSmallest < 0) {
				return false;
			}
			ranges[(i + 1) * 2] = nextLargest;
			ranges[(i + 1) * 2 + 1] = nextSmallest;
			smallest = nextSmallest;
		}
		frame.ackRangeCount = n + 1;
		frame.ecn = ecn;
		if (ecn) {
			frame.ect0 = r.varint();
			frame.ect1 = r.varint();
			frame.ecnCe = r.varint();
		}
		return !r.failed;
	}
}
