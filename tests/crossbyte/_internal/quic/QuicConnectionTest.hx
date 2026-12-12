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
	Two QUIC connections, client and server, over a simulated network: the
	handshake, streams both ways, flow control, stream limits, loss and
	reordering, key update, close, idle timeout, resets, Retry, Version
	Negotiation, stateless reset and datagrams.

	The network runs on its own clock, so a test of an idle timeout or of a
	lost first flight takes milliseconds, and its losses are seeded, so a
	failure repeats.
**/
class QuicConnectionTest extends utest.Test {
	#if !(js && !nodejs)
	private var fixture:Null<QuicTlsFixture>;

	private function ready():Bool {
		if (!QuicCrypto.isSupported) {
			Assert.isFalse(QuicCrypto.isSupported);
			return false;
		}
		fixture = QuicTlsFixture.get();
		if (fixture == null) {
			Assert.pass();
			return false;
		}
		return true;
	}

	private function network(?clientConfig:QuicConnectionConfig, ?serverConfig:QuicConnectionConfig, seed:Int = 7):QuicNetwork {
		var tls:QuicTlsClientConfig = new QuicTlsClientConfig();
		tls.serverName = "localhost";
		tls.alpn = ["hq-interop"];
		tls.trustedRoots = [fixture.root];
		var serverTls:QuicTlsServerConfig = new QuicTlsServerConfig([fixture.ecLeaf], new TlsSigner(fixture.ecKey));
		serverTls.alpn = ["hq-interop"];
		return new QuicNetwork(clientConfig == null ? new QuicConnectionConfig() : clientConfig, tls,
			serverConfig == null ? new QuicConnectionConfig() : serverConfig, serverTls, seed);
	}

	private static function confirmed(n:QuicNetwork):Bool {
		return n.client.handshakeConfirmed && n.server != null && n.server.handshakeConfirmed;
	}

	@:allow(crossbyte._internal.quic)
	private static function pattern(length:Int, salt:Int):Bytes {
		var b:Bytes = Bytes.alloc(length);
		for (i in 0...length) {
			b.set(i, (i * 31 + salt + (i >> 8)) & 0xff);
		}
		return b;
	}

	/** Echoes every stream the server is given back to the client, whole, once it has all of it. **/
	@:allow(crossbyte._internal.quic)
	private static function echo(server:QuicConnection):Void {
		server.onStream = (s) -> {
			var received:haxe.io.BytesBuffer = new haxe.io.BytesBuffer();
			var answered:Bool = false;
			s.onReadable = (stream) -> {
				var got:Bytes = stream.readAll();
				received.addBytes(got, 0, got.length);
				if (stream.finished && stream.canWrite && !answered) {
					answered = true;
					var all:Bytes = received.getBytes();
					stream.write(all);
					stream.finish();
				}
			};
		};
	}

	/** Sends `data` on a new stream and collects what comes back. **/
	@:allow(crossbyte._internal.quic)
	private static function exchange(client:QuicConnection, data:Bytes, result:Array<Bytes>):Null<QuicStream> {
		var s:Null<QuicStream> = client.openStream(true);
		if (s == null) {
			return null;
		}
		var received:haxe.io.BytesBuffer = new haxe.io.BytesBuffer();
		s.onReadable = (stream) -> {
			var got:Bytes = stream.readAll();
			received.addBytes(got, 0, got.length);
			if (stream.finished) {
				result.push(received.getBytes());
			}
		};
		s.write(data);
		s.finish();
		return s;
	}

	public function testAHandshakeCompletesAndIsConfirmed():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		Assert.equals(QuicConnection.ESTABLISHED, n.client.state);
		Assert.equals(QuicConnection.ESTABLISHED, n.server.state);
		Assert.equals(n.server.localCid.toHex(), n.client.remoteCid.toHex());
		Assert.equals(n.client.localCid.toHex(), n.server.remoteCid.toHex());
		Assert.equals("hq-interop", n.client.tls.alpn);
		Assert.isTrue(n.client.recovery.isDiscarded(0) && n.client.recovery.isDiscarded(1), "the client let its Initial and Handshake keys go");
		Assert.isTrue(n.server.recovery.isDiscarded(0) && n.server.recovery.isDiscarded(1));
		Assert.isTrue(n.client.recovery.hasRttSample);
		// One round trip and a bit: 10 ms each way.
		Assert.isTrue(n.now < 0.1, 'took ${n.now}');
	}

	public function testAStreamCarriesDataBothWays():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var data:Bytes = pattern(200000, 3);
		var result:Array<Bytes> = [];
		Assert.notNull(exchange(n.client, data, result));
		Assert.isTrue(n.run(() -> result.length == 1, 30.0), 'stalled at ${n.now}');
		Assert.equals(data.length, result[0].length);
		Assert.equals(0, data.compare(result[0]));
	}

	public function testFlowControlHoldsTheSenderAndReleasesIt():Void {
		if (!ready()) {
			return;
		}
		var small:QuicConnectionConfig = new QuicConnectionConfig();
		small.initialMaxData = 16384.0;
		small.initialMaxStreamDataBidiLocal = 8192.0;
		small.initialMaxStreamDataBidiRemote = 8192.0;
		var n:QuicNetwork = network(small, small);
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var data:Bytes = pattern(300000, 9);
		var result:Array<Bytes> = [];
		exchange(n.client, data, result);
		Assert.isTrue(n.run(() -> result.length == 1, 60.0), 'stalled at ${n.now}');
		Assert.equals(0, data.compare(result[0]));
		// A sender past a limit is closed with FLOW_CONTROL_ERROR; neither was.
		Assert.equals(QuicConnection.ESTABLISHED, n.server.state);
	}

	public function testTheConnectionsLimitHoldsManyStreamsAndReleasesThem():Void {
		if (!ready()) {
			return;
		}
		// Ten streams whose own limits never bind, through a connection limit
		// of two of them: each must go on once the limit rises, though nothing
		// names the streams it held.
		var small:QuicConnectionConfig = new QuicConnectionConfig();
		small.initialMaxData = 20000.0;
		var n:QuicNetwork = network(small, small);
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var result:Array<Bytes> = [];
		for (i in 0...10) {
			exchange(n.client, pattern(10000, i), result);
		}
		Assert.isTrue(n.run(() -> result.length == 10, 20.0), 'finished ${result.length} of 10');
	}

	public function testStreamsBeyondTheLimitWaitForMore():Void {
		if (!ready()) {
			return;
		}
		var serverConfig:QuicConnectionConfig = new QuicConnectionConfig();
		serverConfig.initialMaxStreamsBidi = 4.0;
		var n:QuicNetwork = network(null, serverConfig);
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var result:Array<Bytes> = [];
		var started:Int = 0;
		var refused:Int = 0;
		Assert.isTrue(n.run(() -> {
			while (started < 20) {
				if (exchange(n.client, pattern(3000, started), result) == null) {
					refused++;
					break;
				}
				started++;
			}
			return result.length == 20;
		}, 30.0), 'finished ${result.length} of 20');
		Assert.isTrue(refused > 0, "the limit held streams back");
	}

	public function testLossIsRecovered():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network(null, null, 1234);
		n.lossRate = 0.1;
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n), 20.0), "the handshake through 10% loss");
		var data:Bytes = pattern(150000, 5);
		var result:Array<Bytes> = [];
		exchange(n.client, data, result);
		Assert.isTrue(n.run(() -> result.length == 1, 120.0), 'stalled at ${n.now}');
		Assert.equals(0, data.compare(result[0]));
		Assert.isTrue(n.droppedCount > 10, 'dropped ${n.droppedCount}');
	}

	public function testALostFirstFlightIsSentAgain():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		// The client's first two datagrams, and the server's first.
		n.drop = (toServer, index, data) -> (toServer && index < 2) || (!toServer && index == 0);
		Assert.isTrue(n.run(() -> confirmed(n), 20.0));
		Assert.isTrue(n.now > 0.3, "a probe timeout passed");
	}

	public function testReorderingIsAbsorbed():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network(null, null, 99);
		n.jitter = 0.02;
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n), 10.0));
		var data:Bytes = pattern(100000, 1);
		var result:Array<Bytes> = [];
		exchange(n.client, data, result);
		Assert.isTrue(n.run(() -> result.length == 1, 60.0));
		Assert.equals(0, data.compare(result[0]));
	}

	public function testKeysUpdateMidTransfer():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		// Something acknowledged in the first phase, so an update may start.
		var warm:Array<Bytes> = [];
		exchange(n.client, pattern(1000, 1), warm);
		Assert.isTrue(n.run(() -> warm.length == 1, 5.0));
		Assert.isTrue(n.client.initiateKeyUpdate());
		Assert.isFalse(n.client.initiateKeyUpdate(), "not again before an acknowledgement");
		var data:Bytes = pattern(80000, 2);
		var result:Array<Bytes> = [];
		exchange(n.client, data, result);
		Assert.isTrue(n.run(() -> result.length == 1, 30.0));
		Assert.equals(0, data.compare(result[0]));
		Assert.equals(1, n.client.keyPhase);
		Assert.equals(1, n.server.keyPhase, "the server followed");
		// And the server may start the next one.
		Assert.isTrue(n.server.initiateKeyUpdate());
		var again:Array<Bytes> = [];
		exchange(n.client, pattern(5000, 3), again);
		Assert.isTrue(n.run(() -> again.length == 1, 30.0));
		Assert.equals(0, n.client.keyPhase);
		Assert.equals(0, n.server.keyPhase);
	}

	public function testACloseReachesThePeer():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var serverClosed:Bool = false;
		n.server.onClosed = () -> serverClosed = true;
		n.client.close(0x101, "bye");
		Assert.isTrue(n.run(() -> n.server.state >= QuicConnection.DRAINING, 5.0));
		Assert.isTrue(serverClosed, "told at once, not after the draining period");
		Assert.isTrue(n.server.closedByPeer);
		Assert.isTrue(n.server.closeApplication);
		Assert.equals(257.0, n.server.closeCode);
		Assert.equals("bye", n.server.closeReason);
		Assert.isTrue(n.run(() -> n.client.isClosed && n.server.isClosed, 10.0), "both closed after their timers");
		Assert.isTrue(serverClosed);
	}

	public function testAnIdleConnectionTimesOut():Void {
		if (!ready()) {
			return;
		}
		var idle:QuicConnectionConfig = new QuicConnectionConfig();
		idle.maxIdleTimeout = 2000.0;
		var n:QuicNetwork = network(idle, null);
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var at:Float = n.now;
		Assert.isTrue(n.run(() -> n.client.isClosed && n.server.isClosed, 10.0));
		Assert.isTrue(n.now - at >= 1.9, 'closed after ${n.now - at}');
		Assert.equals("idle timeout", n.client.closeReason);
	}

	public function testAQuietConnectionIsKeptUpWhenAskedTo():Void {
		if (!ready()) {
			return;
		}
		var idle:QuicConnectionConfig = new QuicConnectionConfig();
		idle.maxIdleTimeout = 2000.0;
		var n:QuicNetwork = network(null, idle);
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		n.server.keepAlive = true;
		var sent:Int = n.sentToClient;
		n.run(() -> false, 20.0);
		Assert.equals(QuicConnection.ESTABLISHED, n.client.state);
		Assert.equals(QuicConnection.ESTABLISHED, n.server.state);
		// A ping a second, and not many times that.
		Assert.isTrue(n.sentToClient - sent >= 15 && n.sentToClient - sent <= 60, 'sent ${n.sentToClient - sent}');
		n.server.keepAlive = false;
		Assert.isTrue(n.run(() -> n.client.isClosed && n.server.isClosed, 10.0));
		// And a peer that has gone is not waited for.
		n = network(null, idle);
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		n.server.keepAlive = true;
		n.lossRate = 1.0;
		Assert.isTrue(n.run(() -> n.server.isClosed, 10.0), "the server waits on no one");
	}

	public function testStoppedStreamsAreCountedAndLetGo():Void {
		if (!ready()) {
			return;
		}
		var small:QuicConnectionConfig = new QuicConnectionConfig();
		small.initialMaxData = 20000.0;
		small.initialMaxStreamsBidi = 5.0;
		var n:QuicNetwork = network(null, small);
		var stopped:Int = 0;
		n.onServer = (server) -> server.onStream = (s) -> s.onReadable = (s) -> {
			if (!s.isStopped) {
				// What has come is never read, and the rest still comes.
				stopped++;
				s.stopSending(9);
				s.finish();
			}
		};
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		// Twenty times the window and forty times the streams there are: each
		// must be given back though not a byte is read. Half end as they
		// are asked to stop, and so may never say they were reset.
		var opened:Int = 0;
		Assert.isTrue(n.run(() -> {
			while (opened < 200) {
				var s:Null<QuicStream> = n.client.openStream(true);
				if (s == null) {
					return false;
				}
				s.write(pattern(opened % 2 == 0 ? 1000 : 9000, opened));
				s.finish();
				opened++;
			}
			return stopped == 200;
		}, 60.0), 'stopped $stopped of $opened');
	}

	public function testAWriterIsToldAsItsDataGoesOut():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		var server:Null<QuicStream> = null;
		n.onServer = (c) -> c.onStream = (s) -> server = s;
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var left:Int = 1000000;
		var most:Int = 0;
		var s:QuicStream = n.client.openStream(true);
		var more:QuicStream->Void = null;
		more = (s) -> {
			while (left > 0 && s.unsent < 16384) {
				s.write(pattern(4096, left));
				left -= 4096;
			}
			if (s.unsent > most) {
				most = s.unsent;
			}
			if (left <= 0) {
				s.onWritable = null;
				s.finish();
			}
		};
		s.onWritable = more;
		more(s);
		var got:Int = 0;
		Assert.isTrue(n.run(() -> {
			if (server != null) {
				got += server.readAll().length;
			}
			return server != null && server.finished;
		}, 60.0), 'read $got, $left left to write');
		Assert.equals(1003520, got);
		Assert.isTrue(most < 16384 + 4096, 'held $most');
	}

	public function testResetAndStopSendingReachThePeer():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		var serverStreams:Array<QuicStream> = [];
		n.onServer = (server) -> server.onStream = (s) -> serverStreams.push(s);
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var a:QuicStream = n.client.openStream(true);
		a.write(pattern(5000, 1));
		Assert.isTrue(n.run(() -> serverStreams.length == 1, 5.0));
		a.reset(77);
		Assert.isTrue(n.run(() -> serverStreams[0].resetByPeer >= 0, 5.0));
		Assert.equals(77.0, serverStreams[0].resetByPeer);

		var b:QuicStream = n.client.openStream(true);
		b.write(pattern(100, 2));
		Assert.isTrue(n.run(() -> serverStreams.length == 2, 5.0));
		serverStreams[1].stopSending(88);
		Assert.isTrue(n.run(() -> b.stopRequested >= 0, 5.0));
		Assert.equals(88.0, b.stopRequested);
		// The client answers STOP_SENDING by resetting its side.
		Assert.isTrue(n.run(() -> serverStreams[1].resetByPeer >= 0, 5.0));
		Assert.equals(88.0, serverStreams[1].resetByPeer);
	}

	public function testARetryIsFollowed():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		n.retry = true;
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		Assert.equals(1, n.retries);
		// The server learned the original DCID from the token, and declared it.
		Assert.equals(n.client.originalDcid.toHex(), n.server.originalDcid.toHex());
		Assert.equals(n.server.localCid.toHex(), n.client.remoteCid.toHex());
	}

	public function testVersionNegotiationMovesTheClientToVersion2():Void {
		if (!ready()) {
			return;
		}
		var clientConfig:QuicConnectionConfig = new QuicConnectionConfig();
		clientConfig.versions = [QuicVersion.V1, QuicVersion.V2];
		var n:QuicNetwork = network(clientConfig, null);
		n.serverVersions = [QuicVersion.V2];
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		Assert.equals(1, n.negotiations);
		Assert.equals(QuicVersion.V2, n.client.version);
		Assert.equals(QuicVersion.V2, n.server.version);
	}

	public function testNoVersionInCommonEndsTheAttempt():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		n.serverVersions = [QuicVersion.V2];
		Assert.isTrue(n.run(() -> n.client.isClosed, 5.0));
		Assert.equals((QuicTransportError.VERSION_NEGOTIATION_ERROR : Int) * 1.0, n.client.closeCode);
	}

	public function testAStatelessResetEndsTheConnection():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var token:Bytes = @:privateAccess n.server.__resetToken;
		var reset:Bytes = pattern(40, 6);
		reset.set(0, 0x40 | (reset.get(0) & 0x3f));
		reset.blit(reset.length - 16, token, 0, 16);
		n.inject(reset, false);
		Assert.isTrue(n.run(() -> n.client.state >= QuicConnection.DRAINING, 2.0));
		Assert.equals("stateless reset", n.client.closeReason);
	}

	public function testDatagramsArriveWhenAccepted():Void {
		if (!ready()) {
			return;
		}
		var config:QuicConnectionConfig = new QuicConnectionConfig();
		config.maxDatagramFrameSize = 1200.0;
		var n:QuicNetwork = network(config, config);
		var got:Array<String> = [];
		n.onServer = (server) -> server.onDatagram = (d) -> got.push(d.toString());
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		Assert.isTrue(n.client.sendDatagram(Bytes.ofString("ping")));
		Assert.isFalse(n.client.sendDatagram(Bytes.alloc(1300)), "past the peer's limit");
		Assert.isTrue(n.run(() -> got.length == 1, 5.0));
		Assert.equals("ping", got[0]);
	}

	public function testAReceiverThatOnlyAcknowledgesHearsWhichArrived():Void {
		if (!ready()) {
			return;
		}
		// Windows too large to need raising, so the client sends nothing but
		// acknowledgements: no window update for its ACKs to ride along with.
		var config:QuicConnectionConfig = new QuicConnectionConfig();
		config.initialMaxData = 16777216.0;
		config.initialMaxStreamDataBidiLocal = 16777216.0;
		var n:QuicNetwork = network(config, null, 31);
		n.lossRate = 0.03;
		// Enough packets for more gaps than the client keeps ranges for.
		var reply:Bytes = pattern(2000000, 8);
		n.onServer = (server) -> server.onStream = (s) -> s.onReadable = (stream) -> {
			stream.readAll();
			if (stream.finished && stream.canWrite) {
				stream.write(reply);
				stream.finish();
			}
		};
		Assert.isTrue(n.run(() -> confirmed(n), 10.0));
		var result:Array<Bytes> = [];
		exchange(n.client, Bytes.ofString("get"), result);
		Assert.isTrue(n.run(() -> result.length == 1, 60.0), 'stalled at ${n.now}');
		Assert.equals(0, reply.compare(result[0]));
		// The client sent little but acknowledgements, and still the server
		// told it which of those arrived: it reports only what is recent.
		var floor:Float = @:privateAccess n.client.__receivedFloor[2];
		Assert.isTrue(floor > 1000, 'reported from packet $floor on');
		Assert.equals(-1.0, @:privateAccess n.client.__received[2].droppedBelow, "never had to forget ranges for room");
	}

	public function testAPeerAcknowledgingAPacketNumberLeftOutIsRefused():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var data:Bytes = pattern(2000000, 6);
		var result:Array<Bytes> = [];
		exchange(n.client, data, result);
		Assert.isTrue(n.run(() -> result.length == 1, 30.0));
		Assert.equals(0, data.compare(result[0]), "numbers left out cost an honest peer nothing");
		var skipped:Array<Float> = @:privateAccess n.client.recovery.__skipped;
		Assert.isTrue(skipped.length > 0, "some were left out");
		// The server claims one it never had, as a peer inflating its ACKs would.
		@:privateAccess n.server.__received[2].add(skipped[skipped.length - 1], skipped[skipped.length - 1] + 1);
		@:privateAccess n.server.__ackPending[2] = true;
		Assert.isTrue(n.run(() -> n.client.state >= QuicConnection.CLOSING, 5.0));
		Assert.equals(QuicTransportError.PROTOCOL_VIOLATION, n.client.closeCode);
	}

	public function testAReplayedPacketIsNotProcessedTwice():Void {
		if (!ready()) {
			return;
		}
		var config:QuicConnectionConfig = new QuicConnectionConfig();
		config.maxDatagramFrameSize = 1200.0;
		var n:QuicNetwork = network(config, config, 41);
		var got:Array<String> = [];
		n.client.onDatagram = (d) -> got.push(d.toString());
		var capture:Bool = false;
		var captured:Null<Bytes> = null;
		n.drop = (toServer, index, data) -> {
			if (capture && !toServer) {
				captured = data.sub(0, data.length);
				capture = false;
			}
			return false;
		};
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		Assert.isTrue(n.run(() -> n.client.pathMtu.size == 1452 && n.server.pathMtu.size == 1452, 5.0));
		capture = true;
		n.server.sendDatagram(Bytes.ofString("once"));
		Assert.isTrue(n.run(() -> got.length == 1, 5.0));
		Assert.notNull(captured);
		// Then 60 packets to the client with a gap after each, and the server
		// told nothing: more gaps than the client keeps ranges for, so the
		// one captured falls below them.
		n.drop = (toServer, index, data) -> toServer || index % 2 == 0;
		for (i in 0...120) {
			n.server.sendDatagram(Bytes.ofString("x"));
			n.run(() -> false, 0.002);
		}
		// What is still on its way arrives first.
		n.run(() -> false, 0.1);
		Assert.isTrue(@:privateAccess n.client.__received[2].droppedBelow > 0, "ranges were dropped");
		var before:Int = got.length;
		n.inject(captured, false);
		n.run(() -> false, 0.05);
		Assert.equals(before, got.length, "the replay was dropped");
		Assert.equals(1, got.filter(d -> d == "once").length);
	}

	public function testADatagramIsAsLargeAsAPacketCarries():Void {
		if (!ready()) {
			return;
		}
		var config:QuicConnectionConfig = new QuicConnectionConfig();
		config.maxDatagramFrameSize = 65535.0;
		var n:QuicNetwork = network(config, config);
		var got:Array<Int> = [];
		n.onServer = (server) -> server.onDatagram = (d) -> got.push(d.length);
		Assert.isTrue(n.run(() -> confirmed(n) && n.client.pathMtu.size == 1452, 5.0));
		var most:Int = n.client.maxDatagramPayload;
		Assert.isTrue(most > 1400, 'room for $most');
		Assert.isFalse(n.client.sendDatagram(Bytes.alloc(most + 1)), "past what a packet carries");
		Assert.isTrue(n.client.sendDatagram(Bytes.alloc(most)));
		Assert.isTrue(n.run(() -> got.length == 1, 5.0));
		Assert.equals(most, got[0]);
		// Queued, and then the path shrinks under it: it is dropped, not left in the way.
		Assert.isTrue(n.client.sendDatagram(Bytes.alloc(most)));
		n.client.pathMtu.onBlackHole(n.now);
		Assert.isTrue(n.client.sendDatagram(Bytes.alloc(100)));
		Assert.isTrue(n.run(() -> got.length == 2, 5.0));
		Assert.equals(100, got[1]);
	}

	public function testPathMtuDiscoveryFindsWhatThePathCarries():Void {
		if (!ready()) {
			return;
		}
		for (mtu in [1500, 1452, 1400, 1280, 1200]) {
			var n:QuicNetwork = network(null, null, mtu);
			n.mtu = mtu;
			n.onServer = echo;
			var largest:Int = 0;
			n.drop = (toServer, index, data) -> {
				if (data.length <= mtu && data.length > largest) {
					largest = data.length;
				}
				return false;
			};
			Assert.isTrue(n.run(() -> confirmed(n), 5.0));
			var data:Bytes = pattern(300000, mtu);
			var result:Array<Bytes> = [];
			exchange(n.client, data, result);
			Assert.isTrue(n.run(() -> result.length == 1 && !n.client.pathMtu.searching && !n.server.pathMtu.searching, 60.0),
				'MTU $mtu: stalled at ${n.now}');
			Assert.equals(0, data.compare(result[0]), 'MTU $mtu');
			for (c in [n.client, n.server]) {
				var size:Int = c.pathMtu.size;
				var expected:Int = mtu < 1452 ? mtu : 1452;
				// Within a search's step of the most the path carries, never past it.
				Assert.isTrue(size <= expected && expected - size < 20, 'MTU $mtu: found ${size}');
				Assert.equals(size, c.recovery.congestion.maxDatagramSize, "full packets are that size");
			}
			Assert.isTrue(largest <= mtu && (mtu == 1200 || largest > 1200), 'MTU $mtu: the largest datagram that arrived was $largest');
		}
	}

	public function testABlackHoleFallsBackAndTheSearchFindsTheSmallerPath():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network(null, null, 21);
		n.onServer = echo;
		Assert.isTrue(n.run(() -> confirmed(n) && n.client.pathMtu.size == 1452 && n.server.pathMtu.size == 1452, 5.0));
		var data:Bytes = pattern(400000, 9);
		var result:Array<Bytes> = [];
		exchange(n.client, data, result);
		Assert.isTrue(n.run(() -> n.client.recovery.bytesInFlight > 20000, 5.0));
		// A tunnel, say, comes into the route: 1452 no longer fits, either way.
		n.mtu = 1300;
		Assert.isTrue(n.run(() -> result.length == 1 && !n.client.pathMtu.searching && !n.server.pathMtu.searching, 60.0), 'stalled at ${n.now}');
		Assert.equals(0, data.compare(result[0]));
		for (c in [n.client, n.server]) {
			Assert.isTrue(c.pathMtu.size <= 1300 && c.pathMtu.size > 1280, 'found ${c.pathMtu.size}');
		}
		Assert.isTrue(n.tooLarge > 0);
	}

	public function testWithoutDiscoveryNothingGoesPastTheBase():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		n.client.pathMtuDiscovery = false;
		n.onServer = (server) -> {
			server.pathMtuDiscovery = false;
			echo(server);
		};
		var largest:Int = 0;
		n.drop = (toServer, index, data) -> {
			if (data.length > largest) {
				largest = data.length;
			}
			return false;
		};
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		var data:Bytes = pattern(100000, 4);
		var result:Array<Bytes> = [];
		exchange(n.client, data, result);
		Assert.isTrue(n.run(() -> result.length == 1, 30.0));
		Assert.equals(1200, largest);
		Assert.equals(1200, n.client.pathMtu.size);
		Assert.equals(1200, n.server.pathMtu.size);
	}

	public function testThePeersMaxUdpPayloadSizeCapsTheSearch():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = network();
		n.onServer = echo;
		// Stops with the client just confirmed, before it has sent anything since.
		Assert.isTrue(n.run(() -> confirmed(n), 5.0));
		Assert.isFalse(n.client.pathMtu.started);
		// As if the server had said so in its transport parameters.
		n.client.peerParameters.maxUdpPayloadSize = 1350;
		var data:Bytes = pattern(100000, 2);
		var result:Array<Bytes> = [];
		exchange(n.client, data, result);
		Assert.isTrue(n.run(() -> result.length == 1 && !n.client.pathMtu.searching, 30.0));
		Assert.isTrue(n.client.pathMtu.size <= 1350 && n.client.pathMtu.size > 1330, 'found ${n.client.pathMtu.size}');
	}
	#end
}
