package crossbyte._internal.quic;

import haxe.io.Bytes;
import utest.Assert;

/**
	QUIC packet protection against the worked examples in RFC 9001 Appendix
	A and RFC 9369 Appendix A: keys from a connection ID, a client's and a
	server's Initial byte for byte, a Retry's integrity tag, and a
	ChaCha20-Poly1305 short header packet.

	A round trip proves only that sealing and opening agree with each other.
	These pin the bytes every other QUIC implementation produces, so a
	mistake in a label, a nonce or a mask shows here rather than as a peer
	that silently drops everything.
**/
class QuicPacketProtectionTest extends utest.Test {
	static final DCID:String = "8394c8f03e515708";
	static final SERVER_CID:String = "f067a5502a4262b5";
	static final CHACHA_SECRET:String = "9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b";

	// RFC 9001 and RFC 9369, Appendix A, taken from the RFC text by a script
	// rather than copied by hand.
	static final CLIENT_CRYPTO_V1:String = "060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e86804fe3a47f06a2b69484c000004130113"
		+ "02010000c000000010000e00000b6578616d706c652e636f6dff01000100000a00080006001d00170018001000070005"
		+ "04616c706e000500050100000000003300260024001d00209370b2c9caa47fbabaf4559fedba753de171fa71f50f1ce1"
		+ "5d43e994ec74d748002b0003020304000d0010000e0403050306030203080408050806002d00020101001c0002400100"
		+ "3900320408ffffffffffffffff05048000ffff07048000ffff0801100104800075300901100f088394c8f03e51570806"
		+ "048000ffff";
	static final CLIENT_PACKET_V1:String = "c000000001088394c8f03e5157080000449e7b9aec34d1b1c98dd7689fb8ec11d242b123dc9bd8bab936b47d92ec356c"
		+ "0bab7df5976d27cd449f63300099f3991c260ec4c60d17b31f8429157bb35a1282a643a8d2262cad67500cadb8e7378c"
		+ "8eb7539ec4d4905fed1bee1fc8aafba17c750e2c7ace01e6005f80fcb7df621230c83711b39343fa028cea7f7fb5ff89"
		+ "eac2308249a02252155e2347b63d58c5457afd84d05dfffdb20392844ae812154682e9cf012f9021a6f0be17ddd0c208"
		+ "4dce25ff9b06cde535d0f920a2db1bf362c23e596d11a4f5a6cf3948838a3aec4e15daf8500a6ef69ec4e3feb6b1d98e"
		+ "610ac8b7ec3faf6ad760b7bad1db4ba3485e8a94dc250ae3fdb41ed15fb6a8e5eba0fc3dd60bc8e30c5c4287e53805db"
		+ "059ae0648db2f64264ed5e39be2e20d82df566da8dd5998ccabdae053060ae6c7b4378e846d29f37ed7b4ea9ec5d82e7"
		+ "961b7f25a9323851f681d582363aa5f89937f5a67258bf63ad6f1a0b1d96dbd4faddfcefc5266ba6611722395c906556"
		+ "be52afe3f565636ad1b17d508b73d8743eeb524be22b3dcbc2c7468d54119c7468449a13d8e3b95811a198f3491de3e7"
		+ "fe942b330407abf82a4ed7c1b311663ac69890f4157015853d91e923037c227a33cdd5ec281ca3f79c44546b9d90ca00"
		+ "f064c99e3dd97911d39fe9c5d0b23a229a234cb36186c4819e8b9c5927726632291d6a418211cc2962e20fe47feb3edf"
		+ "330f2c603a9d48c0fcb5699dbfe5896425c5bac4aee82e57a85aaf4e2513e4f05796b07ba2ee47d80506f8d2c25e50fd"
		+ "14de71e6c418559302f939b0e1abd576f279c4b2e0feb85c1f28ff18f58891ffef132eef2fa09346aee33c28eb130ff2"
		+ "8f5b766953334113211996d20011a198e3fc433f9f2541010ae17c1bf202580f6047472fb36857fe843b19f5984009dd"
		+ "c324044e847a4f4a0ab34f719595de37252d6235365e9b84392b061085349d73203a4a13e96f5432ec0fd4a1ee65accd"
		+ "d5e3904df54c1da510b0ff20dcc0c77fcb2c0e0eb605cb0504db87632cf3d8b4dae6e705769d1de354270123cb11450e"
		+ "fc60ac47683d7b8d0f811365565fd98c4c8eb936bcab8d069fc33bd801b03adea2e1fbc5aa463d08ca19896d2bf59a07"
		+ "1b851e6c239052172f296bfb5e72404790a2181014f3b94a4e97d117b438130368cc39dbb2d198065ae3986547926cd2"
		+ "162f40a29f0c3c8745c0f50fba3852e566d44575c29d39a03f0cda721984b6f440591f355e12d439ff150aab7613499d"
		+ "bd49adabc8676eef023b15b65bfc5ca06948109f23f350db82123535eb8a7433bdabcb909271a6ecbcb58b936a88cd4e"
		+ "8f2e6ff5800175f113253d8fa9ca8885c2f552e657dc603f252e1a8e308f76f0be79e2fb8f5d5fbbe2e30ecadd220723"
		+ "c8c0aea8078cdfcb3868263ff8f0940054da48781893a7e49ad5aff4af300cd804a6b6279ab3ff3afb64491c85194aab"
		+ "760d58a606654f9f4400e8b38591356fbf6425aca26dc85244259ff2b19c41b9f96f3ca9ec1dde434da7d2d392b905dd"
		+ "f3d1f9af93d1af5950bd493f5aa731b4056df31bd267b6b90a079831aaf579be0a39013137aac6d404f518cfd4684064"
		+ "7e78bfe706ca4cf5e9c5453e9f7cfd2b8b4c8d169a44e55c88d4a9a7f9474241e221af44860018ab0856972e194cd934";
	static final SERVER_PAYLOAD_V1:String = "02000000000600405a020000560303eefce7f7b37ba1d1632e96677825ddf73988cfc79825df566dc5430b9a045a1200"
		+ "130100002e00330024001d00209d3c940d89690b84d08a60993c144eca684d1081287c834d5311bcf32bb9da1a002b00"
		+ "020304";
	static final SERVER_PACKET_V1:String = "cf000000010008f067a5502a4262b5004075c0d95a482cd0991cd25b0aac406a5816b6394100f37a1c69797554780bb3"
		+ "8cc5a99f5ede4cf73c3ec2493a1839b3dbcba3f6ea46c5b7684df3548e7ddeb9c3bf9c73cc3f3bded74b562bfb19fb84"
		+ "022f8ef4cdd93795d77d06edbb7aaf2f58891850abbdca3d20398c276456cbc42158407dd074ee";
	static final RETRY_V1:String = "ff000000010008f067a5502a4262b5746f6b656e04a265ba2eff4d829058fb3f0f2496ba";
	static final CLIENT_CRYPTO_V2:String = "060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e86804fe3a47f06a2b69484c000004130113"
		+ "02010000c000000010000e00000b6578616d706c652e636f6dff01000100000a00080006001d00170018001000070005"
		+ "04616c706e000500050100000000003300260024001d00209370b2c9caa47fbabaf4559fedba753de171fa71f50f1ce1"
		+ "5d43e994ec74d748002b0003020304000d0010000e0403050306030203080408050806002d00020101001c0002400100"
		+ "3900320408ffffffffffffffff05048000ffff07048000ffff0801100104800075300901100f088394c8f03e51570806"
		+ "048000ffff";
	static final CLIENT_PACKET_V2:String = "d76b3343cf088394c8f03e5157080000449ea0c95e82ffe67b6abcdb4298b485dd04de806071bf03dceebfa162e75d6c"
		+ "96058bdbfb127cdfcbf903388e99ad049f9a3dd4425ae4d0992cfff18ecf0fdb5a842d09747052f17ac2053d21f57c5d"
		+ "250f2c4f0e0202b70785b7946e992e58a59ac52dea6774d4f03b55545243cf1a12834e3f249a78d395e0d18f4d766004"
		+ "f1a2674802a747eaa901c3f10cda5500cb9122faa9f1df66c392079a1b40f0de1c6054196a11cbea40afb6ef5253cd68"
		+ "18f6625efce3b6def6ba7e4b37a40f7732e093daa7d52190935b8da58976ff3312ae50b187c1433c0f028edcc4c2838b"
		+ "6a9bfc226ca4b4530e7a4ccee1bfa2a3d396ae5a3fb512384b2fdd851f784a65e03f2c4fbe11a53c7777c023462239dd"
		+ "6f7521a3f6c7d5dd3ec9b3f233773d4b46d23cc375eb198c63301c21801f6520bcfb7966fc49b393f0061d974a2706df"
		+ "8c4a9449f11d7f3d2dcbb90c6b877045636e7c0c0fe4eb0f697545460c806910d2c355f1d253bc9d2452aaa549e27a1f"
		+ "ac7cf4ed77f322e8fa894b6a83810a34b361901751a6f5eb65a0326e07de7c1216ccce2d0193f958bb3850a833f7ae43"
		+ "2b65bc5a53975c155aa4bcb4f7b2c4e54df16efaf6ddea94e2c50b4cd1dfe06017e0e9d02900cffe1935e0491d77ffb4"
		+ "fdf85290fdd893d577b1131a610ef6a5c32b2ee0293617a37cbb08b847741c3b8017c25ca9052ca1079d8b78aebd4787"
		+ "6d330a30f6a8c6d61dd1ab5589329de714d19d61370f8149748c72f132f0fc99f34d766c6938597040d8f9e2bb522ff9"
		+ "9c63a344d6a2ae8aa8e51b7b90a4a806105fcbca31506c446151adfeceb51b91abfe43960977c87471cf9ad4074d30e1"
		+ "0d6a7f03c63bd5d4317f68ff325ba3bd80bf4dc8b52a0ba031758022eb025cdd770b44d6d6cf0670f4e990b22347a7db"
		+ "848265e3e5eb72dfe8299ad7481a408322cac55786e52f633b2fb6b614eaed18d703dd84045a274ae8bfa73379661388"
		+ "d6991fe39b0d93debb41700b41f90a15c4d526250235ddcd6776fc77bc97e7a417ebcb31600d01e57f32162a8560cacc"
		+ "7e27a096d37a1a86952ec71bd89a3e9a30a2a26162984d7740f81193e8238e61f6b5b984d4d3dfa033c1bb7e4f0037fe"
		+ "bf406d91c0dccf32acf423cfa1e7071010d3f270121b493ce85054ef58bada42310138fe081adb04e2bd901f2f13458b"
		+ "3d6758158197107c14ebb193230cd1157380aa79cae1374a7c1e5bbcb80ee23e06ebfde206bfb0fcbc0edc4ebec30966"
		+ "1bdd908d532eb0c6adc38b7ca7331dce8dfce39ab71e7c32d318d136b6100671a1ae6a6600e3899f31f0eed19e3417d1"
		+ "34b90c9058f8632c798d4490da4987307cba922d61c39805d072b589bd52fdf1e86215c2d54e6670e07383a27bbffb5a"
		+ "ddf47d66aa85a0c6f9f32e59d85a44dd5d3b22dc2be80919b490437ae4f36a0ae55edf1d0b5cb4e9a3ecabee93dfc6e3"
		+ "8d209d0fa6536d27a5d6fbb17641cde27525d61093f1b28072d111b2b4ae5f89d5974ee12e5cf7d5da4d6a31123041f3"
		+ "3e61407e76cffcdcfd7e19ba58cf4b536f4c4938ae79324dc402894b44faf8afbab35282ab659d13c93f70412e85cb19"
		+ "9a37ddec600545473cfb5a05e08d0b209973b2172b4d21fb69745a262ccde96ba18b2faa745b6fe189cf772a9f84cbfc";
	static final SERVER_PAYLOAD_V2:String = "02000000000600405a020000560303eefce7f7b37ba1d1632e96677825ddf73988cfc79825df566dc5430b9a045a1200"
		+ "130100002e00330024001d00209d3c940d89690b84d08a60993c144eca684d1081287c834d5311bcf32bb9da1a002b00"
		+ "020304";
	static final SERVER_PACKET_V2:String = "dc6b3343cf0008f067a5502a4262b5004075d92faaf16f05d8a4398c47089698baeea26b91eb761d9b89237bbf872630"
		+ "17915358230035f7fd3945d88965cf17f9af6e16886c61bfc703106fbaf3cb4cfa52382dd16a393e42757507698075b2"
		+ "c984c707f0a0812d8cd5a6881eaf21ceda98f4bd23f6fe1a3e2c43edd9ce7ca84bed8521e2e140";
	static final RETRY_V2:String = "cf6b3343cf0008f067a5502a4262b5746f6b656ec8646ce8bfe33952d955543665dcc7b6";

	private function unsupported():Bool {
		if (!QuicCrypto.isSupported) {
			Assert.isFalse(QuicCrypto.isSupported);
			return true;
		}
		return false;
	}

	// ------------------------------------------------------------- keys

	public function testTheLabelsAreRfc9001s():Void {
		// Pure byte layout: no cryptography, so it runs everywhere.
		Assert.equals("00200f746c73313320636c69656e7420696e00", QuicKeyMaterial.hkdfLabel("client in", null, 32).toHex());
		Assert.equals("00200f746c7331332073657276657220696e00", QuicKeyMaterial.hkdfLabel("server in", null, 32).toHex());
		Assert.equals("00100e746c7331332071756963206b657900", QuicKeyMaterial.hkdfLabel("quic key", null, 16).toHex());
		Assert.equals("000c0d746c733133207175696320697600", QuicKeyMaterial.hkdfLabel("quic iv", null, 12).toHex());
		Assert.equals("00100d746c733133207175696320687000", QuicKeyMaterial.hkdfLabel("quic hp", null, 16).toHex());
		Assert.equals("001010746c73313320717569637632206b657900", QuicKeyMaterial.hkdfLabel("quicv2 key", null, 16).toHex());
		Assert.equals("000c0f746c7331332071756963763220697600", QuicKeyMaterial.hkdfLabel("quicv2 iv", null, 12).toHex());
		Assert.equals("00100f746c7331332071756963763220687000", QuicKeyMaterial.hkdfLabel("quicv2 hp", null, 16).toHex());
	}

	public function testInitialKeysAreRfc9001s():Void {
		if (unsupported()) {
			return;
		}
		var initial:Bytes = QuicKeyMaterial.initialSecret(QuicVersion.V1, Bytes.ofHex(DCID), 0, 8);
		Assert.equals("7db5df06e7a69e432496adedb00851923595221596ae2ae9fb8115c1e9ed0a44", initial.toHex());

		var client:Bytes = QuicKeyMaterial.initialDirectionSecret(initial, false);
		Assert.equals("c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea", client.toHex());
		Assert.equals("1f369613dd76d5467730efcbe3b1a22d", QuicKeyMaterial.expandLabel(SHA256, client, "quic key", null, 16).toHex());
		Assert.equals("fa044b2f42a3fd3b46fb255c", QuicKeyMaterial.expandLabel(SHA256, client, "quic iv", null, 12).toHex());
		Assert.equals("9f50449e04a0e810283a1e9933adedd2", QuicKeyMaterial.expandLabel(SHA256, client, "quic hp", null, 16).toHex());

		var server:Bytes = QuicKeyMaterial.initialDirectionSecret(initial, true);
		Assert.equals("3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b", server.toHex());
		Assert.equals("cf3a5331653c364c88f0f379b6067e37", QuicKeyMaterial.expandLabel(SHA256, server, "quic key", null, 16).toHex());
		Assert.equals("0ac1493ca1905853b0bba03e", QuicKeyMaterial.expandLabel(SHA256, server, "quic iv", null, 12).toHex());
		Assert.equals("c206b8d9b9f0f37644430b490eeaa314", QuicKeyMaterial.expandLabel(SHA256, server, "quic hp", null, 16).toHex());
	}

	public function testInitialKeysAreRfc9369sForVersion2():Void {
		if (unsupported()) {
			return;
		}
		var v:Int = QuicVersion.V2;
		var initial:Bytes = QuicKeyMaterial.initialSecret(v, Bytes.ofHex(DCID), 0, 8);
		Assert.equals("2062e8b3cd8d52092614b8071d0aa1fb7c2e3ac193f78b280e72d8f5751f6aba", initial.toHex());

		var client:Bytes = QuicKeyMaterial.initialDirectionSecret(initial, false);
		Assert.equals("14ec9d6eb9fd7af83bf5a668bc17a7e283766aade7ecd0891f70f9ff7f4bf47b", client.toHex());
		Assert.equals("8b1a0bc121284290a29e0971b5cd045d", QuicKeyMaterial.expandLabel(SHA256, client, QuicVersion.keyLabel(v), null, 16).toHex());
		Assert.equals("91f73e2351d8fa91660e909f", QuicKeyMaterial.expandLabel(SHA256, client, QuicVersion.ivLabel(v), null, 12).toHex());
		Assert.equals("45b95e15235d6f45a6b19cbcb0294ba9", QuicKeyMaterial.expandLabel(SHA256, client, QuicVersion.hpLabel(v), null, 16).toHex());

		var server:Bytes = QuicKeyMaterial.initialDirectionSecret(initial, true);
		Assert.equals("0263db1782731bf4588e7e4d93b7463907cb8cd8200b5da55a8bd488eafc37c1", server.toHex());
		Assert.equals("82db637861d55e1d011f19ea71d5d2a7", QuicKeyMaterial.expandLabel(SHA256, server, QuicVersion.keyLabel(v), null, 16).toHex());
		Assert.equals("dd13c276499c0249d3310652", QuicKeyMaterial.expandLabel(SHA256, server, QuicVersion.ivLabel(v), null, 12).toHex());
		Assert.equals("edf6d05c83121201b436e16877593c3a", QuicKeyMaterial.expandLabel(SHA256, server, QuicVersion.hpLabel(v), null, 16).toHex());
	}

	public function testTheRetryKeysComeFromTheirSecret():Void {
		if (unsupported()) {
			return;
		}
		// RFC 9369 gives the secret version 2's Retry key and nonce are
		// expanded from, which says the fixed bytes were copied right.
		var secret:Bytes = Bytes.ofHex("c4dd2484d681aefa4ff4d69c2c20299984a765a5d3c31982f38fc74162155e9f");
		Assert.equals(QuicVersion.retryKey(QuicVersion.V2).toHex(), QuicKeyMaterial.expandLabel(SHA256, secret, "quicv2 key", null, 16).toHex());
		Assert.equals(QuicVersion.retryNonce(QuicVersion.V2).toHex(), QuicKeyMaterial.expandLabel(SHA256, secret, "quicv2 iv", null, 12).toHex());
	}

	// ---------------------------------------------------------- Initials

	public function testTheClientInitialIsRfc9001s():Void {
		if (unsupported()) {
			return;
		}
		clientInitial(QuicVersion.V1, CLIENT_CRYPTO_V1, CLIENT_PACKET_V1, "c300000001088394c8f03e5157080000449e00000002", "437b9aec36");
	}

	public function testTheClientInitialIsRfc9369sForVersion2():Void {
		if (unsupported()) {
			return;
		}
		clientInitial(QuicVersion.V2, CLIENT_CRYPTO_V2, CLIENT_PACKET_V2, "d36b3343cf088394c8f03e5157080000449e00000002", "94a0c95e80");
	}

	public function testTheServerInitialIsRfc9001s():Void {
		if (unsupported()) {
			return;
		}
		serverInitial(QuicVersion.V1, SERVER_PAYLOAD_V1, SERVER_PACKET_V1, "c1000000010008f067a5502a4262b50040750001", "2ec0d8356a");
	}

	public function testTheServerInitialIsRfc9369sForVersion2():Void {
		if (unsupported()) {
			return;
		}
		serverInitial(QuicVersion.V2, SERVER_PAYLOAD_V2, SERVER_PACKET_V2, "d16b3343cf0008f067a5502a4262b50040750001", "4dd92e91ea");
	}

	/** Builds the client's Initial from its parts and checks every stage, then takes the RFC's packet apart again. **/
	private function clientInitial(version:Int, crypto:String, expected:String, header:String, mask:String):Void {
		var dcid:Bytes = Bytes.ofHex(DCID);
		var initial:Bytes = QuicKeyMaterial.initialSecret(version, dcid, 0, 8);
		var secret:Bytes = QuicKeyMaterial.initialDirectionSecret(initial, false);
		var key:QuicPacketKey = QuicKeyMaterial.packetKey(AES_128_GCM_SHA256, version, secret);
		var hp:QuicHeaderProtection = QuicKeyMaterial.headerProtection(AES_128_GCM_SHA256, version, secret);

		var packet:Bytes = Bytes.alloc(1200);
		var w:QuicWriter = new QuicWriter(packet);
		var pnOffset:Int = QuicPacketHeader.writeLong(w, version, INITIAL, dcid, 0, 8, dcid, 0, 0, null, 0, 0, 2, 4, 2);
		var payloadOffset:Int = w.position;
		var frames:Bytes = Bytes.ofHex(crypto);
		w.bytesFrom(frames, 0, frames.length);
		// PADDING to a 1162-byte payload.
		w.zeros(1162 - frames.length);
		QuicPacketHeader.finishLong(w, pnOffset, 2, w.position + QuicAead.TAG_LENGTH);
		Assert.isFalse(w.failed);
		Assert.equals(header, packet.sub(0, payloadOffset).toHex());

		key.seal(packet, 0, payloadOffset, 1162, 2);
		Assert.equals(mask, hp.mask(packet, pnOffset + 4).sub(0, 5).toHex());
		hp.apply(packet, 0, pnOffset, 4);
		Assert.equals(expected, packet.toHex());

		// And the other way, from the RFC's bytes.
		var received:Bytes = Bytes.ofHex(expected);
		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isTrue(h.parse(received, 0, received.length, 0));
		Assert.equals(QuicPacketType.INITIAL, h.type);
		Assert.equals(version, h.version);
		Assert.equals(DCID, received.sub(h.dcidOffset, h.dcidLength).toHex());
		Assert.equals(0, h.scidLength);
		Assert.equals(0, h.tokenLength);
		Assert.equals(1200, h.end);
		var pnLength:Int = hp.remove(received, 0, h.pnOffset, h.end);
		Assert.equals(4, pnLength);
		var pn:Float = QuicPacketNumber.decode(QuicPacketNumber.readTruncated(received, h.pnOffset, pnLength), pnLength, QuicPacketNumber.NONE);
		Assert.equals(2.0, pn);
		var payloadAt:Int = h.pnOffset + pnLength;
		Assert.isTrue(key.open(received, 0, payloadAt, h.end - payloadAt, pn));
		var r:QuicReader = new QuicReader(received, payloadAt, h.end - QuicAead.TAG_LENGTH);
		var f:QuicFrame = new QuicFrame();
		Assert.equals(0, QuicFrameReader.read(r, f));
		Assert.equals(QuicFrameType.CRYPTO, f.type);
		Assert.equals(0.0, f.offset);
		Assert.equals(frames.length - 4, f.dataLength);
		Assert.equals(crypto.substr(8), received.sub(f.dataOffset, f.dataLength).toHex());
		Assert.equals(0, QuicFrameReader.read(r, f));
		Assert.equals(QuicFrameType.PADDING, f.type);
		Assert.equals(0, r.remaining);
	}

	private function serverInitial(version:Int, payload:String, expected:String, header:String, mask:String):Void {
		var dcid:Bytes = Bytes.ofHex(DCID);
		var scid:Bytes = Bytes.ofHex(SERVER_CID);
		var initial:Bytes = QuicKeyMaterial.initialSecret(version, dcid, 0, 8);
		var secret:Bytes = QuicKeyMaterial.initialDirectionSecret(initial, true);
		var key:QuicPacketKey = QuicKeyMaterial.packetKey(AES_128_GCM_SHA256, version, secret);
		var hp:QuicHeaderProtection = QuicKeyMaterial.headerProtection(AES_128_GCM_SHA256, version, secret);
		var frames:Bytes = Bytes.ofHex(payload);

		var packet:Bytes = Bytes.alloc(Std.int(expected.length / 2));
		var w:QuicWriter = new QuicWriter(packet);
		var pnOffset:Int = QuicPacketHeader.writeLong(w, version, INITIAL, dcid, 0, 0, scid, 0, 8, null, 0, 0, 1, 2, 2);
		var payloadOffset:Int = w.position;
		w.bytesFrom(frames, 0, frames.length);
		QuicPacketHeader.finishLong(w, pnOffset, 2, w.position + QuicAead.TAG_LENGTH);
		Assert.isFalse(w.failed);
		Assert.equals(header, packet.sub(0, payloadOffset).toHex());

		key.seal(packet, 0, payloadOffset, frames.length, 1);
		Assert.equals(mask, hp.mask(packet, pnOffset + 4).sub(0, 5).toHex());
		hp.apply(packet, 0, pnOffset, 2);
		Assert.equals(expected, packet.toHex());

		var received:Bytes = Bytes.ofHex(expected);
		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isTrue(h.parse(received, 0, received.length, 0));
		Assert.equals(QuicPacketType.INITIAL, h.type);
		Assert.equals(SERVER_CID, received.sub(h.scidOffset, h.scidLength).toHex());
		var pnLength:Int = hp.remove(received, 0, h.pnOffset, h.end);
		Assert.equals(2, pnLength);
		var pn:Float = QuicPacketNumber.decode(QuicPacketNumber.readTruncated(received, h.pnOffset, pnLength), pnLength, QuicPacketNumber.NONE);
		Assert.equals(1.0, pn);
		var payloadAt:Int = h.pnOffset + pnLength;
		Assert.isTrue(key.open(received, 0, payloadAt, h.end - payloadAt, pn));
		var r:QuicReader = new QuicReader(received, payloadAt, h.end - QuicAead.TAG_LENGTH);
		var f:QuicFrame = new QuicFrame();
		Assert.equals(0, QuicFrameReader.read(r, f));
		Assert.equals(QuicFrameType.ACK, f.type);
		Assert.equals(0.0, f.largestAcknowledged);
		Assert.equals(1, f.ackRangeCount);
		Assert.isTrue(f.acknowledges(0));
		Assert.equals(0, QuicFrameReader.read(r, f));
		Assert.equals(QuicFrameType.CRYPTO, f.type);
		Assert.equals(90, f.dataLength);
		Assert.equals(0, r.remaining);
	}

	public function testAnAlteredInitialDoesNotOpen():Void {
		if (unsupported()) {
			return;
		}
		var secret:Bytes = QuicKeyMaterial.initialDirectionSecret(QuicKeyMaterial.initialSecret(QuicVersion.V1, Bytes.ofHex(DCID), 0, 8), false);
		var key:QuicPacketKey = QuicKeyMaterial.packetKey(AES_128_GCM_SHA256, QuicVersion.V1, secret);
		var hp:QuicHeaderProtection = QuicKeyMaterial.headerProtection(AES_128_GCM_SHA256, QuicVersion.V1, secret);
		// One byte of the header, one of the payload, one of the tag: each is
		// covered, and each must cost the packet.
		for (at in [5, 400, 1199]) {
			var received:Bytes = Bytes.ofHex(CLIENT_PACKET_V1);
			received.set(at, received.get(at) ^ 0x01);
			var h:QuicPacketHeader = new QuicPacketHeader();
			if (!h.parse(received, 0, received.length, 0)) {
				// A changed connection ID length makes no packet at all, which is as good.
				continue;
			}
			var pnLength:Int = hp.remove(received, 0, h.pnOffset, h.end);
			var payloadAt:Int = h.pnOffset + pnLength;
			Assert.isFalse(key.open(received, 0, payloadAt, h.end - payloadAt, 2), 'byte $at');
		}
	}

	// ------------------------------------------------------------- Retry

	public function testTheRetryIsRfc9001s():Void {
		if (unsupported()) {
			return;
		}
		retry(QuicVersion.V1, RETRY_V1);
	}

	public function testTheRetryIsRfc9369sForVersion2():Void {
		if (unsupported()) {
			return;
		}
		retry(QuicVersion.V2, RETRY_V2);
	}

	private function retry(version:Int, expected:String):Void {
		var odcid:Bytes = Bytes.ofHex(DCID);
		var scid:Bytes = Bytes.ofHex(SERVER_CID);
		var token:Bytes = Bytes.ofString("token");
		var packet:Bytes = Bytes.alloc(Std.int(expected.length / 2));
		var w:QuicWriter = new QuicWriter(packet);
		QuicRetry.write(w, version, odcid, 0, 0, scid, 0, 8, token, 0, token.length, odcid, 0, 8, 0x0f);
		Assert.isFalse(w.failed);
		Assert.equals(expected, packet.toHex());

		var received:Bytes = Bytes.ofHex(expected);
		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isTrue(h.parse(received, 0, received.length, 0));
		Assert.equals(QuicPacketType.RETRY, h.type);
		Assert.equals("token", received.getString(h.tokenOffset, h.tokenLength));
		Assert.isTrue(QuicRetry.verify(version, odcid, 0, 8, received, 0, received.length));
		// The tag answers this client's Initial, and no other.
		var otherCid:Bytes = Bytes.ofHex("8394c8f03e515709");
		Assert.isFalse(QuicRetry.verify(version, otherCid, 0, 8, received, 0, received.length));
		received.set(10, received.get(10) ^ 0x80);
		Assert.isFalse(QuicRetry.verify(version, odcid, 0, 8, received, 0, received.length));
	}

	// -------------------------------------------------- ChaCha20, 1-RTT

	public function testTheChaChaShortHeaderIsRfc9001s():Void {
		if (unsupported()) {
			return;
		}
		chachaShortHeader(QuicVersion.V1, "c6d98ff3441c3fe1b2182094f69caa2ed4b716b65488960a7a984979fb23e1c8", "e0459b3474bdd0e44a41c144",
			"25a282b9e82f06f21f488917a4fc8f1b73573685608597d0efcb076b0ab7a7a4", "1223504755036d556342ee9361d253421a826c9ecdf3c7148684b36b714881f9",
			"e0459b3474bdd0e46d417eb0", "655e5cd55c41f69080575d7999c25a5bfb", "aefefe7d03", "4cfe4189655e5cd55c41f69080575d7999c25a5bfb");
	}

	public function testTheChaChaShortHeaderIsRfc9369sForVersion2():Void {
		if (unsupported()) {
			return;
		}
		chachaShortHeader(QuicVersion.V2, "3bfcddd72bcf02541d7fa0dd1f5f9eeea817e09a6963a0e6c7df0f9a1bab90f2", "a6b5bc6ab7dafce30ffff5dd",
			"d659760d2ba434a226fd37b35c69e2da8211d10c4f12538787d65645d5d1b8e2", "c69374c49e3d2a9466fa689e49d476db5d0dfbc87d32ceeaa6343fd0ae4c7d88",
			"a6b5bc6ab7dafce328ff4a29", "0ae7b6b932bc27d786f4bc2bb20f2162ba", "97580e32bf", "5558b1c60ae7b6b932bc27d786f4bc2bb20f2162ba");
	}

	private function chachaShortHeader(version:Int, keyHex:String, ivHex:String, hpHex:String, kuHex:String, nonceHex:String, ciphertext:String,
			mask:String, expected:String):Void {
		var suite:QuicCipherSuite = CHACHA20_POLY1305_SHA256;
		var secret:Bytes = Bytes.ofHex(CHACHA_SECRET);
		Assert.equals(keyHex, QuicKeyMaterial.expandLabel(SHA256, secret, QuicVersion.keyLabel(version), null, 32).toHex());
		Assert.equals(ivHex, QuicKeyMaterial.expandLabel(SHA256, secret, QuicVersion.ivLabel(version), null, 12).toHex());
		Assert.equals(hpHex, QuicKeyMaterial.expandLabel(SHA256, secret, QuicVersion.hpLabel(version), null, 32).toHex());
		Assert.equals(kuHex, QuicKeyMaterial.nextSecret(suite, version, secret).toHex());

		var key:QuicPacketKey = QuicKeyMaterial.packetKey(suite, version, secret);
		var hp:QuicHeaderProtection = QuicKeyMaterial.headerProtection(suite, version, secret);
		var pn:Float = 654360564.0;
		Assert.equals(nonceHex, key.nonce(pn).toHex());

		var packet:Bytes = Bytes.alloc(21);
		var w:QuicWriter = new QuicWriter(packet);
		var pnOffset:Int = QuicPacketHeader.writeShort(w, packet, 0, 0, pn, 3, false);
		Assert.equals("4200bff4", packet.sub(0, w.position).toHex());
		var payloadOffset:Int = w.position;
		QuicFrameWriter.ping(w);
		key.seal(packet, 0, payloadOffset, 1, pn);
		Assert.equals(ciphertext, packet.sub(payloadOffset, 17).toHex());
		Assert.equals(mask, hp.mask(packet, pnOffset + 4).sub(0, 5).toHex());
		hp.apply(packet, 0, pnOffset, 3);
		Assert.equals(expected, packet.toHex());

		var received:Bytes = Bytes.ofHex(expected);
		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isTrue(h.parse(received, 0, received.length, 0));
		Assert.equals(QuicPacketType.ONE_RTT, h.type);
		var pnLength:Int = hp.remove(received, 0, h.pnOffset, h.end);
		Assert.equals(3, pnLength);
		Assert.equals(0, received.get(0) & 0x04, "key phase 0");
		var decoded:Float = QuicPacketNumber.decode(QuicPacketNumber.readTruncated(received, h.pnOffset, pnLength), pnLength, pn - 1);
		Assert.equals(pn, decoded);
		var payloadAt:Int = h.pnOffset + pnLength;
		Assert.isTrue(key.open(received, 0, payloadAt, h.end - payloadAt, decoded));
		Assert.equals(QuicFrameType.PING, received.get(payloadAt));
	}

	public function testEveryCipherSuiteSealsAndOpens():Void {
		if (unsupported()) {
			return;
		}
		var secret:Bytes = Bytes.ofHex(CHACHA_SECRET + CHACHA_SECRET.substr(0, 32));
		var suites:Array<QuicCipherSuite> = [AES_128_GCM_SHA256, AES_256_GCM_SHA384, CHACHA20_POLY1305_SHA256];
		for (suite in suites) {
			var s:Bytes = secret.sub(0, suite.hash.length);
			var key:QuicPacketKey = QuicKeyMaterial.packetKey(suite, QuicVersion.V1, s);
			var hp:QuicHeaderProtection = QuicKeyMaterial.headerProtection(suite, QuicVersion.V1, s);
			var packet:Bytes = Bytes.alloc(64);
			var w:QuicWriter = new QuicWriter(packet);
			var pnOffset:Int = QuicPacketHeader.writeShort(w, packet, 0, 0, 7.0, 1, true);
			var payloadOffset:Int = w.position;
			QuicFrameWriter.ping(w);
			QuicFrameWriter.padding(w, 20);
			var payloadLength:Int = w.position - payloadOffset;
			key.seal(packet, 0, payloadOffset, payloadLength, 7.0);
			hp.apply(packet, 0, pnOffset, 1);
			var end:Int = payloadOffset + payloadLength + QuicAead.TAG_LENGTH;

			Assert.equals(1, hp.remove(packet, 0, pnOffset, end), '$suite');
			Assert.equals(0x44, packet.get(0), 'key phase kept under $suite');
			Assert.isTrue(key.open(packet, 0, payloadOffset, end - payloadOffset, 7.0), '$suite');
			Assert.equals(QuicFrameType.PING, packet.get(payloadOffset));
			// Under the wrong packet number the nonce differs, and nothing opens.
			key.seal(packet, 0, payloadOffset, payloadLength, 8.0);
			Assert.isFalse(key.open(packet, 0, payloadOffset, end - payloadOffset, 9.0), '$suite');
			key.dispose();
			hp.dispose();
		}
	}

	public function testAPacketTooShortToSampleIsDropped():Void {
		if (unsupported()) {
			return;
		}
		var hp:QuicHeaderProtection = new QuicHeaderProtection(AES_128_GCM_SHA256, Bytes.alloc(16));
		// The sample needs 4 + 16 bytes from where the packet number starts.
		Assert.equals(0, hp.remove(Bytes.alloc(20), 0, 1, 20));
		Assert.notEquals(0, hp.remove(Bytes.alloc(21), 0, 1, 21));
	}
}
