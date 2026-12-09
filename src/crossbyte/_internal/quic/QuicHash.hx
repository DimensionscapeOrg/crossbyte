package crossbyte._internal.quic;

/** The hashes TLS 1.3's key schedule runs on for QUIC's cipher suites. **/
enum abstract QuicHash(Int) to Int {
	var SHA256 = 0;
	var SHA384 = 1;

	/** Bytes in a digest, and in every secret derived under the hash. **/
	public var length(get, never):Int;

	private inline function get_length():Int {
		return (cast this : QuicHash) == SHA384 ? 48 : 32;
	}
}
