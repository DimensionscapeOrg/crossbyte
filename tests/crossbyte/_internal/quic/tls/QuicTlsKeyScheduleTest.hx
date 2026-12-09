package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicCrypto;
import crossbyte._internal.quic.QuicHash;
import haxe.io.Bytes;
import utest.Assert;

/**
	TLS 1.3's key schedule and key exchange against published traces: RFC
	8448's simple 1-RTT handshake step by step, RFC 7748's X25519 and RFC
	5903's P-256 exchanges.

	A handshake between two copies of this implementation agreeing proves
	only that they agree. These pin every secret to what every other TLS 1.3
	stack derives from the same messages.
**/
class QuicTlsKeyScheduleTest extends utest.Test {
	// RFC 8448 section 3, taken from the RFC text by a script rather than
	// copied by hand.
	static final CLIENT_PRIVATE:String = "49af42ba7f7994852d713ef2784bcbcaa7911de26adc5642cb634540e7ea5005";
	static final CLIENT_PUBLIC:String = "99381de560e4bd43d23d8e435a7dbafeb3c06e51c13cae4d5413691e529aaf2c";
	static final CLIENT_HELLO:String = "010000c00303cb34ecb1e78163ba1c38c6dacb196a6dffa21a8d9912ec18a2ef6283024dece700000613011303130201"
		+ "0000910000000b0009000006736572766572ff01000100000a00140012001d0017001800190100010101020103010400"
		+ "230000003300260024001d002099381de560e4bd43d23d8e435a7dbafeb3c06e51c13cae4d5413691e529aaf2c002b00"
		+ "03020304000d0020001e040305030603020308040805080604010501060102010402050206020202002d00020101001c"
		+ "00024001";
	static final EARLY_SECRET:String = "33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a";
	static final SERVER_PRIVATE:String = "b1580eeadf6dd589b8ef4f2d5652578cc810e9980191ec8d058308cea216a21e";
	static final SERVER_PUBLIC:String = "c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f";
	static final SERVER_HELLO:String = "020000560303a6af06a4121860dc5e6e60249cd34c95930c8ac5cb1434dac155772ed3e2692800130100002e00330024"
		+ "001d0020c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f002b00020304";
	static final SHARED_SECRET:String = "8bd4054fb55b9d63fdfbacf9f04b9f0d35e6d63f537563efd46272900f89492d";
	static final HANDSHAKE_SECRET:String = "1dc826e93606aa6fdc0aadc12f741b01046aa6b99f691ed221a9f0ca043fbeac";
	static final HELLO_HASH:String = "860c06edc07858ee8e78f0e7428c58edd6b43f2ca3e6e95f02ed063cf0e1cad8";
	static final CLIENT_HS_TRAFFIC:String = "b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21";
	static final SERVER_HS_TRAFFIC:String = "b67b7d690cc16c4e75e54213cb2d37b4e9c912bcded9105d42befd59d391ad38";
	static final MASTER_SECRET:String = "18df06843d13a08bf2a449844c5f8a478001bc4d4c627984d5a41da8d0402919";
	static final SERVER_HS_KEY:String = "3fce516009c21727d0f2e4e86ee403bc";
	static final SERVER_HS_IV:String = "5d313eb2671276ee13000b30";
	static final ENCRYPTED_EXTENSIONS:String = "080000240022000a00140012001d00170018001901000101010201030104001c0002400100000000";
	static final CERTIFICATE:String = "0b0001b9000001b50001b0308201ac30820115a003020102020102300d06092a864886f70d01010b0500300e310c300a"
		+ "06035504031303727361301e170d3136303733303031323335395a170d3236303733303031323335395a300e310c300a"
		+ "0603550403130372736130819f300d06092a864886f70d010101050003818d0030818902818100b4bb498f8279303d98"
		+ "0836399b36c6988c0c68de55e1bdb826d3901a2461eafd2de49a91d015abbc9a95137ace6c1af19eaa6af98c7ced4312"
		+ "0998e187a80ee0ccb0524b1b018c3e0b63264d449a6d38e22a5fda430846748030530ef0461c8ca9d9efbfae8ea6d1d0"
		+ "3e2bd193eff0ab9a8002c47428a6d35a8d88d79f7f1e3f0203010001a31a301830090603551d1304023000300b060355"
		+ "1d0f0404030205a0300d06092a864886f70d01010b05000381810085aad2a0e5b9276b908c65f73a7267170618a54c5f"
		+ "8a7b337d2df7a594365417f2eae8f8a58c8f8172f9319cf36b7fd6c55b80f21a03015156726096fd335e5e67f2dbf102"
		+ "702e608ccae6bec1fc63a42a99be5c3eb7107c3c54e9b9eb2bd5203b1c3b84e0a8b2f759409ba3eac9d91d402dcc0cc8"
		+ "f8961229ac9187b42b4de10000";
	static final CERTIFICATE_VERIFY:String = "0f000084080400805a747c5d88fa9bd2e55ab085a61015b7211f824cd484145ab3ff52f1fda8477b0b7abc90db78e2d3"
		+ "3a5c141a078653fa6bef780c5ea248eeaaa785c4f394cab6d30bbe8d4859ee511f602957b15411ac027671459e46445c"
		+ "9ea58c181e818e95b8c3fb0bf3278409d3be152a3da5043e063dda65cdf5aea20d53dfacd42f74f3";
	static final SERVER_FINISHED_KEY:String = "008d3b66f816ea559f96b537e885c31fc068bf492c652f01f288a1d8cdc19fc8";
	static final SERVER_VERIFY_DATA:String = "9b9b141d906337fbd2cbdce71df4deda4ab42c309572cb7fffee5454b78f0718";
	static final SERVER_FINISHED:String = "140000209b9b141d906337fbd2cbdce71df4deda4ab42c309572cb7fffee5454b78f0718";
	static final SERVER_FINISHED_HASH:String = "9608102a0f1ccc6db6250b7b7e417b1a000eaada3daae4777a7686c9ff83df13";
	static final CLIENT_AP_TRAFFIC:String = "9e40646ce79a7f9dc05af8889bce6552875afa0b06df0087f792ebb7c17504a5";
	static final SERVER_AP_TRAFFIC:String = "a11af9f05531f856ad47116b45a950328204b4f44bfb6b3a4b4f1f3fcb631643";
	static final EXPORTER_MASTER:String = "fe22f881176eda18eb8f44529e6792c50c9a3f89452f68d8ae311b4309d3cf50";
	static final CLIENT_FINISHED_KEY:String = "b80ad01015fb2f0bd65ff7d4da5d6bf83f84821d1f87fdc7d3c75b5a7b42d9c4";
	static final CLIENT_VERIFY_DATA:String = "a8ec436d677634ae525ac1fcebe11a039ec17694fac6e98527b642f2edd5ce61";
	static final CLIENT_FINISHED:String = "14000020a8ec436d677634ae525ac1fcebe11a039ec17694fac6e98527b642f2edd5ce61";
	static final CLIENT_FINISHED_HASH:String = "209145a96ee8e2a122ff810047cc952684658d6049e86429426db87c54ad143d";
	static final RESUMPTION_MASTER:String = "7df235f2031d2a051287d02b0241b0bfdaf86cc856231f2d5aba46c434ec196c";
	static final NEW_SESSION_TICKET:String = "040000c90000001efad6aac502000000b22c035d829359ee5ff7af4ec900000000262a6494dc486d2c8a34cb33fa90bf"
		+ "1b0070ad3c498883c9367c09a2be785abc55cd226097a3a982117283f82a03a143efd3ff5dd36d64e861be7fd61d2827"
		+ "db279cce145077d454a3664d4e6da4d29ee03725a6a4dafcd0fc67d2aea70529513e3da2677fa5906c5b3f7d8f92f228"
		+ "bda40dda721470f9fbf297b5aea617646fac5c03272e970727c621a79141ef5f7de6505e5bfbc388e93343694093934a"
		+ "e4d3570008002a000400000400";

	private function unsupported():Bool {
		if (!QuicCrypto.isSupported) {
			Assert.isFalse(QuicCrypto.isSupported);
			return true;
		}
		return false;
	}

	/** The messages of the trace, as they go into the transcript. **/
	private static function messages(names:Array<String>):Bytes {
		var hex:StringBuf = new StringBuf();
		for (n in names) {
			hex.add(n);
		}
		return Bytes.ofHex(hex.toString());
	}

	public function testTheKeyScheduleIsRfc8448s():Void {
		if (unsupported()) {
			return;
		}
		var s:TlsKeySchedule = new TlsKeySchedule(SHA256);
		var early:Bytes = s.earlySecret();
		Assert.equals(EARLY_SECRET, early.toHex());

		var handshake:Bytes = s.handshakeSecret(early, Bytes.ofHex(SHARED_SECRET));
		Assert.equals(HANDSHAKE_SECRET, handshake.toHex());

		var helloHash:Bytes = QuicCrypto.hash(SHA256, messages([CLIENT_HELLO, SERVER_HELLO]));
		Assert.equals(HELLO_HASH, helloHash.toHex());
		var clientHs:Bytes = s.deriveSecret(handshake, "c hs traffic", helloHash);
		var serverHs:Bytes = s.deriveSecret(handshake, "s hs traffic", helloHash);
		Assert.equals(CLIENT_HS_TRAFFIC, clientHs.toHex());
		Assert.equals(SERVER_HS_TRAFFIC, serverHs.toHex());

		var master:Bytes = s.masterSecret(handshake);
		Assert.equals(MASTER_SECRET, master.toHex());

		// The server's Finished covers everything through its CertificateVerify.
		var serverFinishedKey:Bytes = s.finishedKey(serverHs);
		Assert.equals(SERVER_FINISHED_KEY, serverFinishedKey.toHex());
		var throughVerify:Bytes = QuicCrypto.hash(SHA256, messages([CLIENT_HELLO, SERVER_HELLO, ENCRYPTED_EXTENSIONS, CERTIFICATE, CERTIFICATE_VERIFY]));
		Assert.equals(SERVER_VERIFY_DATA, s.verifyData(serverFinishedKey, throughVerify).toHex());

		var throughFinished:Bytes = QuicCrypto.hash(SHA256,
			messages([CLIENT_HELLO, SERVER_HELLO, ENCRYPTED_EXTENSIONS, CERTIFICATE, CERTIFICATE_VERIFY, SERVER_FINISHED]));
		Assert.equals(SERVER_FINISHED_HASH, throughFinished.toHex());
		Assert.equals(CLIENT_AP_TRAFFIC, s.deriveSecret(master, "c ap traffic", throughFinished).toHex());
		Assert.equals(SERVER_AP_TRAFFIC, s.deriveSecret(master, "s ap traffic", throughFinished).toHex());
		Assert.equals(EXPORTER_MASTER, s.deriveSecret(master, "exp master", throughFinished).toHex());

		// The client's Finished covers the same, and the resumption secret
		// the client's Finished as well.
		var clientFinishedKey:Bytes = s.finishedKey(clientHs);
		Assert.equals(CLIENT_FINISHED_KEY, clientFinishedKey.toHex());
		Assert.equals(CLIENT_VERIFY_DATA, s.verifyData(clientFinishedKey, throughFinished).toHex());
		var throughClientFinished:Bytes = QuicCrypto.hash(SHA256,
			messages([CLIENT_HELLO, SERVER_HELLO, ENCRYPTED_EXTENSIONS, CERTIFICATE, CERTIFICATE_VERIFY, SERVER_FINISHED, CLIENT_FINISHED]));
		Assert.equals(CLIENT_FINISHED_HASH, throughClientFinished.toHex());
		Assert.equals(RESUMPTION_MASTER, s.deriveSecret(master, "res master", throughClientFinished).toHex());
	}

	public function testTheTranscriptHashesAsTheTraceDoes():Void {
		if (unsupported()) {
			return;
		}
		var t:TlsTranscript = new TlsTranscript();
		t.add(Bytes.ofHex(CLIENT_HELLO));
		t.add(Bytes.ofHex(SERVER_HELLO));
		Assert.equals(HELLO_HASH, t.hash(SHA256).toHex());
		// Hashing leaves the transcript as it was.
		Assert.equals(HELLO_HASH, t.hash(SHA256).toHex());
		for (m in [ENCRYPTED_EXTENSIONS, CERTIFICATE, CERTIFICATE_VERIFY, SERVER_FINISHED]) {
			t.add(Bytes.ofHex(m));
		}
		Assert.equals(SERVER_FINISHED_HASH, t.hash(SHA256).toHex());
	}

	public function testTheTraceKeySharesAgree():Void {
		if (unsupported() || !TlsKeyShare.canCompute(TlsNamedGroup.X25519)) {
			Assert.pass();
			return;
		}
		var client:TlsKeyShare = new TlsKeyShare(TlsNamedGroup.X25519, Bytes.ofHex(CLIENT_PRIVATE));
		var server:TlsKeyShare = new TlsKeyShare(TlsNamedGroup.X25519, Bytes.ofHex(SERVER_PRIVATE));
		if (client.publicKey != null) {
			Assert.equals(CLIENT_PUBLIC, client.publicKey.toHex());
			Assert.equals(SERVER_PUBLIC, server.publicKey.toHex());
		}
		Assert.equals(SHARED_SECRET, client.shared(Bytes.ofHex(SERVER_PUBLIC)).toHex());
		Assert.equals(SHARED_SECRET, server.shared(Bytes.ofHex(CLIENT_PUBLIC)).toHex());
	}

	public function testTheTraceHellosRead():Void {
		var ch:Bytes = Bytes.ofHex(CLIENT_HELLO);
		var hello:TlsClientHello = TlsClientHello.decode(ch, 4, ch.length - 4);
		Assert.equals("cb34ecb1e78163ba1c38c6dacb196a6dffa21a8d9912ec18a2ef6283024dece7", hello.random.toHex());
		Assert.equals("4865,4867,4866", hello.cipherSuites.join(","));
		Assert.equals("server", hello.serverName);
		Assert.equals("772", hello.versions.join(","));
		Assert.equals(1, hello.keyShares.length);
		Assert.equals(TlsNamedGroup.X25519, hello.keyShares[0].group);
		Assert.equals(CLIENT_PUBLIC, hello.keyShares[0].key.toHex());
		Assert.isTrue(hello.groups.indexOf(TlsNamedGroup.SECP256R1) >= 0);
		Assert.isTrue(hello.signatureSchemes.indexOf(TlsSignatureScheme.RSA_PSS_RSAE_SHA256) >= 0);
		Assert.isNull(hello.transportParameters);

		var sh:Bytes = Bytes.ofHex(SERVER_HELLO);
		var server:TlsServerHello = TlsServerHello.decode(sh, 4, sh.length - 4);
		Assert.isFalse(server.isHelloRetryRequest);
		Assert.equals(0x1301, server.cipherSuite);
		Assert.equals(TlsNamedGroup.X25519, server.keyShareGroup);
		Assert.equals(SERVER_PUBLIC, server.keyShare.toHex());
		// And it encodes back to the same bytes.
		Assert.equals(SERVER_HELLO, server.encode().toHex());
	}

	public function testTheTraceCertificateVerifyChecks():Void {
		if (unsupported() || TlsSignatures.supportedSchemes().indexOf(TlsSignatureScheme.RSA_PSS_RSAE_SHA256) < 0) {
			Assert.pass();
			return;
		}
		var certificateMessage:Bytes = Bytes.ofHex(CERTIFICATE);
		var certificate = TlsMessages.decodeCertificate(certificateMessage, 4, certificateMessage.length - 4);
		Assert.equals(1, certificate.chain.length);
		var verifyMessage:Bytes = Bytes.ofHex(CERTIFICATE_VERIFY);
		var verify = TlsMessages.decodeCertificateVerify(verifyMessage, 4, verifyMessage.length - 4);
		Assert.equals(TlsSignatureScheme.RSA_PSS_RSAE_SHA256, verify.scheme);
		var transcript:Bytes = QuicCrypto.hash(SHA256, messages([CLIENT_HELLO, SERVER_HELLO, ENCRYPTED_EXTENSIONS, CERTIFICATE]));
		var content:Bytes = TlsSignatureScheme.content(true, transcript);
		Assert.isTrue(TlsSignatures.verify(verify.scheme, certificate.chain[0], content, verify.signature));
		// The client's context string, or any other transcript, does not verify.
		Assert.isFalse(TlsSignatures.verify(verify.scheme, certificate.chain[0], TlsSignatureScheme.content(false, transcript), verify.signature));
		var altered:Bytes = verify.signature.sub(0, verify.signature.length);
		altered.set(10, altered.get(10) ^ 1);
		Assert.isFalse(TlsSignatures.verify(verify.scheme, certificate.chain[0], content, altered));
		// Nor under a scheme the key does not fit.
		Assert.isFalse(TlsSignatures.verify(TlsSignatureScheme.ECDSA_SECP256R1_SHA256, certificate.chain[0], content, verify.signature));
	}

	public function testX25519IsRfc7748s():Void {
		if (unsupported() || !TlsKeyShare.canCompute(TlsNamedGroup.X25519)) {
			Assert.pass();
			return;
		}
		var alice:TlsKeyShare = new TlsKeyShare(TlsNamedGroup.X25519, Bytes.ofHex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"));
		var bob:TlsKeyShare = new TlsKeyShare(TlsNamedGroup.X25519, Bytes.ofHex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"));
		if (alice.publicKey != null) {
			Assert.equals("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a", alice.publicKey.toHex());
			Assert.equals("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f", bob.publicKey.toHex());
		}
		var k:String = "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742";
		Assert.equals(k, alice.shared(Bytes.ofHex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")).toHex());
		Assert.equals(k, bob.shared(Bytes.ofHex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")).toHex());
	}

	public function testX25519RefusesASmallOrderPoint():Void {
		if (unsupported() || !TlsKeyShare.canCompute(TlsNamedGroup.X25519)) {
			Assert.pass();
			return;
		}
		var share:TlsKeyShare = new TlsKeyShare(TlsNamedGroup.X25519);
		// The point of order 1 (u = 1) and of order 4 (u = 0): every result is zero.
		Assert.isNull(share.shared(Bytes.ofHex("0100000000000000000000000000000000000000000000000000000000000000")));
		Assert.isNull(share.shared(Bytes.alloc(32)));
		Assert.isNull(share.shared(Bytes.alloc(31)), "the wrong length");
	}

	public function testP256IsRfc5903s():Void {
		if (unsupported() || !TlsKeyShare.canCompute(TlsNamedGroup.SECP256R1)) {
			Assert.pass();
			return;
		}
		var initiator:TlsKeyShare = new TlsKeyShare(TlsNamedGroup.SECP256R1,
			Bytes.ofHex("c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433"));
		var responderPublic:String = "04d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf6356fbf3ca366cc23e8157854c13c58d6aac23f046ada30f8353e74f33039872ab";
		if (initiator.publicKey != null) {
			Assert.equals("04dad0b65394221cf9b051e1feca5787d098dfe637fc90b9ef945d0c37725811805271a0461cdb8252d61f1c456fa3e59ab1f45b33accf5f58389e0577b8990bb3",
				initiator.publicKey.toHex());
		}
		Assert.equals("d6840f6b42f6edafd13116e0e12565202fef8e9ece7dce03812464d04b9442de", initiator.shared(Bytes.ofHex(responderPublic)).toHex());
	}

	public function testANistPointOffTheCurveIsRefused():Void {
		if (unsupported() || !TlsKeyShare.canCompute(TlsNamedGroup.SECP256R1)) {
			Assert.pass();
			return;
		}
		var share:TlsKeyShare = new TlsKeyShare(TlsNamedGroup.SECP256R1);
		var point:Bytes = Bytes.ofHex("04d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf6356fbf3ca366cc23e8157854c13c58d6aac23f046ada30f8353e74f33039872ab");
		point.set(64, point.get(64) ^ 1);
		Assert.isNull(share.shared(point), "y off by one");
		Assert.isNull(share.shared(Bytes.ofHex("02d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf63")), "compressed");
	}

	public function testFreshSharesAgreeInEveryGroup():Void {
		if (unsupported()) {
			return;
		}
		var groups:Array<Int> = TlsNamedGroup.supported();
		Assert.isTrue(groups.indexOf(TlsNamedGroup.SECP256R1) >= 0, "P-256 everywhere QUIC runs");
		for (group in groups) {
			var a:TlsKeyShare = new TlsKeyShare(group);
			var b:TlsKeyShare = new TlsKeyShare(group);
			var ab:Bytes = a.shared(b.publicKey);
			var ba:Bytes = b.shared(a.publicKey);
			Assert.notNull(ab, TlsNamedGroup.name(group));
			Assert.equals(ab.toHex(), ba.toHex(), TlsNamedGroup.name(group));
			Assert.notEquals(a.publicKey.toHex(), b.publicKey.toHex());
		}
	}
}
