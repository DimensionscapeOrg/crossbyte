package crossbyte._internal.quic;

/**
	QUIC frame types (RFC 9000 §19, Table 3), and RFC 9221's DATAGRAM.

	ACK, STREAM, MAX_STREAMS, STREAMS_BLOCKED, CONNECTION_CLOSE and DATAGRAM
	span several values, their low bits flags; `QuicFrame.type` holds the base
	value and the flags are read into its fields.
**/
final class QuicFrameType {
	public static inline var PADDING:Int = 0x00;
	public static inline var PING:Int = 0x01;

	/** 0x02, or 0x03 with ECN counts. **/
	public static inline var ACK:Int = 0x02;

	public static inline var ACK_ECN:Int = 0x03;
	public static inline var RESET_STREAM:Int = 0x04;
	public static inline var STOP_SENDING:Int = 0x05;
	public static inline var CRYPTO:Int = 0x06;
	public static inline var NEW_TOKEN:Int = 0x07;

	/** 0x08 to 0x0f: OFF 0x04, LEN 0x02, FIN 0x01. **/
	public static inline var STREAM:Int = 0x08;

	public static inline var STREAM_OFF:Int = 0x04;
	public static inline var STREAM_LEN:Int = 0x02;
	public static inline var STREAM_FIN:Int = 0x01;
	public static inline var MAX_DATA:Int = 0x10;
	public static inline var MAX_STREAM_DATA:Int = 0x11;

	/** 0x12 bidirectional, 0x13 unidirectional. **/
	public static inline var MAX_STREAMS:Int = 0x12;

	public static inline var DATA_BLOCKED:Int = 0x14;
	public static inline var STREAM_DATA_BLOCKED:Int = 0x15;

	/** 0x16 bidirectional, 0x17 unidirectional. **/
	public static inline var STREAMS_BLOCKED:Int = 0x16;

	public static inline var NEW_CONNECTION_ID:Int = 0x18;
	public static inline var RETIRE_CONNECTION_ID:Int = 0x19;
	public static inline var PATH_CHALLENGE:Int = 0x1a;
	public static inline var PATH_RESPONSE:Int = 0x1b;

	/** 0x1c for a transport error, 0x1d for an application's. **/
	public static inline var CONNECTION_CLOSE:Int = 0x1c;

	public static inline var CONNECTION_CLOSE_APPLICATION:Int = 0x1d;
	public static inline var HANDSHAKE_DONE:Int = 0x1e;

	/** RFC 9221: 0x30 running to the end of the packet, 0x31 with a length. **/
	public static inline var DATAGRAM:Int = 0x30;

	public static inline var DATAGRAM_LEN:Int = 0x31;

	/**
		Whether a packet holding a frame of this base type must be
		acknowledged. Only ACK, PADDING and CONNECTION_CLOSE are not
		(RFC 9000 §13.2).
	**/
	public static inline function isAckEliciting(type:Int):Bool {
		return type != PADDING && type != ACK && type != CONNECTION_CLOSE;
	}

	/**
		Whether a frame of this base type may appear in a packet of `packet`'s
		type (RFC 9000 Table 3). `application` says, for CONNECTION_CLOSE,
		whether it is the application's (0x1d), which Initial and Handshake
		packets may not carry. A frame where it may not be is a
		PROTOCOL_VIOLATION.
	**/
	public static function allowedIn(type:Int, packet:QuicPacketType, application:Bool = false):Bool {
		return switch (packet) {
			case INITIAL | HANDSHAKE:
				type == PADDING || type == PING || type == ACK || type == CRYPTO || (type == CONNECTION_CLOSE && !application);
			case ZERO_RTT:
				type != ACK && type != CRYPTO && type != NEW_TOKEN && type != PATH_RESPONSE && type != HANDSHAKE_DONE;
			case ONE_RTT:
				true;
			default:
				false;
		}
	}
}
