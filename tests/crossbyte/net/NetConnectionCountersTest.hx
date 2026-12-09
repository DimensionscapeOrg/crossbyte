package crossbyte.net;

import crossbyte.io.ByteArray;
import crossbyte.io.ByteArrayInput;
import crossbyte.rpc.RPCCommands;
import crossbyte.rpc.RPCHandler;
import crossbyte.rpc.RPCResponse;
import crossbyte.rpc.RPCSession;
import haxe.io.Bytes;
import utest.Assert;
import utest.Async;

/**
	What a connection says it has sent and received (`bytesSent`,
	`bytesReceived`, `messagesSent`, `messagesReceived`), over each transport
	`NetConnection` adapts: known amounts each way, checked at both ends,
	with a WebSocket's frame headers and local IPC's frame lengths counted
	where CrossByte frames them.
**/
class NetConnectionCountersTest extends utest.Test {
	// 100, 200 and 1,000 bytes: a WebSocket frames the first with a
	// two-byte header and the others, past 125, with four, and a client adds
	// a four-byte mask to each.
	private static final SIZES:Array<Int> = [100, 200, 1000];
	private static inline var TOTAL:Int = 1300;
	private static inline var ANSWER:Int = 100;

	public function testANewConnectionHasCountedNothing():Void {
		#if (cpp || java || jvm || eval || nodejs)
		var connection = new NetConnection("tcp://127.0.0.1:9");
		Assert.equals(0.0, connection.bytesSent);
		Assert.equals(0.0, connection.bytesReceived);
		Assert.equals(0.0, connection.messagesSent);
		Assert.equals(0.0, connection.messagesReceived);
		connection.close();
		#else
		Assert.pass();
		#end
	}

	#if (cpp || java || jvm || eval || nodejs)
	/**
		TCP carries no framing of CrossByte's: both ends count the bytes
		exactly. Arrivals are what `messagesReceived` counts there, as many as
		the reader was called for, which the peer's sends do not decide.
		Read once the connection has closed, the totals are still there, and
		the socket wrapped again carries them.
	**/
	@:timeout(20000)
	public function testTcpCountsBothWays(async:Async):Void {
		__exchange("tcp", null, (client, server) -> {
			Assert.equals(TOTAL * 1.0, client.bytesSent);
			Assert.equals(TOTAL * 1.0, server.bytesReceived);
			Assert.equals(3.0, client.messagesSent);
			Assert.isTrue(server.messagesReceived >= 1 && server.messagesReceived <= 3, "arrivals: " + server.messagesReceived);
			Assert.equals(ANSWER * 1.0, server.bytesSent);
			Assert.equals(ANSWER * 1.0, client.bytesReceived);
			Assert.equals(1.0, server.messagesSent);
			Assert.equals(1.0, client.messagesReceived);

			// The same socket wrapped again: the bytes are the socket's.
			var again:NetConnection = NetConnection.fromSocket(NetConnection.toSocket(client));
			Assert.equals(client.bytesSent, again.bytesSent);
			Assert.equals(client.bytesReceived, again.bytesReceived);

			client.close();
			Assert.equals(TOTAL * 1.0, client.bytesSent, "closing lost the total");
			Assert.equals(ANSWER * 1.0, client.bytesReceived, "closing lost the total");
		}, async);
	}
	#end

	#if (cpp || java || jvm || nodejs)
	/** Over TLS the plaintext is counted: what CrossByte hands to the TLS layer and takes from it. **/
	@:timeout(20000)
	public function testTlsCountsThePlaintext(async:Async):Void {
		var fixture = TLSTestFixture.trusted();
		if (fixture == null) {
			Assert.warn("no certificate toolchain on this machine; the case did not run");
			async.done();
			return;
		}
		__exchange("tls", {host: {certificate: fixture.certificate, key: fixture.key}, dial: {certAuthority: fixture.certificate}}, (client, server) -> {
			Assert.equals(TOTAL * 1.0, client.bytesSent);
			Assert.equals(TOTAL * 1.0, server.bytesReceived);
			Assert.equals(ANSWER * 1.0, server.bytesSent);
			Assert.equals(ANSWER * 1.0, client.bytesReceived);
			Assert.equals(3.0, client.messagesSent);
			Assert.equals(1.0, client.messagesReceived);
		}, async);
	}

	/**
		A WebSocket's bytes are its frames whole: from the client, a two-byte
		header and a four-byte mask for a payload of up to 125 bytes and two
		more for one up to 65,535; from the server, unmasked, two. The
		opening handshake is counted too, before any message. A message is a
		message at both ends.
	**/
	@:timeout(20000)
	public function testAWebSocketCountsItsFrames(async:Async):Void {
		__exchange("ws", null, (client, server) -> {
			var framed:Float = (100 + 6) + (200 + 8) + (1000 + 8);
			Assert.equals(framed, client.bytesSent - __baseline.clientSent, "the client's frames: " + __baseline + " then " + client.bytesSent);
			Assert.equals(framed, server.bytesReceived - __baseline.serverReceived, "what the server read: " + __baseline + " then " + server.bytesReceived);
			Assert.equals(ANSWER + 2.0, server.bytesSent - __baseline.serverSent, "the server's frame: " + __baseline + " then " + server.bytesSent);
			Assert.equals(ANSWER + 2.0, client.bytesReceived - __baseline.clientReceived, "what the client read: " + __baseline + " then " + client.bytesReceived);
			Assert.isTrue(__baseline.clientSent > 0 && __baseline.clientReceived > 0, "the opening handshake was not counted");
			Assert.equals(__baseline.clientSent, __baseline.serverReceived, "the two ends disagree on the handshake");
			Assert.equals(__baseline.serverSent, __baseline.clientReceived, "the two ends disagree on the answer to it");
			Assert.equals(3.0, client.messagesSent);
			Assert.equals(3.0, server.messagesReceived);
			Assert.equals(1.0, server.messagesSent);
			Assert.equals(1.0, client.messagesReceived);
		}, async);
	}
	#end

	#if ((cpp || java || jvm || nodejs) && !eval)
	/**
		Reliable UDP counts its messages' own bytes: the session's headers,
		acknowledgements and retransmissions are below the connection and
		not in these.
	**/
	@:timeout(20000)
	public function testReliableUdpCountsItsMessages(async:Async):Void {
		__exchange("rudp", null, (client, server) -> {
			Assert.equals(TOTAL * 1.0, client.bytesSent);
			Assert.equals(TOTAL * 1.0, server.bytesReceived);
			Assert.equals(ANSWER * 1.0, server.bytesSent);
			Assert.equals(ANSWER * 1.0, client.bytesReceived);
			Assert.equals(3.0, client.messagesSent);
			Assert.equals(3.0, server.messagesReceived);
			Assert.equals(1.0, server.messagesSent);
			Assert.equals(1.0, client.messagesReceived);
		}, async);
	}
	#end

	#if (cpp || java || jvm || eval || nodejs)
	/**
		An RPC session counts nothing of its own: its frames are what its
		connection sends, once, and what one end sent the other received.
	**/
	@:timeout(20000)
	public function testAnRpcSessionIsCountedOnceByItsConnection(async:Async):Void {
		var serverConnection:INetConnection = null;
		// Kept: a discarded `new` fails the jvm's verifier here.
		var serverSessions:Array<RPCSession<Dynamic, Dynamic>> = [];
		var host = new NetHost("tcp://127.0.0.1:0", function(peer:INetConnection) {
			serverConnection = peer;
			serverSessions.push(new RPCSession(peer, null, new CountedHandler()));
		}, null, null, true);
		NetPump.until(() -> host.localPort != 0, 5.0, function(_) {
			var connection = new NetConnection('tcp://127.0.0.1:${host.localPort}');
			var commands = new CountedCommands();
			var session = new RPCSession<CountedCommands>(connection, commands);
			var answers:Array<RPCResponse<Bytes>> = [];
			NetPump.until(() -> session.up && serverConnection != null, 5.0, function(_) {
				for (i in 0...5) {
					answers.push(commands.echo(Bytes.alloc(1000)));
				}
				var settled = () -> answers.filter(a -> !a.completed).length == 0 && serverConnection.bytesReceived == connection.bytesSent
					&& connection.bytesReceived == serverConnection.bytesSent;
				NetPump.until(settled, 10.0, function(_) {
					Assert.isTrue(answers.filter(a -> a.succeeded).length == 5, "not every call was answered");
					Assert.isTrue(connection.bytesSent > 5000, "the calls' bytes: " + connection.bytesSent);
					Assert.equals(connection.bytesSent, serverConnection.bytesReceived, "one end counted what the other did not");
					Assert.equals(serverConnection.bytesSent, connection.bytesReceived, "one end counted what the other did not");
					session.close();
					host.close();
					async.done();
				});
			});
		});
	}
	#end

	/**
		Local IPC counts each message's four-byte frame length with it; a
		connection wrapped as a `NetConnection` says what the
		`LocalConnection` it wraps says.
	**/
	public function testLocalIpcCountsItsFrames():Void {
		#if (cpp && (windows || linux || mac || macos))
		var name = "__cb_counters_" + Std.random(1000000) + "_" + Std.int(haxe.Timer.stamp() * 1000);
		var server = new crossbyte.ipc.LocalConnection();
		var client = new crossbyte.ipc.LocalConnection();
		var readyCount = 0;
		var received = 0;
		var answered = 0;
		server.onReady = () -> readyCount++;
		server.onData = input -> {
			received += input.bytesAvailable;
			if (received >= TOTAL) {
				server.send(__bytes(ANSWER));
			}
		};
		server.readEnabled = true;
		server.listen(name);
		client.onReady = () -> readyCount++;
		client.onData = input -> answered += input.bytesAvailable;
		client.readEnabled = true;
		client.connect(name);
		var wrapped:NetConnection = NetConnection.fromLocalConnection(client);
		try {
			__pumpUntil(() -> readyCount == 2 && server.connected && client.connected, 5.0);
			for (size in SIZES) {
				wrapped.send(__bytes(size));
			}
			__pumpUntil(() -> answered >= ANSWER, 5.0);
			Assert.equals(TOTAL + 12.0, client.bytesSent);
			Assert.equals(TOTAL + 12.0, server.bytesReceived);
			Assert.equals(ANSWER + 4.0, server.bytesSent);
			Assert.equals(ANSWER + 4.0, client.bytesReceived);
			Assert.equals(3.0, client.messagesSent);
			Assert.equals(3.0, server.messagesReceived);
			Assert.equals(1.0, client.messagesReceived);
			Assert.equals(client.bytesSent, wrapped.bytesSent, "the wrapper said something else");
			Assert.equals(client.bytesReceived, wrapped.bytesReceived, "the wrapper said something else");
			Assert.equals(client.messagesSent, wrapped.messagesSent);
			Assert.equals(client.messagesReceived, wrapped.messagesReceived);
		} catch (e:Dynamic) {
			try client.close() catch (_:Dynamic) {}
			try server.close() catch (_:Dynamic) {}
			throw e;
		}
		try client.close() catch (_:Dynamic) {}
		try server.close() catch (_:Dynamic) {}
		#else
		Assert.pass();
		#end
	}

	#if (cpp || java || jvm || eval || nodejs)
	// What each end had counted once both were up, before the messages: a
	// WebSocket's opening handshake.
	private var __baseline:{clientSent:Float, clientReceived:Float, serverSent:Float, serverReceived:Float};

	/**
		Dials `scheme`, sends `SIZES` from the client and, once they have all
		arrived, `ANSWER` bytes back, then calls `check` with both ends once
		the answer is in.
	**/
	private function __exchange(scheme:String, tls:Null<{host:TLSOptions, dial:TLSOptions}>, check:(NetConnection, NetConnection) -> Void,
			async:Async):Void {
		var server:NetConnection = null;
		var received = 0;
		var host = new NetHost('$scheme://127.0.0.1:0', function(peer:INetConnection) {
			server = NetConnection.fromINetConnection(peer);
			peer.onData = (input:ByteArrayInput) -> {
				received += input.bytesAvailable;
				input.position = input.length;
				if (received == TOTAL) {
					peer.send(__bytes(ANSWER));
				}
			};
			peer.readEnabled = true;
		}, null, null, true, tls == null ? null : tls.host);
		NetPump.until(() -> host.localPort != 0, 5.0, function(_) {
			var ready = false;
			var answered = 0;
			var uri = '$scheme://127.0.0.1:${host.localPort}' + (scheme == "ws" ? "/" : "");
			var client:NetConnection = #if !(js && !nodejs) tls != null ? new NetConnection(uri, null, () -> ready = true, null, null, false,
				tls.dial) : #end new NetConnection(uri, null, () -> ready = true);
			client.onData = input -> {
				answered += input.bytesAvailable;
				input.position = input.length;
			};
			client.readEnabled = true;
			NetPump.until(() -> ready && server != null, 10.0, function(_) {
				Assert.isTrue(ready && server != null, '$scheme: the connection never came up');
				if (!ready || server == null) {
					client.close();
					host.close();
					async.done();
					return;
				}
				__baseline = {
					clientSent: client.bytesSent,
					clientReceived: client.bytesReceived,
					serverSent: server.bytesSent,
					serverReceived: server.bytesReceived
				};
				for (size in SIZES) {
					client.send(__bytes(size));
				}
				NetPump.until(() -> answered >= ANSWER, 10.0, function(_) {
					Assert.equals(TOTAL, received, '$scheme: the server read');
					Assert.equals(ANSWER, answered, '$scheme: the client read');
					check(client, server);
					client.close();
					host.close();
					async.done();
				});
			});
		});
	}
	#end

	private static function __bytes(length:Int):ByteArray {
		var bytes = new ByteArray();
		for (i in 0...length) {
			bytes.writeByte((i * 7) & 0xFF);
		}
		bytes.position = 0;
		return bytes;
	}

	#if cpp
	private static function __pumpUntil(done:Void->Bool, timeout:Float):Void {
		var runtime = crossbyte.core.CrossByte.current();
		var deadline = haxe.Timer.stamp() + timeout;
		while (!done() && haxe.Timer.stamp() < deadline) {
			runtime.pump(1 / 60, 0);
			crossbyte.sys.System.sleep(0.001);
		}
	}
	#end
}

#if (cpp || java || jvm || eval || nodejs)
private class CountedCommands extends RPCCommands {
	public function new() {}

	@:rpc public function echo(blob:Bytes):RPCResponse<Bytes> {}
}

private class CountedHandler extends RPCHandler {
	public function new() {}

	@:rpc public function echo(blob:Bytes):Bytes {
		return blob;
	}
}
#end
