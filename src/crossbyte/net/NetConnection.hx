package crossbyte.net;

// Built for the browser too, where tcp://, ws:// and wss:// are each a crossbyte.net.Socket, which a page makes as its own WebSocket.

import crossbyte.core.CrossByte;
import crossbyte.errors.IOError;
#if !js
import crossbyte.ipc.LocalConnection;
#end
import crossbyte.net.Endpoint.parseUrl;
import crossbyte.net._internal.CloseObservable;
import crossbyte.net._internal.RTCConnection;
import crossbyte.net._internal.RuntimeHandOff;
import crossbyte.net.rtc.PeerChannels;
import crossbyte.errors.SecurityError;
import crossbyte.events.IOErrorEvent;
import crossbyte.events.Event;
import crossbyte.events.WebSocketCloseEvent;
import crossbyte.events._internal.Arrivals;
import crossbyte.io.ByteArrayInput;
import crossbyte.events.ProgressEvent;
import crossbyte.events.OutputProgressEvent;
import crossbyte.io.ByteArray;
// The two events that belong to transports a page has not got.
#if !(js && !nodejs)
import crossbyte.events.DatagramSocketDataEvent;
import crossbyte.events.ReliableDatagramSocketConnectEvent;
#end

/**
 * High-level connection wrapper over CrossByte's supported stream transports.
 *
 * `NetConnection` normalizes TCP, WebSocket, local IPC, reliable datagram sockets
 * and WebRTC data channels behind the `INetConnection` contract. Use the callback properties for the hot
 * data path and the static conversion helpers when you need to reach the
 * underlying transport type.
 *
 * Over TCP, WebSocket, reliable UDP and WebRTC alike, a connection tells
 * its callbacks the same story, whatever its transport's own events are:
 *
 * - `onReady` once, when it is up.
 * - `onError` for what went wrong: a connect that failed (refused, not
 *   found, not made within its timeout) or a transport error. Reads stop
 *   there.
 * - `onClose` exactly once, when it is over, however it ended: closed by
 *   either end, failed, or timed out, before or after it was ready. It is
 *   given why: `Reason.Closed`, a WebSocket peer's `Reason.Code`, or the
 *   reason `onError` was given when that is what ended it. Nothing is
 *   called after it.
 *
 * A deadline that passed is `Reason.Timeout`, to both: a connect not made
 * within its socket's `connectTimeout`, and anything else its transport
 * reports as an `ioError` with `IOErrorEvent.TIMEOUT_ERROR_ID`. Output past
 * its transport's limit, for a peer that does not read, is
 * `Reason.Overflow`; `bytesPending`, `outputHighWater` and
 * `outputLowWater` say of a backlog before it gets that far.
 */
abstract NetConnection(NetConnectionBase) from NetConnectionBase to NetConnectionBase {
	/** Remote peer address. */
	public var remoteAddress(get, never):String;
	/** Remote peer port. */
	public var remotePort(get, never):Int;
	/** Local bound address. */
	public var localAddress(get, never):String;
	/** Local bound port. */
	public var localPort(get, never):Int;
	/** Active transport protocol. */
	public var protocol(get, set):Protocol;
	/** `true` while the wrapped transport is connected. */
	public var connected(get, never):Bool;
	/** Enables or disables delivery to `onData`. */
	public var readEnabled(get, set):Bool;
	/** Timestamp of the most recent inbound payload, in uptime seconds. */
	public var inTimestamp(get, set):Float;
	/** Timestamp of the most recent outbound payload, in uptime seconds. */
	public var outTimestamp(get, set):Float;
	/**
		Every byte sent since the connection opened, as a running total,
		CrossByte's own framing included where it frames (a WebSocket's frame
		headers, local IPC's frame lengths); see
		`NetConnectionBase.bytesSent` and `docs/limits.md` for each transport.
		Sample it twice for a rate.
	**/
	public var bytesSent(get, never):Float;
	/** Every byte received since the connection opened; see `bytesSent`. */
	public var bytesReceived(get, never):Float;
	/** How many messages were sent; see `NetConnectionBase.messagesSent`. */
	public var messagesSent(get, never):Float;
	/**
		How many times `onData` was called: a message each over WebSocket,
		local IPC and reliable UDP, an arrival each over TCP and in a page.
	**/
	public var messagesReceived(get, never):Float;
	/** Called when incoming data is available. */
	public var onData(get, set):ByteArrayInput->Void;
	/** Called once, when the connection is over, with why; see the class notes. */
	public var onClose(get, set):Reason->Void;
	/** Called when a connect fails or the transport reports an error; `onClose` follows. */
	public var onError(get, set):Reason->Void;
	/** Called once the connection becomes ready for I/O. */
	public var onReady(get, set):Void->Void;
	/**
		The bytes sent that have not gone yet; see
		`NetConnectionBase.bytesPending`.
	**/
	public var bytesPending(get, never):Int;
	/**
		How many bytes may wait unsent before `onOutputHigh` is called, `0`
		for none; see `NetConnectionBase.outputHighWater`. A server sending
		each client a stream of updates skips them for a client that is high,
		and sends it the whole state once it has drained:

		```haxe
		// Given connection:NetConnection.
		var behind = false;
		connection.outputHighWater = 256 * 1024;
		connection.outputLowWater = 32 * 1024;
		connection.onOutputHigh = () -> behind = true;
		connection.onOutputDrained = () -> behind = false;
		```
	**/
	public var outputHighWater(get, set):Int;
	/**
		Where what waits has to fall to for `onOutputDrained`; see
		`NetConnectionBase.outputLowWater`.
	**/
	public var outputLowWater(get, set):Int;
	/** Called once what waits unsent reaches `outputHighWater`. */
	public var onOutputHigh(get, set):Null<Void->Void>;
	/** Called once, after `onOutputHigh`, when what waits has fallen to `outputLowWater`. */
	public var onOutputDrained(get, set):Null<Void->Void>;

	/**
	 * Connects to a transport URI and wraps the resulting connection.
	 *
	 * Supported schemes are `tcp://`, `tls://` (TCP with TLS), `ws://`,
	 * `wss://`, `rudp://`, `local://` (natively only), and `webrtc+ws://` and
	 * `webrtc+wss://` (natively and in a browser). In a browser, `ws://`
	 * and `wss://` (and `tcp://`, since a page's `Socket` is a WebSocket)
	 * connect to a WebSocket server, as a `NetHost` made from a `ws://` or
	 * `wss://` URI is. Any other scheme throws an `ArgumentError` naming the
	 * ones this target takes.
	 *
	 * A `webrtc+ws://` or `webrtc+wss://` URI names a `NetHost` made from the
	 * same URI: this connects a WebSocket to the rest of it (`ws://` or
	 * `wss://`, its path included), offers WebRTC over it, and is ready once
	 * two data channels to the host are open, one reliable and ordered and
	 * one neither, when the WebSocket is closed. `send` goes on the reliable
	 * one; an RPC call given `DeliveryMode.UNRELIABLE` or
	 * `DeliveryMode.sequenced` goes on the other, as over a reliable UDP
	 * session's datagrams. See `crossbyte.net.rtc.PeerChannels`, and
	 * `fromSignalling` for a connection the application already has.
	 *
	 * A `tls://` or `wss://` connection verifies the server's certificate
	 * against the system's trust store, and presents none of its own. `tls`
	 * says otherwise: an authority to trust in place of the system's (a
	 * private CA, or a development server's own certificate), whether to
	 * verify at all, and a certificate and key to present to a server that
	 * requires one (see `TLSOptions`):
	 *
	 * ```haxe
	 * var connection = new NetConnection("tls://rpc.internal:7000", null, null, null, null, false, {
	 * 	certAuthority: Certificate.fromFile("cluster-ca.pem"),
	 * 	certificate: Certificate.fromFile("host.pem"),
	 * 	key: Key.fromFile("host.key")
	 * });
	 * ```
	 *
	 * A `local://` connect waits on the calling thread for a listener, for
	 * `LocalConnection.connectTimeout`'s default, 5 seconds. For another
	 * wait, make the `LocalConnection`, set its `connectTimeout`, connect it
	 * and wrap it with `fromLocalConnection`. The other transports connect
	 * without waiting.
	 *
	 * @throws crossbyte.errors.ArgumentError For `local://`, when no listener
	 * took the connection in that time, where the other transports report a
	 * failed connect through `onError` and `onClose` alone. For `tls` given
	 * with a scheme that is not `tls://`, `wss://` or `webrtc+wss://`, which
	 * would not use it, and for a certificate in it without its key. For
	 * `webrtc+` where WebRTC cannot run (`PeerChannels.isSupported`).
	 */
	public inline function new(uri:String, ?onData:ByteArrayInput->Void, ?onReady:Void->Void, ?onClose:Reason->Void, ?onError:Reason->Void,
			readEnabled:Bool = false #if !(js && !nodejs), ?tls:TLSOptions #end):Void {
		var endpoint:Endpoint = parseUrl(uri);
		var protocol:Protocol = endpoint.protocol;
		if (protocol == WEBRTC) {
			@:privateAccess RTCConnection.__requireSupport();
		}
		#if !(js && !nodejs)
		__checkTls(uri, endpoint, tls);
		#else
		if (protocol == TCP && endpoint.secure) {
			throw new crossbyte.errors.ArgumentError(__unsupported(uri));
		}
		#end
		this = switch (protocol) {
			case TCP:
				var socket:Socket = new Socket();
				#if !(js && !nodejs)
				__applyTls(socket, endpoint.secure, tls);
				#end
				var nc:TCPConnection = new TCPConnection(socket);
				nc.onData = onData;
				nc.onClose = onClose;
				nc.onReady = onReady;
				nc.onError = onError;
				nc.readEnabled = readEnabled;

				socket.connect(endpoint.address, endpoint.port);
				nc;
			#if !(js && !nodejs)
			case WEBSOCKET:
				var socket = new WebSocket();
				__applyTls(socket, endpoint.secure, tls);
				var nc = new WSConnection(socket);
				nc.onData = onData;
				nc.onClose = onClose;
				nc.onReady = onReady;
				nc.onError = onError;
				nc.readEnabled = readEnabled;

				socket.connect(endpoint.address + endpoint.resource, endpoint.port);
				nc;
			case RUDP:
				var socket = new ReliableDatagramSocket();
				var nc = new RUDPConnection(socket);
				nc.onData = onData;
				nc.onClose = onClose;
				nc.onReady = onReady;
				nc.onError = onError;
				nc.readEnabled = readEnabled;

				socket.connect(endpoint.address, endpoint.port);
				nc;
			#end
			#if !js
			case LOCAL:
				var connection = new LocalConnection();
				connection.onData = onData;
				connection.onClose = onClose;
				connection.onReady = onReady;
				connection.onError = onError;
				connection.readEnabled = readEnabled;
				connection.connect(endpoint.address);
				new NetConnectionAdapter(connection);
			#end
			case WEBRTC:
				var nc = __dialWebRTC(endpoint #if !(js && !nodejs), tls #end);
				nc.onData = onData;
				nc.onClose = onClose;
				nc.onReady = onReady;
				nc.onError = onError;
				nc.readEnabled = readEnabled;
				nc;
			#if (js && !nodejs)
			// In a page a Socket is the page's own WebSocket, so a ws:// or
			// wss:// URL is a Socket dialled with that scheme.
			case WEBSOCKET:
				var socket:Socket = new Socket();
				var nc:TCPConnection = new TCPConnection(socket);
				nc.onData = onData;
				nc.onClose = onClose;
				nc.onReady = onReady;
				nc.onError = onError;
				nc.readEnabled = readEnabled;

				socket.secure = endpoint.secure;
				socket.connect(endpoint.address + endpoint.resource, endpoint.port);
				nc;
			#end
			default:
				throw new crossbyte.errors.ArgumentError(__unsupported(uri));
		}
	}

	/**
		A connection to `uri` whose `local://` connect waits `connectTimeout`
		seconds for a listener rather than the default; any other URI as the
		constructor makes it. `RPCSession.dial` makes its single tries here.
	**/
	@:allow(crossbyte.rpc.RPCSession)
	@:noCompletion private static function __dialWithin(uri:String, connectTimeout:Float):NetConnection {
		#if !js
		var endpoint:Endpoint = parseUrl(uri);
		if (endpoint.protocol == LOCAL) {
			var connection = new LocalConnection();
			connection.connectTimeout = connectTimeout;
			connection.connect(endpoint.address);
			return fromLocalConnection(connection);
		}
		#end
		return new NetConnection(uri);
	}

	@:noCompletion private static function __unsupported(uri:String):String {
		#if (js && !nodejs)
		return 'NetConnection cannot connect to $uri: in a browser it takes tcp://, ws:// and wss:// (each a WebSocket to the server), and webrtc+ws:// and webrtc+wss://.';
		#elseif js
		return 'NetConnection cannot connect to $uri: it takes tcp://, tls://, ws://, wss:// and rudp:// (local://, webrtc+ws:// and webrtc+wss:// are native only).';
		#else
		return 'NetConnection cannot connect to $uri: it takes tcp://, tls://, ws://, wss://, rudp://, local://, webrtc+ws:// and webrtc+wss://'
			+ (LocalConnection.isSupported ? '.' : ' (local:// and webrtc+ native only).');
		#end
	}

	/**
		A WebRTC connection offered over a WebSocket to `endpoint`; out of
		the inlined constructor, which cannot make a `NetConnection` itself.
	**/
	@:noCompletion private static function __dialWebRTC(endpoint:Endpoint #if !(js && !nodejs), tls:Null<TLSOptions> #end):RTCConnection {
		return RTCConnection.dial(new NetConnection(__signallingUri(endpoint) #if !(js && !nodejs), null, null, null, null, false, tls #end), endpoint.address,
			endpoint.port);
	}

	/** The WebSocket a `webrtc+ws://` or `webrtc+wss://` endpoint is signalled over. **/
	@:noCompletion private static function __signallingUri(endpoint:Endpoint):String {
		final host:String = endpoint.address.indexOf(":") >= 0 ? "[" + endpoint.address + "]" : endpoint.address;
		return (endpoint.secure ? "wss://" : "ws://") + host + ":" + endpoint.port + endpoint.resource;
	}

	#if !(js && !nodejs)
	/** Refuses `tls` for a connection that would not use it, before anything is made. **/
	@:noCompletion private static function __checkTls(uri:String, endpoint:Endpoint, tls:Null<TLSOptions>):Void {
		if (tls == null) {
			return;
		}
		if (!endpoint.secure || (endpoint.protocol != TCP && endpoint.protocol != WEBSOCKET && endpoint.protocol != WEBRTC)) {
			throw new crossbyte.errors.ArgumentError("Only a tls://, wss:// or webrtc+wss:// connection takes TLS options; " + uri + " would not use them.");
		}
		if ((tls.certificate == null) != (tls.key == null)) {
			throw new crossbyte.errors.ArgumentError("A client certificate needs its key, and a key its certificate.");
		}
	}

	/** A `tls://` or `wss://` socket made secure, with what `tls` says, before it connects. **/
	@:noCompletion private static function __applyTls(socket:Socket, secure:Bool, tls:Null<TLSOptions>):Void {
		socket.secure = secure;
		if (!secure || tls == null) {
			return;
		}
		socket.verifyCert = tls.verifyCert != false;
		if (tls.certAuthority != null) {
			socket.certAuthority = tls.certAuthority;
		}
		socket.setCertificate(tls.certificate, tls.key);
	}
	#end

	@:to public inline function toINetConnection():INetConnection {
		return cast this;
	}

	/** Exposes the wrapped transport-specific value. */
	public inline function expose():Transport {
		return this.expose();
	}

	/**
		Sends `data`, all of its `length` bytes, over the wrapped transport.

		`data` is the caller's again as soon as this returns: every transport
		copies what it keeps to send later, so a buffer may be written over
		and sent again at once, and a payload a listener was handed for its
		call alone (a datagram's `event.data`) may be sent on from inside
		it. See `INetConnection.send`.
	**/
	public inline function send(data:ByteArray):Void {
		this.send(data);
	}

	/**
		Closes the wrapped transport, and tells `onClose` `Reason.Closed` if
		the connection had not already ended. On one that has (closed by
		its peer, failed, closed already), it does nothing, and does not
		throw.

		Over TCP, WebSocket and reliable UDP it may be called from any
		thread: from one that is not the connection's runtime's, the close is
		handed to the runtime and happens there after this returns, so
		`onClose` is called on the runtime's thread, as every other callback
		is.
	**/
	public inline function close():Void {
		this.close();
	}

	@:noCompletion private inline function get_remoteAddress():String {
		return (cast this : INetConnection).remoteAddress;
	}

	@:noCompletion private inline function get_remotePort():Int {
		return (cast this : INetConnection).remotePort;
	}

	@:noCompletion private inline function get_localAddress():String {
		return (cast this : INetConnection).localAddress;
	}

	@:noCompletion private inline function get_localPort():Int {
		return (cast this : INetConnection).localPort;
	}

	@:noCompletion private inline function get_protocol():Protocol {
		return this.protocol;
	}

	@:noCompletion private inline function set_protocol(value:Protocol):Protocol {
		return this.protocol = value;
	}

	@:noCompletion private inline function get_connected():Bool {
		return (cast this : INetConnection).connected;
	}

	@:noCompletion private inline function get_readEnabled():Bool {
		return (cast this : INetConnection).readEnabled;
	}

	@:noCompletion private inline function set_readEnabled(value:Bool):Bool {
		return (cast this : INetConnection).readEnabled = value;
	}

	@:noCompletion private inline function get_inTimestamp():Float {
		return this.inTimestamp;
	}

	@:noCompletion private inline function set_inTimestamp(value:Float):Float {
		this.inTimestamp = value;
		return value;
	}

	@:noCompletion private inline function get_outTimestamp():Float {
		return this.outTimestamp;
	}

	@:noCompletion private inline function set_outTimestamp(value:Float):Float {
		this.outTimestamp = value;
		return value;
	}

	@:noCompletion private inline function get_bytesSent():Float {
		return this.bytesSent;
	}

	@:noCompletion private inline function get_bytesReceived():Float {
		return this.bytesReceived;
	}

	@:noCompletion private inline function get_messagesSent():Float {
		return this.messagesSent;
	}

	@:noCompletion private inline function get_messagesReceived():Float {
		return this.messagesReceived;
	}

	@:noCompletion private inline function get_onData():ByteArrayInput->Void {
		return (cast this : INetConnection).onData;
	}

	@:noCompletion private inline function set_onData(value:ByteArrayInput->Void):ByteArrayInput->Void {
		return (cast this : INetConnection).onData = value;
	}

	@:noCompletion private inline function get_onClose():Reason->Void {
		return (cast this : INetConnection).onClose;
	}

	@:noCompletion private inline function set_onClose(value:Reason->Void):Reason->Void {
		return (cast this : INetConnection).onClose = value;
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return (cast this : INetConnection).onError;
	}

	@:noCompletion private inline function set_onError(value:Reason->Void):Reason->Void {
		return (cast this : INetConnection).onError = value;
	}

	@:noCompletion private inline function get_onReady():Void->Void {
		return (cast this : INetConnection).onReady;
	}

	@:noCompletion private inline function set_onReady(value:Void->Void):Void->Void {
		return (cast this : INetConnection).onReady = value;
	}

	@:noCompletion private inline function get_bytesPending():Int {
		return this.bytesPending;
	}

	@:noCompletion private inline function get_outputHighWater():Int {
		return this.outputHighWater;
	}

	@:noCompletion private inline function set_outputHighWater(value:Int):Int {
		return this.outputHighWater = value;
	}

	@:noCompletion private inline function get_outputLowWater():Int {
		return this.outputLowWater;
	}

	@:noCompletion private inline function set_outputLowWater(value:Int):Int {
		return this.outputLowWater = value;
	}

	@:noCompletion private inline function get_onOutputHigh():Null<Void->Void> {
		return this.onOutputHigh;
	}

	@:noCompletion private inline function set_onOutputHigh(value:Null<Void->Void>):Null<Void->Void> {
		return this.onOutputHigh = value;
	}

	@:noCompletion private inline function get_onOutputDrained():Null<Void->Void> {
		return this.onOutputDrained;
	}

	@:noCompletion private inline function set_onOutputDrained(value:Null<Void->Void>):Null<Void->Void> {
		return this.onOutputDrained = value;
	}

	/** Returns the wrapped TCP socket when this connection uses `Protocol.TCP`. */
	public static inline function toSocket(connection:NetConnection):Socket {
		var socket:Socket = null;

		if (connection.protocol == TCP) {
			socket = (cast connection : TCPConnection).__socket;
		}

		return socket;
	}

	#if !(js && !nodejs)
	/** Returns the wrapped WebSocket when this connection uses `Protocol.WEBSOCKET`. */
	public static inline function toWebSocket(connection:NetConnection):WebSocket {
		var socket:WebSocket = null;

		if (connection.protocol == WEBSOCKET) {
			socket = (cast connection : WSConnection).__socket;
		}

		return socket;
	}

	/** Returns the wrapped reliable datagram socket when this connection uses `Protocol.RUDP`. */
	public static inline function toReliableDatagramSocket(connection:NetConnection):ReliableDatagramSocket {
		var socket:ReliableDatagramSocket = null;

		if (connection.protocol == RUDP) {
			socket = (cast connection : RUDPConnection).__socket;
		}

		return socket;
	}

	// The IPC transport, and only it. Node has the other three (TCP,
	// WebSocket and reliable datagram all run there), but LocalConnection
	// needs an operating-system IPC channel and shared memory, which it has
	// not got. Protocol.LOCAL is therefore not a case that exists there
	// rather than one that fails at runtime.
	#if !js
	/** Returns the wrapped local IPC transport when this connection uses `Protocol.LOCAL`. */
	public static inline function toLocalConnection(connection:NetConnection):LocalConnection {
		var local:LocalConnection = null;

		if (connection.protocol == LOCAL) {
			var base:Dynamic = connection;
			if (Std.isOfType(base, LocalConnection)) {
				local = cast base;
			} else if (Std.isOfType(base, NetConnectionAdapter)) {
				var adapter:NetConnectionAdapter = cast base;
				if (Std.isOfType(adapter.__connection, LocalConnection)) {
					local = cast adapter.__connection;
				}
			}
		}

		return local;
	}
	#end

	#end

	/**
		Returns the peer connection and data channels when this connection
		uses `Protocol.WEBRTC`, as `expose()` does, and null otherwise.
	**/
	public static function toPeerChannels(connection:NetConnection):Null<PeerChannels> {
		if (connection.protocol == WEBRTC) {
			final base:NetConnectionBase = connection;
			if (Std.isOfType(base, RTCConnection)) {
				return (cast base : RTCConnection).channels;
			}
		}
		return null;
	}

	/**
		A WebRTC connection negotiated over `signalling`, a connection the
		application already has to a WebRTC host: the other end handed to
		`NetHost.acceptSignalling`, or accepted by a `NetHost` made from a
		`webrtc+ws://` or `webrtc+wss://` URI. Any transport carries it.

		`signalling` is the new connection's from now on: it reads the
		exchange from it (set no `onData` of your own meanwhile, and make no
		`RPCSession` on it), and closes it once the data channels are open, or
		once the connection fails. Wait for anything sent on it before to
		have been answered first, so nothing else is in it when the offer
		goes. It may still be connecting: the offer goes once it is up.

		A client connected to its game's host over a WebSocket, `lobby`,
		moves to WebRTC once the host has said it will take the offer there:

		```haxe
		// Given lobby:NetConnection.
		var game = NetConnection.fromSignalling(lobby);
		game.onReady = () -> trace("WebRTC is up");
		```

		@throws crossbyte.errors.ArgumentError Where WebRTC cannot run
			(`PeerChannels.isSupported`), and for no `signalling`.
	**/
	public static function fromSignalling(signalling:NetConnection, ?onData:ByteArrayInput->Void, ?onReady:Void->Void, ?onClose:Reason->Void,
			?onError:Reason->Void, readEnabled:Bool = false):NetConnection {
		var nc = RTCConnection.dial(signalling);
		nc.onData = onData;
		nc.onClose = onClose;
		nc.onReady = onReady;
		nc.onError = onError;
		nc.readEnabled = readEnabled;
		return nc;
	}

	@:from
	/** Wraps an existing TCP socket as a `NetConnection`. */
	public static inline function fromSocket(socket:Socket):NetConnection {
		var nc:NetConnection = new TCPConnection(socket);
		return nc;
	}

	@:from
	/**
		Wraps an arbitrary `INetConnection`, adapting external implementations
		when needed. The same connection wrapped again, while an `RPCSession`
		is observing it, is the same `NetConnection`.
	**/
	public static inline function fromINetConnection(connection:INetConnection):NetConnection {
		if (Std.isOfType(connection, NetConnectionBase)) {
			return cast connection;
		}
		return NetConnectionAdapter.of(connection);
	}

	/** Wraps an existing TCP socket and immediately binds connection callbacks. */
	public static inline function fromSocketWith(socket:Socket, ?onData:ByteArrayInput->Void, ?onReady:Void->Void, ?onClose:Reason->Void,
			?onError:Reason->Void, readEnabled:Bool = false):NetConnection {
		var nc:TCPConnection = new TCPConnection(socket);

		nc.onData = onData;
		nc.onClose = onClose;
		nc.onReady = onReady;
		nc.onError = onError;
		nc.readEnabled = readEnabled;
		if (nc.connected) {
			nc.onReady();
		}

		return nc;
	}

	#if !(js && !nodejs)
	@:from
	/** Wraps an existing WebSocket as a `NetConnection`. */
	public static inline function fromWebSocket(webSocket:WebSocket):NetConnection {
		@:privateAccess
		var nc:NetConnection = new WSConnection(webSocket);
		return nc;
	}

	@:from
	/** Wraps an existing reliable datagram socket as a `NetConnection`. */
	public static inline function fromReliableDatagramSocket(reliableDatagramSocket:ReliableDatagramSocket):NetConnection {
		@:privateAccess
		var nc:NetConnection = new RUDPConnection(reliableDatagramSocket);
		return nc;
	}

	#end

	#if !js
	@:from
	/** Wraps an existing local IPC transport as a `NetConnection`. */
	public static inline function fromLocalConnection(localConnection:LocalConnection):NetConnection {
		return fromINetConnection(localConnection);
	}
	#end
}

@:allow(crossbyte.net.NetConnection)
private class NetConnectionAdapter extends NetConnectionBase implements INetConnection {
	public var remoteAddress(get, never):String;
	public var remotePort(get, never):Int;
	public var localAddress(get, never):String;
	public var localPort(get, never):Int;
	public var connected(get, never):Bool;
	public var readEnabled(get, set):Bool;
	public var onData(get, set):ByteArrayInput->Void;
	public var onClose(get, set):Reason->Void;
	public var onError(get, set):Reason->Void;
	public var onReady(get, set):Void->Void;

	@:noCompletion private var __connection:INetConnection;
	// Set once this has wrapped the inner connection's onClose to tell an
	// observer; the application's callback is then kept here. The same for
	// onReady.
	@:noCompletion private var __forwardingClose:Bool = false;
	@:noCompletion private var __applicationOnClose:Reason->Void = null;
	@:noCompletion private var __forwardingReady:Bool = false;
	@:noCompletion private var __applicationOnReady:Void->Void = null;

	/*
		The adapters forwarding a connection's onClose or onReady to an
		observer, by the connection they wrap. A connection an application
		wrote has only those callbacks to be observed through, and the one
		adapter observing it keeps the application's own behind its forwarder.
		Wrapped a second time (`(connection : NetConnection).onClose = ...`
		after a session was made on it), a new adapter would set the callback
		on the connection itself, over the forwarder: the session would never
		hear it end, and the calls waiting on it would wait for good. So a
		connection that is being observed is wrapped by the adapter observing
		it, until it ends.

		Only connections that are not CrossByte's own come here, and only while
		observed; guarded, since runtimes on other threads wrap their own.
	*/
	@:noCompletion private static var __observed:Null<haxe.ds.ObjectMap<INetConnection, NetConnectionAdapter>> = null;
	#if (cpp || neko || hl || java || jvm || eval)
	@:noCompletion private static final __observedLock:sys.thread.Mutex = new sys.thread.Mutex();
	#end

	/** The adapter for `connection`: the one observing it, if one is, or a new one. **/
	@:noCompletion private static function of(connection:INetConnection):NetConnectionAdapter {
		var adapter:Null<NetConnectionAdapter> = null;
		#if (cpp || neko || hl || java || jvm || eval)
		__observedLock.acquire();
		#end
		if (__observed != null) {
			adapter = __observed.get(connection);
		}
		#if (cpp || neko || hl || java || jvm || eval)
		__observedLock.release();
		#end
		return adapter != null ? adapter : new NetConnectionAdapter(connection);
	}

	@:noCompletion private function __setObserved(observed:Bool):Void {
		#if (cpp || neko || hl || java || jvm || eval)
		__observedLock.acquire();
		#end
		if (observed) {
			if (__observed == null) {
				__observed = new haxe.ds.ObjectMap();
			}
			__observed.set(__connection, this);
		} else if (__observed != null && __observed.get(__connection) == this) {
			__observed.remove(__connection);
		}
		#if (cpp || neko || hl || java || jvm || eval)
		__observedLock.release();
		#end
	}

	private function new(connection:INetConnection) {
		__connection = connection;
		protocol = connection.protocol;
		inTimestamp = connection.inTimestamp;
		outTimestamp = connection.outTimestamp;
	}

	override private function get_bytesSent():Float {
		return __connection.bytesSent;
	}

	override private function get_bytesReceived():Float {
		return __connection.bytesReceived;
	}

	override private function get_messagesSent():Float {
		return __connection.messagesSent;
	}

	override private function get_messagesReceived():Float {
		return __connection.messagesReceived;
	}

	/** What a local IPC connection holds for its peer; nothing anything else can say. **/
	override public function __bytesQueued():Int {
		#if !js
		if (Std.isOfType(__connection, LocalConnection)) {
			return (cast __connection : LocalConnection).bytesPending;
		}
		#end
		return 0;
	}

	/** A local IPC connection's message: 8 MiB, past which its send goes nowhere. **/
	override public function __largestSend():Int {
		#if !js
		if (Std.isOfType(__connection, LocalConnection)) {
			return LocalConnection.MAX_FRAME_SIZE;
		}
		#end
		return 0;
	}

	@:noCompletion private inline function get_remoteAddress():String {
		return __connection.remoteAddress;
	}

	@:noCompletion private inline function get_remotePort():Int {
		return __connection.remotePort;
	}

	@:noCompletion private inline function get_localAddress():String {
		return __connection.localAddress;
	}

	@:noCompletion private inline function get_localPort():Int {
		return __connection.localPort;
	}

	@:noCompletion private inline function get_connected():Bool {
		return __connection.connected;
	}

	@:noCompletion private inline function get_readEnabled():Bool {
		return __connection.readEnabled;
	}

	@:noCompletion private inline function set_readEnabled(value:Bool):Bool {
		return __connection.readEnabled = value;
	}

	@:noCompletion private inline function get_onData():ByteArrayInput->Void {
		return __connection.onData;
	}

	@:noCompletion private inline function set_onData(value:ByteArrayInput->Void):ByteArrayInput->Void {
		return __connection.onData = value;
	}

	@:noCompletion private inline function get_onClose():Reason->Void {
		return __forwardingClose ? __applicationOnClose : __connection.onClose;
	}

	@:noCompletion private inline function set_onClose(value:Reason->Void):Reason->Void {
		if (__forwardingClose) {
			return __applicationOnClose = value;
		}
		return __connection.onClose = value;
	}

	/**
		Handed on to the wrapped connection when it can be told itself, as a
		`LocalConnection` can. Any other has only its `onClose` to go by, so
		this wraps that, keeping the application's callback here: set through
		this `NetConnection` afterwards, it stays wrapped. Set on the wrapped
		connection directly, it replaces the wrapper, as it would any callback.
	**/
	override public function __observeClose(observer:Null<Reason->Void>):Void {
		if (Std.isOfType(__connection, CloseObservable)) {
			(cast __connection : CloseObservable).__observeClose(observer);
			return;
		}
		super.__observeClose(observer);
		if (!__forwardingClose) {
			__applicationOnClose = __connection.onClose;
			__connection.onClose = __forwardClose;
			__forwardingClose = true;
		}
		__setObserved(observer != null);
	}

	@:noCompletion private function __forwardClose(reason:Reason):Void {
		// Ended: wrapped again from here on, it may have a new adapter.
		__setObserved(false);
		__notifyClose(reason);
		final onClose = __applicationOnClose;
		if (onClose != null) {
			onClose(reason);
		}
	}

	/** As `__observeClose`, for the connection becoming ready. **/
	override public function __observeReady(observer:Null<Void->Void>):Void {
		if (Std.isOfType(__connection, CloseObservable)) {
			(cast __connection : CloseObservable).__observeReady(observer);
			return;
		}
		super.__observeReady(observer);
		if (!__forwardingReady) {
			__applicationOnReady = __connection.onReady;
			__connection.onReady = __forwardReady;
			__forwardingReady = true;
		}
		if (observer != null) {
			__setObserved(true);
		}
	}

	@:noCompletion private function __forwardReady():Void {
		__notifyReady();
		final onReady = __applicationOnReady;
		if (onReady != null) {
			onReady();
		}
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __connection.onError;
	}

	@:noCompletion private inline function set_onError(value:Reason->Void):Reason->Void {
		return __connection.onError = value;
	}

	@:noCompletion private inline function get_onReady():Void->Void {
		return __forwardingReady ? __applicationOnReady : __connection.onReady;
	}

	@:noCompletion private inline function set_onReady(value:Void->Void):Void->Void {
		if (__forwardingReady) {
			return __applicationOnReady = value;
		}
		return __connection.onReady = value;
	}

	public inline function expose():Transport {
		return __connection.expose();
	}

	public inline function send(data:ByteArray):Void {
		__connection.send(data);
		// When it sent, by its runtime's clock, as the connections CrossByte
		// ships stamp theirs: reading the wrapped connection's outTimestamp
		// goes through reflection on the jvm, a boxed Float, 24 bytes a send.
		// With no runtime on this thread there is no clock but its own.
		final now:Float = @:privateAccess crossbyte.Timer.tryGetTime();
		outTimestamp = now >= 0.0 ? now : __connection.outTimestamp;
		__noteOutput();
	}

	public inline function close():Void {
		__connection.close();
	}
}

@:access(crossbyte.net.Socket)
@:allow(crossbyte.net.NetConnection)
private class TCPConnection extends NetConnectionBase implements INetConnection implements #if (cpp && !macro) crossbyte.core._internal.PassSend #else crossbyte.core._internal.PassFlush #end {
	public var remoteAddress(get, never):String;
	public var remotePort(get, never):Int;
	public var localAddress(get, never):String;
	public var localPort(get, never):Int;
	public var autoFlush:Bool = true;
	public var connected(get, never):Bool;
	public var readEnabled(get, set):Bool;
	public var onData(get, set):ByteArrayInput->Void;
	public var onClose(get, set):Reason->Void;
	public var onError(get, set):Reason->Void;
	public var onReady(get, set):Void->Void;

	@:noCompletion private var __socket:Socket;
	@:noCompletion private var __onData:ByteArrayInput->Void = __noopData;
	@:noCompletion private var __onClose:Reason->Void = __noopClose;
	@:noCompletion private var __onError:Reason->Void = __noopError;
	@:noCompletion private var __onReady:Void->Void = __noopReady;
	@:noCompletion private var __isReceiving:Bool = false;
	@:noCompletion private var __lifecycleReady:Bool = false;

	@:noCompletion private inline function get_remoteAddress():String {
		return __socket.remoteAddress;
	}

	@:noCompletion private inline function get_remotePort():Int {
		return __socket.remotePort;
	}

	@:noCompletion private inline function get_localAddress():String {
		return __socket.localAddress;
	}

	@:noCompletion private inline function get_localPort():Int {
		return __socket.localPort;
	}

	@:noCompletion private inline function get_onData():ByteArrayInput->Void {
		return __onData;
	}

	@:noCompletion private inline function get_onClose():Reason->Void {
		return __onClose;
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __onError;
	}

	@:noCompletion private inline function get_onReady():Void->Void {
		return __onReady;
	}

	@:noCompletion private inline function set_onData(v:ByteArrayInput->Void):ByteArrayInput->Void {
		__onData = (v != null) ? v : __noopData;
		return __onData;
	}

	@:noCompletion private inline function set_onClose(v:Reason->Void):Reason->Void {
		__onClose = (v != null) ? v : __noopClose;
		return __onClose;
	}

	@:noCompletion private inline function set_onError(v:Reason->Void):Reason->Void {
		__onError = (v != null) ? v : __noopError;
		return __onError;
	}

	@:noCompletion private inline function set_onReady(v:Void->Void):Void->Void {
		__onReady = (v != null) ? v : __noopReady;
		return __onReady;
	}

	// Not once it has ended: onClose, told as this side closes and before its
	// socket has, reads it as over, as it does when the peer closed.
	@:noCompletion private inline function get_connected():Bool {
		return !__ended && __socket.connected;
	}

	@:noCompletion inline function get_readEnabled():Bool {
		return __isReceiving;
	}

	@:noCompletion inline function set_readEnabled(v:Bool):Bool {
		if (v == __isReceiving) {
			return v;
		}
		__isReceiving = v;
		if (v) {
			__socket.addEventListener(ProgressEvent.SOCKET_DATA, socket_onData);
		} else {
			__socket.removeEventListener(ProgressEvent.SOCKET_DATA, socket_onData);
		}

		return v;
	}

	@:noCompletion private function new(socket:Socket) {
		protocol = TCP;
		__holdsOutput = true;
		__paces = true;
		#if (js && !nodejs)
		// A page's Socket is a WebSocket: each send a message.
		__sendsMessages = true;
		#end
		this.__socket = socket;
		__prepareLifecycle();
	}

	public inline function expose():Transport {
		return TCP(__socket);
	}

	/**
		Writes `data` and has it sent when the runtime's pass ends, with
		everything else sent on this connection in the pass, in one write:
		on the runtime's own thread. From any other, or with no runtime to
		end a pass, it is sent at once, and so it is on a socket whose
		`outputOverflowPolicy` throws, for the throw to reach this call.

		A write per send would be a system call apiece: RPC over TCP,
		twenty calls a tick, spends 0.5 µs a call this way against 7.0 µs,
		nearly all of it in the kernel, with a write each.
	**/
	override public function __bytesPending():Int {
		return __socket.bytesPending;
	}

	/**
		The socket's own count, kept for its progress events: what the
		system took and what it still holds, so a send costs nothing more.
		Of the socket's life, so a socket wrapped after it connected brings
		what it sent before.
	**/
	override private function get_bytesSent():Float {
		return __socket.__sentTotal() + __socket.__unsentOwn();
	}

	override private function get_bytesReceived():Float {
		return __socket.__receivedTotal();
	}

	public function send(data:ByteArray):Void {
		this.__writeBytes(data, 0, 0);
		__sendWritten();
	}

	/** Part of `data` in place, sent as `send` sends. **/
	override public function __sendRange(data:ByteArray, offset:Int, length:Int):Void {
		this.__writeBytes(data, offset, length);
		__sendWritten();
	}

	/**
		Told by the socket's OUTPUT_PROGRESS, at the end of each pass that moved bytes.
		On Node, whose writes report going only when asked as they are made,
		it is asked at each tick instead.
	**/
	override public function __watchOutput(watching:Bool):Void {
		#if nodejs
		super.__watchOutput(watching);
		#else
		final marks = __outputMarks();
		if (marks.progress == null) {
			marks.progress = socket_onOutputMoved;
		}
		if (watching) {
			__socket.addEventListener(OutputProgressEvent.OUTPUT_PROGRESS, marks.progress);
		} else {
			__socket.removeEventListener(OutputProgressEvent.OUTPUT_PROGRESS, marks.progress);
		}
		#end
	}

	@:noCompletion private function socket_onOutputMoved(_:OutputProgressEvent):Void {
		__outputMoved();
	}

	override public function __queueLimit():Int {
		return __socket.maxOutputBufferSize;
	}

	/** A socket stops reading at its `maxInputBufferSize` under `PAUSE`, and closes past it under `CLOSE`. **/
	override public function __inputCapacity():Int {
		return __socket.maxInputBufferSize > 0 ? __socket.maxInputBufferSize : 0;
	}

	// A paced sender waiting for room; see __whenQueueUnder.
	@:noCompletion private var __roomBelow:Int = 0;
	@:noCompletion private var __onRoom:Null<Void->Void> = null;

	/** Told by the socket's OUTPUT_PROGRESS, which comes at the end of a pass that moved bytes. **/
	override public function __whenQueueUnder(below:Int, room:Void->Void):Bool {
		__roomBelow = below;
		if (__onRoom == null) {
			__socket.addEventListener(OutputProgressEvent.OUTPUT_PROGRESS, socket_onProgress);
		}
		__onRoom = room;
		return true;
	}

	@:noCompletion private function socket_onProgress(_:OutputProgressEvent):Void {
		final room = __onRoom;
		if (room == null || __socket.bytesPending >= __roomBelow) {
			return;
		}
		__onRoom = null;
		__socket.removeEventListener(OutputProgressEvent.OUTPUT_PROGRESS, socket_onProgress);
		room();
	}

	/** What was just written goes when the pass ends, or at once; see `send`. **/
	@:noCompletion private inline function __sendWritten():Void {
		if (__passFlushQueued) {
			return;
		}
		final runtime:CrossByte = __socket.__runtime();
		if (runtime != null && !@:privateAccess runtime.__didExit && CrossByte.__currentOrNull() == runtime
			&& !(__socket.outputOverflowPolicy == THROW && __socket.maxOutputBufferSize > 0)) {
			__passFlushQueued = true;
			#if (cpp && !macro)
			// With the pass's other connections' writes, from the runtime's
			// sending threads where it has them.
			@:privateAccess runtime.__queuePassSend(this);
			#else
			@:privateAccess runtime.__queuePassFlush(this);
			#end
			return;
		}
		this.flush();
		// What the system would not take: the backlog the marks watch.
		__noteOutput();
	}

	// Whether this connection's sends are to be flushed when the pass ends.
	@:noCompletion private var __passFlushQueued:Bool = false;

	/** The runtime's call at the end of a pass: what `send` wrote goes now. **/
	@:noCompletion public function __flushPass():Void {
		__passFlushQueued = false;
		// Closed meanwhile: what was written has nobody to go to, and the
		// socket said so when it closed.
		if (__socket == null || __socket.__socket == null) {
			return;
		}
		try {
			__socket.flush();
		} catch (_:Dynamic) {}
		// What the system would not take of the pass's sends: the backlog the
		// marks watch, asked once a pass rather than at every send.
		__noteOutput();
	}

	#if (cpp && !macro)
	// Whether the write gathered into the pass's batch failed, as `flush`
	// would have thrown, which `__flushPass` ignores and goes no further.
	@:noCompletion private var __passFailed:Bool = false;

	/**
		What `send` wrote, put in the runtime's batch to go with the pass's
		other connections' writes; see `PassSend`. False for a connection
		whose socket writes otherwise (TLS, still connecting, full, closed),
		which the runtime flushes with `__flushPass` instead.
	**/
	@:noCompletion public function __gatherPass(batch:crossbyte._internal.socket.SendBatch):Bool {
		if (__socket == null || __socket.__socket == null || !__socket.__gatherFlush(batch, this)) {
			return false;
		}
		__passFlushQueued = false;
		return true;
	}

	/** What the system took of the gathered write; see `PassSend`. **/
	@:noCompletion public function __settlePass(took:Int):Void {
		__passFailed = __socket.__settleFlush(took);
	}

	/** The rest of `__flushPass`, once the batch has been taken in. **/
	@:noCompletion public function __passSent():Void {
		final failed:Bool = __passFailed;
		__passFailed = false;
		if (!failed && __socket.__socket != null) {
			try {
				@:privateAccess __socket.__enforceOutputLimit();
			} catch (_:Dynamic) {}
		}
		__noteOutput();
	}
	#end

	public inline function writeBytes(bytes:ByteArray, offset:Int = 0, length:Int = 0):Void {
		__writeBytes(bytes, offset, length);
		if (autoFlush) {
			__socket.__queueWrite();
		}
	}

	public inline function flush():Void {
		__socket.flush();
	}

	public inline function close():Void {
		__closeWith(Reason.Closed);
	}

	override public function __closeWith(reason:Reason):Void {
		// From another thread, on the socket's runtime; see `NetConnection.close`.
		var runtime:Null<CrossByte> = @:privateAccess __socket.__runtime();
		if (RuntimeHandOff.offThread(runtime) && runtime.post(() -> __closeWith(reason))) {
			return;
		}
		__disposeLifecycle();
		__end(reason);
		try {
			__socket.close();
		} catch (_:Dynamic) {}
	}

	/**
		The connection is over: the observer and then `onClose` are told,
		once, and nothing is told after: not by another `close()`, nor by
		the peer's close.
	**/
	@:noCompletion private function __end(reason:Reason):Void {
		if (__ended) {
			return;
		}
		__ended = true;
		readEnabled = false;
		__notifyClose(reason);
		__onClose(reason);
	}

	@:noCompletion private inline function __writeBytes(bytes:ByteArray, offset:Int, length:Int):Void {
		if (__socket.__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		#if ((cpp || jvm) && !macro)
		// Grown from the storage the runtime keeps, as the socket's own
		// writes grow it: a large frame, or the pieces of one a pass,
		// allocated an output of their size each time it drained.
		__socket.__makeOutputRoom(length == 0 ? bytes.length - offset : length);
		#end
		__socket.__output.writeBytes(bytes, offset, length);
		outTimestamp = __uptime();
		__messagesSent += 1.0;
	}

	/**
		The uptime of the runtime the socket is on, asked of the socket
		rather than read from the native socket's own runtime field, which
		a Node client does not have.
	**/
	@:noCompletion private inline function __uptime():Float {
		final runtime:CrossByte = __socket.__runtime();
		return runtime != null ? runtime.uptime : 0.0;
	}

	@:noCompletion private inline function socket_onData(_e:ProgressEvent):Void {
		inTimestamp = __uptime();
		__messagesReceived += 1.0;
		final input:ByteArrayInput = __socket.__input;
		#if debug
		try
			__onData(input)
		catch (_:Dynamic) {/* swallow/log */}
		#else
		__onData(input);
		#end
	}

	private inline function socket_onClose(_e:Event):Void {
		__end(__failure != null ? __failure : Reason.Closed);
	}

	@:noCompletion private inline function socket_onReady(_e:Event):Void {
		__socket.removeEventListener(Event.CONNECT, socket_onReady);
		__notifyReady();
		__onReady();
	}

	/**
		An error stops the reads, and `onError` is told. A `Socket` whose
		connect failed says so with this alone (no connection came up, so
		no `close` follows), and the connection ends here, with `onError`
		and then `onClose`, as a WebSocket's and a reliable UDP one's do;
		one that was up ends with the `close` its socket dispatches next.
	**/
	@:noCompletion private function socket_onIoError(e:IOErrorEvent):Void {
		if (__ended) {
			return;
		}
		final reason:Reason = NetConnectionBase.__reasonOf(e);
		if (__failure == null) {
			__failure = reason;
		}
		readEnabled = false;
		__notifyClose(reason);
		__onError(reason);
		if (!__socket.connected) {
			__end(reason);
		}
	}

	@:noCompletion private inline function socket_onSecError(e:SecurityError):Void {
		readEnabled = false;
		final reason = Reason.Error(e.message);
		__notifyClose(reason);
		__onError(reason);
	}

	@:noCompletion private inline function __prepareLifecycle():Void {
		if (__lifecycleReady || __socket == null) {
			return;
		}

		__lifecycleReady = true;

		if (!connected) {
			__socket.addEventListener(Event.CONNECT, socket_onReady);
		} else {
			__onReady();
		}

		__socket.addEventListener(Event.CLOSE, socket_onClose);
		__socket.addEventListener(IOErrorEvent.IO_ERROR, socket_onIoError);
		// __socket.addEventListener(SecurityError.SECURITY_ERROR, socket_onSecError);
	}

	@:noCompletion private inline function __disposeLifecycle():Void {
		if (!__lifecycleReady || __socket == null)
			return;
		__lifecycleReady = false;
		__socket.removeEventListener(Event.CONNECT, socket_onReady);
		__socket.removeEventListener(Event.CLOSE, socket_onClose);
		__socket.removeEventListener(IOErrorEvent.IO_ERROR, socket_onIoError);
		// __socket.removeEventListener(SecurityError.SECURITY_ERROR, socket_onSecError);
	}

	@:noCompletion private static inline function __noopReady():Void {}

	@:noCompletion private static inline function __noopData(_:ByteArrayInput):Void {}

	@:noCompletion private static inline function __noopClose(_:Reason):Void {}

	@:noCompletion private static inline function __noopError(_:Reason):Void {}
}

@:allow(crossbyte.net.NetConnection)
#if !(js && !nodejs)
private class RUDPConnection extends NetConnectionBase implements INetConnection implements crossbyte.core._internal.PassFlush {
	public var remoteAddress(get, never):String;
	public var remotePort(get, never):Int;
	public var localAddress(get, never):String;
	public var localPort(get, never):Int;
	public var connected(get, never):Bool;
	public var readEnabled(get, set):Bool;
	public var onData(get, set):ByteArrayInput->Void;
	public var onClose(get, set):Reason->Void;
	public var onError(get, set):Reason->Void;
	public var onReady(get, set):Void->Void;

	@:noCompletion private var __socket:ReliableDatagramSocket;
	@:noCompletion private var __onData:ByteArrayInput->Void = __noopData;
	@:noCompletion private var __onClose:Reason->Void = __noopClose;
	@:noCompletion private var __onError:Reason->Void = __noopError;
	@:noCompletion private var __onReady:Void->Void = __noopReady;
	@:noCompletion private var __receiving:Bool = false;
	@:noCompletion private var __lifecycleReady:Bool = false;

	@:noCompletion private inline function get_remoteAddress():String {
		return __socket.remoteAddress;
	}

	@:noCompletion private inline function get_remotePort():Int {
		return __socket.remotePort;
	}

	@:noCompletion private inline function get_localAddress():String {
		return __socket.localAddress;
	}

	@:noCompletion private inline function get_localPort():Int {
		return __socket.localPort;
	}

	// Not once it has ended: onClose, told as this side closes and before its
	// socket has, reads it as over, as it does when the peer closed.
	@:noCompletion private inline function get_connected():Bool {
		return !__ended && __socket.connected;
	}

	@:noCompletion private inline function get_onData():ByteArrayInput->Void {
		return __onData;
	}

	@:noCompletion private inline function get_onClose():Reason->Void {
		return __onClose;
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __onError;
	}

	@:noCompletion private inline function get_onReady():Void->Void {
		return __onReady;
	}

	@:noCompletion private inline function set_onData(v:ByteArrayInput->Void):ByteArrayInput->Void {
		// A reader set now keeps what it is handed unless it says otherwise
		// after (see `__borrowsInput`), as an RPCSession does.
		__borrowsInput = false;
		__onData = (v != null) ? v : __noopData;
		return __onData;
	}

	@:noCompletion private inline function set_onClose(v:Reason->Void):Reason->Void {
		__onClose = (v != null) ? v : __noopClose;
		return __onClose;
	}

	@:noCompletion private inline function set_onError(v:Reason->Void):Reason->Void {
		__onError = (v != null) ? v : __noopError;
		return __onError;
	}

	@:noCompletion private inline function set_onReady(v:Void->Void):Void->Void {
		__onReady = (v != null) ? v : __noopReady;
		return __onReady;
	}

	@:noCompletion private inline function set_readEnabled(v:Bool):Bool {
		if (v == __receiving) {
			return v;
		}

		__receiving = v;
		if (v) {
			switch (__socket.mode) {
				case DATAGRAM:
					__socket.addEventListener(DatagramSocketDataEvent.DATA, socket_onDatagramData);
				case STREAM:
					__socket.addEventListener(ProgressEvent.SOCKET_DATA, socket_onStreamData);
			}
		} else {
			__socket.removeEventListener(DatagramSocketDataEvent.DATA, socket_onDatagramData);
			__socket.removeEventListener(ProgressEvent.SOCKET_DATA, socket_onStreamData);
		}

		return v;
	}

	@:noCompletion private inline function get_readEnabled():Bool {
		return __receiving;
	}

	// The messages' own bytes: the session's headers, acknowledgements,
	// retransmissions and keepalives are its own, below this; see
	// docs/limits.md.
	@:noCompletion private var __bytesSent:Float = 0.0;
	@:noCompletion private var __bytesReceived:Float = 0.0;

	override private function get_bytesSent():Float {
		return __bytesSent;
	}

	override private function get_bytesReceived():Float {
		return __bytesReceived;
	}

	private function new(socket:ReliableDatagramSocket) {
		protocol = RUDP;
		__paces = true;
		__socket = socket;
		__prepareLifecycle();
	}

	public inline function expose():Transport {
		return RUDP(__socket);
	}

	public function send(data:ByteArray):Void {
		switch (__socket.mode) {
			case DATAGRAM:
				__socket.__send(data, 0, 0, RELIABLE);
			case STREAM:
				__socket.__writeBytes(data, 0, 0);
				__socket.flush();
		}
		outTimestamp = __uptime();
		__bytesSent += data.length;
		__messagesSent += 1.0;
		__noteOutput();
	}

	/** In `DATAGRAM` mode a message goes in any `DeliveryMode`; a stream has one. **/
	override public function __takesDelivery():Bool {
		return __socket.mode == ReliableDatagramSocketMode.DATAGRAM;
	}

	/** `data` as one message in `delivery`'s mode, in `DATAGRAM` mode; as `send` sends it otherwise. **/
	override public function __sendWith(data:ByteArray, delivery:DeliveryMode):Void {
		if (__socket.mode != ReliableDatagramSocketMode.DATAGRAM) {
			send(data);
			return;
		}
		__socket.__send(data, 0, 0, delivery);
		outTimestamp = __uptime();
		__bytesSent += data.length;
		__messagesSent += 1.0;
		__noteOutput();
	}

	/** Part of `data` in place, as one message in `DATAGRAM` mode, as `send` sends the whole. **/
	override public function __sendRange(data:ByteArray, offset:Int, length:Int):Void {
		switch (__socket.mode) {
			case DATAGRAM:
				__socket.__send(data, offset, length, RELIABLE);
			case STREAM:
				__socket.__writeBytes(data, offset, length);
				__socket.flush();
		}
		outTimestamp = __uptime();
		__bytesSent += length == 0 ? data.length - offset : length;
		__messagesSent += 1.0;
		__noteOutput();
	}

	/**
		Told by the congestion window, once what it holds back is down to
		`outputLowWater`: from inside its own accounting, so the drain is
		told when the pass ends, where it may send.
	**/
	override public function __watchOutput(watching:Bool):Void {
		if (!watching) {
			@:privateAccess __socket.__whenDrainedTo(0, null);
			return;
		}
		final marks = __outputMarks();
		if (marks.drained == null) {
			marks.drained = __windowDrained;
		}
		@:privateAccess __socket.__whenDrainedTo(marks.low, marks.drained);
	}

	@:noCompletion private function __windowDrained():Void {
		var runtime:Null<CrossByte> = @:privateAccess __socket.__transportRuntime();
		if (runtime == null) {
			runtime = CrossByte.__currentOrNull();
		}
		if (runtime == null) {
			__outputMoved();
			return;
		}
		final marks = __outputMarks();
		if (!marks.drainQueued) {
			marks.drainQueued = true;
			@:privateAccess runtime.__queuePassFlush(this);
		}
	}

	/** The pass has ended: the drain the window reported is told. **/
	@:noCompletion public function __flushPass():Void {
		__outputMarks().drainQueued = false;
		__outputMoved();
		if (__marks.isHigh && !__ended) {
			// Back above it meanwhile: the window is asked again.
			__watchOutput(true);
		}
	}

	/** What the congestion window holds back. **/
	override public function __bytesQueued():Int {
		return __socket.bufferedAmount;
	}

	override public function __queueLimit():Int {
		return __socket.maxOutputBufferSize;
	}

	/** What the window may hold before the session ends itself, less what it holds now. **/
	override public function __largestSend():Int {
		final limit:Int = __socket.maxOutputBufferSize;
		if (limit <= 0) {
			return 0;
		}
		final room:Int = limit - __socket.bufferedAmount;
		return room > 0 ? room : 1;
	}

	/** Told as the congestion window lets what waits out; see `ReliableDatagramSocket.__whenQueueUnder`. **/
	override public function __whenQueueUnder(below:Int, room:Void->Void):Bool {
		@:privateAccess __socket.__whenQueueUnder(below, room);
		return true;
	}

	/**
		The uptime of the runtime the socket delivers on, read off its
		transport, rather than `CrossByte.current()` for every message: a
		thread-local lookup a message, and on JavaScript the application's
		runtime rather than a child's whenever a socket's callback is what
		sends or receives (a clock the child's heartbeat does not read). The
		calling thread's is the fallback for a socket with no transport yet.
	**/
	@:noCompletion private inline function __uptime():Float {
		var runtime:Null<CrossByte> = @:privateAccess __socket.__transportRuntime();
		if (runtime == null) {
			runtime = CrossByte.__currentOrNull();
		}
		return runtime != null ? runtime.uptime : 0.0;
	}

	public function close():Void {
		__closeWith(Reason.Closed);
	}

	override public function __closeWith(reason:Reason):Void {
		// From another thread, on the session's runtime; see `NetConnection.close`.
		var runtime:Null<CrossByte> = @:privateAccess __socket.__transportRuntime();
		if (RuntimeHandOff.offThread(runtime) && runtime.post(() -> __closeWith(reason))) {
			return;
		}
		__disposeLifecycle();
		__end(reason);
		try {
			__socket.close();
		} catch (_:Dynamic) {}
	}

	/** As `TCPConnection.__end`: `onClose` once, and nothing after. **/
	@:noCompletion private function __end(reason:Reason):Void {
		if (__ended) {
			return;
		}
		__ended = true;
		readEnabled = false;
		__notifyClose(reason);
		__onClose(reason);
	}

	@:noCompletion private function socket_onDatagramData(event:DatagramSocketDataEvent):Void {
		inTimestamp = __uptime();
		__bytesReceived += event.data.length;
		__messagesReceived += 1.0;
		if (__borrowsInput) {
			// A reader that keeps nothing (an RPCSession) reads the message
			// where it lies: the copy below was most of what an RPC call over
			// reliable UDP allocated.
			final arrived:ByteArray = event.data;
			arrived.position = 0;
			__onData(arrived);
			return;
		}
		// A copy: the event's bytes are valid only during this call, and what
		// `onData` is handed is the application's to keep, on every transport
		// (a stream's own input over TCP and WebSocket, and here the message).
		var message:ByteArray = Arrivals.copyOf(event.data);
		message.position = 0;
		__onData(message);
	}

	/**
		The stream's own input, as a TCP connection hands its socket's: what
		the reader leaves unread stays there for the next arrival, so a frame
		split across arrivals (an RPC call larger than a datagram) is read
		whole once the rest is in. Each arrival handed over in a buffer of its
		own took the unread part with it.
	**/
	@:noCompletion private function socket_onStreamData(_event:ProgressEvent):Void {
		inTimestamp = __uptime();
		__bytesReceived += _event.bytesLoaded;
		__messagesReceived += 1.0;
		final input:ByteArray = @:privateAccess __socket.__input;
		if (input == null) {
			return;
		}
		__onData(input);
	}

	@:noCompletion private inline function socket_onClose(_e:Event):Void {
		__end(__failure != null ? __failure : Reason.Closed);
	}

	@:noCompletion private inline function socket_onReady(_e:Event):Void {
		__socket.removeEventListener(Event.CONNECT, socket_onReady);
		__notifyReady();
		__onReady();
	}

	/**
		As a TCP connection's: the reads stop and `onError` is told; a
		connect that failed ends here, and one that was up with the `close`
		that follows.
	**/
	@:noCompletion private function socket_onIoError(e:IOErrorEvent):Void {
		if (__ended) {
			return;
		}
		final reason:Reason = NetConnectionBase.__reasonOf(e);
		if (__failure == null) {
			__failure = reason;
		}
		readEnabled = false;
		__notifyClose(reason);
		__onError(reason);
		if (!__socket.connected) {
			__end(reason);
		}
	}

	@:noCompletion private inline function __prepareLifecycle():Void {
		if (__lifecycleReady || __socket == null) {
			return;
		}

		__lifecycleReady = true;
		if (!connected) {
			__socket.addEventListener(Event.CONNECT, socket_onReady);
		} else {
			__onReady();
		}
		__socket.addEventListener(Event.CLOSE, socket_onClose);
		__socket.addEventListener(IOErrorEvent.IO_ERROR, socket_onIoError);
	}

	@:noCompletion private inline function __disposeLifecycle():Void {
		if (!__lifecycleReady || __socket == null) {
			return;
		}

		__lifecycleReady = false;
		__socket.removeEventListener(Event.CONNECT, socket_onReady);
		__socket.removeEventListener(Event.CLOSE, socket_onClose);
		__socket.removeEventListener(IOErrorEvent.IO_ERROR, socket_onIoError);
	}

	@:noCompletion private static inline function __noopReady():Void {}

	@:noCompletion private static inline function __noopData(_:ByteArrayInput):Void {}

	@:noCompletion private static inline function __noopClose(_:Reason):Void {}

	@:noCompletion private static inline function __noopError(_:Reason):Void {}
}

@:access(crossbyte.net.WebSocket)
@:allow(crossbyte.net.NetConnection)
private class WSConnection extends NetConnectionBase implements INetConnection {
	public var remoteAddress(get, never):String;
	public var remotePort(get, never):Int;
	public var localAddress(get, never):String;
	public var localPort(get, never):Int;
	public var connected(get, never):Bool;
	public var readEnabled(get, set):Bool;
	public var onData(get, set):ByteArrayInput->Void;
	public var onClose(get, set):Reason->Void;
	public var onError(get, set):Reason->Void;
	public var onReady(get, set):Void->Void;

	@:noCompletion private var __socket:WebSocket;
	@:noCompletion private var __onData:ByteArrayInput->Void = __noopData;
	@:noCompletion private var __onClose:Reason->Void = __noopClose;
	@:noCompletion private var __onError:Reason->Void = __noopError;
	@:noCompletion private var __onReady:Void->Void = __noopReady;
	@:noCompletion private var __receiving:Bool = false;
	@:noCompletion private var __lifecycleReady:Bool = false;

	@:noCompletion private inline function get_remoteAddress():String {
		return __socket.remoteAddress;
	}

	@:noCompletion private inline function get_remotePort():Int {
		return __socket.remotePort;
	}

	@:noCompletion private inline function get_localAddress():String {
		return __socket.localAddress;
	}

	@:noCompletion private inline function get_localPort():Int {
		return __socket.localPort;
	}

	// Not once it has ended; see TCPConnection.
	private inline function get_connected():Bool {
		return !__ended && __socket.connected;
	}

	@:noCompletion private inline function get_onData():ByteArrayInput->Void {
		return __onData;
	}

	@:noCompletion private inline function get_onClose():Reason->Void {
		return __onClose;
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __onError;
	}

	@:noCompletion private inline function get_onReady():Void->Void {
		return __onReady;
	}

	@:noCompletion private inline function set_onData(v:ByteArrayInput->Void):ByteArrayInput->Void {
		__onData = (v != null) ? v : __noopData;
		return __onData;
	}

	@:noCompletion private inline function set_onClose(v:Reason->Void):Reason->Void {
		__onClose = (v != null) ? v : __noopClose;
		return __onClose;
	}

	@:noCompletion private inline function set_onError(v:Reason->Void):Reason->Void {
		__onError = (v != null) ? v : __noopError;
		return __onError;
	}

	@:noCompletion private inline function set_onReady(v:Void->Void):Void->Void {
		__onReady = (v != null) ? v : __noopReady;
		return __onReady;
	}

	@:noCompletion private inline function set_readEnabled(v:Bool):Bool {
		if (v == __receiving) {
			return v;
		}

		__receiving = v;
		if (v) {
			__socket.addEventListener(ProgressEvent.SOCKET_DATA, socket_onData);
		} else {
			__socket.removeEventListener(ProgressEvent.SOCKET_DATA, socket_onData);
		}

		return v;
	}

	@:noCompletion private inline function get_readEnabled():Bool {
		return __receiving;
	}

	private function new(socket:WebSocket) {
		__holdsOutput = true;
		__paces = true;
		__sendsMessages = true;
		protocol = WEBSOCKET;
		this.__socket = socket;
		__prepareLifecycle();
	}

	public inline function expose():Transport {
		return WEBSOCKET(__socket);
	}

	public inline function toSocket<T>():T {
		return cast __socket;
	}

	// A paced sender waiting for room; see __whenQueueUnder.
	@:noCompletion private var __roomBelow:Int = 0;
	@:noCompletion private var __onRoom:Null<Void->Void> = null;

	/**
		Told by the socket's OUTPUT_PROGRESS, as a TCP connection's is. Asked
		each tick instead, the pieces of a large answer waited out the rest
		of the tick whenever the system's buffer filled: at 60 ticks a second
		an 8 MB answer went at about 520 MB/s, where whole it went at 720 on
		the jvm and 860 natively, and in pieces told this way at 940 and
		1,140.
	**/
	override public function __whenQueueUnder(below:Int, room:Void->Void):Bool {
		__roomBelow = below;
		if (__onRoom == null) {
			__socket.addEventListener(OutputProgressEvent.OUTPUT_PROGRESS, socket_onProgress);
		}
		__onRoom = room;
		return true;
	}

	@:noCompletion private function socket_onProgress(_:OutputProgressEvent):Void {
		final room = __onRoom;
		if (room == null || __socket.bytesPending >= __roomBelow) {
			return;
		}
		__onRoom = null;
		__socket.removeEventListener(OutputProgressEvent.OUTPUT_PROGRESS, socket_onProgress);
		room();
	}

	override public function __bytesPending():Int {
		return __socket.bytesPending;
	}

	/**
		The session's own counts, its frames' headers, its control frames
		and its opening handshake included: what it has handed to the system
		and still holds, and what it has read. A send costs nothing more.
	**/
	override private function get_bytesSent():Float {
		return @:privateAccess (__socket.__sentTotal() + __socket.__unsentOwn());
	}

	override private function get_bytesReceived():Float {
		return @:privateAccess __socket.__receivedTotal();
	}

	public function send(data:ByteArray):Void {
		__socket.__writeBytes(data, 0, 0);
		__socket.flush();
		outTimestamp = __uptime();
		__messagesSent += 1.0;
		__noteOutput();
	}

	/** Part of `data` in place, as one message, as `send` sends the whole. **/
	override public function __sendRange(data:ByteArray, offset:Int, length:Int):Void {
		__socket.__writeBytes(data, offset, length);
		__socket.flush();
		outTimestamp = __uptime();
		__messagesSent += 1.0;
		__noteOutput();
	}

	/**
		Told by the session's OUTPUT_PROGRESS, as a TCP connection's is.
		On Node, whose writes report going only when asked as they are made,
		it is asked at each tick instead.
	**/
	override public function __watchOutput(watching:Bool):Void {
		#if nodejs
		super.__watchOutput(watching);
		#else
		final marks = __outputMarks();
		if (marks.progress == null) {
			marks.progress = socket_onOutputMoved;
		}
		if (watching) {
			__socket.addEventListener(OutputProgressEvent.OUTPUT_PROGRESS, marks.progress);
		} else {
			__socket.removeEventListener(OutputProgressEvent.OUTPUT_PROGRESS, marks.progress);
		}
		#end
	}

	@:noCompletion private function socket_onOutputMoved(_:OutputProgressEvent):Void {
		__outputMoved();
	}

	/**
		The uptime of the runtime the session runs on, as a reliable
		connection's is read: `send` asked `CrossByte.current()`, a lookup a
		message and on JavaScript the application's runtime whenever a
		socket's callback sent.
	**/
	@:noCompletion private inline function __uptime():Float {
		var runtime:Null<CrossByte> = @:privateAccess __socket.__cbInstance;
		if (runtime == null) {
			runtime = CrossByte.__currentOrNull();
		}
		return runtime != null ? runtime.uptime : 0.0;
	}

	public function close():Void {
		__closeWith(Reason.Closed);
	}

	/**
		Closed once. A WebSocket already closed (by its peer, or by a
		close() before this one) throws from its own close(); this does not,
		so closing a connection whose peer has gone is not an error.
	**/
	override public function __closeWith(reason:Reason):Void {
		// From another thread, on the session's runtime; see `NetConnection.close`.
		var runtime:Null<CrossByte> = @:privateAccess __socket.__runtime();
		if (RuntimeHandOff.offThread(runtime) && runtime.post(() -> __closeWith(reason))) {
			return;
		}
		__disposeLifecycle();
		__end(reason);
		try {
			__socket.close();
		} catch (_:Dynamic) {}
	}

	/** As `TCPConnection.__end`: `onClose` once, and nothing after. **/
	@:noCompletion private function __end(reason:Reason):Void {
		if (__ended) {
			return;
		}
		__ended = true;
		readEnabled = false;
		__notifyClose(reason);
		__onClose(reason);
	}

	@:noCompletion private inline function socket_onData(_e:ProgressEvent):Void {
		inTimestamp = __uptime();
		__messagesReceived += 1.0;
		@:privateAccess __onData(__socket.__input);
	}

	@:noCompletion private inline function socket_onClose(e:Event):Void {
		__end(__failure != null ? __failure : __closeReason(e));
	}

	/**
		How the peer closed: `Reason.Code` with the close frame's code and
		reason, or `Reason.Closed` when the session ended with no code known.
		A server going away and a server refusing a protocol violation are
		two closes to the application, and to an RPC call that failed because
		of it.
	**/
	@:noCompletion private static function __closeReason(e:Event):Reason {
		final closed:WebSocketCloseEvent = Std.downcast(e, WebSocketCloseEvent);
		if (closed == null || closed.code == 0) {
			return Reason.Closed;
		}
		return Reason.Code(closed.code, closed.reason);
	}

	@:noCompletion private inline function socket_onReady(_e:Event):Void {
		__socket.removeEventListener(Event.CONNECT, socket_onReady);
		__notifyReady();
		__onReady();
	}

	/**
		As a TCP connection's: the reads stop and `onError` is told; a
		connect that failed ends here, and one that was up with the close
		that follows, told the error's reason rather than the 1006 a
		WebSocket closes with after one.
	**/
	@:noCompletion private function socket_onIoError(e:IOErrorEvent):Void {
		if (__ended) {
			return;
		}
		final reason:Reason = NetConnectionBase.__reasonOf(e);
		if (__failure == null) {
			__failure = reason;
		}
		readEnabled = false;
		__notifyClose(reason);
		__onError(reason);
		if (!__socket.connected) {
			__end(reason);
		}
	}

	@:noCompletion private inline function __prepareLifecycle():Void {
		if (__lifecycleReady || __socket == null) {
			return;
		}

		__lifecycleReady = true;
		if (!connected) {
			__socket.addEventListener(Event.CONNECT, socket_onReady);
		}
		__socket.addEventListener(Event.CLOSE, socket_onClose);
		__socket.addEventListener(IOErrorEvent.IO_ERROR, socket_onIoError);
	}

	@:noCompletion private inline function __disposeLifecycle():Void {
		if (!__lifecycleReady || __socket == null) {
			return;
		}

		__lifecycleReady = false;
		__socket.removeEventListener(Event.CONNECT, socket_onReady);
		__socket.removeEventListener(Event.CLOSE, socket_onClose);
		__socket.removeEventListener(IOErrorEvent.IO_ERROR, socket_onIoError);
	}

	@:noCompletion private static inline function __noopReady():Void {}

	@:noCompletion private static inline function __noopData(_:ByteArrayInput):Void {}

	@:noCompletion private static inline function __noopClose(_:Reason):Void {}

	@:noCompletion private static inline function __noopError(_:Reason):Void {}
}
#end
