package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicReader;
import haxe.io.Bytes;

/**
	The handshake messages after the hellos (RFC 8446 §4.3 to §4.6), each a
	pair of functions: encode to a framed message, decode from a body.
	Decoding throws a `TlsError` for anything malformed.
**/
final class TlsMessages {
	/** EncryptedExtensions with the protocol the server chose and its transport parameters. **/
	public static function encryptedExtensions(alpn:String, transportParameters:Bytes):Bytes {
		var ext:TlsBuilder = new TlsBuilder();
		ext.extension(TlsHandshake.EXT_ALPN, TlsClientHello.alpnList([alpn]));
		ext.extension(TlsHandshake.EXT_QUIC_TRANSPORT_PARAMETERS, transportParameters);
		return TlsHandshake.frame(TlsHandshake.ENCRYPTED_EXTENSIONS, new TlsBuilder().vector(2, ext.done()).done());
	}

	/**
		Reads EncryptedExtensions. `offered` are the extensions the client
		sent: a response to any other is unsupported_extension (RFC 8446
		§4.2), and the ones that belong only in a ServerHello are
		illegal_parameter.
	**/
	public static function decodeEncryptedExtensions(bytes:Bytes, offset:Int, length:Int, offered:Array<Int>):EncryptedExtensions {
		var r:QuicReader = new QuicReader(bytes, offset, offset + length);
		var list:Array<TlsExtensionAt> = TlsHandshake.extensions(r);
		TlsHandshake.finish(r, "EncryptedExtensions");
		var out:EncryptedExtensions = {alpn: null, transportParameters: null};
		for (e in list) {
			switch (e.type) {
				case TlsHandshake.EXT_KEY_SHARE | TlsHandshake.EXT_SUPPORTED_VERSIONS | TlsHandshake.EXT_PRE_SHARED_KEY | TlsHandshake.EXT_COOKIE:
					throw TlsError.alert(ILLEGAL_PARAMETER, 'EncryptedExtensions carried extension ${e.type}');
				default:
			}
			if (offered.indexOf(e.type) < 0) {
				throw TlsError.alert(UNSUPPORTED_EXTENSION, 'EncryptedExtensions answered extension ${e.type}, which was not offered');
			}
			if (e.type == TlsHandshake.EXT_ALPN) {
				var protocols:Array<String> = TlsClientHello.readAlpnList(TlsHandshake.readerOf(bytes, e));
				if (protocols.length != 1) {
					throw TlsError.alert(ILLEGAL_PARAMETER, "the server chose more than one protocol");
				}
				out.alpn = protocols[0];
			} else if (e.type == TlsHandshake.EXT_QUIC_TRANSPORT_PARAMETERS) {
				out.transportParameters = bytes.sub(e.offset, e.length);
			}
		}
		return out;
	}

	/** A Certificate message: the request context (empty for a server's) and the chain, end entity first. **/
	public static function certificate(context:Bytes, chain:Array<Bytes>):Bytes {
		var list:TlsBuilder = new TlsBuilder();
		for (der in chain) {
			list.vector(3, der);
			list.u16(0);
		}
		return TlsHandshake.frame(TlsHandshake.CERTIFICATE, new TlsBuilder().vector(1, context).vector(3, list.done()).done());
	}

	public static function decodeCertificate(bytes:Bytes, offset:Int, length:Int):CertificateMessage {
		var r:QuicReader = new QuicReader(bytes, offset, offset + length);
		var contextLength:Int = r.u8();
		var context:Bytes = TlsHandshake.copy(r, contextLength);
		var listLength:Int = r.u24();
		var end:Int = r.position + listLength;
		if (r.failed || end > r.limit) {
			throw TlsError.alert(DECODE_ERROR, "a malformed Certificate");
		}
		var chain:Array<Bytes> = [];
		while (r.position < end) {
			var size:Int = r.u24();
			if (size == 0) {
				throw TlsError.alert(DECODE_ERROR, "an empty certificate");
			}
			chain.push(TlsHandshake.copy(r, size));
			// Each entry's extensions (OCSP, SCTs): read past.
			var extensionsLength:Int = r.u16();
			r.take(extensionsLength);
			if (r.failed || r.position > end) {
				throw TlsError.alert(DECODE_ERROR, "a malformed certificate entry");
			}
		}
		TlsHandshake.finish(r, "Certificate");
		return {context: context, chain: chain};
	}

	public static function certificateVerify(scheme:Int, signature:Bytes):Bytes {
		return TlsHandshake.frame(TlsHandshake.CERTIFICATE_VERIFY, new TlsBuilder().u16(scheme).vector(2, signature).done());
	}

	public static function decodeCertificateVerify(bytes:Bytes, offset:Int, length:Int):CertificateVerifyMessage {
		var r:QuicReader = new QuicReader(bytes, offset, offset + length);
		var scheme:Int = r.u16();
		var signatureLength:Int = r.u16();
		var signature:Bytes = TlsHandshake.copy(r, signatureLength);
		TlsHandshake.finish(r, "CertificateVerify");
		return {scheme: scheme, signature: signature};
	}

	public static function finished(verifyData:Bytes):Bytes {
		return TlsHandshake.frame(TlsHandshake.FINISHED, verifyData);
	}

	/**
		Reads a CertificateRequest far enough to answer it: its context. The
		client then sends an empty Certificate, as it holds no certificate of
		its own.
	**/
	public static function decodeCertificateRequest(bytes:Bytes, offset:Int, length:Int):Bytes {
		var r:QuicReader = new QuicReader(bytes, offset, offset + length);
		var contextLength:Int = r.u8();
		var context:Bytes = TlsHandshake.copy(r, contextLength);
		var list:Array<TlsExtensionAt> = TlsHandshake.extensions(r);
		TlsHandshake.finish(r, "CertificateRequest");
		if (TlsHandshake.find(list, TlsHandshake.EXT_SIGNATURE_ALGORITHMS) == null) {
			throw TlsError.alert(MISSING_EXTENSION, "a CertificateRequest without signature_algorithms");
		}
		return context;
	}

	/** Checks that a NewSessionTicket is well formed; its contents are not kept yet. **/
	public static function checkNewSessionTicket(bytes:Bytes, offset:Int, length:Int):Void {
		var r:QuicReader = new QuicReader(bytes, offset, offset + length);
		r.u32();
		r.u32();
		r.take(r.u8());
		var ticketLength:Int = r.u16();
		if (ticketLength == 0) {
			throw TlsError.alert(DECODE_ERROR, "an empty session ticket");
		}
		r.take(ticketLength);
		TlsHandshake.extensions(r);
		TlsHandshake.finish(r, "NewSessionTicket");
	}
}

typedef EncryptedExtensions = {
	var alpn:Null<String>;
	var transportParameters:Null<Bytes>;
}

typedef CertificateMessage = {
	var context:Bytes;
	var chain:Array<Bytes>;
}

typedef CertificateVerifyMessage = {
	var scheme:Int;
	var signature:Bytes;
}
