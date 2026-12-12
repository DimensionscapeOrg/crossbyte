package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicReader;
import haxe.io.Bytes;

/**
	A ClientHello (RFC 8446 §4.1.2), as QUIC's client sends it and a server
	reads it: what the client offers, field by field. Extensions this
	implementation does not know are skipped, as TLS requires.
**/
final class TlsClientHello {
	public var random:Bytes = Bytes.alloc(32);

	/** Empty in QUIC, which has no middlebox compatibility mode. **/
	public var legacySessionId:Bytes = Bytes.alloc(0);

	public var cipherSuites:Array<Int> = [];

	/** Null when the client sent no server_name. **/
	public var serverName:Null<String> = null;

	public var groups:Array<Int> = [];
	public var signatureSchemes:Array<Int> = [];
	public var keyShares:Array<TlsKeyShareEntry> = [];
	public var versions:Array<Int> = [];
	public var alpn:Array<String> = [];

	/** The quic_transport_parameters extension's data, or null when absent. **/
	public var transportParameters:Null<Bytes> = null;

	public var cookie:Null<Bytes> = null;

	/** Whether the client offered a pre-shared key, or early data: neither is taken up yet, both are read past. **/
	public var offeredPsk:Bool = false;

	public var offeredEarlyData:Bool = false;

	public function new() {}

	/** The whole message, framed. **/
	public function encode():Bytes {
		var b:TlsBuilder = new TlsBuilder();
		b.u16(TlsHandshake.LEGACY_VERSION);
		b.bytes(random);
		b.vector(1, legacySessionId);
		b.u16(cipherSuites.length * 2);
		for (suite in cipherSuites) {
			b.u16(suite);
		}
		// legacy_compression_methods: null only.
		b.u8(1).u8(0);

		var ext:TlsBuilder = new TlsBuilder();
		if (serverName != null) {
			var name:Bytes = Bytes.ofString(serverName);
			ext.extension(TlsHandshake.EXT_SERVER_NAME, new TlsBuilder().u16(3 + name.length).u8(0).vector(2, name).done());
		}
		ext.extension(TlsHandshake.EXT_SUPPORTED_GROUPS, __u16List(groups));
		ext.extension(TlsHandshake.EXT_SIGNATURE_ALGORITHMS, __u16List(signatureSchemes));
		var versionList:TlsBuilder = new TlsBuilder().u8(versions.length * 2);
		for (v in versions) {
			versionList.u16(v);
		}
		ext.extension(TlsHandshake.EXT_SUPPORTED_VERSIONS, versionList.done());
		var shares:TlsBuilder = new TlsBuilder();
		for (share in keyShares) {
			shares.u16(share.group).vector(2, share.key);
		}
		ext.extension(TlsHandshake.EXT_KEY_SHARE, new TlsBuilder().vector(2, shares.done()).done());
		if (alpn.length > 0) {
			ext.extension(TlsHandshake.EXT_ALPN, alpnList(alpn));
		}
		if (cookie != null) {
			ext.extension(TlsHandshake.EXT_COOKIE, new TlsBuilder().vector(2, cookie).done());
		}
		if (transportParameters != null) {
			ext.extension(TlsHandshake.EXT_QUIC_TRANSPORT_PARAMETERS, transportParameters);
		}
		b.vector(2, ext.done());
		return TlsHandshake.frame(TlsHandshake.CLIENT_HELLO, b.done());
	}

	/** Reads a ClientHello's body, `length` bytes of `bytes` from `offset`. Throws a `TlsError` for one that is malformed. **/
	public static function decode(bytes:Bytes, offset:Int, length:Int):TlsClientHello {
		var hello:TlsClientHello = new TlsClientHello();
		var r:QuicReader = new QuicReader(bytes, offset, offset + length);
		r.u16();
		hello.random = TlsHandshake.copy(r, 32);
		var sessionLength:Int = r.u8();
		if (sessionLength > 32) {
			throw TlsError.alert(DECODE_ERROR, "a legacy_session_id past 32 bytes");
		}
		hello.legacySessionId = TlsHandshake.copy(r, sessionLength);
		var suitesLength:Int = r.u16();
		if (suitesLength < 2 || (suitesLength & 1) != 0) {
			throw TlsError.alert(DECODE_ERROR, "a malformed cipher suite list");
		}
		for (_ in 0...(suitesLength >> 1)) {
			hello.cipherSuites.push(r.u16());
		}
		var compression:Int = r.u8();
		var nullOnly:Bool = compression == 1 && r.u8() == 0;
		if (r.failed) {
			throw TlsError.alert(DECODE_ERROR, "a ClientHello cut short");
		}
		if (!nullOnly) {
			// RFC 8446 §4.1.2: a TLS 1.3 ClientHello offers no compression.
			throw TlsError.alert(ILLEGAL_PARAMETER, "a ClientHello offering compression");
		}
		var list:Array<TlsExtensionAt> = TlsHandshake.extensions(r);
		TlsHandshake.finish(r, "ClientHello");

		for (e in list) {
			var x:QuicReader = TlsHandshake.readerOf(bytes, e);
			switch (e.type) {
				case TlsHandshake.EXT_SERVER_NAME:
					var listLength:Int = x.u16();
					var end:Int = x.position + listLength;
					while (!x.failed && x.position < end) {
						var type:Int = x.u8();
						var nameLength:Int = x.u16();
						var at:Int = x.take(nameLength);
						if (!x.failed && type == 0 && hello.serverName == null) {
							// The client's bytes, not always text: U+FFFD where they are not.
							hello.serverName = crossbyte._internal.Utf8.lenientOf(bytes, at, nameLength);
						}
					}
					TlsHandshake.finish(x, "server_name");
				case TlsHandshake.EXT_SUPPORTED_GROUPS:
					hello.groups = __readU16List(x, "supported_groups");
				case TlsHandshake.EXT_SIGNATURE_ALGORITHMS:
					hello.signatureSchemes = __readU16List(x, "signature_algorithms");
				case TlsHandshake.EXT_SUPPORTED_VERSIONS:
					var count:Int = x.u8();
					if ((count & 1) != 0) {
						throw TlsError.alert(DECODE_ERROR, "a malformed supported_versions");
					}
					for (_ in 0...(count >> 1)) {
						hello.versions.push(x.u16());
					}
					TlsHandshake.finish(x, "supported_versions");
				case TlsHandshake.EXT_KEY_SHARE:
					var sharesLength:Int = x.u16();
					var end:Int = x.position + sharesLength;
					while (!x.failed && x.position < end) {
						var group:Int = x.u16();
						var keyLength:Int = x.u16();
						if (keyLength == 0) {
							throw TlsError.alert(DECODE_ERROR, "an empty key share");
						}
						var key:Bytes = TlsHandshake.copy(x, keyLength);
						for (s in hello.keyShares) {
							if (s.group == group) {
								throw TlsError.alert(ILLEGAL_PARAMETER, "two key shares for one group");
							}
						}
						hello.keyShares.push({group: group, key: key});
					}
					TlsHandshake.finish(x, "key_share");
				case TlsHandshake.EXT_ALPN:
					hello.alpn = readAlpnList(x);
				case TlsHandshake.EXT_COOKIE:
					var cookieLength:Int = x.u16();
					hello.cookie = TlsHandshake.copy(x, cookieLength);
					TlsHandshake.finish(x, "cookie");
				case TlsHandshake.EXT_QUIC_TRANSPORT_PARAMETERS:
					hello.transportParameters = bytes.sub(e.offset, e.length);
				case TlsHandshake.EXT_PRE_SHARED_KEY:
					hello.offeredPsk = true;
					if (e != list[list.length - 1]) {
						// RFC 8446 §4.2.11: pre_shared_key comes last.
						throw TlsError.alert(ILLEGAL_PARAMETER, "pre_shared_key is not the last extension");
					}
				case TlsHandshake.EXT_EARLY_DATA:
					hello.offeredEarlyData = true;
				default:
			}
		}
		return hello;
	}

	/** An ALPN extension's data: the protocol names, each behind a 1-byte length, behind a 2-byte length. **/
	public static function alpnList(protocols:Array<String>):Bytes {
		var names:TlsBuilder = new TlsBuilder();
		for (p in protocols) {
			names.vector(1, Bytes.ofString(p));
		}
		return new TlsBuilder().vector(2, names.done()).done();
	}

	public static function readAlpnList(x:QuicReader):Array<String> {
		var out:Array<String> = [];
		var listLength:Int = x.u16();
		var end:Int = x.position + listLength;
		while (!x.failed && x.position < end) {
			var nameLength:Int = x.u8();
			if (nameLength == 0) {
				throw TlsError.alert(DECODE_ERROR, "an empty protocol name");
			}
			var at:Int = x.take(nameLength);
			if (!x.failed) {
				out.push(crossbyte._internal.Utf8.lenientOf(x.bytes, at, nameLength));
			}
		}
		TlsHandshake.finish(x, "application_layer_protocol_negotiation");
		if (out.length == 0) {
			throw TlsError.alert(DECODE_ERROR, "an empty protocol list");
		}
		return out;
	}

	@:noCompletion private static function __u16List(values:Array<Int>):Bytes {
		var b:TlsBuilder = new TlsBuilder().u16(values.length * 2);
		for (v in values) {
			b.u16(v);
		}
		return b.done();
	}

	@:noCompletion private static function __readU16List(x:QuicReader, what:String):Array<Int> {
		var count:Int = x.u16();
		if ((count & 1) != 0 || count == 0) {
			throw TlsError.alert(DECODE_ERROR, 'a malformed $what');
		}
		var out:Array<Int> = [];
		for (_ in 0...(count >> 1)) {
			out.push(x.u16());
		}
		TlsHandshake.finish(x, what);
		return out;
	}
}
