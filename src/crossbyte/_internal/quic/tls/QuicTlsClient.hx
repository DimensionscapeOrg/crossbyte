package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicCipherSuite;
import crossbyte._internal.quic.QuicTransportParameters;
import haxe.io.Bytes;

/**
	The client side of QUIC's TLS 1.3 handshake.

	It offers one key share (the first group it supports) and answers a
	HelloRetryRequest once with another. It checks the server's chain against
	the system's roots or the ones it was given, the server's name against
	the certificate, the CertificateVerify signature and both Finished
	messages, and requires ALPN and the server's transport parameters, as
	RFC 9001 §8 does. It holds no certificate of its own: a server that asks
	for one gets an empty Certificate.
**/
final class QuicTlsClient extends QuicTls {
	static inline var WAIT_SERVER_HELLO:Int = 0;
	static inline var WAIT_ENCRYPTED_EXTENSIONS:Int = 1;
	static inline var WAIT_CERTIFICATE_OR_REQUEST:Int = 2;
	static inline var WAIT_CERTIFICATE:Int = 3;
	static inline var WAIT_CERTIFICATE_VERIFY:Int = 4;
	static inline var WAIT_FINISHED:Int = 5;
	static inline var CONNECTED:Int = 6;

	public final config:QuicTlsClientConfig;

	/** The chain the server presented, end entity first, once it has. **/
	public var peerCertificates(default, null):Array<Bytes> = [];

	@:noCompletion private var __state:Int = WAIT_SERVER_HELLO;
	@:noCompletion private var __hello:TlsClientHello;
	@:noCompletion private var __share:Null<TlsKeyShare> = null;
	@:noCompletion private var __retried:Bool = false;
	@:noCompletion private var __clientHandshakeSecret:Null<Bytes> = null;
	@:noCompletion private var __serverHandshakeSecret:Null<Bytes> = null;
	@:noCompletion private var __handshakeSecret:Null<Bytes> = null;
	@:noCompletion private var __certificateRequestContext:Null<Bytes> = null;

	public function new(config:QuicTlsClientConfig) {
		super();
		this.config = config;
	}

	/** Writes the ClientHello at the Initial level. Call once, before anything is received. **/
	public function start():Void {
		try {
			if (config.alpn.length == 0) {
				throw TlsError.alert(INTERNAL_ERROR, "QUIC needs at least one application protocol");
			}
			var groups:Array<Int> = config.groups();
			if (groups.length == 0) {
				throw TlsError.alert(INTERNAL_ERROR, "no key exchange group is available");
			}
			__hello = new TlsClientHello();
			__hello.random = QuicTls.__random();
			for (suite in config.cipherSuites) {
				__hello.cipherSuites.push(suite);
			}
			// SNI carries a DNS name, never an address (RFC 6066 §3).
			if (config.serverName != null && TlsCertificateNames.addressOf(config.serverName) == null) {
				__hello.serverName = config.serverName;
			}
			__hello.groups = groups;
			__hello.signatureSchemes = config.signatureSchemes();
			__hello.versions = [TlsHandshake.TLS13];
			__hello.alpn = config.alpn;
			__hello.transportParameters = config.transportParameters;
			__share = new TlsKeyShare(groups[0]);
			__hello.keyShares = [{group: groups[0], key: __share.publicKey}];
			var message:Bytes = __hello.encode();
			__transcript.add(message);
			__send(QuicTls.INITIAL, message);
		} catch (e:TlsError) {
			__fail(e);
		} catch (e:Dynamic) {
			__fail(TlsError.alert(INTERNAL_ERROR, 'the ClientHello could not be made: $e'));
		}
	}

	override function __handle(level:Int, type:Int, message:Bytes, raw:Bytes):Void {
		var body:Int = 4;
		var length:Int = message.length - 4;
		switch (__state) {
			case WAIT_SERVER_HELLO:
				__expect(level, QuicTls.INITIAL, type, TlsHandshake.SERVER_HELLO);
				__serverHello(message, body, length);
			case WAIT_ENCRYPTED_EXTENSIONS:
				__expect(level, QuicTls.HANDSHAKE, type, TlsHandshake.ENCRYPTED_EXTENSIONS);
				var offered:Array<Int> = [
					TlsHandshake.EXT_SUPPORTED_GROUPS,
					TlsHandshake.EXT_ALPN,
					TlsHandshake.EXT_QUIC_TRANSPORT_PARAMETERS
				];
				if (__hello.serverName != null) {
					offered.push(TlsHandshake.EXT_SERVER_NAME);
				}
				var ee = TlsMessages.decodeEncryptedExtensions(message, body, length, offered);
				if (ee.alpn == null) {
					throw TlsError.alert(NO_APPLICATION_PROTOCOL, "the server chose no application protocol");
				}
				if (config.alpn.indexOf(ee.alpn) < 0) {
					throw TlsError.alert(NO_APPLICATION_PROTOCOL, 'the server chose ${ee.alpn}, which was not offered');
				}
				if (ee.transportParameters == null) {
					throw TlsError.alert(MISSING_EXTENSION, "the server sent no transport parameters");
				}
				peerTransportParameters = QuicTransportParameters.decode(ee.transportParameters, 0, ee.transportParameters.length, true);
				alpn = ee.alpn;
				__transcript.add(message);
				__state = WAIT_CERTIFICATE_OR_REQUEST;
			case WAIT_CERTIFICATE_OR_REQUEST if (type == TlsHandshake.CERTIFICATE_REQUEST):
				__expect(level, QuicTls.HANDSHAKE, type, TlsHandshake.CERTIFICATE_REQUEST);
				__certificateRequestContext = TlsMessages.decodeCertificateRequest(message, body, length);
				__transcript.add(message);
				__state = WAIT_CERTIFICATE;
			case WAIT_CERTIFICATE_OR_REQUEST | WAIT_CERTIFICATE:
				__expect(level, QuicTls.HANDSHAKE, type, TlsHandshake.CERTIFICATE);
				var certificate = TlsMessages.decodeCertificate(message, body, length);
				if (certificate.context.length != 0) {
					throw TlsError.alert(ILLEGAL_PARAMETER, "a server Certificate with a request context");
				}
				if (certificate.chain.length == 0) {
					throw TlsError.alert(DECODE_ERROR, "the server presented no certificate");
				}
				peerCertificates = certificate.chain;
				if (config.verifyPeer) {
					__verifyChain(certificate.chain);
				}
				__transcript.add(message);
				__state = WAIT_CERTIFICATE_VERIFY;
			case WAIT_CERTIFICATE_VERIFY:
				__expect(level, QuicTls.HANDSHAKE, type, TlsHandshake.CERTIFICATE_VERIFY);
				var verify = TlsMessages.decodeCertificateVerify(message, body, length);
				if (__hello.signatureSchemes.indexOf(verify.scheme) < 0) {
					throw TlsError.alert(ILLEGAL_PARAMETER, 'the server signed with scheme ${verify.scheme}, which was not offered');
				}
				var content:Bytes = TlsSignatureScheme.content(true, __transcript.hash(cipherSuite.hash));
				if (!TlsSignatures.verify(verify.scheme, peerCertificates[0], content, verify.signature)) {
					throw TlsError.alert(DECRYPT_ERROR, "the server's CertificateVerify does not verify");
				}
				signatureScheme = verify.scheme;
				__transcript.add(message);
				__state = WAIT_FINISHED;
			case WAIT_FINISHED:
				__expect(level, QuicTls.HANDSHAKE, type, TlsHandshake.FINISHED);
				__serverFinished(message, body, length);
			case CONNECTED:
				if (level != QuicTls.APPLICATION) {
					throw TlsError.alert(UNEXPECTED_MESSAGE, 'message $type at level $level after the handshake');
				}
				if (type == TlsHandshake.NEW_SESSION_TICKET) {
					// Resumption is not taken up yet: checked, then let go.
					TlsMessages.checkNewSessionTicket(message, body, length);
				} else {
					// KeyUpdate included: QUIC updates keys itself (RFC 9001 §6).
					throw TlsError.alert(UNEXPECTED_MESSAGE, 'message $type after the handshake');
				}
			default:
				throw TlsError.alert(UNEXPECTED_MESSAGE, 'message $type');
		}
	}

	@:noCompletion private function __serverHello(message:Bytes, body:Int, length:Int):Void {
		var hello:TlsServerHello = TlsServerHello.decode(message, body, length);
		if (hello.legacySessionIdEcho.compare(__hello.legacySessionId) != 0) {
			throw TlsError.alert(ILLEGAL_PARAMETER, "the server echoed another session id");
		}
		if (__hello.cipherSuites.indexOf(hello.cipherSuite) < 0 || !QuicCipherSuite.isKnown(hello.cipherSuite)) {
			throw TlsError.alert(ILLEGAL_PARAMETER, "the server chose a cipher suite that was not offered");
		}
		if (__retried && (cast hello.cipherSuite : QuicCipherSuite) != cipherSuite) {
			throw TlsError.alert(ILLEGAL_PARAMETER, "the cipher suite changed after HelloRetryRequest");
		}
		cipherSuite = cast hello.cipherSuite;

		if (hello.isHelloRetryRequest) {
			if (__retried) {
				throw TlsError.alert(UNEXPECTED_MESSAGE, "a second HelloRetryRequest");
			}
			var asked:Int = hello.keyShareGroup;
			if (__hello.groups.indexOf(asked) < 0 || asked == __share.group) {
				throw TlsError.alert(ILLEGAL_PARAMETER, "the HelloRetryRequest asked for a group it cannot have");
			}
			__retried = true;
			__transcript.replaceWithMessageHash(cipherSuite.hash);
			__transcript.add(message);
			__share.dispose();
			__share = new TlsKeyShare(asked);
			__hello.keyShares = [{group: asked, key: __share.publicKey}];
			__hello.cookie = hello.cookie;
			var second:Bytes = __hello.encode();
			__transcript.add(second);
			__send(QuicTls.INITIAL, second);
			return;
		}

		if (hello.keyShare == null || hello.keyShareGroup != __share.group) {
			throw TlsError.alert(ILLEGAL_PARAMETER, "the server's key share is not for the group offered");
		}
		var shared:Null<Bytes> = __share.shared(hello.keyShare);
		__share.dispose();
		if (shared == null) {
			throw TlsError.alert(ILLEGAL_PARAMETER, "the server's key share is not a valid key");
		}
		group = hello.keyShareGroup;
		__transcript.add(message);
		__levelDone(QuicTls.INITIAL);

		__schedule = new TlsKeySchedule(cipherSuite.hash);
		__handshakeSecret = __schedule.handshakeSecret(__schedule.earlySecret(), shared);
		shared.fill(0, shared.length, 0);
		var helloHash:Bytes = __transcript.hash(cipherSuite.hash);
		__clientHandshakeSecret = __schedule.deriveSecret(__handshakeSecret, "c hs traffic", helloHash);
		__serverHandshakeSecret = __schedule.deriveSecret(__handshakeSecret, "s hs traffic", helloHash);
		__emitRead(QuicTls.HANDSHAKE, __serverHandshakeSecret);
		__emitWrite(QuicTls.HANDSHAKE, __clientHandshakeSecret);
		__state = WAIT_ENCRYPTED_EXTENSIONS;
	}

	@:noCompletion private function __serverFinished(message:Bytes, body:Int, length:Int):Void {
		var expected:Bytes = __schedule.verifyData(__schedule.finishedKey(__serverHandshakeSecret), __transcript.hash(cipherSuite.hash));
		if (!QuicTls.__equal(expected, message.sub(body, length))) {
			throw TlsError.alert(DECRYPT_ERROR, "the server's Finished does not verify");
		}
		__transcript.add(message);
		__levelDone(QuicTls.HANDSHAKE);

		var finishedHash:Bytes = __transcript.hash(cipherSuite.hash);
		var master:Bytes = __schedule.masterSecret(__handshakeSecret);
		var clientApplication:Bytes = __schedule.deriveSecret(master, "c ap traffic", finishedHash);
		var serverApplication:Bytes = __schedule.deriveSecret(master, "s ap traffic", finishedHash);
		__emitRead(QuicTls.APPLICATION, serverApplication);

		if (__certificateRequestContext != null) {
			// No certificate of our own to give: an empty one, as TLS allows.
			var empty:Bytes = TlsMessages.certificate(__certificateRequestContext, []);
			__transcript.add(empty);
			__send(QuicTls.HANDSHAKE, empty);
		}
		var finished:Bytes = TlsMessages.finished(__schedule.verifyData(__schedule.finishedKey(__clientHandshakeSecret),
			__transcript.hash(cipherSuite.hash)));
		__transcript.add(finished);
		__send(QuicTls.HANDSHAKE, finished);
		__emitWrite(QuicTls.APPLICATION, clientApplication);
		__state = CONNECTED;
		complete = true;
	}

	@:noCompletion private function __verifyChain(chain:Array<Bytes>):Void {
		var alert:Int = TlsChainVerifier.verify(chain, config.trustedRoots);
		if (alert != 0) {
			throw TlsError.alert(cast alert, "the server's certificate chain does not verify");
		}
		var name:Null<String> = config.serverName;
		if (name == null) {
			throw TlsError.alert(BAD_CERTIFICATE, "no server name to check the certificate against");
		}
		if (!TlsCertificateNames.matches(chain[0], name)) {
			throw TlsError.alert(BAD_CERTIFICATE, 'the certificate does not name $name');
		}
	}

	@:noCompletion private static function __expect(level:Int, wantLevel:Int, type:Int, wantType:Int):Void {
		if (type != wantType || level != wantLevel) {
			throw TlsError.alert(UNEXPECTED_MESSAGE, 'message $type at level $level where $wantType at level $wantLevel was due');
		}
	}
}
