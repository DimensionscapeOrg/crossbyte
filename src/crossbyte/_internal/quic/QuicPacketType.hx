package crossbyte._internal.quic;

/**
	What a QUIC packet is, once its header has been read.

	The long header's type bits mean different things in different versions
	(`QuicVersion.packetType`), so a packet's type is this, not those bits.
**/
enum abstract QuicPacketType(Int) to Int {
	var INITIAL = 0;
	var ZERO_RTT = 1;
	var HANDSHAKE = 2;
	var RETRY = 3;
	var VERSION_NEGOTIATION = 4;

	/** A short header packet, protected with 1-RTT keys. **/
	var ONE_RTT = 5;

	/**
		A long header packet of a version CrossByte does not speak. Only its
		version-independent fields (RFC 8999) were read: enough for a server
		to answer with Version Negotiation.
	**/
	var UNSUPPORTED_VERSION = 6;

	/**
		The packet number space the type's packets are numbered in: 0 for
		Initial, 1 for Handshake, 2 for 0-RTT and 1-RTT, which share one.
		-1 for the types that carry no packet number.
	**/
	public var space(get, never):Int;

	private inline function get_space():Int {
		return switch (cast this : QuicPacketType) {
			case INITIAL: 0;
			case HANDSHAKE: 1;
			case ZERO_RTT | ONE_RTT: 2;
			default: -1;
		}
	}

	/** Whether the type is protected and numbered: Initial, 0-RTT, Handshake and 1-RTT. **/
	public var isProtected(get, never):Bool;

	private inline function get_isProtected():Bool {
		return space >= 0;
	}
}
