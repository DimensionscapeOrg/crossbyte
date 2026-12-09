package crossbyte.net;

import crossbyte.io.ByteArray;
import crossbyte.net.RemotePeerRPC.RemotePeerCommands;
import crossbyte.rpc.RPCResponse;
import crossbyte.rpc.RPCSession;
import utest.Assert;
import utest.Async;

/**
	A `NetConnection` and an RPC session dialled over `tcp://` and `ws://` to
	a server on another machine, which loopback cannot stand in for: the
	device's own network stack, a route off it, and a peer that is not the
	same process.

	The server is `tests/android/AndroidPeerServer.hx`, run on the machine the
	device can reach. `CB_REMOTE_PEER` names it as `host:port`, the first of
	its four ports; an Android emulator reaches its host at 10.0.2.2. Without
	it each case passes and says it was not asked to run, so the suites that
	register it everywhere else stay green with no server.
**/
class RemotePeerTest extends utest.Test {
	#if (cpp || java || jvm || eval || nodejs)
	@:timeout(20000)
	public function testATcpConnectionCarriesDataToARemotePeer(async:Async):Void {
		__roundTrip("tcp", 0, async);
	}

	@:timeout(20000)
	public function testAWebSocketConnectionCarriesDataToARemotePeer(async:Async):Void {
		__roundTrip("ws", 1, async);
	}

	@:timeout(20000)
	public function testAnRpcCallGoesToARemotePeerOverTcp(async:Async):Void {
		__call("tcp", 2, async);
	}

	@:timeout(20000)
	public function testAnRpcCallGoesToARemotePeerOverAWebSocket(async:Async):Void {
		__call("ws", 3, async);
	}

	private static function __peer():{host:String, port:Int} {
		var value = Sys.getEnv("CB_REMOTE_PEER");
		if (value == null || value.length == 0) {
			return null;
		}
		var colon = value.lastIndexOf(":");
		return {host: value.substr(0, colon), port: Std.parseInt(value.substr(colon + 1))};
	}

	private static function __roundTrip(scheme:String, offset:Int, async:Async):Void {
		var peer = __peer();
		if (peer == null) {
			Assert.pass("CB_REMOTE_PEER is not set");
			async.done();
			return;
		}
		var heard:String = "";
		var ready:Bool = false;
		var failure:String = null;
		var uri = '$scheme://${peer.host}:${peer.port + offset}';
		var connection = new NetConnection(uri, input -> heard += input.readUtfBytes(input.bytesAvailable), () -> ready = true, null,
			reason -> failure = Std.string(reason), true);
		NetPump.until(() -> ready || failure != null, 10.0, function(_) {
			Assert.isTrue(ready, '$uri never became ready: $failure');
			var bytes = new ByteArray();
			bytes.writeUtfBytes("from the device over " + scheme);
			connection.send(bytes);
			var expected = ("from the device over " + scheme).toUpperCase();
			NetPump.until(() -> heard == expected || failure != null, 10.0, function(_) {
				Assert.equals(expected, heard, '$uri did not answer: $failure');
				Assert.isTrue(connection.connected);
				connection.close();
				async.done();
			});
		});
	}

	private static function __call(scheme:String, offset:Int, async:Async):Void {
		var peer = __peer();
		if (peer == null) {
			Assert.pass("CB_REMOTE_PEER is not set");
			async.done();
			return;
		}
		var uri = '$scheme://${peer.host}:${peer.port + offset}';
		var commands = new RemotePeerCommands();
		var session = RPCSession.dial(uri, commands);
		NetPump.until(() -> session.up, 10.0, function(_) {
			Assert.isTrue(session.up, 'the session to $uri never came up');
			var sum:RPCResponse<Int> = commands.add(40, 2);
			var shout:RPCResponse<String> = commands.shout("rpc over " + scheme);
			NetPump.until(() -> sum.completed && shout.completed, 10.0, function(_) {
				Assert.isTrue(sum.succeeded, "add failed: " + sum.error);
				Assert.equals(42, sum.result);
				Assert.isTrue(shout.succeeded, "shout failed: " + shout.error);
				Assert.equals(("rpc over " + scheme).toUpperCase(), shout.result);
				session.close();
				async.done();
			});
		});
	}
	#end
}
