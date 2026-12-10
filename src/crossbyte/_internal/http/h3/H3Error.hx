package crossbyte._internal.http.h3;

import crossbyte.errors.Error as CBError;

/**
	Something a peer sent broke HTTP/3: what ends for it, and with which
	code. A connection error ends the connection; a stream error ends one
	request and leaves the rest (RFC 9114 §8).
**/
class H3Error extends CBError {
	public final code:H3ErrorCode;
	public final endsConnection:Bool;

	public function new(code:H3ErrorCode, message:String, endsConnection:Bool = true) {
		super(message);
		this.code = code;
		this.endsConnection = endsConnection;
	}
}
