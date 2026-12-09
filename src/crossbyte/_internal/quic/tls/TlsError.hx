package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicTransportError;

/**
	Why a handshake stopped, as the QUIC transport error the connection closes
	with: CRYPTO_ERROR plus a TLS alert for anything TLS decides, or a
	transport error of QUIC's own (a TRANSPORT_PARAMETER_ERROR, a
	PROTOCOL_VIOLATION) for what RFC 9001 says is the transport's to report.

	Thrown inside the handshake, where a malformed message is an exception and
	not a routine event; the handshake catches it, records it, and stops.
**/
class TlsError {
	/** The QUIC transport error code to close with. **/
	public final code:Int;

	/** What went wrong, for the CONNECTION_CLOSE reason and the log. Never anything secret. **/
	public final reason:String;

	public function new(code:Int, reason:String) {
		this.code = code;
		this.reason = reason;
	}

	public static inline function alert(alert:TlsAlert, reason:String):TlsError {
		return new TlsError(QuicTransportError.CRYPTO_ERROR + (alert : Int), reason);
	}

	/** The TLS alert this error carries, or -1 for a transport error of QUIC's own. **/
	public var tlsAlert(get, never):Int;

	private inline function get_tlsAlert():Int {
		return code >= 0x0100 && code <= 0x01ff ? code - 0x0100 : -1;
	}

	public function toString():String {
		return 'TlsError(0x${StringTools.hex(code)}: $reason)';
	}
}
