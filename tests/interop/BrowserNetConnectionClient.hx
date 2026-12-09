import crossbyte.io.ByteArray;
import crossbyte.io.ByteArrayInput;
import crossbyte.net.DeliveryMode;
import crossbyte.net.NetConnection;
import crossbyte.net.NetConnectionBase;
import crossbyte.net.Protocol;
import crossbyte.net.Reason;

/**
	The page half of `ci/interop`'s NetConnection case: CrossByte in a
	browser dialling a native `NetHost` with `webrtc+ws://`, as a browser
	player dials a game server, signalled over the WebSocket the URI names
	and carried on the page's own `RTCPeerConnection`.

	The harness calls `window.__dialNetConnection(url)` and reads what
	happened from `window.__netconnection`: whether it came up, as which
	protocol, what came back on each channel, and how it ended. It sends
	five reliable messages, an unreliable one and two sequenced ones, and
	asks the host to answer on the unreliable channel; the host echoes the
	rest reliably (`BrowserInteropPeer`'s `nethost` mode).
**/
@:access(crossbyte.core.CrossByte)
class BrowserNetConnectionClient {
	static var state:Dynamic;
	static var connection:NetConnection;

	static function main():Void {
		new crossbyte.core.CrossByte(true, DEFAULT, true);

		state = {
			ready: false,
			protocol: null,
			remote: null,
			heard: [],
			errors: [],
			closed: null,
			failed: null
		};
		js.Syntax.code("window.__netconnection = {0}", state);
		js.Syntax.code("window.__dialNetConnection = {0}", dial);
		js.Syntax.code("window.__closeNetConnection = {0}", close);
	}

	static function dial(url:String):Void {
		try {
			connection = new NetConnection(url, onData, onReady, reason -> state.closed = Std.string(reason), reason -> {
				(state.errors : Array<String>).push(Std.string(reason));
			}, true);
		} catch (error:Dynamic) {
			state.failed = Std.string(error);
		}
	}

	static function onReady():Void {
		state.ready = true;
		state.protocol = connection.protocol == Protocol.WEBRTC ? "WebRTC" : Std.string(connection.protocol);
		state.remote = connection.remoteAddress + ":" + connection.remotePort;
		for (i in 0...5) {
			connection.send(bytes("r" + i));
		}
		(connection : NetConnectionBase).__sendWith(bytes("u"), DeliveryMode.UNRELIABLE);
		(connection : NetConnectionBase).__sendWith(bytes("s0"), DeliveryMode.sequenced(0));
		(connection : NetConnectionBase).__sendWith(bytes("s1"), DeliveryMode.sequenced(0));
		connection.send(bytes("lossy-please"));
	}

	static function onData(input:ByteArrayInput):Void {
		var message:ByteArray = cast input;
		(state.heard : Array<String>).push(message.readUtfBytes(message.bytesAvailable));
	}

	static function close():Void {
		if (connection != null) {
			connection.close();
		}
	}

	static function bytes(text:String):ByteArray {
		var bytes = new ByteArray();
		bytes.writeUtfBytes(text);
		bytes.position = 0;
		return bytes;
	}
}
