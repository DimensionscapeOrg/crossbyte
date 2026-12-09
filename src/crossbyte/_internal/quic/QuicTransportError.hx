package crossbyte._internal.quic;

/**
	QUIC's transport error codes (RFC 9000 §20.1), as a CONNECTION_CLOSE of
	type 0x1c carries them. Application protocols (HTTP/3) have their own,
	carried in type 0x1d.
**/
enum abstract QuicTransportError(Int) to Int {
	var NO_ERROR = 0x00;
	var INTERNAL_ERROR = 0x01;
	var CONNECTION_REFUSED = 0x02;
	var FLOW_CONTROL_ERROR = 0x03;
	var STREAM_LIMIT_ERROR = 0x04;
	var STREAM_STATE_ERROR = 0x05;
	var FINAL_SIZE_ERROR = 0x06;
	var FRAME_ENCODING_ERROR = 0x07;
	var TRANSPORT_PARAMETER_ERROR = 0x08;
	var CONNECTION_ID_LIMIT_ERROR = 0x09;
	var PROTOCOL_VIOLATION = 0x0a;
	var INVALID_TOKEN = 0x0b;
	var APPLICATION_ERROR = 0x0c;
	var CRYPTO_BUFFER_EXCEEDED = 0x0d;
	var KEY_UPDATE_ERROR = 0x0e;
	var AEAD_LIMIT_REACHED = 0x0f;
	var NO_VIABLE_PATH = 0x10;

	/** RFC 9368. **/
	var VERSION_NEGOTIATION_ERROR = 0x11;

	/** The first of the 256 codes a TLS alert maps to: 0x0100 plus the alert. **/
	var CRYPTO_ERROR = 0x0100;

	public static inline function cryptoError(alert:Int):QuicTransportError {
		return cast(0x0100 | (alert & 0xff));
	}
}
