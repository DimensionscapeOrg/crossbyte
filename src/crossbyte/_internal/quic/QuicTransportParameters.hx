package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	QUIC's transport parameters (RFC 9000 §18), which each side declares in
	its TLS handshake (the quic_transport_parameters extension, RFC 9001
	§8.2): its limits, its timers, and the connection IDs it used, so the
	other can check nobody on the path swapped them.

	Every field holds the protocol's default until a value is set or read.
	Numbers are `Float`, as everywhere in this package. Parameters this
	implementation does not know are skipped, as RFC 9000 requires, which is
	also what lets greased ones through.
**/
final class QuicTransportParameters {
	public static inline var ORIGINAL_DESTINATION_CONNECTION_ID:Int = 0x00;
	public static inline var MAX_IDLE_TIMEOUT:Int = 0x01;
	public static inline var STATELESS_RESET_TOKEN:Int = 0x02;
	public static inline var MAX_UDP_PAYLOAD_SIZE:Int = 0x03;
	public static inline var INITIAL_MAX_DATA:Int = 0x04;
	public static inline var INITIAL_MAX_STREAM_DATA_BIDI_LOCAL:Int = 0x05;
	public static inline var INITIAL_MAX_STREAM_DATA_BIDI_REMOTE:Int = 0x06;
	public static inline var INITIAL_MAX_STREAM_DATA_UNI:Int = 0x07;
	public static inline var INITIAL_MAX_STREAMS_BIDI:Int = 0x08;
	public static inline var INITIAL_MAX_STREAMS_UNI:Int = 0x09;
	public static inline var ACK_DELAY_EXPONENT:Int = 0x0a;
	public static inline var MAX_ACK_DELAY:Int = 0x0b;
	public static inline var DISABLE_ACTIVE_MIGRATION:Int = 0x0c;
	public static inline var PREFERRED_ADDRESS:Int = 0x0d;
	public static inline var ACTIVE_CONNECTION_ID_LIMIT:Int = 0x0e;
	public static inline var INITIAL_SOURCE_CONNECTION_ID:Int = 0x0f;
	public static inline var RETRY_SOURCE_CONNECTION_ID:Int = 0x10;

	/** RFC 9221: the largest DATAGRAM frame accepted; absent means none are. **/
	public static inline var MAX_DATAGRAM_FRAME_SIZE:Int = 0x20;

	/** Milliseconds; 0 means no idle timeout. **/
	public var maxIdleTimeout:Float = 0.0;

	public var statelessResetToken:Null<Bytes> = null;
	public var maxUdpPayloadSize:Float = 65527.0;
	public var initialMaxData:Float = 0.0;
	public var initialMaxStreamDataBidiLocal:Float = 0.0;
	public var initialMaxStreamDataBidiRemote:Float = 0.0;
	public var initialMaxStreamDataUni:Float = 0.0;
	public var initialMaxStreamsBidi:Float = 0.0;
	public var initialMaxStreamsUni:Float = 0.0;
	public var ackDelayExponent:Int = 3;

	/** Milliseconds. **/
	public var maxAckDelay:Float = 25.0;

	public var disableActiveMigration:Bool = false;

	/** A server's preferred address, as the raw parameter: read and carried, not yet acted on. **/
	public var preferredAddress:Null<Bytes> = null;

	public var activeConnectionIdLimit:Float = 2.0;
	public var originalDestinationConnectionId:Null<Bytes> = null;
	public var initialSourceConnectionId:Null<Bytes> = null;
	public var retrySourceConnectionId:Null<Bytes> = null;

	/** -1 when DATAGRAM frames are not accepted at all. **/
	public var maxDatagramFrameSize:Float = -1.0;

	public function new() {}

	/** The parameters as the extension carries them. Only what differs from a default is written, and every connection ID that is set. **/
	public function encode():Bytes {
		var out:Bytes = Bytes.alloc(512);
		var w:QuicWriter = new QuicWriter(out);
		__bytes(w, ORIGINAL_DESTINATION_CONNECTION_ID, originalDestinationConnectionId);
		__number(w, MAX_IDLE_TIMEOUT, maxIdleTimeout, 0.0);
		__bytes(w, STATELESS_RESET_TOKEN, statelessResetToken);
		__number(w, MAX_UDP_PAYLOAD_SIZE, maxUdpPayloadSize, 65527.0);
		__number(w, INITIAL_MAX_DATA, initialMaxData, 0.0);
		__number(w, INITIAL_MAX_STREAM_DATA_BIDI_LOCAL, initialMaxStreamDataBidiLocal, 0.0);
		__number(w, INITIAL_MAX_STREAM_DATA_BIDI_REMOTE, initialMaxStreamDataBidiRemote, 0.0);
		__number(w, INITIAL_MAX_STREAM_DATA_UNI, initialMaxStreamDataUni, 0.0);
		__number(w, INITIAL_MAX_STREAMS_BIDI, initialMaxStreamsBidi, 0.0);
		__number(w, INITIAL_MAX_STREAMS_UNI, initialMaxStreamsUni, 0.0);
		__number(w, ACK_DELAY_EXPONENT, ackDelayExponent * 1.0, 3.0);
		__number(w, MAX_ACK_DELAY, maxAckDelay, 25.0);
		if (disableActiveMigration) {
			w.varintInt(DISABLE_ACTIVE_MIGRATION);
			w.varintInt(0);
		}
		__bytes(w, PREFERRED_ADDRESS, preferredAddress);
		__number(w, ACTIVE_CONNECTION_ID_LIMIT, activeConnectionIdLimit, 2.0);
		__bytes(w, INITIAL_SOURCE_CONNECTION_ID, initialSourceConnectionId);
		__bytes(w, RETRY_SOURCE_CONNECTION_ID, retrySourceConnectionId);
		if (maxDatagramFrameSize >= 0) {
			__number(w, MAX_DATAGRAM_FRAME_SIZE, maxDatagramFrameSize, -1.0);
		}
		if (w.failed) {
			throw "transport parameters do not fit";
		}
		return out.sub(0, w.position);
	}

	/**
		Reads the parameters a peer sent. `fromServer` says which side sent
		them: a client may not send the server's own (the original and retry
		connection IDs, a stateless reset token, a preferred address).

		Returns the parameters, or throws the transport error code
		TRANSPORT_PARAMETER_ERROR for a parameter repeated, malformed, out of
		its range, or sent by the wrong side.
	**/
	public static function decode(bytes:Bytes, offset:Int, length:Int, fromServer:Bool):QuicTransportParameters {
		var p:QuicTransportParameters = new QuicTransportParameters();
		var r:QuicReader = new QuicReader(bytes, offset, offset + length);
		var seen:Map<Int, Bool> = new Map();
		while (r.remaining > 0) {
			var id:Float = r.varint();
			var size:Int = r.varintInt();
			var at:Int = r.take(size);
			if (r.failed) {
				throw __error("malformed transport parameters");
			}
			if (id > 0x7fffffff) {
				// A greased or unknown parameter past an Int's range.
				continue;
			}
			var key:Int = Std.int(id);
			if (seen.exists(key)) {
				throw __error('transport parameter 0x${StringTools.hex(key)} repeated');
			}
			seen.set(key, true);
			var value:QuicReader = new QuicReader(bytes, at, at + size);
			switch (key) {
				case ORIGINAL_DESTINATION_CONNECTION_ID | STATELESS_RESET_TOKEN | PREFERRED_ADDRESS | RETRY_SOURCE_CONNECTION_ID:
					if (!fromServer) {
						throw __error('a client sent the server\'s transport parameter 0x${StringTools.hex(key)}');
					}
					var copy:Bytes = bytes.sub(at, size);
					switch (key) {
						case ORIGINAL_DESTINATION_CONNECTION_ID:
							__cid(size);
							p.originalDestinationConnectionId = copy;
						case STATELESS_RESET_TOKEN:
							if (size != 16) {
								throw __error("a stateless reset token is 16 bytes");
							}
							p.statelessResetToken = copy;
						case PREFERRED_ADDRESS:
							// IPv4 4+2, IPv6 16+2, a connection ID of 1 to 20
							// with its length, a 16-byte reset token.
							if (size < 4 + 2 + 16 + 2 + 1 + 1 + 16) {
								throw __error("a preferred address too short");
							}
							var cidLength:Int = bytes.get(at + 24);
							if (cidLength < 1 || cidLength > QuicPacketHeader.MAX_CID_LENGTH || size != 25 + cidLength + 16) {
								throw __error("a malformed preferred address");
							}
							p.preferredAddress = copy;
						default:
							__cid(size);
							p.retrySourceConnectionId = copy;
					}
				case INITIAL_SOURCE_CONNECTION_ID:
					__cid(size);
					p.initialSourceConnectionId = bytes.sub(at, size);
				case DISABLE_ACTIVE_MIGRATION:
					if (size != 0) {
						throw __error("disable_active_migration has no value");
					}
					p.disableActiveMigration = true;
				case MAX_IDLE_TIMEOUT | MAX_UDP_PAYLOAD_SIZE | INITIAL_MAX_DATA | INITIAL_MAX_STREAM_DATA_BIDI_LOCAL | INITIAL_MAX_STREAM_DATA_BIDI_REMOTE |
					INITIAL_MAX_STREAM_DATA_UNI | INITIAL_MAX_STREAMS_BIDI | INITIAL_MAX_STREAMS_UNI | ACK_DELAY_EXPONENT | MAX_ACK_DELAY |
					ACTIVE_CONNECTION_ID_LIMIT | MAX_DATAGRAM_FRAME_SIZE:
					var v:Float = value.varint();
					if (value.failed || value.remaining != 0) {
						throw __error('transport parameter 0x${StringTools.hex(key)} is not one integer');
					}
					switch (key) {
						case MAX_IDLE_TIMEOUT:
							p.maxIdleTimeout = v;
						case MAX_UDP_PAYLOAD_SIZE:
							if (v < 1200) {
								throw __error("max_udp_payload_size below 1200");
							}
							p.maxUdpPayloadSize = v;
						case INITIAL_MAX_DATA:
							p.initialMaxData = v;
						case INITIAL_MAX_STREAM_DATA_BIDI_LOCAL:
							p.initialMaxStreamDataBidiLocal = v;
						case INITIAL_MAX_STREAM_DATA_BIDI_REMOTE:
							p.initialMaxStreamDataBidiRemote = v;
						case INITIAL_MAX_STREAM_DATA_UNI:
							p.initialMaxStreamDataUni = v;
						case INITIAL_MAX_STREAMS_BIDI | INITIAL_MAX_STREAMS_UNI:
							if (v > QuicFrameReader.MAX_STREAM_COUNT) {
								throw __error("a stream limit past 2^60");
							}
							if (key == INITIAL_MAX_STREAMS_BIDI) {
								p.initialMaxStreamsBidi = v;
							} else {
								p.initialMaxStreamsUni = v;
							}
						case ACK_DELAY_EXPONENT:
							if (v > 20) {
								throw __error("ack_delay_exponent past 20");
							}
							p.ackDelayExponent = Std.int(v);
						case MAX_ACK_DELAY:
							if (v >= 16384) {
								throw __error("max_ack_delay of 2^14 or more");
							}
							p.maxAckDelay = v;
						case ACTIVE_CONNECTION_ID_LIMIT:
							if (v < 2) {
								throw __error("active_connection_id_limit below 2");
							}
							p.activeConnectionIdLimit = v;
						default:
							p.maxDatagramFrameSize = v;
					}
				default:
					// Unknown, reserved or greased: ignored.
			}
		}
		return p;
	}

	@:noCompletion private static function __cid(size:Int):Void {
		if (size > QuicPacketHeader.MAX_CID_LENGTH) {
			throw __error("a connection ID past 20 bytes");
		}
	}

	@:noCompletion private static inline function __error(reason:String):crossbyte._internal.quic.tls.TlsError {
		return new crossbyte._internal.quic.tls.TlsError(QuicTransportError.TRANSPORT_PARAMETER_ERROR, reason);
	}

	@:noCompletion private static function __number(w:QuicWriter, id:Int, value:Float, byDefault:Float):Void {
		if (value != byDefault) {
			w.varintInt(id);
			w.varintInt(QuicWriter.varintSize(value));
			w.varint(value);
		}
	}

	@:noCompletion private static function __bytes(w:QuicWriter, id:Int, value:Null<Bytes>):Void {
		if (value != null) {
			w.varintInt(id);
			w.varintInt(value.length);
			w.bytesFrom(value, 0, value.length);
		}
	}
}
