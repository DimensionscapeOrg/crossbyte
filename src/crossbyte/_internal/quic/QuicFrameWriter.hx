package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	Encodes QUIC frames (RFC 9000 §19, RFC 9221) into a packet being built.

	Each writes through a `QuicWriter`, which writes nothing and sets `failed`
	when a frame does not fit. A packet builder that fills a packet to its last
	byte asks the `*Size` functions first, which count exactly what the writer
	would write.
**/
final class QuicFrameWriter {
	public static inline function padding(w:QuicWriter, count:Int):Void {
		w.zeros(count);
	}

	public static inline function ping(w:QuicWriter):Void {
		w.u8(QuicFrameType.PING);
	}

	/**
		An ACK of `rangeCount` ranges, `[largest, smallest]` pairs from the
		highest down as `QuicFrame.ackRanges` holds them, inclusive, at least
		two apart. `ackDelay` is already scaled down by the sender's
		ack_delay_exponent. With `ecn`, the three ECN counts follow (type 0x03).
	**/
	public static function ack(w:QuicWriter, ranges:Array<Float>, rangeCount:Int, ackDelay:Float, ecn:Bool = false, ect0:Float = 0.0, ect1:Float = 0.0,
			ecnCe:Float = 0.0):Void {
		w.u8(ecn ? QuicFrameType.ACK_ECN : QuicFrameType.ACK);
		var largest:Float = ranges[0];
		w.varint(largest);
		w.varint(ackDelay);
		w.varintInt(rangeCount - 1);
		w.varint(largest - ranges[1]);
		var smallest:Float = ranges[1];
		for (i in 1...rangeCount) {
			var nextLargest:Float = ranges[i * 2];
			var nextSmallest:Float = ranges[i * 2 + 1];
			w.varint(smallest - nextLargest - 2);
			w.varint(nextLargest - nextSmallest);
			smallest = nextSmallest;
		}
		if (ecn) {
			w.varint(ect0);
			w.varint(ect1);
			w.varint(ecnCe);
		}
	}

	/** What `ack` writes for the same ranges, without the ECN counts. **/
	public static function ackSize(ranges:Array<Float>, rangeCount:Int, ackDelay:Float):Int {
		var largest:Float = ranges[0];
		var size:Int = 1 + QuicWriter.varintSize(largest) + QuicWriter.varintSize(ackDelay) + QuicWriter.varintSizeInt(rangeCount - 1)
			+ QuicWriter.varintSize(largest - ranges[1]);
		var smallest:Float = ranges[1];
		for (i in 1...rangeCount) {
			var nextLargest:Float = ranges[i * 2];
			var nextSmallest:Float = ranges[i * 2 + 1];
			size += QuicWriter.varintSize(smallest - nextLargest - 2) + QuicWriter.varintSize(nextLargest - nextSmallest);
			smallest = nextSmallest;
		}
		return size;
	}

	public static function resetStream(w:QuicWriter, streamId:Float, errorCode:Float, finalSize:Float):Void {
		w.u8(QuicFrameType.RESET_STREAM);
		w.varint(streamId);
		w.varint(errorCode);
		w.varint(finalSize);
	}

	public static function stopSending(w:QuicWriter, streamId:Float, errorCode:Float):Void {
		w.u8(QuicFrameType.STOP_SENDING);
		w.varint(streamId);
		w.varint(errorCode);
	}

	public static function crypto(w:QuicWriter, offset:Float, data:Bytes, dataOffset:Int, length:Int):Void {
		w.u8(QuicFrameType.CRYPTO);
		w.varint(offset);
		w.varintInt(length);
		w.bytesFrom(data, dataOffset, length);
	}

	/** What `crypto` writes before the data. **/
	public static inline function cryptoHeaderSize(offset:Float, length:Int):Int {
		return 1 + QuicWriter.varintSize(offset) + QuicWriter.varintSizeInt(length);
	}

	public static function newToken(w:QuicWriter, token:Bytes, offset:Int, length:Int):Void {
		w.u8(QuicFrameType.NEW_TOKEN);
		w.varintInt(length);
		w.bytesFrom(token, offset, length);
	}

	/**
		A STREAM frame. Without `withLength` its data runs to the end of the
		packet, which saves the length field in the last frame of a packet.
		An offset of 0 is left out.
	**/
	public static function stream(w:QuicWriter, streamId:Float, offset:Float, data:Null<Bytes>, dataOffset:Int, length:Int, fin:Bool,
			withLength:Bool):Void {
		var type:Int = QuicFrameType.STREAM;
		if (offset > 0) {
			type |= QuicFrameType.STREAM_OFF;
		}
		if (withLength) {
			type |= QuicFrameType.STREAM_LEN;
		}
		if (fin) {
			type |= QuicFrameType.STREAM_FIN;
		}
		w.u8(type);
		w.varint(streamId);
		if (offset > 0) {
			w.varint(offset);
		}
		if (withLength) {
			w.varintInt(length);
		}
		if (length > 0) {
			w.bytesFrom(data, dataOffset, length);
		}
	}

	/** What `stream` writes before the data. **/
	public static inline function streamHeaderSize(streamId:Float, offset:Float, length:Int, withLength:Bool):Int {
		return 1 + QuicWriter.varintSize(streamId) + (offset > 0 ? QuicWriter.varintSize(offset) : 0)
			+ (withLength ? QuicWriter.varintSizeInt(length) : 0);
	}

	public static function maxData(w:QuicWriter, maximum:Float):Void {
		w.u8(QuicFrameType.MAX_DATA);
		w.varint(maximum);
	}

	public static function maxStreamData(w:QuicWriter, streamId:Float, maximum:Float):Void {
		w.u8(QuicFrameType.MAX_STREAM_DATA);
		w.varint(streamId);
		w.varint(maximum);
	}

	public static function maxStreams(w:QuicWriter, bidirectional:Bool, maximum:Float):Void {
		w.u8(bidirectional ? QuicFrameType.MAX_STREAMS : QuicFrameType.MAX_STREAMS + 1);
		w.varint(maximum);
	}

	public static function dataBlocked(w:QuicWriter, limit:Float):Void {
		w.u8(QuicFrameType.DATA_BLOCKED);
		w.varint(limit);
	}

	public static function streamDataBlocked(w:QuicWriter, streamId:Float, limit:Float):Void {
		w.u8(QuicFrameType.STREAM_DATA_BLOCKED);
		w.varint(streamId);
		w.varint(limit);
	}

	public static function streamsBlocked(w:QuicWriter, bidirectional:Bool, limit:Float):Void {
		w.u8(bidirectional ? QuicFrameType.STREAMS_BLOCKED : QuicFrameType.STREAMS_BLOCKED + 1);
		w.varint(limit);
	}

	public static function newConnectionId(w:QuicWriter, sequence:Float, retirePriorTo:Float, cid:Bytes, cidOffset:Int, cidLength:Int, resetToken:Bytes,
			resetTokenOffset:Int):Void {
		w.u8(QuicFrameType.NEW_CONNECTION_ID);
		w.varint(sequence);
		w.varint(retirePriorTo);
		w.u8(cidLength);
		w.bytesFrom(cid, cidOffset, cidLength);
		w.bytesFrom(resetToken, resetTokenOffset, 16);
	}

	public static function retireConnectionId(w:QuicWriter, sequence:Float):Void {
		w.u8(QuicFrameType.RETIRE_CONNECTION_ID);
		w.varint(sequence);
	}

	/** PATH_CHALLENGE, or with `response` PATH_RESPONSE, carrying 8 bytes of `data` from `offset`. **/
	public static function path(w:QuicWriter, response:Bool, data:Bytes, offset:Int):Void {
		w.u8(response ? QuicFrameType.PATH_RESPONSE : QuicFrameType.PATH_CHALLENGE);
		w.bytesFrom(data, offset, 8);
	}

	/**
		A CONNECTION_CLOSE: the transport's (0x1c, naming the frame type that
		caused it) or, with `application`, the application's (0x1d, which has
		no frame type). `reason` may be null for none.
	**/
	public static function connectionClose(w:QuicWriter, application:Bool, errorCode:Float, frameType:Float, reason:Null<Bytes>, reasonOffset:Int,
			reasonLength:Int):Void {
		w.u8(application ? QuicFrameType.CONNECTION_CLOSE_APPLICATION : QuicFrameType.CONNECTION_CLOSE);
		w.varint(errorCode);
		if (!application) {
			w.varint(frameType);
		}
		w.varintInt(reason == null ? 0 : reasonLength);
		if (reason != null) {
			w.bytesFrom(reason, reasonOffset, reasonLength);
		}
	}

	public static inline function handshakeDone(w:QuicWriter):Void {
		w.u8(QuicFrameType.HANDSHAKE_DONE);
	}

	/** A DATAGRAM (RFC 9221). Without `withLength` it runs to the end of the packet. **/
	public static function datagram(w:QuicWriter, data:Bytes, offset:Int, length:Int, withLength:Bool):Void {
		w.u8(withLength ? QuicFrameType.DATAGRAM_LEN : QuicFrameType.DATAGRAM);
		if (withLength) {
			w.varintInt(length);
		}
		w.bytesFrom(data, offset, length);
	}
}
