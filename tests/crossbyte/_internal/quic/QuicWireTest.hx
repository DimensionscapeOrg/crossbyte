package crossbyte._internal.quic;

import haxe.io.Bytes;
import utest.Assert;

/**
	QUIC's wire format with no cryptography: variable-length integers,
	packet numbers, headers and every frame, against RFC 9000's own examples
	where it gives them.

	Pure byte work, so it means the same thing on every target, the
	interpreter and the browser included; QUIC's 62-bit integers are `Float`
	there as everywhere, and the cases at and past 2^31 are the ones that
	would wrap on a 32-bit `Int`.
**/
class QuicWireTest extends utest.Test {
	static inline var ENCODING:Int = QuicTransportError.FRAME_ENCODING_ERROR;

	// ------------------------------------------------------- integers

	public function testVariableLengthIntegersAreRfc9000s():Void {
		// RFC 9000 Appendix A.1.
		Assert.equals(151288809941952652.0, readVarint("c2197c5eff14e88c"));
		Assert.equals(494878333.0, readVarint("9d7f3e7d"));
		Assert.equals(15293.0, readVarint("7bbd"));
		Assert.equals(37.0, readVarint("25"));
		// Not the shortest encoding, and still 37.
		Assert.equals(37.0, readVarint("4025"));

		Assert.equals("9d7f3e7d", writeVarint(494878333.0));
		Assert.equals("7bbd", writeVarint(15293.0));
		Assert.equals("25", writeVarint(37.0));
	}

	public function testIntegersPast32BitsRoundTripExactly():Void {
		for (value in [0.0, 63.0, 64.0, 16383.0, 16384.0, 1073741823.0, 1073741824.0, 2147483647.0, 2147483648.0, 4294967295.0, 4294967296.0,
			4294967297.0, 1099511627776.0, 9007199254740991.0]) {
			var hex:String = writeVarint(value);
			Assert.equals(value, readVarint(hex), hex);
			Assert.equals(QuicWriter.varintSize(value) * 2, hex.length, hex);
		}
		Assert.equals("c000000080000000", writeVarint(2147483648.0));
		Assert.equals("c000000100000000", writeVarint(4294967296.0));
	}

	public function testAVarintTooLargeForAnIntFailsItsRead():Void {
		var r:QuicReader = new QuicReader(Bytes.ofHex("c000000080000000"));
		Assert.equals(0, r.varintInt());
		Assert.isTrue(r.failed);

		r = new QuicReader(Bytes.ofHex("c00000007fffffff"));
		Assert.equals(2147483647, r.varintInt());
		Assert.isFalse(r.failed);
	}

	public function testReadsPastTheEndFailWithoutThrowing():Void {
		var r:QuicReader = new QuicReader(Bytes.ofHex("c0000000"));
		Assert.equals(0.0, r.varint());
		Assert.isTrue(r.failed);
		Assert.equals(0, r.u8());

		r = new QuicReader(Bytes.ofHex("0102"));
		Assert.equals(0x0102, r.u16());
		Assert.isFalse(r.failed);
		r.u8();
		Assert.isTrue(r.failed);
	}

	public function testWritesThatDoNotFitWriteNothing():Void {
		var w:QuicWriter = new QuicWriter(Bytes.alloc(3));
		w.varint(1073741824.0);
		Assert.isTrue(w.failed);
		Assert.equals(0, w.position);

		w = new QuicWriter(Bytes.alloc(8));
		w.varint(QuicReader.VARINT_BOUND);
		Assert.isTrue(w.failed);
		w = new QuicWriter(Bytes.alloc(8));
		w.varint(-1.0);
		Assert.isTrue(w.failed);

		w = new QuicWriter(Bytes.alloc(2));
		w.varintSized(16384.0, 2);
		Assert.isTrue(w.failed, "16384 needs four bytes");
		w = new QuicWriter(Bytes.alloc(4));
		w.varintSized(37.0, 4);
		Assert.equals("80000025", w.bytes.toHex());
	}

	// --------------------------------------------------- packet numbers

	public function testPacketNumbersAreSentAsRfc9000Says():Void {
		// Appendix A.2: 0xac5c02 with 0xabe8b3 acknowledged needs 16 bits.
		Assert.equals(2, QuicPacketNumber.encodedLength(11295746.0, 11266227.0));
		Assert.equals(1, QuicPacketNumber.encodedLength(0.0, QuicPacketNumber.NONE));
		Assert.equals(1, QuicPacketNumber.encodedLength(228.0, 100.0));
		Assert.equals(2, QuicPacketNumber.encodedLength(229.0, 100.0));
		Assert.equals(4, QuicPacketNumber.encodedLength(4294967296.0 * 3, 0.0));
	}

	public function testPacketNumbersAreRecoveredAsRfc9000Says():Void {
		// Appendix A.3: 0x9b32 after 0xa82f30ea is 0xa82f9b32.
		Assert.equals(2821692210.0, QuicPacketNumber.decode(39730.0, 2, 2821665002.0));
		// Either side of the largest received, and across a wrap of the window.
		Assert.equals(255.0, QuicPacketNumber.decode(255.0, 1, 250.0));
		Assert.equals(256.0, QuicPacketNumber.decode(0.0, 1, 250.0));
		Assert.equals(200.0, QuicPacketNumber.decode(200.0, 1, 250.0));
		Assert.equals(0.0, QuicPacketNumber.decode(0.0, 4, QuicPacketNumber.NONE));
	}

	public function testPacketNumbersRoundTripAcrossThe32BitLine():Void {
		var bytes:Bytes = Bytes.alloc(4);
		var largest:Float = 4294967290.0;
		for (step in 1...12) {
			var pn:Float = largest + step;
			var length:Int = QuicPacketNumber.encodedLength(pn, largest);
			QuicPacketNumber.write(bytes, 0, pn, length);
			Assert.equals(pn, QuicPacketNumber.decode(QuicPacketNumber.readTruncated(bytes, 0, length), length, largest));
		}
	}

	// ----------------------------------------------------------- headers

	public function testALongHeaderIsReadInPlace():Void {
		var packet:Bytes = Bytes.alloc(1200);
		var w:QuicWriter = new QuicWriter(packet);
		var dcid:Bytes = Bytes.ofHex("8394c8f03e515708");
		var scid:Bytes = Bytes.ofHex("f067a5502a4262b5");
		var token:Bytes = Bytes.ofHex("aabbcc");
		var pnOffset:Int = QuicPacketHeader.writeLong(w, QuicVersion.V1, INITIAL, dcid, 0, 8, scid, 0, 8, token, 0, 3, 5.0, 2, 2);
		QuicPacketHeader.finishLong(w, pnOffset, 2, 1200);
		Assert.isFalse(w.failed);

		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isTrue(h.parse(packet, 0, 1200, 8));
		Assert.equals(QuicPacketType.INITIAL, h.type);
		Assert.isTrue(h.isLong);
		Assert.equals(QuicVersion.V1, h.version);
		Assert.isTrue(h.dcidEquals(packet, dcid, 0, 8));
		Assert.equals("f067a5502a4262b5", packet.sub(h.scidOffset, h.scidLength).toHex());
		Assert.equals("aabbcc", packet.sub(h.tokenOffset, h.tokenLength).toHex());
		Assert.equals(pnOffset, h.pnOffset);
		Assert.equals(1200, h.end);
	}

	public function testCoalescedPacketsEachEndWhereTheNextStarts():Void {
		var datagram:Bytes = Bytes.alloc(200);
		var w:QuicWriter = new QuicWriter(datagram);
		var cid:Bytes = Bytes.ofHex("01020304");
		var first:Int = QuicPacketHeader.writeLong(w, QuicVersion.V2, INITIAL, cid, 0, 4, cid, 0, 4, null, 0, 0, 0.0, 1, 2);
		w.zeros(40);
		QuicPacketHeader.finishLong(w, first, 2, w.position);
		var secondStart:Int = w.position;
		var second:Int = QuicPacketHeader.writeLong(w, QuicVersion.V2, HANDSHAKE, cid, 0, 4, cid, 0, 4, null, 0, 0, 0.0, 1, 2);
		w.zeros(40);
		QuicPacketHeader.finishLong(w, second, 2, w.position);
		var thirdStart:Int = w.position;
		QuicPacketHeader.writeShort(w, cid, 0, 4, 9.0, 1, false);
		w.zeros(30);
		var end:Int = w.position;

		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isTrue(h.parse(datagram, 0, end, 4));
		Assert.equals(QuicPacketType.INITIAL, h.type);
		Assert.equals(secondStart, h.end);
		Assert.isTrue(h.parse(datagram, h.end, end, 4));
		Assert.equals(QuicPacketType.HANDSHAKE, h.type);
		Assert.equals(QuicVersion.V2, h.version);
		Assert.equals(thirdStart, h.end);
		Assert.isTrue(h.parse(datagram, h.end, end, 4));
		Assert.equals(QuicPacketType.ONE_RTT, h.type);
		Assert.isFalse(h.isLong);
		Assert.isTrue(h.dcidEquals(datagram, cid, 0, 4));
		Assert.equals(end, h.end);
	}

	public function testTheTypeBitsDifferByVersion():Void {
		for (version in [QuicVersion.V1, QuicVersion.V2]) {
			var types:Array<QuicPacketType> = [INITIAL, ZERO_RTT, HANDSHAKE, RETRY];
			for (type in types) {
				Assert.equals(type, QuicVersion.packetType(version, QuicVersion.typeBits(version, type)));
			}
		}
		Assert.equals(0, QuicVersion.typeBits(QuicVersion.V1, INITIAL));
		Assert.equals(1, QuicVersion.typeBits(QuicVersion.V2, INITIAL));
		Assert.equals(0, QuicVersion.typeBits(QuicVersion.V2, RETRY));
	}

	public function testVersionNegotiationIsWrittenAndRead():Void {
		var datagram:Bytes = Bytes.alloc(64);
		var w:QuicWriter = new QuicWriter(datagram);
		var a:Bytes = Bytes.ofHex("0a0b0c");
		var b:Bytes = Bytes.ofHex("01020304050607");
		QuicPacketHeader.writeVersionNegotiation(w, a, 0, 3, b, 0, 7, [QuicVersion.V2, QuicVersion.V1, 0x1a2a3a4a], 0x55);
		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isTrue(h.parse(datagram, 0, w.position, 0));
		Assert.equals(QuicPacketType.VERSION_NEGOTIATION, h.type);
		Assert.equals(3, h.versionsCount);
		var r:QuicReader = new QuicReader(datagram, h.versionsOffset, w.position);
		Assert.equals(QuicVersion.V2, r.u32());
		Assert.equals(QuicVersion.V1, r.u32());
		Assert.isTrue(QuicVersion.isReserved(r.u32()));
		Assert.equals("0a0b0c", datagram.sub(h.dcidOffset, h.dcidLength).toHex());
	}

	public function testAnUnknownVersionKeepsItsLongConnectionIds():Void {
		// RFC 8999 lets another version's connection IDs run to 255 bytes,
		// and the server echoes them in Version Negotiation.
		var datagram:Bytes = Bytes.alloc(1200);
		datagram.set(0, 0xc0);
		datagram.setInt32(1, 0x1a2a3a4a);
		datagram.set(5, 40);
		datagram.set(46, 30);
		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isTrue(h.parse(datagram, 0, 1200, 0));
		Assert.equals(QuicPacketType.UNSUPPORTED_VERSION, h.type);
		Assert.equals(40, h.dcidLength);
		Assert.equals(30, h.scidLength);

		// The same in version 1 breaks its rules, and is dropped.
		datagram.set(1, 0);
		datagram.set(2, 0);
		datagram.set(3, 0);
		datagram.set(4, 1);
		Assert.isFalse(h.parse(datagram, 0, 1200, 0));
	}

	public function testMalformedHeadersAreDroppedNotThrown():Void {
		var h:QuicPacketHeader = new QuicPacketHeader();
		Assert.isFalse(h.parse(Bytes.alloc(0), 0, 0, 8), "empty");
		// The fixed bit clear.
		Assert.isFalse(h.parse(Bytes.ofHex("0011223344556677889900"), 0, 11, 8), "short, fixed bit clear");
		// A short header with no room for a packet number after its connection ID.
		Assert.isFalse(h.parse(Bytes.ofHex("40112233445566778899"), 0, 9, 8), "short, cut off");
		// A Length that runs past the datagram.
		var packet:Bytes = Bytes.alloc(100);
		var w:QuicWriter = new QuicWriter(packet);
		var pnOffset:Int = QuicPacketHeader.writeLong(w, QuicVersion.V1, HANDSHAKE, packet, 0, 0, packet, 0, 0, null, 0, 0, 0.0, 1, 2);
		QuicPacketHeader.finishLong(w, pnOffset, 2, 101);
		Assert.isFalse(h.parse(packet, 0, 100, 0), "length past the end");
		// Every truncation of a good long header.
		QuicPacketHeader.finishLong(w, pnOffset, 2, 100);
		Assert.isTrue(h.parse(packet, 0, 100, 0));
		for (cut in 0...pnOffset) {
			Assert.isFalse(h.parse(packet, 0, cut, 0), 'cut at $cut');
		}
	}

	// ------------------------------------------------------------ frames

	public function testEveryFrameRoundTrips():Void {
		var payload:Bytes = Bytes.alloc(512);
		var w:QuicWriter = new QuicWriter(payload);
		var data:Bytes = Bytes.ofString("hello");
		var cid:Bytes = Bytes.ofHex("0102030405060708");
		var token:Bytes = Bytes.ofHex("00112233445566778899aabbccddeeff");
		var big:Float = 4294967296.0 * 5 + 3;

		QuicFrameWriter.padding(w, 3);
		QuicFrameWriter.ping(w);
		QuicFrameWriter.ack(w, [100.0, 95.0, 90.0, 90.0, 10.0, 0.0], 3, 25.0, true, 1.0, 2.0, 3.0);
		QuicFrameWriter.resetStream(w, 4.0, 268.0, big);
		QuicFrameWriter.stopSending(w, 8.0, 0x101);
		QuicFrameWriter.crypto(w, 1000.0, data, 0, 5);
		QuicFrameWriter.newToken(w, token, 0, 16);
		QuicFrameWriter.stream(w, 0.0, big, data, 1, 3, true, true);
		QuicFrameWriter.maxData(w, big);
		QuicFrameWriter.maxStreamData(w, 3.0, 65536.0);
		QuicFrameWriter.maxStreams(w, false, 100.0);
		QuicFrameWriter.dataBlocked(w, 1.0);
		QuicFrameWriter.streamDataBlocked(w, 7.0, 2.0);
		QuicFrameWriter.streamsBlocked(w, true, 3.0);
		QuicFrameWriter.newConnectionId(w, 2.0, 1.0, cid, 0, 8, token, 0);
		QuicFrameWriter.retireConnectionId(w, 1.0);
		QuicFrameWriter.path(w, false, cid, 0);
		QuicFrameWriter.path(w, true, cid, 0);
		QuicFrameWriter.connectionClose(w, false, 0x0a, 0x08, Bytes.ofString("why"), 0, 3);
		QuicFrameWriter.connectionClose(w, true, 0x0101, 0, null, 0, 0);
		QuicFrameWriter.handshakeDone(w);
		QuicFrameWriter.datagram(w, data, 0, 5, true);
		QuicFrameWriter.stream(w, 12.0, 0.0, data, 0, 5, false, false);
		Assert.isFalse(w.failed);

		var r:QuicReader = new QuicReader(payload, 0, w.position);
		var f:QuicFrame = new QuicFrame();
		next(r, f, QuicFrameType.PADDING);
		Assert.equals(3, r.position, "a run of PADDING is one frame");
		next(r, f, QuicFrameType.PING);
		next(r, f, QuicFrameType.ACK);
		Assert.equals(100.0, f.largestAcknowledged);
		Assert.equals(25.0, f.ackDelay);
		Assert.equals(3, f.ackRangeCount);
		Assert.equals("100,95,90,90,10,0", f.ackRanges.slice(0, 6).join(","));
		Assert.isTrue(f.ecn);
		Assert.equals(3.0, f.ecnCe);
		Assert.isTrue(f.acknowledges(97));
		Assert.isFalse(f.acknowledges(94));
		Assert.isTrue(f.acknowledges(90));
		Assert.isFalse(f.acknowledges(11));
		Assert.isTrue(f.acknowledges(0));
		next(r, f, QuicFrameType.RESET_STREAM);
		Assert.equals(4.0, f.streamId);
		Assert.equals(268.0, f.errorCode);
		Assert.equals(big, f.finalSize);
		next(r, f, QuicFrameType.STOP_SENDING);
		Assert.equals(0x101 * 1.0, f.errorCode);
		next(r, f, QuicFrameType.CRYPTO);
		Assert.equals(1000.0, f.offset);
		Assert.equals("hello", payload.getString(f.dataOffset, f.dataLength));
		next(r, f, QuicFrameType.NEW_TOKEN);
		Assert.equals(token.toHex(), payload.sub(f.dataOffset, f.dataLength).toHex());
		next(r, f, QuicFrameType.STREAM);
		Assert.equals(0.0, f.streamId);
		Assert.equals(big, f.offset);
		Assert.isTrue(f.fin);
		Assert.equals("ell", payload.getString(f.dataOffset, f.dataLength));
		next(r, f, QuicFrameType.MAX_DATA);
		Assert.equals(big, f.maximum);
		next(r, f, QuicFrameType.MAX_STREAM_DATA);
		Assert.equals(65536.0, f.maximum);
		next(r, f, QuicFrameType.MAX_STREAMS);
		Assert.isFalse(f.bidirectional);
		Assert.equals(100.0, f.maximum);
		next(r, f, QuicFrameType.DATA_BLOCKED);
		next(r, f, QuicFrameType.STREAM_DATA_BLOCKED);
		Assert.equals(7.0, f.streamId);
		next(r, f, QuicFrameType.STREAMS_BLOCKED);
		Assert.isTrue(f.bidirectional);
		next(r, f, QuicFrameType.NEW_CONNECTION_ID);
		Assert.equals(2.0, f.sequence);
		Assert.equals(1.0, f.retirePriorTo);
		Assert.equals(cid.toHex(), payload.sub(f.cidOffset, f.cidLength).toHex());
		Assert.equals(token.toHex(), payload.sub(f.resetTokenOffset, 16).toHex());
		next(r, f, QuicFrameType.RETIRE_CONNECTION_ID);
		next(r, f, QuicFrameType.PATH_CHALLENGE);
		Assert.equals(cid.toHex(), payload.sub(f.dataOffset, 8).toHex());
		next(r, f, QuicFrameType.PATH_RESPONSE);
		next(r, f, QuicFrameType.CONNECTION_CLOSE);
		Assert.isFalse(f.application);
		Assert.equals(10.0, f.errorCode);
		Assert.equals(8.0, f.frameType);
		Assert.equals("why", payload.getString(f.dataOffset, f.dataLength));
		next(r, f, QuicFrameType.CONNECTION_CLOSE);
		Assert.isTrue(f.application);
		Assert.equals(0, f.dataLength);
		next(r, f, QuicFrameType.HANDSHAKE_DONE);
		next(r, f, QuicFrameType.DATAGRAM);
		Assert.equals("hello", payload.getString(f.dataOffset, f.dataLength));
		next(r, f, QuicFrameType.STREAM);
		Assert.equals(12.0, f.streamId);
		Assert.isFalse(f.fin);
		Assert.equals("hello", payload.getString(f.dataOffset, f.dataLength), "a STREAM with no length runs to the end");
		Assert.equals(0, r.remaining);
	}

	public function testTheSizeFunctionsCountWhatIsWritten():Void {
		var ranges:Array<Float> = [5000000000.0, 4999999000.0, 70.0, 2.0];
		var w:QuicWriter = new QuicWriter(Bytes.alloc(64));
		QuicFrameWriter.ack(w, ranges, 2, 300.0);
		Assert.equals(w.position, QuicFrameWriter.ackSize(ranges, 2, 300.0));

		for (offset in [0.0, 1.0, 70000.0, 4294967296.0]) {
			w = new QuicWriter(Bytes.alloc(64));
			QuicFrameWriter.stream(w, 1234.0, offset, Bytes.alloc(9), 0, 9, false, true);
			Assert.equals(w.position - 9, QuicFrameWriter.streamHeaderSize(1234.0, offset, 9, true));
			w = new QuicWriter(Bytes.alloc(64));
			QuicFrameWriter.crypto(w, offset, Bytes.alloc(9), 0, 9);
			Assert.equals(w.position - 9, QuicFrameWriter.cryptoHeaderSize(offset, 9));
		}
	}

	public function testMalformedFramesAreEncodingErrors():Void {
		var cases:Array<Array<String>> = [
			["1f", "an unknown type"],
			["0201000005", "a first range past the largest"],
			["020a000100000a00", "a gap below zero"],
			["0205007fff00", "more ranges than the packet holds"],
			["1801000108", "a connection ID cut off"],
			["180100000102030405060708090a0b0c0d0e0f10", "a zero-length connection ID"],
			["18020115" + "0102030405060708091011121314151617181920" + "21" + "00112233445566778899aabbccddeeff", "a 21-byte connection ID"],
			["1801020401020304" + "00112233445566778899aabbccddeeff", "retire prior to past the sequence"],
			["0700", "an empty NEW_TOKEN"],
			["12d100000000000000", "MAX_STREAMS past 2^60"],
			["0e00ffffffffffffffff0568656c6c6f", "a STREAM offset past 2^62"],
			["0640ff01", "a CRYPTO length past the packet"],
			["1c0a0005776879", "a reason past the packet"],
			["1a01020304", "a PATH_CHALLENGE cut off"],
		];
		var f:QuicFrame = new QuicFrame();
		for (c in cases) {
			var r:QuicReader = new QuicReader(Bytes.ofHex(c[0]));
			Assert.equals(ENCODING, QuicFrameReader.read(r, f), c[1]);
		}
	}

	public function testEveryTruncationOfEveryFrameIsAnErrorNotAThrow():Void {
		var payload:Bytes = Bytes.alloc(256);
		var w:QuicWriter = new QuicWriter(payload);
		var starts:Array<Int> = [];
		var data:Bytes = Bytes.ofString("abc");
		starts.push(w.position);
		QuicFrameWriter.ack(w, [100.0, 95.0, 90.0, 90.0], 2, 25.0, true, 1.0, 2.0, 3.0);
		starts.push(w.position);
		QuicFrameWriter.resetStream(w, 4.0, 1.0, 70000.0);
		starts.push(w.position);
		QuicFrameWriter.crypto(w, 1000.0, data, 0, 3);
		starts.push(w.position);
		QuicFrameWriter.stream(w, 4.0, 70000.0, data, 0, 3, true, true);
		starts.push(w.position);
		QuicFrameWriter.newConnectionId(w, 2.0, 1.0, payload, 0, 8, payload, 0);
		starts.push(w.position);
		QuicFrameWriter.connectionClose(w, false, 1.0, 6.0, data, 0, 3);
		starts.push(w.position);
		QuicFrameWriter.datagram(w, data, 0, 3, true);
		starts.push(w.position);

		var f:QuicFrame = new QuicFrame();
		for (i in 0...starts.length - 1) {
			var start:Int = starts[i];
			var end:Int = starts[i + 1];
			var whole:QuicReader = new QuicReader(payload, start, end);
			Assert.equals(0, QuicFrameReader.read(whole, f), 'frame $i whole');
			Assert.equals(end, whole.position, 'frame $i ends where it should');
			for (cut in start...end) {
				var r:QuicReader = new QuicReader(payload, start, cut);
				Assert.equals(ENCODING, QuicFrameReader.read(r, f), 'frame $i cut at ${cut - start}');
			}
		}
	}

	public function testRandomBytesNeverThrow():Void {
		// Whatever arrives, the parsers answer: a packet or not, a frame or an
		// error. A throw would let anyone end a connection, or a server's
		// receive loop, by sending noise.
		var seed:Int = 12345;
		var h:QuicPacketHeader = new QuicPacketHeader();
		var f:QuicFrame = new QuicFrame();
		var bytes:Bytes = Bytes.alloc(64);
		for (round in 0...3000) {
			var length:Int = 1 + round % 64;
			for (i in 0...length) {
				seed = (seed * 1103515245 + 12345) & 0x7fffffff;
				bytes.set(i, (seed >>> 16) & 0xff);
			}
			// Bias the first byte towards the long header forms and known types.
			if (round % 3 == 0) {
				bytes.set(0, 0xc0 | (bytes.get(0) & 0x3f));
				bytes.set(1, 0);
				bytes.set(2, 0);
				bytes.set(3, 0);
				bytes.set(4, 1);
			}
			h.parse(bytes, 0, length, 8);
			var r:QuicReader = new QuicReader(bytes, 0, length);
			var frames:Int = 0;
			while (r.remaining > 0 && frames < 100) {
				if (QuicFrameReader.read(r, f) != 0) {
					break;
				}
				frames++;
			}
		}
		Assert.pass();
	}

	public function testFramesArePermittedWhereRfc9000Permits():Void {
		Assert.isTrue(QuicFrameType.allowedIn(QuicFrameType.CRYPTO, INITIAL));
		Assert.isTrue(QuicFrameType.allowedIn(QuicFrameType.ACK, HANDSHAKE));
		Assert.isFalse(QuicFrameType.allowedIn(QuicFrameType.STREAM, INITIAL));
		Assert.isTrue(QuicFrameType.allowedIn(QuicFrameType.CONNECTION_CLOSE, INITIAL));
		Assert.isFalse(QuicFrameType.allowedIn(QuicFrameType.CONNECTION_CLOSE, INITIAL, true), "only the transport's close before the handshake ends");
		Assert.isTrue(QuicFrameType.allowedIn(QuicFrameType.STREAM, ZERO_RTT));
		Assert.isFalse(QuicFrameType.allowedIn(QuicFrameType.ACK, ZERO_RTT));
		Assert.isFalse(QuicFrameType.allowedIn(QuicFrameType.HANDSHAKE_DONE, ZERO_RTT));
		Assert.isTrue(QuicFrameType.allowedIn(QuicFrameType.RETIRE_CONNECTION_ID, ZERO_RTT));
		Assert.isTrue(QuicFrameType.allowedIn(QuicFrameType.HANDSHAKE_DONE, ONE_RTT));
		Assert.isFalse(QuicFrameType.isAckEliciting(QuicFrameType.ACK));
		Assert.isFalse(QuicFrameType.isAckEliciting(QuicFrameType.PADDING));
		Assert.isFalse(QuicFrameType.isAckEliciting(QuicFrameType.CONNECTION_CLOSE));
		Assert.isTrue(QuicFrameType.isAckEliciting(QuicFrameType.PING));
	}

	// ------------------------------------------------------------ helpers

	private static function next(r:QuicReader, f:QuicFrame, type:Int):Void {
		Assert.equals(0, QuicFrameReader.read(r, f));
		Assert.equals(type, f.type);
	}

	private static function readVarint(hex:String):Float {
		var r:QuicReader = new QuicReader(Bytes.ofHex(hex));
		var value:Float = r.varint();
		Assert.isFalse(r.failed, hex);
		Assert.equals(0, r.remaining, hex);
		return value;
	}

	private static function writeVarint(value:Float):String {
		var w:QuicWriter = new QuicWriter(Bytes.alloc(8));
		w.varint(value);
		Assert.isFalse(w.failed);
		return w.bytes.sub(0, w.position).toHex();
	}
}
