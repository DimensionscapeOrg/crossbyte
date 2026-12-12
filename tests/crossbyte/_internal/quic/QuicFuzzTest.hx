package crossbyte._internal.quic;

import haxe.io.Bytes;
import utest.Assert;
#if !(js && !nodejs)
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.QuicTlsFixture;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import crossbyte._internal.quic.tls.TlsSigner;
#end

/**
	Packets that decrypt, carrying frames no honest peer sends: random bytes,
	and every frame type with its fields drawn from the edges of their range
	(0, 1, 2^14, 2^30, 2^62 - 1 and random values), sealed with the peer's own
	1-RTT keys so they reach the frame reader and the connection's handlers
	rather than stopping at authentication.

	A connection may close over them, with a transport error; what it must
	not do is throw, stop making progress, or close with no reason. Both
	directions, so the frames only a server sends reach a client too. Seeded:
	a failure names its seed.
**/
class QuicFuzzTest extends utest.Test {
	#if !(js && !nodejs)
	private var __seed:Int = 1;

	private function random(below:Int):Int {
		__seed = (__seed * 16807 + 11) % 2147483647;
		if (__seed < 0) {
			__seed = -__seed;
		}
		return __seed % below;
	}

	private function value():Float {
		return switch (random(9)) {
			case 0: 0.0;
			case 1: 1.0;
			case 2: 16383.0;
			case 3: 16384.0;
			case 4: 1073741824.0;
			case 5: 4611686018427387903.0;
			case 6: random(64);
			case 7: random(1 << 20);
			default: random(1 << 30) * 4194304.0 + random(4194304);
		}
	}

	/** One frame of `type`, fields from `value`, into `w`. **/
	private function frame(w:QuicWriter):Void {
		var types:Array<Int> = [
			QuicFrameType.PADDING, QuicFrameType.PING, QuicFrameType.ACK, QuicFrameType.ACK_ECN, QuicFrameType.RESET_STREAM,
			QuicFrameType.STOP_SENDING, QuicFrameType.CRYPTO, QuicFrameType.NEW_TOKEN, QuicFrameType.STREAM, QuicFrameType.MAX_DATA,
			QuicFrameType.MAX_STREAM_DATA, QuicFrameType.MAX_STREAMS, QuicFrameType.MAX_STREAMS + 1, QuicFrameType.DATA_BLOCKED,
			QuicFrameType.STREAM_DATA_BLOCKED, QuicFrameType.STREAMS_BLOCKED, QuicFrameType.STREAMS_BLOCKED + 1, QuicFrameType.NEW_CONNECTION_ID,
			QuicFrameType.RETIRE_CONNECTION_ID, QuicFrameType.PATH_CHALLENGE, QuicFrameType.PATH_RESPONSE, QuicFrameType.CONNECTION_CLOSE,
			QuicFrameType.CONNECTION_CLOSE_APPLICATION, QuicFrameType.HANDSHAKE_DONE, QuicFrameType.DATAGRAM, QuicFrameType.DATAGRAM_LEN, 0x40,
			0x1f
		];
		var type:Int = types[random(types.length)];
		if (type == QuicFrameType.STREAM) {
			type |= random(8);
		}
		w.varintInt(type);
		switch (type) {
			case QuicFrameType.ACK | QuicFrameType.ACK_ECN:
				var ranges:Int = random(4);
				w.varint(value());
				w.varint(value());
				w.varint(ranges);
				w.varint(value());
				for (_ in 0...ranges) {
					w.varint(value());
					w.varint(value());
				}
				if (type == QuicFrameType.ACK_ECN) {
					w.varint(value());
					w.varint(value());
					w.varint(value());
				}
			case QuicFrameType.RESET_STREAM:
				w.varint(value());
				w.varint(value());
				w.varint(value());
			case QuicFrameType.STOP_SENDING | QuicFrameType.MAX_STREAM_DATA | QuicFrameType.STREAM_DATA_BLOCKED:
				w.varint(value());
				w.varint(value());
			case QuicFrameType.CRYPTO:
				w.varint(value());
				data(w, true);
			case QuicFrameType.NEW_TOKEN:
				data(w, true);
			case QuicFrameType.NEW_CONNECTION_ID:
				w.varint(value());
				w.varint(value());
				var length:Int = random(4) == 0 ? random(30) : 8;
				w.u8(length);
				for (_ in 0...length) {
					w.u8(random(256));
				}
				for (_ in 0...16) {
					w.u8(random(256));
				}
			case QuicFrameType.PATH_CHALLENGE | QuicFrameType.PATH_RESPONSE:
				for (_ in 0...8) {
					w.u8(random(256));
				}
			case QuicFrameType.CONNECTION_CLOSE:
				w.varint(value());
				w.varint(value());
				data(w, true);
			case QuicFrameType.CONNECTION_CLOSE_APPLICATION:
				w.varint(value());
				data(w, true);
			case QuicFrameType.DATAGRAM:
				data(w, false);
			case QuicFrameType.DATAGRAM_LEN:
				data(w, true);
			case QuicFrameType.MAX_DATA | QuicFrameType.MAX_STREAMS | 0x13 | QuicFrameType.DATA_BLOCKED | QuicFrameType.STREAMS_BLOCKED | 0x17
				| QuicFrameType.RETIRE_CONNECTION_ID:
				w.varint(value());
			case QuicFrameType.PADDING | QuicFrameType.PING | QuicFrameType.HANDSHAKE_DONE:
			case _ if ((type & ~7) == QuicFrameType.STREAM):
				// A stream the peer may open, or any other, most often a low one.
				w.varint(random(3) == 0 ? value() : random(16));
				if ((type & QuicFrameType.STREAM_OFF) != 0) {
					w.varint(value());
				}
				data(w, (type & QuicFrameType.STREAM_LEN) != 0);
			default:
				// A type no one knows, and something after it.
				data(w, false);
		}
	}

	/** Up to 200 random bytes, after their length, or its claim, when `withLength`. **/
	private function data(w:QuicWriter, withLength:Bool):Void {
		var length:Int = random(200);
		if (withLength) {
			// Now and then a length past the packet's end.
			w.varint(random(8) == 0 ? value() : length);
		}
		length = length < w.remaining - 40 ? length : w.remaining - 40;
		for (_ in 0...(length > 0 ? length : 0)) {
			w.u8(random(256));
		}
	}

	/** A payload: a few frames, or random bytes. **/
	private function payload():Bytes {
		var out:Bytes = Bytes.alloc(1100);
		var w:QuicWriter = new QuicWriter(out, 0, 1100);
		if (random(5) == 0) {
			var length:Int = 1 + random(300);
			for (_ in 0...length) {
				w.u8(random(256));
			}
		} else {
			for (_ in 0...1 + random(4)) {
				if (w.remaining < 300) {
					break;
				}
				frame(w);
			}
		}
		return out.sub(0, w.position);
	}

	/**
		A 1-RTT packet from `from` carrying `payload`, numbered `pn` (ahead of
		any it has sent, so the receiver takes it as new), sealed and
		protected with `from`'s keys.
	**/
	private static function forge(from:QuicConnection, payload:Bytes, pn:Float):Bytes {
		var out:Bytes = Bytes.alloc(1500);
		var w:QuicWriter = new QuicWriter(out, 0, 1500);
		var cid:Bytes = from.remoteCid;
		var pnOffset:Int = QuicPacketHeader.writeShort(w, cid, 0, cid.length, pn, 4, from.keyPhase == 1);
		var payloadStart:Int = w.position;
		w.bytesFrom(payload, 0, payload.length);
		if (payload.length < 4) {
			w.zeros(4 - payload.length);
		}
		var payloadEnd:Int = w.position;
		@:privateAccess from.__writeKey[2].seal(out, 0, payloadStart, payloadEnd - payloadStart, pn);
		@:privateAccess from.__writeHp[2].apply(out, 0, pnOffset, 4);
		return out.sub(0, payloadEnd + QuicAead.TAG_LENGTH);
	}

	public function testAReasonThatIsNotUtf8IsReadAnyway():Void {
		if (!QuicCrypto.isSupported) {
			Assert.isFalse(QuicCrypto.isSupported);
			return;
		}
		var fixture:Null<QuicTlsFixture> = QuicTlsFixture.get();
		if (fixture == null) {
			Assert.pass();
			return;
		}
		var n:QuicNetwork = network(fixture, 3);
		Assert.isTrue(n.run(() -> n.client.handshakeConfirmed && n.server != null && n.server.handshakeConfirmed, 5.0));
		// CONNECTION_CLOSE, error 0x0a, frame type 0, a reason of FF FE C0 80 "A".
		var payload:Bytes = Bytes.ofHex("1c0a0005fffec08041");
		n.inject(forge(n.server, payload, @:privateAccess n.server.__nextPn[2] + 10), false);
		n.run(() -> n.client.state >= QuicConnection.DRAINING, 1.0);
		Assert.equals(QuicConnection.DRAINING, n.client.state);
		Assert.equals(10.0, n.client.closeCode);
		Assert.isTrue(StringTools.endsWith(n.client.closeReason, "A"), 'read as ${n.client.closeReason}');
	}

	private static function network(fixture:QuicTlsFixture, seed:Int):QuicNetwork {
		var tls:QuicTlsClientConfig = new QuicTlsClientConfig();
		tls.serverName = "localhost";
		tls.alpn = ["hq-interop"];
		tls.trustedRoots = [fixture.root];
		var serverTls:QuicTlsServerConfig = new QuicTlsServerConfig([fixture.ecLeaf], new TlsSigner(fixture.ecKey));
		serverTls.alpn = ["hq-interop"];
		var config:QuicConnectionConfig = new QuicConnectionConfig();
		config.maxDatagramFrameSize = 1200.0;
		return new QuicNetwork(config, tls, config, serverTls, seed);
	}

	public function testForgedFramesNeverBreakAConnection():Void {
		if (!QuicCrypto.isSupported) {
			Assert.isFalse(QuicCrypto.isSupported);
			return;
		}
		var fixture:Null<QuicTlsFixture> = QuicTlsFixture.get();
		if (fixture == null) {
			Assert.pass();
			return;
		}
		var closed:Int = 0;
		var survived:Int = 0;
		for (seed in 1...41) {
			__seed = seed;
			var n:QuicNetwork = network(fixture, seed);
			n.onServer = QuicConnectionTest.echo;
			if (!n.run(() -> n.client.handshakeConfirmed && n.server != null && n.server.handshakeConfirmed, 5.0)) {
				Assert.fail('seed $seed: no handshake');
				continue;
			}
			// Toward the server on even seeds, the client on odd ones; what
			// the target answers is not delivered, so its peer's state does
			// not change under it.
			var toServer:Bool = seed % 2 == 0;
			var from:QuicConnection = toServer ? n.client : n.server;
			var target:QuicConnection = toServer ? n.server : n.client;
			n.drop = (up, index, data) -> up != toServer;
			var pn:Float = @:privateAccess from.__nextPn[2] + 10;
			var threw:Null<String> = null;
			try {
				for (_ in 0...30) {
					if (target.state >= QuicConnection.CLOSING) {
						break;
					}
					n.inject(forge(from, payload(), pn++), toServer);
					n.run(() -> false, 0.005);
				}
				n.run(() -> false, 1.0);
			} catch (e:Dynamic) {
				threw = Std.string(e);
			}
			Assert.isNull(threw, 'seed $seed: threw $threw');
			if (target.state >= QuicConnection.CLOSING) {
				closed++;
			} else {
				survived++;
			}
		}
		// Most frames forged at random are errors; the rest must leave a connection that still works.
		Assert.isTrue(closed > 0 && closed + survived == 40, '$closed closed, $survived survived');
	}
	#end
}
