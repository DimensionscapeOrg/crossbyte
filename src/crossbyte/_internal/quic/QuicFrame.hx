package crossbyte._internal.quic;

/**
	One decoded frame, filled again for every frame `QuicFrameReader.read`
	reads.

	Payloads (stream data, a token, a reason, a connection ID) stay where they
	lie in the packet: their fields are offsets into the bytes the reader was
	reading, good until that buffer is reused. A frame that keeps data copies
	it. A frame object and a payload copy per frame would be two allocations
	for every frame of every packet.

	Which fields mean something depends on `type`; the rest hold whatever the
	last frame that used them left.
**/
final class QuicFrame {
	/** The base type (`QuicFrameType`): STREAM for all of 0x08 to 0x0f, ACK for 0x02 and 0x03, and so on. **/
	public var type:Int = 0;

	/** The type as it was on the wire, flags and all. **/
	public var rawType:Int = 0;

	/** STREAM, RESET_STREAM, STOP_SENDING, MAX_STREAM_DATA, STREAM_DATA_BLOCKED. **/
	public var streamId:Float = 0.0;

	/** STREAM and CRYPTO: where the data falls in its stream. **/
	public var offset:Float = 0.0;

	/** STREAM, CRYPTO, NEW_TOKEN, PATH_CHALLENGE, PATH_RESPONSE, DATAGRAM, and CONNECTION_CLOSE's reason: where the payload starts in the packet, and its length. **/
	public var dataOffset:Int = 0;

	public var dataLength:Int = 0;

	/** STREAM: the frame ends its stream. **/
	public var fin:Bool = false;

	/** RESET_STREAM, STOP_SENDING, CONNECTION_CLOSE. **/
	public var errorCode:Float = 0.0;

	/** RESET_STREAM's final size. **/
	public var finalSize:Float = 0.0;

	/** MAX_DATA, MAX_STREAM_DATA and MAX_STREAMS: the new limit. DATA_BLOCKED, STREAM_DATA_BLOCKED and STREAMS_BLOCKED: the limit met. **/
	public var maximum:Float = 0.0;

	/** MAX_STREAMS and STREAMS_BLOCKED: of bidirectional streams, or unidirectional. **/
	public var bidirectional:Bool = false;

	/** CONNECTION_CLOSE: the application's (0x1d) rather than the transport's (0x1c). **/
	public var application:Bool = false;

	/** A transport CONNECTION_CLOSE's frame type: the frame that caused the error, 0 for none known. **/
	public var frameType:Float = 0.0;

	/** ACK: the largest packet number acknowledged, and the delay in the sender's ack_delay_exponent units. **/
	public var largestAcknowledged:Float = 0.0;

	public var ackDelay:Float = 0.0;

	/**
		ACK: the ranges acknowledged, as `[largest, smallest]` pairs from the
		highest down, `ackRangeCount` of them. Inclusive at both ends.
	**/
	public var ackRanges:Array<Float> = [];

	public var ackRangeCount:Int = 0;

	/** ACK of type 0x03: the ECN counts. **/
	public var ecn:Bool = false;

	public var ect0:Float = 0.0;
	public var ect1:Float = 0.0;
	public var ecnCe:Float = 0.0;

	/** NEW_CONNECTION_ID and RETIRE_CONNECTION_ID: the connection ID's sequence number. **/
	public var sequence:Float = 0.0;

	/** NEW_CONNECTION_ID. **/
	public var retirePriorTo:Float = 0.0;

	public var cidOffset:Int = 0;
	public var cidLength:Int = 0;

	/** NEW_CONNECTION_ID's 16-byte stateless reset token. **/
	public var resetTokenOffset:Int = 0;

	public function new() {}

	/** Whether the ACK acknowledges `packetNumber`. **/
	public function acknowledges(packetNumber:Float):Bool {
		var i:Int = 0;
		while (i < ackRangeCount) {
			var largest:Float = ackRanges[i * 2];
			var smallest:Float = ackRanges[i * 2 + 1];
			if (packetNumber > largest) {
				return false;
			}
			if (packetNumber >= smallest) {
				return true;
			}
			i++;
		}
		return false;
	}
}
