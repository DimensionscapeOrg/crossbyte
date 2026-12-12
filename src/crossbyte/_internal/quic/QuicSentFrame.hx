package crossbyte._internal.quic;

/** What one frame in a sent packet was, as much as settling it needs. **/
final class QuicSentFrame {
	public static inline var CRYPTO:Int = 0;
	public static inline var STREAM:Int = 1;
	public static inline var MAX_DATA:Int = 2;
	public static inline var MAX_STREAM_DATA:Int = 3;
	public static inline var MAX_STREAMS_BIDI:Int = 4;
	public static inline var MAX_STREAMS_UNI:Int = 5;
	public static inline var RESET_STREAM:Int = 6;
	public static inline var STOP_SENDING:Int = 7;
	public static inline var HANDSHAKE_DONE:Int = 8;
	public static inline var NEW_CONNECTION_ID:Int = 9;
	public static inline var RETIRE_CONNECTION_ID:Int = 10;
	public static inline var PING:Int = 11;
	public static inline var DATA_BLOCKED:Int = 12;
	public static inline var DATAGRAM:Int = 13;
	public static inline var PATH_RESPONSE:Int = 14;
	public static inline var PATH_CHALLENGE:Int = 15;

	public var kind:Int;

	/** The stream, or the CRYPTO level; a connection ID's sequence number. **/
	public var id:Float;

	public var offset:Float;
	public var length:Int;
	public var fin:Bool;

	public function new(kind:Int, id:Float, offset:Float, length:Int, fin:Bool) {
		set(kind, id, offset, length, fin);
	}

	public inline function set(kind:Int, id:Float, offset:Float, length:Int, fin:Bool):Void {
		this.kind = kind;
		this.id = id;
		this.offset = offset;
		this.length = length;
		this.fin = fin;
	}
}
