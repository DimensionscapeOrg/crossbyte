package crossbyte._internal.quic;

import haxe.io.Bytes;
import utest.Assert;
import utest.Async;
#if !(js && !nodejs)
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.QuicTlsFixture;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import crossbyte._internal.quic.tls.TlsSigner;
import crossbyte.events.DatagramSocketDataEvent;
import crossbyte.http.HTTPTestSupport;
import crossbyte.io.ByteArray;
import crossbyte.net.DatagramSocket;
#end

/**
	QUIC endpoints on real UDP sockets over loopback: a client and a server
	each on a socket of its own, on one runtime. What the simulated network
	cannot show: routing by connection ID, the Retry and Version Negotiation
	the server's endpoint answers with, the stateless reset for a connection
	it no longer has, and a client that moves to another port.

	Asynchronous, so Node runs it too.
**/
class QuicEndpointTest extends utest.Test {
	#if !(js && !nodejs)
	@:timeout(20000)
	public function testAStreamEchoesOverUdp(async:Async):Void {
		var rig:Null<Rig> = Rig.make(async);
		if (rig == null) {
			return;
		}
		rig.server.onConnection = QuicConnectionTest.echo;
		rig.start(() -> {
			var c:QuicConnection = rig.connect();
			pump(() -> c.handshakeConfirmed, 5, (ok) -> {
				Assert.isTrue(ok, 'no handshake: ${c.closeReason}');
				Assert.equals(1, rig.server.connections.length);
				var data:Bytes = QuicConnectionTest.pattern(100000, 3);
				var result:Array<Bytes> = [];
				QuicConnectionTest.exchange(c, data, result);
				var server:QuicConnection = rig.server.connections[0];
				// Path MTU discovery where the socket refuses to fragment:
				// natively, and loopback carries all it tries.
				var found:Void->Bool = () -> !c.pathMtuDiscovery || (c.pathMtu.size == 1452 && server.pathMtu.size == 1452);
				pump(() -> result.length == 1 && found(), 10, (ok) -> {
					Assert.isTrue(ok, 'no echo, or no MTU found: ${c.pathMtu.size} and ${server.pathMtu.size}');
					if (ok) {
						Assert.equals(0, data.compare(result[0]));
					}
					#if cpp
					var name:String = Sys.systemName();
					if (name == "Windows" || name == "Linux") {
						Assert.isTrue(c.pathMtuDiscovery && server.pathMtuDiscovery, "DF set on both sockets");
					}
					#else
					// Node and the JDK cannot set DF: 1200, which every path carries.
					Assert.isFalse(c.pathMtuDiscovery);
					Assert.equals(1200, c.pathMtu.size);
					#end
					rig.close();
					async.done();
				});
			});
		});
	}

	@:timeout(20000)
	public function testARetryIsAskedAndAnswered(async:Async):Void {
		var rig:Null<Rig> = Rig.make(async);
		if (rig == null) {
			return;
		}
		rig.server.alwaysRetry = true;
		rig.start(() -> {
			var c:QuicConnection = rig.connect();
			pump(() -> c.handshakeConfirmed && rig.server.connections.length == 1 && rig.server.connections[0].handshakeConfirmed, 5, (ok) -> {
				Assert.isTrue(ok, 'no handshake: ${c.closeReason}');
				Assert.isTrue(@:privateAccess c.__retried);
				if (ok) {
					Assert.equals(c.originalDcid.toHex(), rig.server.connections[0].originalDcid.toHex());
				}
				rig.close();
				async.done();
			});
		});
	}

	@:timeout(30000)
	public function testManyConnectionsShareASocket(async:Async):Void {
		var rig:Null<Rig> = Rig.make(async);
		if (rig == null) {
			return;
		}
		rig.server.onConnection = QuicConnectionTest.echo;
		rig.start(() -> {
			var connections:Array<QuicConnection> = [for (_ in 0...20) rig.connect()];
			var results:Array<Bytes> = [];
			var started:Bool = false;
			pump(() -> {
				var all:Bool = true;
				for (c in connections) {
					all = all && c.handshakeConfirmed;
				}
				if (all && !started) {
					started = true;
					for (i in 0...connections.length) {
						QuicConnectionTest.exchange(connections[i], QuicConnectionTest.pattern(2000, i), results);
					}
				}
				return results.length == connections.length;
			}, 20, (ok) -> {
				Assert.isTrue(ok, 'finished ${results.length} of ${connections.length}');
				Assert.equals(20, rig.server.connections.length);
				rig.close();
				async.done();
			});
		});
	}

	@:timeout(30000)
	public function testAClientThatMovesKeepsItsConnection(async:Async):Void {
		var rig:Null<Rig> = Rig.make(async);
		if (rig == null) {
			return;
		}
		rig.server.onConnection = QuicConnectionTest.echo;
		rig.start(() -> {
			var c:QuicConnection = rig.connect();
			pump(() -> c.handshakeConfirmed, 5, (ok) -> {
				Assert.isTrue(ok, 'no handshake: ${c.closeReason}');
				var before:Int = rig.client.localPort;
				var oldCid:String = c.remoteCid.toHex();
				rig.client.rebind("127.0.0.1");
				Assert.notEquals(oldCid, c.remoteCid.toHex(), "a fresh connection ID for the new address");
				var data:Bytes = QuicConnectionTest.pattern(50000, 8);
				var result:Array<Bytes> = [];
				QuicConnectionTest.exchange(c, data, result);
				rig.client.flush(c);
				var server:QuicConnection = rig.server.connections[0];
				pump(() -> result.length == 1 && server.pathValidated && !__issued(server, 0.0), 10, (ok) -> {
					Assert.isTrue(ok, 'echo ${result.length}, validated ${rig.server.connections[0].pathValidated}');
					if (ok) {
						Assert.equals(0, data.compare(result[0]));
						var after:Int = rig.client.localPort;
						Assert.notEquals(before, after);
						Assert.equals(after, rig.server.connections[0].peerPort);
						// The first connection ID is retired, and one issued in its place.
						Assert.equals(4, @:privateAccess server.__issued.length);
					}
					rig.close();
					async.done();
				});
			});
		});
	}

	@:timeout(30000)
	public function testAServerThatLostTheConnectionResetsIt(async:Async):Void {
		var rig:Null<Rig> = Rig.make(async, Bytes.ofHex("00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"));
		if (rig == null) {
			return;
		}
		rig.start(() -> {
			var c:QuicConnection = rig.connect();
			pump(() -> c.handshakeConfirmed, 5, (ok) -> {
				Assert.isTrue(ok, 'no handshake: ${c.closeReason}');
				rig.crashAndRestartServer(() -> {
					// Something the new server cannot place.
					QuicConnectionTest.exchange(c, QuicConnectionTest.pattern(100, 1), []);
					rig.client.flush(c);
					pump(() -> c.state >= QuicConnection.DRAINING, 5, (ok) -> {
						Assert.isTrue(ok, 'still ${c.state}');
						Assert.equals("stateless reset", c.closeReason);
						rig.close();
						async.done();
					});
				});
			});
		});
	}

	@:timeout(20000)
	public function testAnUnknownVersionGetsVersionNegotiation(async:Async):Void {
		var rig:Null<Rig> = Rig.make(async);
		if (rig == null) {
			return;
		}
		rig.start(() -> {
			var socket:DatagramSocket = new DatagramSocket();
			socket.bind(0, "127.0.0.1");
			var answer:Null<Bytes> = null;
			socket.addEventListener(DatagramSocketDataEvent.DATA, (e:DatagramSocketDataEvent) -> {
				var copy:Bytes = Bytes.alloc(e.data.length);
				copy.blit(0, e.data, 0, e.data.length);
				answer = copy;
			});
			socket.receive();
			var packet:ByteArray = new ByteArray(1200);
			packet[0] = 0xc3;
			packet[1] = 0x1a;
			packet[2] = 0x2a;
			packet[3] = 0x3a;
			packet[4] = 0x4a;
			packet[5] = 8;
			packet[14] = 4;
			socket.send(packet, 0, 1200, "127.0.0.1", rig.server.localPort);
			pump(() -> answer != null, 5, (ok) -> {
				Assert.isTrue(ok, "no answer");
				if (ok) {
					var h:QuicPacketHeader = new QuicPacketHeader();
					Assert.isTrue(h.parse(answer, 0, answer.length, 0));
					Assert.equals(QuicPacketType.VERSION_NEGOTIATION, h.type);
					Assert.equals(4, h.dcidLength, "the client's source ID");
					var r:QuicReader = new QuicReader(answer, h.versionsOffset, answer.length);
					Assert.equals(QuicVersion.V1, r.u32());
					Assert.equals(0, rig.server.connections.length);
				}
				socket.close();
				rig.close();
				async.done();
			});
		});
	}

	private static function __issued(c:QuicConnection, sequence:Float):Bool {
		for (i in @:privateAccess c.__issued) {
			if (i.sequence == sequence) {
				return true;
			}
		}
		return false;
	}

	private static function pump(done:Void->Bool, timeout:Float, then:Bool->Void):Void {
		HTTPTestSupport.pumpUntilAsync(done, timeout, then);
	}
	#end
}

#if !(js && !nodejs)
/** A server endpoint and a client endpoint on loopback. **/
private class Rig {
	public var server:QuicEndpoint;
	public var client:QuicEndpoint;

	@:noCompletion private var __fixture:QuicTlsFixture;
	@:noCompletion private var __resetKey:Null<Bytes>;
	@:noCompletion private var __tls:QuicTlsServerConfig;

	function new() {}

	public static function make(async:Async, ?resetKey:Bytes):Null<Rig> {
		if (!DatagramSocket.isSupported || !QuicCrypto.isSupported) {
			Assert.pass();
			async.done();
			return null;
		}
		var fixture:Null<QuicTlsFixture> = QuicTlsFixture.get();
		if (fixture == null) {
			Assert.pass();
			async.done();
			return null;
		}
		var rig:Rig = new Rig();
		rig.__fixture = fixture;
		rig.__resetKey = resetKey;
		rig.__tls = new QuicTlsServerConfig([fixture.ecLeaf], new TlsSigner(fixture.ecKey));
		rig.__tls.alpn = ["hq-interop"];
		rig.server = new QuicEndpoint(new QuicConnectionConfig(), resetKey);
		rig.client = new QuicEndpoint(new QuicConnectionConfig());
		return rig;
	}

	/** Listens, then calls `ready` once the port is known: on Node, not at once. **/
	public function start(ready:Void->Void):Void {
		server.listen(0, "127.0.0.1", __tls);
		HTTPTestSupport.pumpUntilAsync(() -> server.localPort > 0, 5, (ok) -> {
			Assert.isTrue(ok, "the server did not bind");
			ready();
		});
	}

	public function connect():QuicConnection {
		var tls:QuicTlsClientConfig = new QuicTlsClientConfig();
		tls.serverName = "localhost";
		tls.alpn = ["hq-interop"];
		tls.trustedRoots = [__fixture.root];
		return client.connect("127.0.0.1", server.localPort, tls);
	}

	/** The server's process gone and back: its socket closed with nothing said, a new endpoint on the same port with the same reset key. **/
	public function crashAndRestartServer(then:Void->Void):Void {
		var port:Int = server.localPort;
		var socket:DatagramSocket = @:privateAccess server.__socket;
		socket.__setReceiver(null);
		socket.close();
		@:privateAccess server.__socket = null;
		for (c in server.connections.copy()) {
			@:privateAccess server.__forget(c);
		}
		server = new QuicEndpoint(new QuicConnectionConfig(), __resetKey);
		server.listen(port, "127.0.0.1", __tls);
		HTTPTestSupport.pumpUntilAsync(() -> server.localPort > 0, 5, (ok) -> {
			Assert.isTrue(ok, "the server did not bind again");
			then();
		});
	}

	public function close():Void {
		client.close();
		server.close();
	}
}
#end
