package crossbyte.net;

import crossbyte.core.CrossByte;
import crossbyte.events.Event;
import crossbyte.events.ProgressEvent;
import crossbyte.events.ReliableDatagramSocketConnectEvent;
import crossbyte.io.ByteArray;
import utest.Assert;
import crossbyte.test.Require;

@:access(crossbyte.net.Socket)
@:access(crossbyte.net.WebSocket)
class NetConnectionTest extends utest.Test {
	public function testFromSocketWithConnectedSocketInvokesReadyCallback():Void {
		#if !cpp
		Assert.isTrue(true);
		return;
		#end

		var server = new ServerSocket();
		var client = new Socket();
		var accepted:Socket = null;
		var readyCount = 0;
		var wrapped:NetConnection = null;

		server.addEventListener(crossbyte.events.ServerSocketConnectEvent.CONNECT, event -> {
			accepted = event.socket;
		});

		try {
			server.bind(0, "127.0.0.1");
			server.listen();
			client.connect("127.0.0.1", server.localPort);

			pumpUntil(() -> accepted != null, 2.0);

			wrapped = NetConnection.fromSocketWith(accepted, null, () -> readyCount++, null, null);

			Require.notNull(wrapped);
			Assert.equals(1, readyCount);
			Assert.isTrue(wrapped.connected);
		} catch (e:Dynamic) {
			closeQuietly(client);
			closeQuietly(accepted);
			closeServerQuietly(server);
			throw e;
		}

		closeQuietly(client);
		closeQuietly(accepted);
		closeServerQuietly(server);
	}

	public function testUdpProtocolIsRejectedByNetConnectionConstructor():Void {
		Assert.raises(() -> new NetConnection("udp://127.0.0.1:9000"), crossbyte.errors.ArgumentError);
	}

	public function testWebSocketConnectionAdaptsReadyDataAndCloseEvents():Void {
		var socket = new WebSocket();
		var connection = NetConnection.fromWebSocket(socket);
		var readyCount = 0;
		var closed:Reason = null;
		var received:String = null;

		connection.onReady = () -> readyCount++;
		connection.onClose = reason -> closed = reason;
		connection.onData = input -> {
			received = input.readUtfBytes(input.length);
		};
		connection.readEnabled = true;

		socket.__input = new ByteArray();
		socket.__input.writeUtfBytes("hello");
		socket.__input.position = 0;
		socket.dispatchEvent(new Event(Event.CONNECT));
		socket.dispatchEvent(new ProgressEvent(ProgressEvent.SOCKET_DATA, socket.__input.length, 0));
		socket.dispatchEvent(new Event(Event.CLOSE));

		Assert.equals(1, readyCount);
		Assert.equals("hello", received);
		Assert.equals(Reason.Closed, closed);
		Assert.equals(socket, NetConnection.toWebSocket(connection));
	}

	public function testInterfaceRoundTripKeepsWrappedTransport():Void {
		var socket = new WebSocket();
		var connection = NetConnection.fromWebSocket(socket);
		var asInterface:INetConnection = connection;
		var restored:NetConnection = asInterface;

		Assert.equals(Protocol.WEBSOCKET, restored.protocol);
		Assert.equals(socket, NetConnection.toWebSocket(restored));
	}

	public function testLocalUriBuildsConnectedLocalTransport():Void {
		#if !cpp
		Assert.pass();
		return;
		#elseif android
		// No LocalConnection on Android: a local:// connection is refused,
		// and says why, rather than failing somewhere further along.
		try {
			new NetConnection("local://__crossbyte_netconnection_local_android");
			Assert.fail("local:// was taken on Android");
		} catch (e:crossbyte.errors.IllegalOperationError) {
			Assert.isTrue(e.message.indexOf("Android") >= 0, "the refusal does not name Android: " + e.message);
		}
		return;
		#end

		var name = '__crossbyte_netconnection_local_${Std.int(Sys.time() * 1000)}_${Std.random(1000000)}'; // time of day: a name no other run has used
		var server = new crossbyte.ipc.LocalConnection();
		var client:NetConnection = null;
		var received:String = null;

		try {
			server.onData = input -> received = input.readUtfBytes(input.length);
			server.readEnabled = true;
			server.listen(name);

			client = new NetConnection('local://$name');
			pumpUntil(() -> server.connected && client.connected, 2.0);

			client.send(bytesOf("uri-local"));
			pumpUntil(() -> received != null, 2.0);

			Assert.equals(Protocol.LOCAL, client.protocol);
			Assert.notNull(NetConnection.toLocalConnection(client));
			Assert.equals("uri-local", received);
		} catch (e:Dynamic) {
			closeNetQuietly(client);
			try {
				server.close();
			} catch (_:Dynamic) {}
			throw e;
		}

		closeNetQuietly(client);
		server.close();
	}

	public function testReliableDatagramConnectionReceivesDataWhenReadEnabled():Void {
		if (!ReliableDatagramSocket.isSupported) {
			Assert.isFalse(ReliableDatagramSocket.isSupported);
			return;
		}

		var server = new ReliableDatagramServerSocket();
		var client:NetConnection = null;
		var accepted:NetConnection = null;
		var received:String = null;
		var readyCount = 0;

		try {
			server.bind(0, "127.0.0.1");
			server.addEventListener(ReliableDatagramSocketConnectEvent.CONNECT, event -> {
				accepted = NetConnection.fromReliableDatagramSocket(event.socket);
				accepted.onData = input -> received = input.readUtfBytes(input.length);
				accepted.readEnabled = true;
			});
			server.listen();

			client = new NetConnection('rudp://127.0.0.1:${server.localPort}', null, () -> readyCount++);
			pumpUntil(() -> client.connected && accepted != null && accepted.connected, 2.0);

			client.send(bytesOf("reliable"));
			pumpUntil(() -> received != null, 2.0);

			Assert.equals(1, readyCount);
			Assert.equals(Protocol.RUDP, client.protocol);
			Assert.equals(Protocol.RUDP, accepted.protocol);
			Assert.equals("reliable", received);
			Assert.notNull(NetConnection.toReliableDatagramSocket(client));
			Assert.isNull(NetConnection.toSocket(client));
		} catch (e:Dynamic) {
			closeNetQuietly(client);
			closeNetQuietly(accepted);
			closeReliableServerQuietly(server);
			throw e;
		}

		closeNetQuietly(client);
		closeNetQuietly(accepted);
		closeReliableServerQuietly(server);
	}

	private static function bytesOf(value:String):ByteArray {
		var bytes = new ByteArray();
		bytes.writeUtfBytes(value);
		bytes.position = 0;
		return bytes;
	}

	private static function pumpUntil(done:Void->Bool, timeout:Float):Void {
		var runtime = CrossByte.current();
		var deadline = haxe.Timer.stamp() + timeout;
		while (!done() && haxe.Timer.stamp() < deadline) {
			runtime.pump(1 / 60, 0);
			crossbyte.sys.System.sleep(0.001);
		}
	}

	private static function closeQuietly(socket:Socket):Void {
		try {
			if (socket != null && socket.__socket != null) {
				socket.close();
			}
		} catch (_:Dynamic) {}
	}

	private static function closeServerQuietly(server:ServerSocket):Void {
		try {
			if (server != null && server.listening) {
				server.close();
			}
		} catch (_:Dynamic) {}
	}

	private static function closeNetQuietly(connection:NetConnection):Void {
		try {
			if (connection != null) {
				connection.close();
			}
		} catch (_:Dynamic) {}
	}

	private static function closeReliableServerQuietly(server:ReliableDatagramServerSocket):Void {
		try {
			if (server != null) {
				server.close();
			}
		} catch (_:Dynamic) {}
	}
}
