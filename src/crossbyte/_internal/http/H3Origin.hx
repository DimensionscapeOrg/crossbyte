package crossbyte._internal.http;

// Not built for the browser, for the same reason as the rest of the server.
#if !(js && !nodejs)
import crossbyte._internal.quic.QuicConnection;
import crossbyte.core.CrossByte;
import crossbyte.events.Event;
import crossbyte.net.Socket;

/**
	What an HTTP/3 request's handler has in place of a socket: who the client
	is, whether its connection is up, and the `close` event when it ends.
	One for each QUIC connection, shared by its requests.

	Nothing is read or written through it: the connection's streams carry
	the requests and their responses (`H3ResponseWriter`).
**/
@:noCompletion
final class H3Origin extends Socket {
	private final __quic:QuicConnection;

	public function new(quic:QuicConnection) {
		super();
		__quic = quic;
		secure = true;
		#if nodejs
		__nodeRuntime = CrossByte.current();
		#else
		__cbInstance = CrossByte.current();
		#end
	}

	/** The connection has ended: whoever listens hears `close`. **/
	public function ended():Void {
		if (hasEventListener(Event.CLOSE)) {
			dispatchEvent(new Event(Event.CLOSE));
		}
	}

	@:noCompletion override private function get_connected():Bool {
		return __quic.state < QuicConnection.CLOSING;
	}

	@:noCompletion override private function get_remoteAddress():String {
		return __quic.peerAddress;
	}

	@:noCompletion override private function get_remotePort():Int {
		return __quic.peerPort;
	}

	@:noCompletion override private function get_outputBufferLength():Int {
		return 0;
	}

	// A response never ends its connection: every other request is on it too.
	override public function close():Void {}

	// What is written goes out on the connection's next turn.
	override public function flush():Void {}
}
#end
