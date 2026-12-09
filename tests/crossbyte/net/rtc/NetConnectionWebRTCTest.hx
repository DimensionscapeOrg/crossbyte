package crossbyte.net.rtc;

import crossbyte.core.CrossByte;
import crossbyte.io.ByteArray;
import crossbyte.io.ByteArrayInput;
import crossbyte.net.DeliveryMode;
import crossbyte.net.INetConnection;
import crossbyte.net.NetConnection;
import crossbyte.net.NetConnectionBase;
import crossbyte.net.NetHost;
import crossbyte.net.Protocol;
import crossbyte.net.Reason;
import crossbyte.net.Transport;
import crossbyte.net._internal.RTCConnection;
import crossbyte.rpc.RPCCommands;
import crossbyte.rpc.RPCHandler;
import crossbyte.rpc.RPCResponse;
import crossbyte.rpc.RPCSession;
import utest.Assert;

/**
	WebRTC behind `NetConnection` and `NetHost`: a `webrtc+ws://` host and a
	connection dialled to it, signalled over the WebSocket the URI names,
	carrying messages on a reliable channel and an unreliable one.

	What is checked is what a game needs of it and what the other transports
	already promise: each end ready once and closed once, with why; messages
	whole and in order on the reliable channel; the unreliable channel's
	header never handed on, and a sequenced message older than one delivered
	dropped; RPC over it with a delivery mode; a host's limits refused over
	signalling; a signalling host that never answers timing out; and the
	same exchange over a connection the application already had.

	Real sockets on loopback, so native only, like `PeerConnectionHostTest`;
	a page is `ci/interop`'s.
**/
class NetConnectionWebRTCTest extends utest.Test {
	private function unsupported():Bool {
		if (!PeerChannels.isSupported) {
			Assert.isFalse(PeerChannels.isSupported);
			return true;
		}
		return false;
	}

	/**
		A host made from a URI and a connection dialled to it: each comes up
		once, the transport is WebRTC with both channels open on the terms
		promised, the signalling WebSocket is gone, and messages go both ways
		whole and in order.
	**/
	public function testADialledConnectionAndItsHostCarryMessagesBothWays():Void {
		if (unsupported()) return;

		var pair = Pair.open();
		if (!pair.up()) {
			Assert.fail("the connection never came up: " + pair.clientErrors + " " + pair.clientClosed);
			pair.dispose();
			return;
		}

		Assert.equals(1, pair.readies, "onReady was not told once");
		Assert.equals(Protocol.WEBRTC, pair.client.protocol);
		Assert.equals(Protocol.WEBRTC, pair.accepted.protocol);
		Assert.equals(Protocol.WEBRTC, pair.host.protocol);
		Assert.isTrue(pair.client.connected);
		Assert.isTrue(pair.accepted.connected);
		Assert.equals("127.0.0.1", pair.accepted.remoteAddress, "the host does not say where its peer is");
		Assert.equals("127.0.0.1", pair.client.remoteAddress, "the connection does not say where its host is");
		Assert.equals(NetHost.toPeerConnectionHost(pair.host).localPort, pair.client.remotePort, "the path is not to the host's peers' socket");

		for (connection in [pair.client, (pair.accepted : NetConnection)]) {
			switch (connection.expose()) {
				case WEBRTC(channels):
					Assert.notNull(channels.peer);
					Assert.notNull(channels.reliable);
					Assert.notNull(channels.unreliable);
					if (channels.reliable != null && channels.unreliable != null) {
						Assert.equals(PeerChannels.RELIABLE_LABEL, channels.reliable.label);
						Assert.isTrue(channels.reliable.ordered);
						Assert.equals(-1, channels.reliable.maxRetransmits);
						Assert.equals(PeerChannels.UNRELIABLE_LABEL, channels.unreliable.label);
						Assert.isFalse(channels.unreliable.ordered);
						Assert.equals(0, channels.unreliable.maxRetransmits, "the unreliable channel retransmits");
					}
					Assert.equals(channels, NetConnection.toPeerChannels(connection));
				default:
					Assert.fail("a WebRTC connection exposed something else");
			}
		}
		Assert.isNull(NetConnection.toPeerChannels(new NetConnection("tcp://127.0.0.1:9")), "a TCP connection has peer channels");
		Assert.isNull(@:privateAccess (cast pair.client : RTCConnection).__signalling, "the dialling side kept its signalling connection");
		pump(() -> @:privateAccess (cast pair.accepted : RTCConnection).__signalling == null, 2.0);
		Assert.isNull(@:privateAccess (cast pair.accepted : RTCConnection).__signalling, "the host kept the signalling connection");

		for (i in 0...20) {
			pair.client.send(bytes("to host " + i));
		}
		pair.accepted.send(bytes("to client"));
		pump(() -> pair.serverHeard.length >= 20 && pair.clientHeard.length >= 1, 5.0);

		Assert.equals([for (i in 0...20) "to host " + i].join(","), pair.serverHeard.join(","), "the host did not hear each message whole and in order");
		Assert.equals("to client", pair.clientHeard.join(","));
		pair.dispose();
	}

	/**
		An unreliable message arrives without the byte that says what it is,
		and a sequenced one without its channel and number; a sequenced one
		older than one delivered on its channel, or of a kind nobody sends,
		is dropped. Loopback reorders nothing, so the receiving side is
		handed what a reordered path would deliver.
	**/
	public function testTheUnreliableChannelDropsWhatIsStaleAndHandsOnNoHeader():Void {
		if (unsupported()) return;

		var pair = Pair.open();
		if (!pair.up()) {
			Assert.fail("the connection never came up: " + pair.clientErrors);
			pair.dispose();
			return;
		}

		(pair.client : NetConnectionBase).__sendWith(bytes("lossy"), DeliveryMode.UNRELIABLE);
		(pair.client : NetConnectionBase).__sendWith(bytes("first"), DeliveryMode.sequenced(7));
		(pair.client : NetConnectionBase).__sendWith(bytes("second"), DeliveryMode.sequenced(7));
		(pair.client : NetConnectionBase).__sendWith(bytes("reliably"), DeliveryMode.RELIABLE);
		pump(() -> pair.serverHeard.length >= 4, 5.0);
		pair.serverHeard.sort(Reflect.compare);
		Assert.equals("first,lossy,reliably,second", pair.serverHeard.join(","), "a message was lost on loopback, or carried its header");

		var accepted:RTCConnection = cast pair.accepted;
		pair.serverHeard = [];
		@:privateAccess accepted.__arriveUnreliable(sequenced(2, 10, "ten"));
		@:privateAccess accepted.__arriveUnreliable(sequenced(2, 9, "nine"));
		@:privateAccess accepted.__arriveUnreliable(sequenced(2, 10, "ten again"));
		@:privateAccess accepted.__arriveUnreliable(sequenced(3, 1, "another channel"));
		@:privateAccess accepted.__arriveUnreliable(sequenced(2, 11, "eleven"));
		@:privateAccess accepted.__arriveUnreliable(sequenced(4, 0xFFFF, "last before wrapping"));
		@:privateAccess accepted.__arriveUnreliable(sequenced(4, 0, "wrapped"));
		@:privateAccess accepted.__arriveUnreliable(raw([0], "unreliable"));
		@:privateAccess accepted.__arriveUnreliable(raw([9], "unknown kind"));
		@:privateAccess accepted.__arriveUnreliable(raw([1, 2, 0], ""));
		Assert.equals("ten,another channel,eleven,last before wrapping,wrapped,unreliable", pair.serverHeard.join(","));
		pair.dispose();
	}

	/**
		RPC over WebRTC as over reliable UDP: a call goes reliably unless
		given a delivery mode, and a sequenced one-way call goes on the
		unreliable channel. `RPCSession.dial` takes the URI.
	**/
	public function testAnRpcSessionGoesOverWebRtcWithADeliveryMode():Void {
		if (unsupported()) return;

		var handler = new WebRtcMoveHandler();
		var sessions:Array<RPCSession<Dynamic>> = [];
		var host = new NetHost("webrtc+ws://127.0.0.1:0/rpc", connection -> {
			sessions.push(cast new RPCSession(connection, null, handler));
		}, null, null, true);
		var commands = new WebRtcMoveCommands();
		var session = RPCSession.dial('webrtc+ws://127.0.0.1:${host.localPort}/rpc', commands);
		pump(() -> session.up, 20.0);
		Assert.isTrue(session.up, "the dialled session never came up");
		if (session.up) {
			var call:RPCResponse<Int> = commands.add(2, 3);
			commands.delivery(DeliveryMode.sequenced(0)).move(1);
			commands.delivery(DeliveryMode.sequenced(0)).move(2);
			commands.delivery(DeliveryMode.UNRELIABLE).move(3);
			pump(() -> call.completed && handler.moves.length >= 3, 5.0);
			Assert.isTrue(call.succeeded, "the call failed: " + call.error);
			Assert.equals(5, call.result);
			handler.moves.sort(Reflect.compare);
			Assert.equals("1,2,3", handler.moves.join(","), "the calls given a delivery mode did not arrive");
		}
		session.close();
		host.close();
		pump(() -> false, 0.2);
	}

	/** Either end closing is the other's `onClose`, as `Reason.Closed`, once. **/
	public function testEitherEndClosingIsTheOthersClose():Void {
		if (unsupported()) return;

		var pair = Pair.open();
		if (pair.up()) {
			pair.client.close();
			pump(() -> pair.disconnected.length > 0, 5.0);
			Assert.equals(1, pair.clientCloses, "the side that closed was not told once");
			Assert.isTrue(pair.disconnected.length == 1 && Type.enumEq(Reason.Closed, pair.disconnected[0]), "the host heard " + pair.disconnected);
			Assert.isFalse(pair.client.connected);
		} else {
			Assert.fail("the first connection never came up");
		}
		pair.dispose();

		var pair = Pair.open();
		if (pair.up()) {
			pair.accepted.close();
			pump(() -> pair.clientClosed != null, 5.0);
			Assert.isTrue(Type.enumEq(Reason.Closed, pair.clientClosed), "the connection heard " + pair.clientClosed);
			Assert.equals(0, pair.clientErrors.length, "a close was an error: " + pair.clientErrors);
			Assert.equals(1, pair.clientCloses);
		} else {
			Assert.fail("the second connection never came up");
		}
		pair.dispose();
	}

	/**
		What arrives before anyone reads (before `onAccept` sets a reader,
		or while `readEnabled` is off) waits, in order, and is delivered
		once reading starts.
	**/
	public function testReliableMessagesWaitForSomeoneToRead():Void {
		if (unsupported()) return;

		var pair = Pair.open(false);
		if (pair.up()) {
			for (i in 0...5) {
				pair.client.send(bytes("held " + i));
			}
			pump(() -> false, 0.3);
			Assert.equals(0, pair.serverHeard.length, "a message was read with reading off");
			pair.accepted.readEnabled = true;
			Assert.equals([for (i in 0...5) "held " + i].join(","), pair.serverHeard.join(","), "what waited was not delivered in order");
		} else {
			Assert.fail("the connection never came up");
		}
		pair.dispose();
	}

	/** A send before the connection is up throws, as it would on a socket that is not connected. **/
	public function testASendBeforeTheConnectionIsUpThrows():Void {
		if (unsupported()) return;

		var host = new NetHost("webrtc+ws://127.0.0.1:0/rtc", null, null, null, true);
		var client = new NetConnection('webrtc+ws://127.0.0.1:${host.localPort}/rtc');
		var thrown = false;
		try {
			client.send(bytes("too soon"));
		} catch (_:crossbyte.errors.IOError) {
			thrown = true;
		}
		Assert.isTrue(thrown, "a send before the connection was up did not throw");
		client.close();
		host.close();
		pump(() -> false, 0.2);
	}

	/**
		A host at `maxConnections` tells the peer over its signalling
		connection, which fails with that, and counts the refusal; one that
		goes makes room.
	**/
	public function testAHostAtItsLimitRefusesOverSignalling():Void {
		if (unsupported()) return;

		var pair = Pair.open();
		if (!pair.up()) {
			Assert.fail("the first connection never came up");
			pair.dispose();
			return;
		}
		pair.host.maxConnections = 1;

		var errors:Array<Reason> = [];
		var closes:Array<Reason> = [];
		var second = new NetConnection('webrtc+ws://127.0.0.1:${pair.host.localPort}/rtc', null, null, r -> closes.push(r), r -> errors.push(r));
		pump(() -> closes.length > 0, 10.0);
		Assert.equals(1, errors.length, "the refused connection was not told once: " + errors);
		Assert.equals(1, closes.length, "the refused connection was not closed once: " + closes);
		if (errors.length > 0) {
			switch (errors[0]) {
				case Error(message):
					Assert.isTrue(message.indexOf("refused") >= 0, "the refusal does not say so: " + message);
				default:
					Assert.fail("the refusal was " + errors[0]);
			}
		}
		Assert.equals(1.0, pair.host.refusedConnections);

		// The application's own onClose in place of the host's: the host
		// still counts the peer gone.
		var accepted = pair.accepted;
		accepted.onClose = _ -> {};
		pair.client.close();
		pump(() -> !accepted.connected, 5.0);
		var readied = false;
		var third = new NetConnection('webrtc+ws://127.0.0.1:${pair.host.localPort}/rtc', null, () -> readied = true);
		pump(() -> readied, 20.0);
		Assert.isTrue(readied, "the host did not take a peer once one had gone");
		third.close();
		second.close();
		pair.dispose();
	}

	/**
		Behind a trusted proxy (a server's TLS in front of the host), peers are
		counted by the client their WebSocket's upgrade was forwarded for, not
		by the proxy: two clients of one proxy are two addresses, and a second
		peer from one past `maxConnectionsPerAddress` is refused over
		signalling. Counted by the proxy, the second client would be refused.
	**/
	public function testBehindATrustedProxyPeersAreCountedByTheirClient():Void {
		if (unsupported()) return;

		var server = new crossbyte.net.ServerWebSocket();
		server.trustedProxies = new crossbyte.net.TrustedProxies(["loopback"]);
		server.bind(0, "127.0.0.1");
		var peers = new PeerConnectionHost();
		peers.bind(0, "127.0.0.1");
		var host = NetHost.fromPeerConnectionHost(peers, NetHost.fromServerWebSocket(server));
		host.maxConnectionsPerAddress = 1;
		host.listen();

		var first = new crossbyte.net.WirePeer(server.localPort);
		first.upgrade("/", ["X-Forwarded-For: 198.51.100.1"]);
		var second = new crossbyte.net.WirePeer(server.localPort);
		second.upgrade("/", ["X-Forwarded-For: 198.51.100.2"]);
		pump(() -> {
			first.poll();
			second.poll();
			first.head() != null && second.head() != null;
		}, 5.0);
		var again = new crossbyte.net.WirePeer(server.localPort);
		again.upgrade("/", ["X-Forwarded-For: 198.51.100.1"]);
		pump(() -> {
			again.poll();
			again.framesOf(2).length > 0;
		}, 5.0);
		pump(() -> {
			first.poll();
			second.poll();
			false;
		}, 0.3);

		Assert.equals(0, first.framesOf(2).length, "the first client was refused");
		Assert.equals(0, second.framesOf(2).length, "a second client of the proxy was refused, counted under the proxy's address");
		var refusal = again.framesOf(2);
		Assert.equals(1, refusal.length, "a second peer from one client was not refused");
		if (refusal.length > 0) {
			var text = refusal[0].payload.getString(4, refusal[0].payload.length - 4);
			Assert.isTrue(text.indexOf('"error"') >= 0, "the refusal was not an error message: " + text);
		}
		Assert.equals(1.0, host.refusedConnections);

		first.close();
		second.close();
		again.close();
		host.close();
		peers.close();
		pump(() -> false, 0.2);
	}

	/**
		A WebSocket that takes the offer and never answers: the connection
		fails at its `connectTimeout`, as `Reason.Timeout`, to `onError` and
		then `onClose`.
	**/
	public function testASignallingHostThatNeverAnswersTimesOut():Void {
		if (unsupported()) return;

		var silent:Array<INetConnection> = [];
		var mute = new NetHost("ws://127.0.0.1:0", connection -> {
			silent.push(connection);
			connection.readEnabled = true;
		}, null, null, true);
		var errors:Array<Reason> = [];
		var closes:Array<Reason> = [];
		var client = new NetConnection('webrtc+ws://127.0.0.1:${mute.localPort}/', null, null, r -> closes.push(r), r -> errors.push(r));
		NetConnection.toPeerChannels(client).connectTimeout = 0.5;
		pump(() -> closes.length > 0, 5.0);
		Assert.isTrue(errors.length == 1 && Type.enumEq(Reason.Timeout, errors[0]), "onError heard " + errors);
		Assert.isTrue(closes.length == 1 && Type.enumEq(Reason.Timeout, closes[0]), "onClose heard " + closes);
		Assert.equals(1, silent.length, "the offer never reached the WebSocket");
		pump(() -> !silent[0].connected, 2.0);
		Assert.isFalse(silent.length > 0 && silent[0].connected, "the signalling connection was left open");
		mute.close();
	}

	/**
		The same exchange over connections the application already has, on
		any transport (TCP here): `NetConnection.fromSignalling` on one end,
		`NetHost.acceptSignalling` on a host with no signalling host of its
		own on the other, and the host's `PeerConnectionHost` the
		application's.
	**/
	public function testAConnectionTheApplicationHadCarriesTheExchange():Void {
		if (unsupported()) return;

		var peers = new PeerConnectionHost();
		peers.bind(0, "127.0.0.1");
		var accepted:Array<INetConnection> = [];
		var rtc = NetHost.fromPeerConnectionHost(peers, null, connection -> accepted.push(connection));
		Assert.equals(peers, NetHost.toPeerConnectionHost(rtc));
		Assert.isNull(NetHost.toPeerConnectionHost(new NetHost("tcp://127.0.0.1:0")), "a TCP host has a PeerConnectionHost");

		var lobby = new NetHost("tcp://127.0.0.1:0", connection -> NetHost.acceptSignalling(rtc, connection), null, null, true);
		var readied = false;
		var signalling = new NetConnection('tcp://127.0.0.1:${lobby.localPort}');
		var client = NetConnection.fromSignalling(signalling, null, () -> readied = true);
		pump(() -> readied && accepted.length > 0, 20.0);
		Assert.isTrue(readied, "the connection never came up over the application's own connection");
		Assert.equals(1, accepted.length, "the host was not given its peer once");
		Assert.isFalse(signalling.connected, "the signalling connection was not closed once it was done");

		var refused = false;
		try {
			NetHost.acceptSignalling(lobby, signalling);
		} catch (_:crossbyte.errors.IllegalOperationError) {
			refused = true;
		}
		Assert.isTrue(refused, "a TCP host took WebRTC signalling");

		client.close();
		lobby.close();
		rtc.close();
		peers.close();
		pump(() -> false, 0.2);
	}

	/**
		Closing the host stops it taking peers and leaves those it accepted
		open, as every host does; the socket they share closes once the last
		of them has.
	**/
	public function testClosingTheHostLeavesItsPeersOpen():Void {
		if (unsupported()) return;

		var pair = Pair.open();
		if (pair.up()) {
			var peers = NetHost.toPeerConnectionHost(pair.host);
			pair.host.close();
			Assert.isFalse(pair.host.isRunning);
			pair.client.send(bytes("after the host closed"));
			pump(() -> pair.serverHeard.length > 0, 5.0);
			Assert.equals("after the host closed", pair.serverHeard.join(","), "an accepted peer stopped working when its host closed");
			Assert.isTrue(peers.localPort > 0, "the peers' socket closed under a peer");
			pair.client.close();
			pump(() -> peers.localPort == 0, 5.0);
			Assert.equals(0, peers.localPort, "the peers' socket outlived its last peer");
		} else {
			Assert.fail("the connection never came up");
		}
		pair.dispose();
	}

	public static function pump(done:Void->Bool, timeout:Float):Void {
		var runtime = CrossByte.current();
		var deadline = haxe.Timer.stamp() + timeout;
		while (!done() && haxe.Timer.stamp() < deadline) {
			runtime.pump(1 / 60, 0);
			crossbyte.sys.System.sleep(0.001);
		}
	}

	public static function bytes(text:String):ByteArray {
		var bytes = new ByteArray();
		bytes.writeUtfBytes(text);
		bytes.position = 0;
		return bytes;
	}

	private static function sequenced(channel:Int, sequence:Int, text:String):ByteArray {
		return raw([1, channel, (sequence >> 8) & 0xFF, sequence & 0xFF], text);
	}

	private static function raw(header:Array<Int>, text:String):ByteArray {
		var bytes = new ByteArray();
		for (b in header) {
			bytes.writeByte(b);
		}
		bytes.writeUtfBytes(text);
		bytes.position = 0;
		return bytes;
	}
}

/** A host made from a URI, and a connection dialled to it, with what each has heard. **/
private class Pair {
	public var host:NetHost;
	public var client:NetConnection;
	public var accepted:Null<INetConnection> = null;
	public var serverHeard:Array<String> = [];
	public var clientHeard:Array<String> = [];
	public var clientErrors:Array<Reason> = [];
	public var clientClosed:Null<Reason> = null;
	public var clientCloses:Int = 0;
	public var disconnected:Array<Reason> = [];
	public var readies:Int = 0;

	public static function open(read:Bool = true):Pair {
		return new Pair(read);
	}

	private function new(read:Bool) {
		host = new NetHost("webrtc+ws://127.0.0.1:0/rtc", connection -> {
			accepted = connection;
			connection.onData = input -> serverHeard.push(text(input));
			connection.readEnabled = read;
		}, (_, reason) -> disconnected.push(reason), null, true);
		client = new NetConnection('webrtc+ws://127.0.0.1:${host.localPort}/rtc', input -> clientHeard.push(text(input)), () -> readies++, reason -> {
			clientCloses++;
			clientClosed = reason;
		}, reason -> clientErrors.push(reason), true);
	}

	public function up():Bool {
		NetConnectionWebRTCTest.pump(() -> (client.connected && accepted != null) || clientClosed != null, 20.0);
		return client.connected && accepted != null;
	}

	public function dispose():Void {
		try client.close() catch (_:Dynamic) {}
		if (accepted != null) {
			try accepted.close() catch (_:Dynamic) {}
		}
		try host.close() catch (_:Dynamic) {}
		NetConnectionWebRTCTest.pump(() -> false, 0.2);
	}

	private static function text(input:ByteArrayInput):String {
		var bytes:ByteArray = cast input;
		return bytes.readUtfBytes(bytes.bytesAvailable);
	}
}

private class WebRtcMoveCommands extends RPCCommands {
	public function new() {}

	@:rpc public function add(a:Int, b:Int):RPCResponse<Int> {}

	@:rpc public function move(x:Int):Void {}
}

private class WebRtcMoveHandler extends RPCHandler {
	public var moves:Array<Int> = [];

	public function new() {}

	@:rpc public function add(a:Int, b:Int):Int {
		return a + b;
	}

	@:rpc public function move(x:Int):Void {
		moves.push(x);
	}
}
