package crossbyte._internal.quic.tls;

// A server holds a crossbyte.net.Key, which a browser build does not have:
// a page serves nothing.
#if !(js && !nodejs)
import crossbyte._internal.quic.QuicCipherSuite;
import crossbyte._internal.quic.QuicTransportError;
import crossbyte._internal.quic.QuicTransportParameters;
import haxe.io.Bytes;

/**
	The server side of QUIC's TLS 1.3 handshake.

	It chooses by its own preference among what the client offers: the cipher
	suite, the group (one the client sent a key share for, if any, so a
	HelloRetryRequest is needed only when none fits), the signature scheme its
	key can make, and the application protocol. It requires ALPN and the
	client's transport parameters, as RFC 9001 §8 does, and does not ask for
	a client certificate.

	The 1-RTT read secret is handed over only once the client's Finished has
	verified, so nothing the client protects with it is read before the
	handshake is done.
**/
final class QuicTlsServer extends QuicTls {
	static inline var WAIT_CLIENT_HELLO:Int = 0;
	static inline var WAIT_RETRIED_CLIENT_HELLO:Int = 1;
	static inline var WAIT_FINISHED:Int = 2;
	static inline var CONNECTED:Int = 3;

	public final config:QuicTlsServerConfig;

	/** The name the client asked for (SNI), or null when it sent none. **/
	public var serverName(default, null):Null<String> = null;

	@:noCompletion private var __state:Int = WAIT_CLIENT_HELLO;
	@:noCompletion private var __clientApplicationSecret:Null<Bytes> = null;
	@:noCompletion private var __clientHandshakeSecret:Null<Bytes> = null;

	public function new(config:QuicTlsServerConfig) {
		super();
		this.config = config;
	}

	override function __handle(level:Int, type:Int, message:Bytes, raw:Bytes):Void {
		var body:Int = 4;
		var length:Int = message.length - 4;
		switch (__state) {
			case WAIT_CLIENT_HELLO | WAIT_RETRIED_CLIENT_HELLO:
				if (level != QuicTls.INITIAL || type != TlsHandshake.CLIENT_HELLO) {
					throw TlsError.alert(UNEXPECTED_MESSAGE, 'message $type at level $level where a ClientHello was due');
				}
				__clientHello(message, body, length);
			case WAIT_FINISHED:
				if (level != QuicTls.HANDSHAKE || type != TlsHandshake.FINISHED) {
					throw TlsError.alert(UNEXPECTED_MESSAGE, 'message $type at level $level where the client\'s Finished was due');
				}
				var expected:Bytes = __schedule.verifyData(__schedule.finishedKey(__clientHandshakeSecret), __transcript.hash(cipherSuite.hash));
				if (!QuicTls.__equal(expected, message.sub(body, length))) {
					throw TlsError.alert(DECRYPT_ERROR, "the client's Finished does not verify");
				}
				__transcript.add(message);
				__levelDone(QuicTls.HANDSHAKE);
				__emitRead(QuicTls.APPLICATION, __clientApplicationSecret);
				__state = CONNECTED;
				complete = true;
			default:
				// A client sends no handshake message after its Finished.
				throw TlsError.alert(UNEXPECTED_MESSAGE, 'message $type after the handshake');
		}
	}

	@:noCompletion private function __clientHello(message:Bytes, body:Int, length:Int):Void {
		var retried:Bool = __state == WAIT_RETRIED_CLIENT_HELLO;
		var hello:TlsClientHello = TlsClientHello.decode(message, body, length);
		if (hello.versions.indexOf(TlsHandshake.TLS13) < 0) {
			throw TlsError.alert(PROTOCOL_VERSION, "the client does not offer TLS 1.3");
		}
		if (hello.legacySessionId.length != 0) {
			// RFC 9001 §8.4: QUIC has no use for one, and asking for middlebox
			// compatibility is a transport error.
			throw new TlsError(QuicTransportError.PROTOCOL_VIOLATION, "a ClientHello with a legacy_session_id");
		}
		if (hello.transportParameters == null) {
			throw TlsError.alert(MISSING_EXTENSION, "the client sent no transport parameters");
		}

		var suite:Int = -1;
		for (s in config.cipherSuites) {
			if (hello.cipherSuites.indexOf(s) >= 0) {
				suite = s;
				break;
			}
		}
		if (suite < 0) {
			throw TlsError.alert(HANDSHAKE_FAILURE, "no cipher suite in common");
		}
		if (retried && suite != (cipherSuite : Int)) {
			throw TlsError.alert(ILLEGAL_PARAMETER, "the cipher suite changed after HelloRetryRequest");
		}
		cipherSuite = cast suite;

		var protocol:Null<String> = config.chooseProtocol(hello.alpn);
		if (protocol == null) {
			throw TlsError.alert(NO_APPLICATION_PROTOCOL, "no application protocol in common");
		}
		config.presentFor(hello.serverName);
		var scheme:Int = config.signer.choose(hello.signatureSchemes);
		if (scheme < 0) {
			throw TlsError.alert(HANDSHAKE_FAILURE, "the server's key signs with no scheme the client accepts");
		}

		// A group the client sent a key share for, in the server's order; or
		// else ask for one it supports.
		var groups:Array<Int> = config.groups();
		var chosen:Int = -1;
		var peerKey:Null<Bytes> = null;
		for (g in groups) {
			for (share in hello.keyShares) {
				if (share.group == g) {
					chosen = g;
					peerKey = share.key;
					break;
				}
			}
			if (chosen >= 0) {
				break;
			}
		}
		if (retried) {
			if (chosen != group || hello.keyShares.length != 1) {
				throw TlsError.alert(ILLEGAL_PARAMETER, "the retried ClientHello does not carry the key share asked for");
			}
		} else if (chosen < 0) {
			var ask:Int = -1;
			for (g in groups) {
				if (hello.groups.indexOf(g) >= 0) {
					ask = g;
					break;
				}
			}
			if (ask < 0) {
				throw TlsError.alert(HANDSHAKE_FAILURE, "no key exchange group in common");
			}
			group = ask;
			__transcript.add(message);
			__transcript.replaceWithMessageHash(cipherSuite.hash);
			var retry:TlsServerHello = new TlsServerHello();
			retry.random = TlsHandshake.HELLO_RETRY_RANDOM;
			retry.legacySessionIdEcho = hello.legacySessionId;
			retry.cipherSuite = suite;
			retry.keyShareGroup = ask;
			var retryMessage:Bytes = retry.encode();
			__transcript.add(retryMessage);
			__send(QuicTls.INITIAL, retryMessage);
			__state = WAIT_RETRIED_CLIENT_HELLO;
			return;
		}

		peerTransportParameters = QuicTransportParameters.decode(hello.transportParameters, 0, hello.transportParameters.length, false);
		serverName = hello.serverName;
		alpn = protocol;
		signatureScheme = scheme;
		group = chosen;

		var share:TlsKeyShare = new TlsKeyShare(chosen);
		var shared:Null<Bytes> = share.shared(peerKey);
		var serverKey:Null<Bytes> = share.publicKey;
		share.dispose();
		if (shared == null) {
			throw TlsError.alert(ILLEGAL_PARAMETER, "the client's key share is not a valid key");
		}
		__transcript.add(message);
		__levelDone(QuicTls.INITIAL);

		var reply:TlsServerHello = new TlsServerHello();
		reply.random = QuicTls.__random();
		reply.legacySessionIdEcho = hello.legacySessionId;
		reply.cipherSuite = suite;
		reply.keyShareGroup = chosen;
		reply.keyShare = serverKey;
		var serverHello:Bytes = reply.encode();
		__transcript.add(serverHello);
		__send(QuicTls.INITIAL, serverHello);

		__schedule = new TlsKeySchedule(cipherSuite.hash);
		var handshakeSecret:Bytes = __schedule.handshakeSecret(__schedule.earlySecret(), shared);
		shared.fill(0, shared.length, 0);
		var helloHash:Bytes = __transcript.hash(cipherSuite.hash);
		__clientHandshakeSecret = __schedule.deriveSecret(handshakeSecret, "c hs traffic", helloHash);
		var serverHandshakeSecret:Bytes = __schedule.deriveSecret(handshakeSecret, "s hs traffic", helloHash);
		__emitWrite(QuicTls.HANDSHAKE, serverHandshakeSecret);
		__emitRead(QuicTls.HANDSHAKE, __clientHandshakeSecret);

		var encrypted:Bytes = TlsMessages.encryptedExtensions(protocol, config.transportParameters);
		__transcript.add(encrypted);
		__send(QuicTls.HANDSHAKE, encrypted);
		var certificate:Bytes = TlsMessages.certificate(Bytes.alloc(0), config.certificateChain);
		__transcript.add(certificate);
		__send(QuicTls.HANDSHAKE, certificate);
		var signature:Bytes = config.signer.sign(scheme, TlsSignatureScheme.content(true, __transcript.hash(cipherSuite.hash)));
		var verify:Bytes = TlsMessages.certificateVerify(scheme, signature);
		__transcript.add(verify);
		__send(QuicTls.HANDSHAKE, verify);
		var finished:Bytes = TlsMessages.finished(__schedule.verifyData(__schedule.finishedKey(serverHandshakeSecret),
			__transcript.hash(cipherSuite.hash)));
		__transcript.add(finished);
		__send(QuicTls.HANDSHAKE, finished);

		var finishedHash:Bytes = __transcript.hash(cipherSuite.hash);
		var master:Bytes = __schedule.masterSecret(handshakeSecret);
		__clientApplicationSecret = __schedule.deriveSecret(master, "c ap traffic", finishedHash);
		__emitWrite(QuicTls.APPLICATION, __schedule.deriveSecret(master, "s ap traffic", finishedHash));
		__state = WAIT_FINISHED;
	}
}
#end
