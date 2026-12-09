package crossbyte.net;

import crossbyte.rpc.RPCCommands;
import crossbyte.rpc.RPCHandler;
import crossbyte.rpc.RPCResponse;

// The calls RemotePeerTest makes of tests/android/AndroidPeerServer.hx, in a
// module of their own so the server builds without the test runner.

/** What the device asks of `AndroidPeerServer`. **/
class RemotePeerCommands extends RPCCommands {
	public function new() {}

	@:rpc public function add(a:Int, b:Int):RPCResponse<Int> {}

	@:rpc public function shout(text:String):RPCResponse<String> {}
}

/** What `AndroidPeerServer` answers. **/
class RemotePeerHandler extends RPCHandler {
	public function new() {}

	@:rpc public function add(a:Int, b:Int):Int {
		return a + b;
	}

	@:rpc public function shout(text:String):String {
		return text.toUpperCase();
	}
}
