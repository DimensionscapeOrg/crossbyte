import crossbyte.core.HostApplication;
import crossbyte.io.ByteArray;
import crossbyte.io.ByteArrayInput;
import crossbyte.net.INetConnection;
import crossbyte.net.NetHost;
import crossbyte.net.RemotePeerRPC.RemotePeerHandler;
import crossbyte.rpc.RPCSession;

/**
	The far end of `RemotePeerTest`, run on the machine a device under test can
	reach (an Android emulator reaches its host at 10.0.2.2).

	Four listeners from a base port, 47100 unless the first argument names
	another: `tcp://` and `ws://` that answer each message in upper case, then
	`tcp://` and `ws://` that answer `RemotePeerCommands` over RPC. It runs
	until stopped. They bind 127.0.0.1 unless the second argument names an
	address: an emulator's 10.0.2.2 arrives on the host's loopback, and a
	phone on the network needs 0.0.0.0.

	```sh
	haxe ci/android-peer-server.hxml
	export/android-peer-server/AndroidPeerServer.exe 47100 127.0.0.1
	```
**/
class AndroidPeerServer extends HostApplication {
	public static function main():Void {
		var args = Sys.args();
		var base:Null<Int> = args.length > 0 ? Std.parseInt(args[0]) : null;
		new AndroidPeerServer().serve(base != null ? base : 47100, args.length > 1 ? args[1] : "127.0.0.1");
	}

	private final __sessions:Array<RPCSession> = [];

	public function new() {
		super();
	}

	private function serve(base:Int, address:String):Void {
		var hosts:Array<NetHost> = [
			new NetHost('tcp://$address:$base', __echo, null, null, true),
			new NetHost('ws://$address:${base + 1}', __echo, null, null, true),
			new NetHost('tcp://$address:${base + 2}', __answer, null, null, true),
			new NetHost('ws://$address:${base + 3}', __answer, null, null, true)
		];
		Sys.println('AndroidPeerServer: tcp echo $base, ws echo ${base + 1}, tcp rpc ${base + 2}, ws rpc ${base + 3}');
		while (true) {
			advance(1 / 60, 0);
			crossbyte.sys.System.sleep(0.002);
		}
	}

	private static function __echo(peer:INetConnection):Void {
		Sys.println('echo: ${peer.remoteAddress}:${peer.remotePort} over ${peer.protocol}');
		peer.onData = (input:ByteArrayInput) -> {
			var out = new ByteArray();
			out.writeUtfBytes(input.readUtfBytes(input.bytesAvailable).toUpperCase());
			peer.send(out);
		};
		peer.readEnabled = true;
	}

	private function __answer(peer:INetConnection):Void {
		Sys.println('rpc: ${peer.remoteAddress}:${peer.remotePort} over ${peer.protocol}');
		__sessions.push(new RPCSession(peer, null, new RemotePeerHandler()));
	}
}
