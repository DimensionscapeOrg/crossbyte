package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicCipherSuite;
import crossbyte._internal.quic.QuicTransportParameters;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;

/**
	TLS 1.3 as QUIC uses it (RFC 9001): no records, no alerts on the wire, no
	middlebox compatibility mode. The connection feeds it the CRYPTO data of
	each encryption level in order, sends what it leaves at each level, and
	installs the secrets it hands over as it derives them, as BoringSSL's and
	quictls's QUIC interfaces do.

	The encryption levels are QUIC's: `INITIAL`, `EARLY` (0-RTT),
	`HANDSHAKE` and `APPLICATION` (1-RTT).

	A handshake that fails stops for good: `error` says why, as the transport
	error the connection closes with.
**/
class QuicTls {
	public static inline var INITIAL:Int = 0;
	public static inline var EARLY:Int = 1;
	public static inline var HANDSHAKE:Int = 2;
	public static inline var APPLICATION:Int = 3;

	/** Called with each secret this side will send under: the level, the suite, the traffic secret. **/
	public var onWriteSecret:Null<(level:Int, suite:QuicCipherSuite, secret:Bytes) -> Void> = null;

	/** Called with each secret the peer will send under. **/
	public var onReadSecret:Null<(level:Int, suite:QuicCipherSuite, secret:Bytes) -> Void> = null;

	/** True once this side has sent and received both Finished messages. **/
	public var complete(default, null):Bool = false;

	/** Why the handshake stopped, or null while it has not. **/
	public var error(default, null):Null<TlsError> = null;

	/** The application protocol both agreed on: ALPN is required in QUIC. **/
	public var alpn(default, null):Null<String> = null;

	/** What the peer declared in its quic_transport_parameters, once read. **/
	public var peerTransportParameters(default, null):Null<QuicTransportParameters> = null;

	public var cipherSuite(default, null):QuicCipherSuite = AES_128_GCM_SHA256;
	public var group(default, null):Int = 0;
	public var signatureScheme(default, null):Int = 0;

	@:noCompletion private final __incoming:Array<TlsMessageBuffer> = [for (_ in 0...4) new TlsMessageBuffer()];
	@:noCompletion private final __outgoing:Array<Null<BytesBuffer>> = [null, null, null, null];
	@:noCompletion private final __transcript:TlsTranscript = new TlsTranscript();
	@:noCompletion private var __schedule:Null<TlsKeySchedule> = null;

	@:noCompletion private function new() {}

	/**
		CRYPTO data the peer sent at `level`, in order. Handles every message
		it completes. False once the handshake has failed, whether now or
		before.
	**/
	public function receive(level:Int, data:Bytes, offset:Int, length:Int):Bool {
		if (error != null) {
			return false;
		}
		try {
			if (level < INITIAL || level > APPLICATION || level == EARLY) {
				throw TlsError.alert(UNEXPECTED_MESSAGE, 'handshake data at level $level');
			}
			var buffer:TlsMessageBuffer = __incoming[level];
			buffer.add(data, offset, length);
			while (error == null) {
				var message:Null<Bytes> = buffer.next();
				if (message == null) {
					break;
				}
				__handle(level, message.get(0), message, message);
			}
		} catch (e:TlsError) {
			error = e;
		} catch (e:Dynamic) {
			error = TlsError.alert(INTERNAL_ERROR, 'the handshake failed: $e');
		}
		return error == null;
	}

	/** What to send at `level`, or null for nothing; taking it empties the level. **/
	public function takeOutput(level:Int):Null<Bytes> {
		var buffer:Null<BytesBuffer> = __outgoing[level];
		if (buffer == null) {
			return null;
		}
		__outgoing[level] = null;
		return buffer.getBytes();
	}

	/** Whether there is anything to send at any level. **/
	public function hasOutput():Bool {
		for (b in __outgoing) {
			if (b != null) {
				return true;
			}
		}
		return false;
	}

	/** Handles one whole message: its type, and its bytes with the 4-byte header. **/
	@:noCompletion private function __handle(level:Int, type:Int, message:Bytes, raw:Bytes):Void {
		throw TlsError.alert(UNEXPECTED_MESSAGE, 'message $type');
	}

	@:noCompletion private function __send(level:Int, message:Bytes):Void {
		if (__outgoing[level] == null) {
			__outgoing[level] = new BytesBuffer();
		}
		__outgoing[level].addBytes(message, 0, message.length);
	}

	/** Fails the handshake now, from outside a message. **/
	@:noCompletion private function __fail(e:TlsError):Void {
		if (error == null) {
			error = e;
		}
	}

	/**
		RFC 9001 §4.1.3: keys change only at message boundaries, so a level the
		handshake has moved past must hold no part of a message.
	**/
	@:noCompletion private function __levelDone(level:Int):Void {
		if (__incoming[level].buffered > 0) {
			throw TlsError.alert(UNEXPECTED_MESSAGE, 'handshake data left at level $level when its keys were done');
		}
	}

	@:noCompletion private inline function __emitWrite(level:Int, secret:Bytes):Void {
		if (onWriteSecret != null) {
			onWriteSecret(level, cipherSuite, secret);
		}
	}

	@:noCompletion private inline function __emitRead(level:Int, secret:Bytes):Void {
		if (onReadSecret != null) {
			onReadSecret(level, cipherSuite, secret);
		}
	}

	/** The body of a message with its 4-byte header. **/
	@:noCompletion private static inline function __bodyOffset():Int {
		return 4;
	}

	/** Compares two byte strings in time that does not depend on where they differ. **/
	@:noCompletion private static function __equal(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) {
			return false;
		}
		var difference:Int = 0;
		for (i in 0...a.length) {
			difference |= a.get(i) ^ b.get(i);
		}
		return difference == 0;
	}

	/** 32 random bytes, from the platform's secure source. **/
	@:noCompletion private static function __random():Bytes {
		var random:Bytes = crossbyte.crypto.SecureRandom.getSecureRandomBytes(32);
		// A copy of exactly 32: a ByteArray's storage may run past its length.
		var out:Bytes = Bytes.alloc(32);
		out.blit(0, random, 0, 32);
		return out;
	}
}
