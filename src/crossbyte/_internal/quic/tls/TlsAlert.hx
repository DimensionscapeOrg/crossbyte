package crossbyte._internal.quic.tls;

/**
	The TLS alerts (RFC 8446 §6) QUIC's handshake can end with. QUIC sends no
	alert records: an alert becomes the transport error CRYPTO_ERROR, 0x0100
	plus the alert (RFC 9001 §4.8).
**/
enum abstract TlsAlert(Int) to Int {
	var UNEXPECTED_MESSAGE = 10;
	var HANDSHAKE_FAILURE = 40;
	var BAD_CERTIFICATE = 42;
	var UNSUPPORTED_CERTIFICATE = 43;
	var CERTIFICATE_EXPIRED = 45;
	var CERTIFICATE_UNKNOWN = 46;
	var ILLEGAL_PARAMETER = 47;
	var UNKNOWN_CA = 48;
	var DECODE_ERROR = 50;
	var DECRYPT_ERROR = 51;
	var PROTOCOL_VERSION = 70;
	var INSUFFICIENT_SECURITY = 71;
	var INTERNAL_ERROR = 80;
	var MISSING_EXTENSION = 109;
	var UNSUPPORTED_EXTENSION = 110;
	var UNRECOGNIZED_NAME = 112;
	var CERTIFICATE_REQUIRED = 116;
	var NO_APPLICATION_PROTOCOL = 120;
}
