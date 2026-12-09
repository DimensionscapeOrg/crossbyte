package crossbyte._internal.quic;

/**
	The TLS 1.3 cipher suites QUIC protects packets with (RFC 9001 §5.3), by
	their TLS code points. TLS_AES_128_CCM_SHA256 is left out, as most stacks
	leave it out: QUIC only requires AES-128-GCM.
**/
enum abstract QuicCipherSuite(Int) to Int {
	var AES_128_GCM_SHA256 = 0x1301;
	var AES_256_GCM_SHA384 = 0x1302;
	var CHACHA20_POLY1305_SHA256 = 0x1303;

	/** The hash the suite's key schedule runs on. **/
	public var hash(get, never):QuicHash;

	private inline function get_hash():QuicHash {
		return (cast this : QuicCipherSuite) == AES_256_GCM_SHA384 ? SHA384 : SHA256;
	}

	/** Bytes in a packet protection key, and in a header protection key. **/
	public var keyLength(get, never):Int;

	private inline function get_keyLength():Int {
		return (cast this : QuicCipherSuite) == AES_128_GCM_SHA256 ? 16 : 32;
	}

	public var isChaCha(get, never):Bool;

	private inline function get_isChaCha():Bool {
		return (cast this : QuicCipherSuite) == CHACHA20_POLY1305_SHA256;
	}

	/**
		Packets one key may protect before it must be updated (RFC 9001 §6.6):
		2^23 for AES-GCM, and for ChaCha20-Poly1305 more than a connection can
		send.
	**/
	public var confidentialityLimit(get, never):Float;

	private inline function get_confidentialityLimit():Float {
		return isChaCha ? 4611686018427387904.0 : 8388608.0;
	}

	/**
		Packets that fail to open under one key before the connection must end
		(RFC 9001 §6.6): 2^52 for AES-GCM, 2^36 for ChaCha20-Poly1305.
	**/
	public var integrityLimit(get, never):Float;

	private inline function get_integrityLimit():Float {
		return isChaCha ? 68719476736.0 : 4503599627370496.0;
	}

	public static function isKnown(value:Int):Bool {
		return value == AES_128_GCM_SHA256 || value == AES_256_GCM_SHA384 || value == CHACHA20_POLY1305_SHA256;
	}
}
