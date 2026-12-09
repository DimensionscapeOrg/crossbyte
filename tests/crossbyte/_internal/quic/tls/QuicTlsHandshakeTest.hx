package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicCipherSuite;
import crossbyte._internal.quic.QuicCrypto;
import crossbyte._internal.quic.QuicTransportError;
import crossbyte._internal.quic.QuicTransportParameters;
import haxe.io.Bytes;
import utest.Assert;

/**
	QUIC's TLS 1.3 client and server against each other, in memory: every
	cipher suite and group, a HelloRetryRequest, ECDSA and RSA-PSS
	certificates under a real issuer, and each way a handshake must fail.

	Nothing here touches a socket. The handshake is what a QUIC connection
	drives, level by level, and a test that can see every message and secret
	is one that can say which of them went wrong.
**/
class QuicTlsHandshakeTest extends utest.Test {
	#if !(js && !nodejs)
	private var fixture:Null<QuicTlsFixture>;

	private function ready():Bool {
		if (!QuicCrypto.isSupported) {
			Assert.isFalse(QuicCrypto.isSupported);
			return false;
		}
		fixture = QuicTlsFixture.get();
		if (fixture == null) {
			// No openssl to make certificates with: nothing to shake hands over.
			Assert.pass();
			return false;
		}
		return true;
	}

	private function clientConfig():QuicTlsClientConfig {
		var c:QuicTlsClientConfig = new QuicTlsClientConfig();
		c.serverName = "localhost";
		c.alpn = ["h3"];
		c.trustedRoots = [fixture.root];
		var p:QuicTransportParameters = new QuicTransportParameters();
		p.initialMaxData = 1048576.0;
		p.initialSourceConnectionId = Bytes.ofHex("c1c1c1c1");
		c.transportParameters = p.encode();
		return c;
	}

	private function serverConfig(?leaf:Bytes, ?key:crossbyte.net.Key):QuicTlsServerConfig {
		var s:QuicTlsServerConfig = new QuicTlsServerConfig([leaf == null ? fixture.ecLeaf : leaf], new TlsSigner(key == null ? fixture.ecKey : key));
		s.alpn = ["h3"];
		var p:QuicTransportParameters = new QuicTransportParameters();
		p.initialMaxStreamsBidi = 100.0;
		p.originalDestinationConnectionId = Bytes.ofHex("0102030405060708");
		p.initialSourceConnectionId = Bytes.ofHex("5e5e5e5e");
		s.transportParameters = p.encode();
		return s;
	}

	public function testAClientAndServerAgreeOnEverySecret():Void {
		if (!ready()) {
			return;
		}
		var run:Run = new Run(clientConfig(), serverConfig());
		run.go();
		Assert.isNull(run.client.error);
		Assert.isNull(run.server.error);
		Assert.isTrue(run.client.complete);
		Assert.isTrue(run.server.complete);
		run.secretsMatch();
		Assert.equals("h3", run.client.alpn);
		Assert.equals("h3", run.server.alpn);
		Assert.equals("localhost", run.server.serverName);
		Assert.equals(TlsSignatureScheme.ECDSA_SECP256R1_SHA256, run.client.signatureScheme);
		// Each side has the other's transport parameters.
		Assert.equals(100.0, run.client.peerTransportParameters.initialMaxStreamsBidi);
		Assert.equals("0102030405060708", run.client.peerTransportParameters.originalDestinationConnectionId.toHex());
		Assert.equals(1048576.0, run.server.peerTransportParameters.initialMaxData);
		Assert.equals("c1c1c1c1", run.server.peerTransportParameters.initialSourceConnectionId.toHex());
		Assert.equals(1, run.client.peerCertificates.length);
		// The 1-RTT read secret reaches the server only after the client's
		// Finished: in the order handed over, it comes last.
		Assert.equals("read:3", run.serverOrder[run.serverOrder.length - 1]);
	}

	public function testEveryCipherSuite():Void {
		if (!ready()) {
			return;
		}
		var suites:Array<QuicCipherSuite> = [AES_128_GCM_SHA256, AES_256_GCM_SHA384, CHACHA20_POLY1305_SHA256];
		for (suite in suites) {
			var c:QuicTlsClientConfig = clientConfig();
			c.cipherSuites = [suite];
			var run:Run = new Run(c, serverConfig());
			run.go();
			Assert.isTrue(run.client.complete && run.server.complete, 'suite $suite: ${run.client.error} ${run.server.error}');
			Assert.equals(suite, run.client.cipherSuite);
			Assert.equals(suite == AES_256_GCM_SHA384 ? 48 : 32, run.clientWrite.get(QuicTls.APPLICATION).length);
			run.secretsMatch();
		}
	}

	public function testEveryGroup():Void {
		if (!ready()) {
			return;
		}
		for (group in TlsNamedGroup.supported()) {
			var c:QuicTlsClientConfig = clientConfig();
			c.offeredGroups = [group];
			var run:Run = new Run(c, serverConfig());
			run.go();
			Assert.isTrue(run.client.complete && run.server.complete, '${TlsNamedGroup.name(group)}: ${run.client.error} ${run.server.error}');
			Assert.equals(group, run.client.group);
			Assert.equals(group, run.server.group);
			run.secretsMatch();
		}
	}

	public function testAHelloRetryRequestFindsAGroupInCommon():Void {
		if (!ready()) {
			return;
		}
		var groups:Array<Int> = TlsNamedGroup.supported();
		var first:Int = groups[0];
		var other:Int = groups[1];
		var c:QuicTlsClientConfig = clientConfig();
		// The client's key share is for its first group, which the server does not take.
		c.offeredGroups = [first, other];
		var s:QuicTlsServerConfig = serverConfig();
		s.acceptedGroups = [other];
		var run:Run = new Run(c, s);
		run.go();
		Assert.isTrue(run.client.complete && run.server.complete, '${run.client.error} ${run.server.error}');
		Assert.equals(other, run.client.group);
		Assert.equals(2, run.clientHellos, "a second ClientHello");
		run.secretsMatch();
	}

	public function testRsaPssAndP384Certificates():Void {
		if (!ready()) {
			return;
		}
		var cases:Array<Array<Dynamic>> = [
			[fixture.p384Leaf, fixture.p384Key, TlsSignatureScheme.ECDSA_SECP384R1_SHA384]
		];
		if (TlsSignatures.supportedSchemes().indexOf(TlsSignatureScheme.RSA_PSS_RSAE_SHA256) >= 0) {
			cases.push([fixture.rsaLeaf, fixture.rsaKey, TlsSignatureScheme.RSA_PSS_RSAE_SHA256]);
		}
		for (c in cases) {
			var run:Run = new Run(clientConfig(), serverConfig(c[0], c[1]));
			run.go();
			Assert.isTrue(run.client.complete && run.server.complete, '${c[2]}: ${run.client.error} ${run.server.error}');
			Assert.equals((c[2] : Int), run.client.signatureScheme);
		}
	}

	public function testTheMessagesMayArriveAByteAtATime():Void {
		if (!ready()) {
			return;
		}
		var run:Run = new Run(clientConfig(), serverConfig());
		run.chunk = 1;
		run.go();
		Assert.isTrue(run.client.complete && run.server.complete, '${run.client.error} ${run.server.error}');
		run.secretsMatch();
	}

	public function testAnAddressIsCheckedAgainstTheAddressesNamed():Void {
		if (!ready()) {
			return;
		}
		for (host in ["127.0.0.1", "::1"]) {
			var c:QuicTlsClientConfig = clientConfig();
			c.serverName = host;
			var run:Run = new Run(c, serverConfig());
			run.go();
			Assert.isTrue(run.client.complete, '$host: ${run.client.error}');
			Assert.isNull(run.server.serverName, 'no SNI for $host');
		}
	}

	// ------------------------------------------------------------ failures

	public function testAnotherNameIsABadCertificate():Void {
		if (!ready()) {
			return;
		}
		var c:QuicTlsClientConfig = clientConfig();
		c.serverName = "example.com";
		var run:Run = new Run(c, serverConfig());
		run.go();
		Assert.isFalse(run.client.complete);
		Assert.equals(alert(BAD_CERTIFICATE), run.client.error.code);
	}

	public function testAnUntrustedIssuerIsUnknown():Void {
		if (!ready()) {
			return;
		}
		var c:QuicTlsClientConfig = clientConfig();
		c.trustedRoots = [fixture.otherRoot];
		var run:Run = new Run(c, serverConfig());
		run.go();
		Assert.equals(alert(UNKNOWN_CA), run.client.error.code);
	}

	public function testTheSystemRootsDoNotTrustATestIssuer():Void {
		if (!ready()) {
			return;
		}
		var c:QuicTlsClientConfig = clientConfig();
		c.trustedRoots = null;
		var run:Run = new Run(c, serverConfig());
		run.go();
		Assert.equals(alert(UNKNOWN_CA), run.client.error.code);
	}

	public function testAClientOnlyCertificateIsNotAServers():Void {
		if (!ready()) {
			return;
		}
		var run:Run = new Run(clientConfig(), serverConfig(fixture.clientOnlyLeaf, fixture.clientOnlyKey));
		run.go();
		Assert.notNull(run.client.error);
		Assert.isFalse(run.client.complete);
		// mbedTLS and the jvm say so precisely; either way it is refused.
		Assert.isTrue(run.client.error.code == alert(UNSUPPORTED_CERTIFICATE) || run.client.error.code == alert(BAD_CERTIFICATE)
			|| run.client.error.code == alert(CERTIFICATE_UNKNOWN), '${run.client.error}');
	}

	public function testWithoutVerificationAnyCertificateIsTaken():Void {
		if (!ready()) {
			return;
		}
		var c:QuicTlsClientConfig = clientConfig();
		c.trustedRoots = [fixture.otherRoot];
		c.serverName = "example.com";
		c.verifyPeer = false;
		var run:Run = new Run(c, serverConfig());
		run.go();
		Assert.isTrue(run.client.complete, '${run.client.error}');
	}

	public function testNoProtocolInCommonEndsTheHandshake():Void {
		if (!ready()) {
			return;
		}
		var c:QuicTlsClientConfig = clientConfig();
		c.alpn = ["h3-29"];
		var run:Run = new Run(c, serverConfig());
		run.go();
		Assert.equals(alert(NO_APPLICATION_PROTOCOL), run.server.error.code);
		Assert.isFalse(run.client.complete);
	}

	public function testMissingTransportParametersAreMissing():Void {
		if (!ready()) {
			return;
		}
		var hello:TlsClientHello = new TlsClientHello();
		hello.cipherSuites = [0x1301];
		hello.groups = [TlsNamedGroup.SECP256R1];
		hello.signatureSchemes = [TlsSignatureScheme.ECDSA_SECP256R1_SHA256];
		hello.versions = [0x0304];
		hello.alpn = ["h3"];
		hello.keyShares = [{group: TlsNamedGroup.SECP256R1, key: new TlsKeyShare(TlsNamedGroup.SECP256R1).publicKey}];
		var server:QuicTlsServer = new QuicTlsServer(serverConfig());
		var message:Bytes = hello.encode();
		Assert.isFalse(server.receive(QuicTls.INITIAL, message, 0, message.length));
		Assert.equals(alert(MISSING_EXTENSION), server.error.code);

		// And a legacy session id is QUIC's own error.
		hello.transportParameters = new QuicTransportParameters().encode();
		hello.legacySessionId = Bytes.alloc(32);
		server = new QuicTlsServer(serverConfig());
		message = hello.encode();
		Assert.isFalse(server.receive(QuicTls.INITIAL, message, 0, message.length));
		Assert.equals((QuicTransportError.PROTOCOL_VIOLATION : Int), server.error.code);
	}

	public function testATamperedFinishedIsADecryptError():Void {
		if (!ready()) {
			return;
		}
		var run:Run = new Run(clientConfig(), serverConfig());
		// The last byte the server sends at the Handshake level is the end of its Finished.
		run.tamperServerHandshake = true;
		run.go();
		Assert.equals(alert(DECRYPT_ERROR), run.client.error.code);
	}

	public function testATamperedSignatureIsADecryptError():Void {
		if (!ready()) {
			return;
		}
		var run:Run = new Run(clientConfig(), serverConfig());
		run.tamperSignature = true;
		run.go();
		Assert.equals(alert(DECRYPT_ERROR), run.client.error.code);
	}

	public function testDataAtTheWrongLevelIsUnexpected():Void {
		if (!ready()) {
			return;
		}
		var client:QuicTlsClient = new QuicTlsClient(clientConfig());
		client.start();
		var hello:Bytes = client.takeOutput(QuicTls.INITIAL);
		var server:QuicTlsServer = new QuicTlsServer(serverConfig());
		Assert.isFalse(server.receive(QuicTls.HANDSHAKE, hello, 0, hello.length));
		Assert.equals(alert(UNEXPECTED_MESSAGE), server.error.code);
	}

	public function testAKeyUpdateAfterTheHandshakeIsUnexpected():Void {
		if (!ready()) {
			return;
		}
		var run:Run = new Run(clientConfig(), serverConfig());
		run.go();
		var keyUpdate:Bytes = TlsHandshake.frame(TlsHandshake.KEY_UPDATE, Bytes.ofHex("00"));
		Assert.isFalse(run.client.receive(QuicTls.APPLICATION, keyUpdate, 0, keyUpdate.length));
		Assert.equals(alert(UNEXPECTED_MESSAGE), run.client.error.code);
	}

	static function alert(a:TlsAlert):Int {
		return QuicTransportError.CRYPTO_ERROR + (a : Int);
	}
	#end
}

#if !(js && !nodejs)
/** One handshake, driven level by level until neither side has anything to send. **/
private class Run {
	public final client:QuicTlsClient;
	public final server:QuicTlsServer;
	public final clientWrite:Map<Int, Bytes> = new Map();
	public final clientRead:Map<Int, Bytes> = new Map();
	public final serverWrite:Map<Int, Bytes> = new Map();
	public final serverRead:Map<Int, Bytes> = new Map();
	public final serverOrder:Array<String> = [];
	public var chunk:Int = 0;
	public var clientHellos:Int = 0;
	public var tamperServerHandshake:Bool = false;
	public var tamperSignature:Bool = false;

	public function new(clientConfig:QuicTlsClientConfig, serverConfig:QuicTlsServerConfig) {
		client = new QuicTlsClient(clientConfig);
		server = new QuicTlsServer(serverConfig);
		client.onWriteSecret = (level, suite, secret) -> clientWrite.set(level, secret);
		client.onReadSecret = (level, suite, secret) -> clientRead.set(level, secret);
		server.onWriteSecret = (level, suite, secret) -> {
			serverWrite.set(level, secret);
			serverOrder.push('write:$level');
		};
		server.onReadSecret = (level, suite, secret) -> {
			serverRead.set(level, secret);
			serverOrder.push('read:$level');
		};
	}

	public function go():Void {
		client.start();
		for (_ in 0...10) {
			var moved:Bool = false;
			for (level in [QuicTls.INITIAL, QuicTls.HANDSHAKE, QuicTls.APPLICATION]) {
				var fromClient:Null<Bytes> = client.takeOutput(level);
				if (fromClient != null) {
					moved = true;
					if (level == QuicTls.INITIAL) {
						var at:Int = 0;
						while (at + 4 <= fromClient.length) {
							if (fromClient.get(at) == TlsHandshake.CLIENT_HELLO) {
								clientHellos++;
							}
							at += 4 + ((fromClient.get(at + 1) << 16) | (fromClient.get(at + 2) << 8) | fromClient.get(at + 3));
						}
					}
					deliver(server, level, fromClient);
				}
				var fromServer:Null<Bytes> = server.takeOutput(level);
				if (fromServer != null) {
					moved = true;
					if (level == QuicTls.HANDSHAKE && tamperServerHandshake) {
						fromServer.set(fromServer.length - 1, fromServer.get(fromServer.length - 1) ^ 1);
					}
					if (level == QuicTls.HANDSHAKE && tamperSignature) {
						// The CertificateVerify's signature: change its last byte.
						var at:Int = 0;
						while (at + 4 <= fromServer.length) {
							var size:Int = (fromServer.get(at + 1) << 16) | (fromServer.get(at + 2) << 8) | fromServer.get(at + 3);
							if (fromServer.get(at) == TlsHandshake.CERTIFICATE_VERIFY) {
								var last:Int = at + 4 + size - 1;
								fromServer.set(last, fromServer.get(last) ^ 1);
							}
							at += 4 + size;
						}
					}
					deliver(client, level, fromServer);
				}
			}
			if (!moved || client.error != null || server.error != null) {
				break;
			}
		}
	}

	function deliver(to:QuicTls, level:Int, data:Bytes):Void {
		if (chunk <= 0) {
			to.receive(level, data, 0, data.length);
			return;
		}
		var at:Int = 0;
		while (at < data.length) {
			var n:Int = data.length - at < chunk ? data.length - at : chunk;
			to.receive(level, data, at, n);
			at += n;
		}
	}

	public function secretsMatch():Void {
		for (level in [QuicTls.HANDSHAKE, QuicTls.APPLICATION]) {
			Assert.notNull(clientWrite.get(level), 'client write $level');
			Assert.notNull(serverRead.get(level), 'server read $level');
			Assert.equals(clientWrite.get(level).toHex(), serverRead.get(level).toHex(), 'client to server at $level');
			Assert.equals(serverWrite.get(level).toHex(), clientRead.get(level).toHex(), 'server to client at $level');
			Assert.notEquals(clientWrite.get(level).toHex(), serverWrite.get(level).toHex(), 'two directions at $level');
		}
	}
}
#end
