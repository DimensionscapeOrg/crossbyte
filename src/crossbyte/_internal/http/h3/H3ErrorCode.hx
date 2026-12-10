package crossbyte._internal.http.h3;

/**
	HTTP/3's error codes (RFC 9114 §8.1) and QPACK's (RFC 9204 §6), as a
	stream's RESET_STREAM and STOP_SENDING and a connection's close carry
	them.
**/
enum abstract H3ErrorCode(Int) to Int to Float {
	var NO_ERROR = 0x100;
	var GENERAL_PROTOCOL_ERROR = 0x101;
	var INTERNAL_ERROR = 0x102;
	var STREAM_CREATION_ERROR = 0x103;
	var CLOSED_CRITICAL_STREAM = 0x104;
	var FRAME_UNEXPECTED = 0x105;
	var FRAME_ERROR = 0x106;
	var EXCESSIVE_LOAD = 0x107;
	var ID_ERROR = 0x108;
	var SETTINGS_ERROR = 0x109;
	var MISSING_SETTINGS = 0x10a;
	var REQUEST_REJECTED = 0x10b;
	var REQUEST_CANCELLED = 0x10c;
	var REQUEST_INCOMPLETE = 0x10d;
	var MESSAGE_ERROR = 0x10e;
	var CONNECT_ERROR = 0x10f;
	var VERSION_FALLBACK = 0x110;
	var QPACK_DECOMPRESSION_FAILED = 0x200;
	var QPACK_ENCODER_STREAM_ERROR = 0x201;
	var QPACK_DECODER_STREAM_ERROR = 0x202;

	/** `code`, as a peer sent it, for a message: the RFC's name for it, or the number. **/
	public static function nameOf(code:Float):String {
		if (code >= 0x100 && code <= 0x202) {
			var known:H3ErrorCode = cast Std.int(code);
			switch (known) {
				case NO_ERROR:
					return "H3_NO_ERROR";
				case GENERAL_PROTOCOL_ERROR:
					return "H3_GENERAL_PROTOCOL_ERROR";
				case INTERNAL_ERROR:
					return "H3_INTERNAL_ERROR";
				case STREAM_CREATION_ERROR:
					return "H3_STREAM_CREATION_ERROR";
				case CLOSED_CRITICAL_STREAM:
					return "H3_CLOSED_CRITICAL_STREAM";
				case FRAME_UNEXPECTED:
					return "H3_FRAME_UNEXPECTED";
				case FRAME_ERROR:
					return "H3_FRAME_ERROR";
				case EXCESSIVE_LOAD:
					return "H3_EXCESSIVE_LOAD";
				case ID_ERROR:
					return "H3_ID_ERROR";
				case SETTINGS_ERROR:
					return "H3_SETTINGS_ERROR";
				case MISSING_SETTINGS:
					return "H3_MISSING_SETTINGS";
				case REQUEST_REJECTED:
					return "H3_REQUEST_REJECTED";
				case REQUEST_CANCELLED:
					return "H3_REQUEST_CANCELLED";
				case REQUEST_INCOMPLETE:
					return "H3_REQUEST_INCOMPLETE";
				case MESSAGE_ERROR:
					return "H3_MESSAGE_ERROR";
				case CONNECT_ERROR:
					return "H3_CONNECT_ERROR";
				case VERSION_FALLBACK:
					return "H3_VERSION_FALLBACK";
				case QPACK_DECOMPRESSION_FAILED:
					return "QPACK_DECOMPRESSION_FAILED";
				case QPACK_ENCODER_STREAM_ERROR:
					return "QPACK_ENCODER_STREAM_ERROR";
				case QPACK_DECODER_STREAM_ERROR:
					return "QPACK_DECODER_STREAM_ERROR";
				case _:
			}
		}
		return Std.string(code);
	}
}
