package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicTransportError;
import crossbyte._internal.quic.QuicTransportParameters;
import haxe.io.Bytes;
import utest.Assert;

/**
	The byte-level parts of QUIC's TLS with no cryptography: transport
	parameters, the hello messages, and the name check a client makes
	against a certificate. Pure byte work, so it runs on every target.
**/
class QuicTlsCodecTest extends utest.Test {
	// ------------------------------------------------- transport parameters

	public function testTransportParametersRoundTrip():Void {
		var p:QuicTransportParameters = new QuicTransportParameters();
		p.maxIdleTimeout = 30000.0;
		p.initialMaxData = 4294967296.0 * 3;
		p.initialMaxStreamDataBidiLocal = 65536.0;
		p.initialMaxStreamDataBidiRemote = 65536.0;
		p.initialMaxStreamDataUni = 16384.0;
		p.initialMaxStreamsBidi = 100.0;
		p.initialMaxStreamsUni = 3.0;
		p.ackDelayExponent = 8;
		p.maxAckDelay = 20.0;
		p.disableActiveMigration = true;
		p.activeConnectionIdLimit = 4.0;
		p.maxUdpPayloadSize = 1472.0;
		p.statelessResetToken = Bytes.ofHex("00112233445566778899aabbccddeeff");
		p.originalDestinationConnectionId = Bytes.ofHex("0102030405060708");
		p.initialSourceConnectionId = Bytes.ofHex("aa");
		p.retrySourceConnectionId = Bytes.ofHex("bbcc");
		p.maxDatagramFrameSize = 1200.0;
		var bytes:Bytes = p.encode();
		var q:QuicTransportParameters = QuicTransportParameters.decode(bytes, 0, bytes.length, true);
		Assert.equals(30000.0, q.maxIdleTimeout);
		Assert.equals(4294967296.0 * 3, q.initialMaxData);
		Assert.equals(65536.0, q.initialMaxStreamDataBidiLocal);
		Assert.equals(16384.0, q.initialMaxStreamDataUni);
		Assert.equals(100.0, q.initialMaxStreamsBidi);
		Assert.equals(3.0, q.initialMaxStreamsUni);
		Assert.equals(8, q.ackDelayExponent);
		Assert.equals(20.0, q.maxAckDelay);
		Assert.isTrue(q.disableActiveMigration);
		Assert.equals(4.0, q.activeConnectionIdLimit);
		Assert.equals(1472.0, q.maxUdpPayloadSize);
		Assert.equals("00112233445566778899aabbccddeeff", q.statelessResetToken.toHex());
		Assert.equals("0102030405060708", q.originalDestinationConnectionId.toHex());
		Assert.equals("aa", q.initialSourceConnectionId.toHex());
		Assert.equals("bbcc", q.retrySourceConnectionId.toHex());
		Assert.equals(1200.0, q.maxDatagramFrameSize);
	}

	public function testDefaultsAreLeftOutAndReadBack():Void {
		var empty:Bytes = new QuicTransportParameters().encode();
		Assert.equals(0, empty.length);
		var q:QuicTransportParameters = QuicTransportParameters.decode(empty, 0, 0, false);
		Assert.equals(3, q.ackDelayExponent);
		Assert.equals(25.0, q.maxAckDelay);
		Assert.equals(65527.0, q.maxUdpPayloadSize);
		Assert.equals(2.0, q.activeConnectionIdLimit);
		Assert.equals(-1.0, q.maxDatagramFrameSize, "DATAGRAM off unless declared");
	}

	public function testUnknownAndGreasedParametersAreSkipped():Void {
		// 0x1b (27 * 31 + 27 is reserved space; any unknown id will do) with
		// two bytes, then initial_max_data 1000.
		var bytes:Bytes = Bytes.ofHex("401b02abcd" + "0402" + "43e8");
		var q:QuicTransportParameters = QuicTransportParameters.decode(bytes, 0, bytes.length, false);
		Assert.equals(1000.0, q.initialMaxData);
	}

	public function testBadTransportParametersAreTransportParameterErrors():Void {
		var cases:Array<Array<Dynamic>> = [
			["040110" + "040110", false, "a parameter repeated"],
			["0001aa", false, "the server's original_destination_connection_id from a client"],
			["0210" + "00112233445566778899aabbccddeeff", false, "a stateless reset token from a client"],
			["020400112233", true, "a stateless reset token of 4 bytes"],
			["0a0115", false, "ack_delay_exponent 21"],
			["0b0480004000", false, "max_ack_delay 2^14"],
			["030244af", false, "max_udp_payload_size 1199"],
			["0e0101", false, "active_connection_id_limit 1"],
			["0c0100", false, "disable_active_migration with a value"],
			["0f15" + "000102030405060708090a0b0c0d0e0f1011121314", false, "a 21-byte connection ID"],
			["0803d00000", false, "an integer cut short"],
			["04", false, "a parameter cut short"],
		];
		for (c in cases) {
			var bytes:Bytes = Bytes.ofHex(c[0]);
			try {
				QuicTransportParameters.decode(bytes, 0, bytes.length, c[1]);
				Assert.fail('accepted ${c[2]}');
			} catch (e:TlsError) {
				Assert.equals((QuicTransportError.TRANSPORT_PARAMETER_ERROR : Int), e.code, c[2]);
			}
		}
	}

	// ----------------------------------------------------------- the hellos

	public function testAServerNameThatIsNotUtf8IsReadAnyway():Void {
		var hello:TlsClientHello = new TlsClientHello();
		hello.random = Bytes.alloc(32);
		hello.cipherSuites = [0x1301];
		hello.serverName = "qzqzqz";
		hello.alpn = ["qzqzqy"];
		hello.groups = [TlsNamedGroup.X25519];
		hello.signatureSchemes = [0x0403];
		hello.versions = [0x0304];
		hello.keyShares = [{group: TlsNamedGroup.X25519, key: Bytes.alloc(32)}];
		var hex:String = hello.encode().toHex();
		// The name and the protocol's bytes made into ones UTF-8 has no reading for.
		hex = StringTools.replace(hex, Bytes.ofString("qzqzqz").toHex(), "fffec08041ff");
		hex = StringTools.replace(hex, Bytes.ofString("qzqzqy").toHex(), "c0c1f5f6f7f8");
		var message:Bytes = Bytes.ofHex(hex);
		var back:TlsClientHello = TlsClientHello.decode(message, 4, message.length - 4);
		Assert.notNull(back.serverName);
		Assert.equals(1, back.alpn.length);
	}

	public function testAClientHelloRoundTrips():Void {
		var hello:TlsClientHello = new TlsClientHello();
		hello.random = Bytes.ofHex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f");
		hello.cipherSuites = [0x1301, 0x1303];
		hello.serverName = "example.com";
		hello.groups = [TlsNamedGroup.X25519, TlsNamedGroup.SECP256R1];
		hello.signatureSchemes = [0x0403, 0x0804];
		hello.versions = [0x0304];
		hello.alpn = ["h3", "hq-interop"];
		hello.keyShares = [{group: TlsNamedGroup.X25519, key: Bytes.alloc(32)}];
		hello.transportParameters = Bytes.ofHex("0102abcd");
		hello.cookie = Bytes.ofHex("c00c1e");
		var message:Bytes = hello.encode();
		Assert.equals(TlsHandshake.CLIENT_HELLO, message.get(0));
		var back:TlsClientHello = TlsClientHello.decode(message, 4, message.length - 4);
		Assert.equals(hello.random.toHex(), back.random.toHex());
		Assert.equals("4865,4867", back.cipherSuites.join(","));
		Assert.equals("example.com", back.serverName);
		Assert.equals("29,23", back.groups.join(","));
		Assert.equals("1027,2052", back.signatureSchemes.join(","));
		Assert.equals("h3,hq-interop", back.alpn.join(","));
		Assert.equals(1, back.keyShares.length);
		Assert.equals("0102abcd", back.transportParameters.toHex());
		Assert.equals("c00c1e", back.cookie.toHex());
		Assert.equals(message.toHex(), back.encode().toHex());
	}

	public function testMalformedHellosAreRefusedNotThrownAbout():Void {
		var hello:TlsClientHello = new TlsClientHello();
		hello.cipherSuites = [0x1301];
		hello.groups = [TlsNamedGroup.SECP256R1];
		hello.signatureSchemes = [0x0403];
		hello.versions = [0x0304];
		hello.alpn = ["h3"];
		hello.keyShares = [{group: TlsNamedGroup.SECP256R1, key: Bytes.alloc(65)}];
		var message:Bytes = hello.encode();
		// Every truncation is a decode_error (or an illegal_parameter), never
		// some other exception.
		for (cut in 4...message.length) {
			try {
				TlsClientHello.decode(message, 4, cut - 4);
				Assert.fail('accepted a ClientHello cut at $cut');
			} catch (e:TlsError) {
				Assert.isTrue(e.tlsAlert == (TlsAlert.DECODE_ERROR : Int) || e.tlsAlert == (TlsAlert.ILLEGAL_PARAMETER : Int), '$e at $cut');
			}
		}
		// A repeated extension is illegal.
		var twice:Bytes = Bytes.ofHex("0303" + StringTools.lpad("", "0", 64) + "00" + "00021301" + "0100" + "000e" + "002b0003020304" + "002b0003020304");
		try {
			TlsClientHello.decode(twice, 0, twice.length);
			Assert.fail("accepted a repeated extension");
		} catch (e:TlsError) {
			Assert.equals((TlsAlert.ILLEGAL_PARAMETER : Int), e.tlsAlert);
		}
	}

	public function testAServerHelloNamingAnExtensionNotOfferedIsRefused():Void {
		var hello:TlsServerHello = new TlsServerHello();
		hello.cipherSuite = 0x1301;
		hello.keyShareGroup = TlsNamedGroup.X25519;
		hello.keyShare = Bytes.alloc(32);
		var message:Bytes = hello.encode();
		var back:TlsServerHello = TlsServerHello.decode(message, 4, message.length - 4);
		Assert.equals(0x1301, back.cipherSuite);
		Assert.isFalse(back.isHelloRetryRequest);

		// Append an ALPN extension, which belongs in EncryptedExtensions.
		var extensionsAt:Int = 4 + 2 + 32 + 1 + 2 + 1;
		var length:Int = (message.get(extensionsAt) << 8) | message.get(extensionsAt + 1);
		var extra:Bytes = Bytes.ofHex("0010000500030268" + "33");
		var grown:Bytes = Bytes.alloc(message.length + extra.length);
		grown.blit(0, message, 0, message.length);
		grown.blit(message.length, extra, 0, extra.length);
		grown.set(extensionsAt, (length + extra.length) >> 8);
		grown.set(extensionsAt + 1, (length + extra.length) & 0xff);
		try {
			TlsServerHello.decode(grown, 4, grown.length - 4);
			Assert.fail("accepted ALPN in a ServerHello");
		} catch (e:TlsError) {
			Assert.equals((TlsAlert.UNSUPPORTED_EXTENSION : Int), e.tlsAlert);
		}
	}

	public function testAHelloRetryRequestIsKnownByItsRandom():Void {
		var retry:TlsServerHello = new TlsServerHello();
		retry.random = TlsHandshake.HELLO_RETRY_RANDOM;
		retry.cipherSuite = 0x1301;
		retry.keyShareGroup = TlsNamedGroup.SECP256R1;
		retry.cookie = Bytes.ofHex("0a0b");
		var message:Bytes = retry.encode();
		var back:TlsServerHello = TlsServerHello.decode(message, 4, message.length - 4);
		Assert.isTrue(back.isHelloRetryRequest);
		Assert.equals(TlsNamedGroup.SECP256R1, back.keyShareGroup);
		Assert.isNull(back.keyShare);
		Assert.equals("0a0b", back.cookie.toHex());
	}

	public function testMessagesSplitAnywhereAreReassembled():Void {
		var buffer:TlsMessageBuffer = new TlsMessageBuffer();
		var a:Bytes = TlsHandshake.frame(TlsHandshake.FINISHED, Bytes.alloc(32));
		var b:Bytes = TlsHandshake.frame(TlsHandshake.NEW_SESSION_TICKET, Bytes.alloc(5));
		var both:Bytes = Bytes.alloc(a.length + b.length);
		both.blit(0, a, 0, a.length);
		both.blit(a.length, b, 0, b.length);
		var got:Array<Int> = [];
		for (i in 0...both.length) {
			buffer.add(both, i, 1);
			var m:Null<Bytes> = buffer.next();
			while (m != null) {
				got.push(m.get(0));
				m = buffer.next();
			}
		}
		Assert.equals("20,4", got.join(","));
		Assert.equals(0, buffer.buffered);
	}

	// -------------------------------------------------- certificate names

	public function testWildcardsCoverOneLeftmostLabel():Void {
		var der:Bytes = __certificateNaming(["*.example.com", "exact.test"], []);
		Assert.isTrue(TlsCertificateNames.matches(der, "a.example.com"));
		Assert.isTrue(TlsCertificateNames.matches(der, "A.EXAMPLE.com"));
		Assert.isTrue(TlsCertificateNames.matches(der, "a.example.com."));
		Assert.isFalse(TlsCertificateNames.matches(der, "example.com"));
		Assert.isFalse(TlsCertificateNames.matches(der, "a.b.example.com"));
		Assert.isTrue(TlsCertificateNames.matches(der, "exact.test"));
		Assert.isFalse(TlsCertificateNames.matches(der, "x.exact.test"));
		Assert.isFalse(TlsCertificateNames.matches(der, "127.0.0.1"), "no address named");

		var tooWide:Bytes = __certificateNaming(["*.com", "a*.example.org"], []);
		Assert.isFalse(TlsCertificateNames.matches(tooWide, "example.com"));
		Assert.isFalse(TlsCertificateNames.matches(tooWide, "ab.example.org"));
	}

	public function testAddressesMatchOnlyAddresses():Void {
		var der:Bytes = __certificateNaming(["127.0.0.1"], [Bytes.ofHex("c0a80001"), Bytes.ofHex("20010db8000000000000000000000001")]);
		Assert.isTrue(TlsCertificateNames.matches(der, "192.168.0.1"));
		Assert.isTrue(TlsCertificateNames.matches(der, "2001:db8::1"));
		Assert.isTrue(TlsCertificateNames.matches(der, "[2001:db8:0:0:0:0:0:1]"));
		Assert.isFalse(TlsCertificateNames.matches(der, "192.168.0.2"));
		// An address written as a DNS name does not name the address.
		Assert.isFalse(TlsCertificateNames.matches(der, "127.0.0.1"));
	}

	public function testAddressTextIsRead():Void {
		Assert.equals("7f000001", TlsCertificateNames.addressOf("127.0.0.1").toHex());
		Assert.equals("00000000000000000000000000000001", TlsCertificateNames.addressOf("::1").toHex());
		Assert.equals("00000000000000000000ffffc0000201", TlsCertificateNames.addressOf("::ffff:192.0.2.1").toHex());
		Assert.isNull(TlsCertificateNames.addressOf("256.0.0.1"));
		Assert.isNull(TlsCertificateNames.addressOf("example.com"));
		Assert.isNull(TlsCertificateNames.addressOf("1::2::3"));
	}

	public function testACertificateThatCannotBeWalkedNamesNothing():Void {
		var der:Bytes = __certificateNaming(["example.com"], []);
		for (cut in 0...der.length) {
			Assert.isFalse(TlsCertificateNames.matches(der.sub(0, cut), "example.com"), 'cut at $cut');
		}
		Assert.isTrue(TlsCertificateNames.matches(der, "example.com"));
	}

	/**
		The skeleton of a certificate: a TBSCertificate with a version, a
		serial and an extensions field holding subjectAltName, and nothing
		else. Enough for the names to be found where a real one keeps them.
	**/
	static function __certificateNaming(dns:Array<String>, addresses:Array<Bytes>):Bytes {
		var names:String = "";
		for (d in dns) {
			names += "82" + __len(d.length) + Bytes.ofString(d).toHex();
		}
		for (a in addresses) {
			names += "87" + __len(a.length) + a.toHex();
		}
		var general:String = "30" + __len(names.length >> 1) + names;
		var octets:String = "04" + __len(general.length >> 1) + general;
		var extension:String = "0603551d11" + octets;
		var extensionSeq:String = "30" + __len(extension.length >> 1) + extension;
		var list:String = "30" + __len(extensionSeq.length >> 1) + extensionSeq;
		var explicit:String = "a3" + __len(list.length >> 1) + list;
		var tbsBody:String = "a003020102" + "020101" + explicit;
		var tbs:String = "30" + __len(tbsBody.length >> 1) + tbsBody;
		var cert:String = "30" + __len(tbs.length >> 1) + tbs;
		return Bytes.ofHex(cert);
	}

	static function __len(n:Int):String {
		return n < 128 ? StringTools.hex(n, 2) : "81" + StringTools.hex(n, 2);
	}
}

