package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicReader;
import haxe.io.Bytes;

/**
	A ServerHello (RFC 8446 §4.1.3), or a HelloRetryRequest, which is a
	ServerHello with a fixed random asking the client to try again with a
	key share for another group.
**/
final class TlsServerHello {
	public var random:Bytes = Bytes.alloc(32);
	public var legacySessionIdEcho:Bytes = Bytes.alloc(0);
	public var cipherSuite:Int = 0;
	public var selectedVersion:Int = 0;

	/** The server's key share; for a HelloRetryRequest, only `group` is set, the group asked for. **/
	public var keyShareGroup:Int = 0;

	public var keyShare:Null<Bytes> = null;

	/** A HelloRetryRequest's cookie, for the client to send back. **/
	public var cookie:Null<Bytes> = null;

	public function new() {}

	public var isHelloRetryRequest(get, never):Bool;

	private function get_isHelloRetryRequest():Bool {
		return random.compare(TlsHandshake.HELLO_RETRY_RANDOM) == 0;
	}

	public function encode():Bytes {
		var b:TlsBuilder = new TlsBuilder();
		b.u16(TlsHandshake.LEGACY_VERSION);
		b.bytes(random);
		b.vector(1, legacySessionIdEcho);
		b.u16(cipherSuite);
		b.u8(0);
		// key_share then supported_versions, the order RFC 8448's traces show.
		var ext:TlsBuilder = new TlsBuilder();
		if (keyShare != null) {
			ext.extension(TlsHandshake.EXT_KEY_SHARE, new TlsBuilder().u16(keyShareGroup).vector(2, keyShare).done());
		} else {
			ext.extension(TlsHandshake.EXT_KEY_SHARE, new TlsBuilder().u16(keyShareGroup).done());
		}
		ext.extension(TlsHandshake.EXT_SUPPORTED_VERSIONS, new TlsBuilder().u16(TlsHandshake.TLS13).done());
		if (cookie != null) {
			ext.extension(TlsHandshake.EXT_COOKIE, new TlsBuilder().vector(2, cookie).done());
		}
		b.vector(2, ext.done());
		return TlsHandshake.frame(TlsHandshake.SERVER_HELLO, b.done());
	}

	/**
		Reads a ServerHello's body. An extension the client did not offer is
		unsupported_extension; a malformed one, decode_error.
	**/
	public static function decode(bytes:Bytes, offset:Int, length:Int):TlsServerHello {
		var hello:TlsServerHello = new TlsServerHello();
		var r:QuicReader = new QuicReader(bytes, offset, offset + length);
		var legacy:Int = r.u16();
		hello.random = TlsHandshake.copy(r, 32);
		var sessionLength:Int = r.u8();
		if (sessionLength > 32) {
			throw TlsError.alert(DECODE_ERROR, "a legacy_session_id_echo past 32 bytes");
		}
		hello.legacySessionIdEcho = TlsHandshake.copy(r, sessionLength);
		hello.cipherSuite = r.u16();
		var compression:Int = r.u8();
		if (r.failed) {
			throw TlsError.alert(DECODE_ERROR, "a ServerHello cut short");
		}
		if (compression != 0) {
			throw TlsError.alert(ILLEGAL_PARAMETER, "a ServerHello choosing compression");
		}
		var list:Array<TlsExtensionAt> = TlsHandshake.extensions(r);
		TlsHandshake.finish(r, "ServerHello");
		var retry:Bool = hello.isHelloRetryRequest;
		for (e in list) {
			var x:QuicReader = TlsHandshake.readerOf(bytes, e);
			switch (e.type) {
				case TlsHandshake.EXT_SUPPORTED_VERSIONS:
					hello.selectedVersion = x.u16();
					TlsHandshake.finish(x, "supported_versions");
				case TlsHandshake.EXT_KEY_SHARE:
					hello.keyShareGroup = x.u16();
					if (!retry) {
						var keyLength:Int = x.u16();
						if (keyLength == 0) {
							throw TlsError.alert(DECODE_ERROR, "an empty key share");
						}
						hello.keyShare = TlsHandshake.copy(x, keyLength);
					}
					TlsHandshake.finish(x, "key_share");
				case TlsHandshake.EXT_COOKIE if (retry):
					var cookieLength:Int = x.u16();
					if (cookieLength == 0) {
						throw TlsError.alert(DECODE_ERROR, "an empty cookie");
					}
					hello.cookie = TlsHandshake.copy(x, cookieLength);
					TlsHandshake.finish(x, "cookie");
				default:
					throw TlsError.alert(UNSUPPORTED_EXTENSION, 'a ServerHello with extension ${e.type}, which was not offered');
			}
		}
		if (legacy != TlsHandshake.LEGACY_VERSION || hello.selectedVersion != TlsHandshake.TLS13) {
			throw TlsError.alert(PROTOCOL_VERSION, "the server did not choose TLS 1.3");
		}
		return hello;
	}
}
