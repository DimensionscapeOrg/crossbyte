package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicReader;
import haxe.io.Bytes;

/**
	TLS 1.3 handshake message framing (RFC 8446 §4): a type, a 3-byte length,
	the body. QUIC carries these back to back in its CRYPTO frames, one
	stream of them per encryption level, with no TLS records around them.
**/
final class TlsHandshake {
	public static inline var CLIENT_HELLO:Int = 1;
	public static inline var SERVER_HELLO:Int = 2;
	public static inline var NEW_SESSION_TICKET:Int = 4;
	public static inline var END_OF_EARLY_DATA:Int = 5;
	public static inline var ENCRYPTED_EXTENSIONS:Int = 8;
	public static inline var CERTIFICATE:Int = 11;
	public static inline var CERTIFICATE_REQUEST:Int = 13;
	public static inline var CERTIFICATE_VERIFY:Int = 15;
	public static inline var FINISHED:Int = 20;
	public static inline var KEY_UPDATE:Int = 24;

	/** The synthetic message a HelloRetryRequest puts in the transcript in place of the first ClientHello (RFC 8446 §4.4.1). **/
	public static inline var MESSAGE_HASH:Int = 254;

	public static inline var TLS13:Int = 0x0304;
	public static inline var LEGACY_VERSION:Int = 0x0303;

	public static inline var EXT_SERVER_NAME:Int = 0;
	public static inline var EXT_SUPPORTED_GROUPS:Int = 10;
	public static inline var EXT_SIGNATURE_ALGORITHMS:Int = 13;
	public static inline var EXT_ALPN:Int = 16;
	public static inline var EXT_PRE_SHARED_KEY:Int = 41;
	public static inline var EXT_EARLY_DATA:Int = 42;
	public static inline var EXT_SUPPORTED_VERSIONS:Int = 43;
	public static inline var EXT_COOKIE:Int = 44;
	public static inline var EXT_PSK_KEY_EXCHANGE_MODES:Int = 45;
	public static inline var EXT_SIGNATURE_ALGORITHMS_CERT:Int = 50;
	public static inline var EXT_KEY_SHARE:Int = 51;

	/** RFC 9001 §8.2. **/
	public static inline var EXT_QUIC_TRANSPORT_PARAMETERS:Int = 0x39;

	/** A ServerHello whose random is this is a HelloRetryRequest: SHA-256 of "HelloRetryRequest". **/
	public static var HELLO_RETRY_RANDOM(default, never):Bytes = Bytes.ofHex("cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c");

	/** `body` framed as a handshake message of `type`. **/
	public static function frame(type:Int, body:Bytes):Bytes {
		var out:Bytes = Bytes.alloc(4 + body.length);
		out.set(0, type);
		out.set(1, (body.length >>> 16) & 0xff);
		out.set(2, (body.length >>> 8) & 0xff);
		out.set(3, body.length & 0xff);
		out.blit(4, body, 0, body.length);
		return out;
	}

	/**
		Reads an extension block (a 2-byte length, then each extension's type
		and 2-byte-length data) into where each extension's data lies, in the
		order sent. A repeated extension is illegal_parameter, a malformed
		block decode_error.
	**/
	public static function extensions(r:QuicReader):Array<TlsExtensionAt> {
		var total:Int = r.u16();
		var end:Int = r.position + total;
		if (r.failed || end > r.limit) {
			throw TlsError.alert(DECODE_ERROR, "an extension block past its message");
		}
		var out:Array<TlsExtensionAt> = [];
		while (r.position < end) {
			var type:Int = r.u16();
			var length:Int = r.u16();
			var at:Int = r.take(length);
			if (r.failed || r.position > end) {
				throw TlsError.alert(DECODE_ERROR, "a malformed extension");
			}
			for (e in out) {
				if (e.type == type) {
					throw TlsError.alert(ILLEGAL_PARAMETER, 'extension $type repeated');
				}
			}
			out.push({type: type, offset: at, length: length});
		}
		return out;
	}

	/** Where the extension of `type` lies in `list`, or null when it was not sent. **/
	public static function find(list:Array<TlsExtensionAt>, type:Int):Null<TlsExtensionAt> {
		for (e in list) {
			if (e.type == type) {
				return e;
			}
		}
		return null;
	}

	/** A reader over just the data of `extension`, which must be read whole. **/
	public static inline function readerOf(bytes:Bytes, extension:TlsExtensionAt):QuicReader {
		return new QuicReader(bytes, extension.offset, extension.offset + extension.length);
	}

	/** Fails `r`'s message with decode_error unless it was read without overrunning and to its end. **/
	public static function finish(r:QuicReader, what:String):Void {
		if (r.failed || r.remaining != 0) {
			throw TlsError.alert(DECODE_ERROR, 'a malformed $what');
		}
	}

	/** Bytes taken from `r` as a copy: a vector's contents, its length already read. **/
	public static function copy(r:QuicReader, length:Int):Bytes {
		var at:Int = r.take(length);
		if (r.failed) {
			return Bytes.alloc(0);
		}
		return r.bytes.sub(at, length);
	}
}
