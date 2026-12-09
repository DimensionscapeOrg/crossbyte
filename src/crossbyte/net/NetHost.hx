package crossbyte.net;

import crossbyte.Future;

// Not built for the browser: it accepts connections, which needs a listening socket.
#if !(js && !nodejs)

import crossbyte.events.Event;
import crossbyte.events.ServerSocketConnectEvent;
import crossbyte.events.ReliableDatagramSocketConnectEvent;
import crossbyte.net.Endpoint.__parseListenUrl;
import crossbyte.net._internal.RTCConnection;
import crossbyte.net.ice.IceCandidate;
import crossbyte.net.rtc.PeerChannels;
import crossbyte.net.rtc.PeerConnectionHost;

/**
 * High-level server host wrapper over CrossByte's supported listener transports.
 *
 * `NetHost` normalizes TCP, WebSocket, reliable datagram and WebRTC listeners
 * behind the `INetHost` contract. Accepted clients are surfaced through
 * `onAccept` and later disconnects are forwarded to `onDisconnect`.
 *
 * When the underlying `ServerSocket` or `ServerWebSocket` is spread over
 * several runtimes (`runtimes`, `runtimeCount`), `onAccept` and
 * `onDisconnect` run on the runtime that serves the connection, so they
 * must be safe to call from those threads.
 */
@:forward
abstract NetHost(INetHost) from INetHost to INetHost {
	/**
		Creates a host from a transport URI (`tcp://`, `tls://`, `ws://`,
		`wss://`, `rudp://`, `webrtc+ws://` or `webrtc+wss://`), binds it, and
		starts it listening if asked.

		Port 0, as in `tcp://127.0.0.1:0`, binds a port the system chooses,
		as `ServerSocket.bind(0)` does, and `localPort` says which: once the
		host is bound, and on Node once it is listening, a turn after
		`listen()`.

		A `tls://` host (TCP with TLS) or a `wss://` one terminates TLS, and
		needs the certificate it presents and its key in `tls`, which are
		installed before the host binds; `setCertificate` replaces them on a
		host already running. `tls.clientAuthority` requires every client to present a
		certificate that authority issued (mutual TLS); a host reads nothing
		else in `TLSOptions`, so the options its own connections dial with
		can be the same object. For anything more (SNI, ALPN), make the
		`ServerSocket` or `ServerWebSocket` and wrap it with
		`fromServerSocket` or `fromServerWebSocket`.

		```haxe
		// Given certificate:Certificate, key:Key, clusterAuthority:Certificate.
		var host = new NetHost("tls://0.0.0.0:7000", connection -> {}, null, null, true,
			{certificate: certificate, key: key, clientAuthority: clusterAuthority});
		```

		A `webrtc+ws://` or `webrtc+wss://` host listens twice on the URI's
		port: for the WebSocket its peers signal over, on TCP, and for their
		data channels, on UDP, on a `PeerConnectionHost` they all share (if
		that UDP port is taken, on one the system chooses). Open both through
		a firewall. Each peer that signals is answered there, and `onAccept`
		is given its connection once both its data channels are open, its
		WebSocket then closed. Its ICE candidate is the address the host is
		bound to; bound to a wildcard, the one carrying the default route
		(`LocalAddress.primary`), found as it starts listening. A server
		whose public address is not on any interface (behind a cloud's 1:1
		NAT) gives that address to the host's `PeerConnectionHost`:

		```haxe
		// Given onAccept:crossbyte.net.INetConnection->Void.
		var host = new NetHost("webrtc+ws://0.0.0.0:7000/rtc", onAccept);
		var peers = NetHost.toPeerConnectionHost(host);
		peers.addLocalCandidate(crossbyte.net.ice.IceCandidate.host("203.0.113.7", peers.localPort));
		host.listen();
		```

		@throws crossbyte.errors.ArgumentError For a `tls://`, `wss://` or
			`webrtc+wss://` host without a certificate and key in `tls`, for
			`tls` given to a host of any other scheme, which would not use it,
			and for `webrtc+` where WebRTC cannot run
			(`PeerChannels.isSupported`).
	**/
	public inline function new(uri:String, ?onAccept:INetConnection->Void, ?onDisconnect:(INetConnection, Reason) -> Void, ?onError:Reason->Void,
			startListening:Bool = false, ?tls:TLSOptions):Void {
		var endpoint:Endpoint = __parseListenUrl(uri);
		var secure:Bool = endpoint.secure;
		// Before anything is bound. A secure host bound in this constructor
		// with no way to reach its certificate: every handshake failed, and
		// nothing said why.
		if (endpoint.protocol == WEBRTC && !PeerChannels.isSupported) {
			throw new crossbyte.errors.ArgumentError("NetHost cannot listen on " + uri
				+ ": WebRTC runs natively, where PeerConnection's DTLS has mbedTLS, and not on this target. Check PeerChannels.isSupported.");
		}
		if (secure && (tls == null || tls.certificate == null || tls.key == null)) {
			throw new crossbyte.errors.ArgumentError("A " + (endpoint.protocol == TCP ? "tls://" : endpoint.protocol == WEBRTC ? "webrtc+wss://" : "wss://")
				+ " host needs the certificate it presents and its key: pass them in `tls` to NetHost's constructor, or make the server yourself and wrap it.");
		}
		if (!secure && tls != null) {
			throw new crossbyte.errors.ArgumentError("Only a tls://, wss:// or webrtc+wss:// host takes TLS options; " + uri + " would not use them.");
		}
		this = switch (endpoint.protocol) {
			case TCP:
				var server = new ServerSocket(secure);
				if (secure) {
					server.setCertificate(tls.certificate, tls.key);
					if (tls.clientAuthority != null) {
						server.requireClientCertificate(tls.clientAuthority);
					}
				}
				server.bind(endpoint.port, endpoint.address);
				fromServerSocket(server, onAccept, onDisconnect, onError);
			case WEBSOCKET:
				var server = new ServerWebSocket(secure);
				if (secure) {
					server.cert = {certificate: tls.certificate, key: tls.key};
					if (tls.clientAuthority != null) {
						server.requireClientCertificate(tls.clientAuthority);
					}
				}
				server.bind(endpoint.port, endpoint.address);
				fromServerWebSocket(server, onAccept, onDisconnect, onError);
			case RUDP:
				var server = new ReliableDatagramServerSocket();
				server.bind(endpoint.port, endpoint.address);
				fromReliableDatagramServerSocket(server, onAccept, onDisconnect, onError);
			case WEBRTC:
				__webRTCHost(endpoint, tls, onAccept, onDisconnect, onError);
			default:
				throw new crossbyte.errors.ArgumentError("NetHost cannot listen on " + uri
					+ ": it takes tcp://, tls://, ws://, wss://, rudp://, webrtc+ws:// and webrtc+wss://. For local IPC, listen with a crossbyte.ipc.LocalConnection, one per peer.");
		}

		if (startListening) {
			this.listen();
		}
	}

	/** Wraps an existing TCP `ServerSocket`. */
	public static inline function fromServerSocket(server:ServerSocket, ?onAccept:INetConnection->Void,
			?onDisconnect:(INetConnection, Reason) -> Void, ?onError:Reason->Void):NetHost {
		var host:TCPHost = new TCPHost(server);
		host.onAccept = onAccept;
		host.onDisconnect = onDisconnect;
		host.onError = onError;
		return host;
	}

	/** Wraps an existing `ServerWebSocket`. */
	public static inline function fromServerWebSocket(server:ServerWebSocket, ?onAccept:INetConnection->Void,
			?onDisconnect:(INetConnection, Reason) -> Void, ?onError:Reason->Void):NetHost {
		var host:WebSocketHost = new WebSocketHost(server);
		host.onAccept = onAccept;
		host.onDisconnect = onDisconnect;
		host.onError = onError;
		return host;
	}

	/** Wraps an existing `ReliableDatagramServerSocket`. */
	public static inline function fromReliableDatagramServerSocket(server:ReliableDatagramServerSocket, ?onAccept:INetConnection->Void,
			?onDisconnect:(INetConnection, Reason) -> Void, ?onError:Reason->Void):NetHost {
		var host:RUDPHost = new RUDPHost(server);
		host.onAccept = onAccept;
		host.onDisconnect = onDisconnect;
		host.onError = onError;
		return host;
	}

	/**
		A WebRTC host whose peers' data channels share `peers`' socket, and
		who signal over the connections `signalling` accepts: any host, a
		`wss://` one behind the same certificate as the rest of a server, a
		`tls://` one, or none, for a host given its peers one at a time with
		`acceptSignalling`. Its connections are what a `webrtc+ws://` host's
		are; see the constructor.

		`peers` is the application's: bind it (and give it the address peers
		reach it on, if it is bound to a wildcard) before peers arrive, and
		close it once the host and its connections are done with it. Closing
		the host closes `signalling`.

		```haxe
		// Given signalling:NetHost, onAccept:crossbyte.net.INetConnection->Void.
		var peers = new crossbyte.net.rtc.PeerConnectionHost();
		peers.bind(7001, "0.0.0.0");
		peers.addLocalCandidate(crossbyte.net.ice.IceCandidate.host("203.0.113.7", 7001));
		var host = NetHost.fromPeerConnectionHost(peers, signalling, onAccept);
		host.listen();
		```

		@throws crossbyte.errors.ArgumentError Where WebRTC cannot run
			(`PeerChannels.isSupported`), and for no `peers`.
	**/
	public static function fromPeerConnectionHost(peers:PeerConnectionHost, ?signalling:NetHost, ?onAccept:INetConnection->Void,
			?onDisconnect:(INetConnection, Reason) -> Void, ?onError:Reason->Void):NetHost {
		if (!PeerChannels.isSupported) {
			throw new crossbyte.errors.ArgumentError("A WebRTC host cannot run on this target: it needs what PeerConnection needs. Check PeerChannels.isSupported.");
		}
		if (peers == null) {
			throw new crossbyte.errors.ArgumentError("A WebRTC host needs the PeerConnectionHost its peers share.");
		}
		var host = new WebRTCHost(peers, false, signalling, false);
		host.onAccept = onAccept;
		host.onDisconnect = onDisconnect;
		host.onError = onError;
		return host;
	}

	/**
		Takes `signalling`, a connection the application accepted elsewhere,
		as a WebRTC peer's signalling: the peer offers over it (see
		`NetConnection.fromSignalling`), and `host`'s `onAccept` is given its
		connection once its data channels are open. `signalling` is the host's
		from now on, and closed once that is done or has failed. Counted
		under `host`'s limits as one its own signalling host accepted.

		@throws crossbyte.errors.IllegalOperationError For a host that is not
			a WebRTC one.
	**/
	public static function acceptSignalling(host:NetHost, signalling:INetConnection):Void {
		final inner:INetHost = host;
		if (!Std.isOfType(inner, WebRTCHost)) {
			throw new crossbyte.errors.IllegalOperationError("Only a WebRTC host answers WebRTC signalling; this one is "
				+ (inner == null ? "null" : inner.protocol.toString()) + ".");
		}
		(cast inner : WebRTCHost).__signal(signalling);
	}

	/**
		The `PeerConnectionHost` a WebRTC host's peers share, to give it the
		address they reach it on or read its port; null for any other host.
	**/
	public static function toPeerConnectionHost(host:NetHost):Null<PeerConnectionHost> {
		final inner:INetHost = host;
		return Std.isOfType(inner, WebRTCHost) ? (cast inner : WebRTCHost).__peers : null;
	}

	/** A `webrtc+ws://` or `webrtc+wss://` host: its WebSocket and its peers on the URI's port. **/
	@:noCompletion private static function __webRTCHost(endpoint:Endpoint, tls:Null<TLSOptions>, onAccept:Null<INetConnection->Void>,
			onDisconnect:Null<(INetConnection, Reason) -> Void>, onError:Null<Reason->Void>):NetHost {
		var server = new ServerWebSocket(endpoint.secure);
		if (endpoint.secure) {
			server.cert = {certificate: tls.certificate, key: tls.key};
			if (tls.clientAuthority != null) {
				server.requireClientCertificate(tls.clientAuthority);
			}
		}
		server.bind(endpoint.port, endpoint.address);
		// UDP on the WebSocket's port number, so one number is opened through a
		// firewall for both; on another if something already has it.
		var peers:PeerConnectionHost;
		try {
			peers = new PeerConnectionHost();
			peers.bind(server.localPort, endpoint.address);
		} catch (_:Dynamic) {
			try {
				peers = new PeerConnectionHost();
				peers.bind(0, endpoint.address);
			} catch (error:Dynamic) {
				try {
					server.close();
				} catch (_:Dynamic) {}
				throw error;
			}
		}
		final address:String = endpoint.address;
		final wildcard:Bool = address == "0.0.0.0" || address == "::" || address == "";
		var host = new WebRTCHost(peers, true, fromServerWebSocket(server), wildcard);
		host.onAccept = onAccept;
		host.onDisconnect = onDisconnect;
		host.onError = onError;
		return host;
	}

}

private typedef DisconnectHandler = (INetConnection, Reason) -> Void;

private class BaseNetHost<TServer:ServerSocket> implements INetHost {
	public var canDial(get, never):Bool;

	@:noCompletion private inline function get_canDial():Bool {
		return false;
	}

	/** Kept, and never read: this host cannot dial. See `INetHost.connectTimeout`. **/
	public var connectTimeout(get, set):Float;

	@:noCompletion private var __connectTimeout:Float = 20.0;

	@:noCompletion private function get_connectTimeout():Float {
		return __connectTimeout;
	}

	@:noCompletion private function set_connectTimeout(value:Float):Float {
		if (!(value >= 0)) {
			throw new crossbyte.errors.RangeError("A connect timeout cannot be negative.");
		}
		return __connectTimeout = value;
	}

	/** Kept, and never read: this host asks nothing. See `INetHost.stunTimeout`. **/
	public var stunTimeout(get, set):Float;

	@:noCompletion private var __stunTimeout:Float = StunClient.DEFAULT_TIMEOUT;

	@:noCompletion private function get_stunTimeout():Float {
		return __stunTimeout;
	}

	@:noCompletion private function set_stunTimeout(value:Float):Float {
		return __stunTimeout = value;
	}

	/**
	 * Always refuses. Accepting and connecting are separate sockets on a stream
	 * transport, so there is no listening endpoint here to leave from.
	 */
	public function dial(address:String, port:Int):INetConnection {
		throw new crossbyte.errors.IllegalOperationError("A " + protocol.toString()
			+ " host cannot dial from its listening endpoint: accepting and connecting are separate sockets on a stream transport. Use NetConnection for an outgoing session.");
	}

	/**
	 * Always fails, for the same reason as `dial` refuses: there is no single
	 * endpoint here whose outside appearance would mean anything. Failed
	 * rather than thrown, as everything this answers with a `Future` reports
	 * failure; see `INetHost`.
	 */
	public function discoverPublicAddress(server:String, port:Int = 3478):Future<ReflexiveAddress> {
		var refusal = new crossbyte.errors.IllegalOperationError("A " + protocol.toString()
			+ " host has no listening endpoint to discover: accepting and connecting are separate sockets on a stream transport.");
		return Future.failed(refusal.message, refusal);
	}

	/**
	 * Always fails, as `dial` refuses: a relay is reached through one socket
	 * that both listens and dials, and a stream host has two.
	 */
	public function allocateRelay(server:String, port:Int = 3478, username:String, password:String, useChannels:Bool = false,
			?transport:TurnTransport):Future<ReflexiveAddress> {
		var refusal = __noRelay("allocateRelay");
		return Future.failed(refusal.message, refusal);
	}

	/** Always refuses; see `allocateRelay`. **/
	public function dialRelayed(address:String, port:Int):INetConnection {
		throw __noRelay("dialRelayed");
	}

	/** Always refuses; see `allocateRelay`. **/
	public function permitRelayedPeer(address:String):Void {
		throw __noRelay("permitRelayedPeer");
	}

	@:noCompletion private function __noRelay(what:String):crossbyte.errors.IllegalOperationError {
		return new crossbyte.errors.IllegalOperationError("A " + protocol.toString() + " host has no relay: " + what
			+ " needs one socket that both listens and dials, and accepting and connecting are separate sockets on a stream transport.");
	}

	/**
	 * Answers, where `discoverPublicAddress` refuses.
	 *
	 * The refusal above is about there being no single endpoint whose outside
	 * appearance means anything. That objection does not apply here: this asks
	 * the routing table which interface reaches the peer, and a host with two
	 * sockets still has exactly one answer to that. What it needs from the host
	 * is only that it is running, so `localPort` is settled and the address has
	 * something to pair with.
	 */
	public function localAddressFor(destination:String):Future<String> {
		if (!isRunning) {
			var future = new Future<String>();
			@:privateAccess future.__fail("A local address can only be reported for a running host, because otherwise there is no port to pair it with.",
				new crossbyte.errors.IllegalOperationError("Host is not running."));
			return future;
		}

		return LocalAddress.forDestination(destination);
	}

	public var localAddress(get, never):String;
	public var localPort(get, never):Int;
	public var isRunning(get, null):Bool = false;
	public var protocol(default, null):Protocol;
	/** The server's `maxConnections`; see `INetHost.maxConnections`. **/
	public var maxConnections(get, set):Int;
	/** The server's `refusedConnections`. **/
	public var refusedConnections(get, never):Float;
	public var onAccept(get, set):INetConnection->Void;
	public var onDisconnect(get, set):DisconnectHandler;
	public var onError(get, set):Reason->Void;

	@:noCompletion private inline function get_maxConnections():Int {
		return __server.maxConnections;
	}

	@:noCompletion private inline function set_maxConnections(value:Int):Int {
		return __server.maxConnections = value;
	}

	@:noCompletion private inline function get_refusedConnections():Float {
		return __server.refusedConnections;
	}

	public var maxConnectionsPerAddress(get, set):Int;
	public var maxPendingHandshakesPerAddress(get, set):Int;

	@:noCompletion private inline function get_maxConnectionsPerAddress():Int {
		return __server.maxConnectionsPerAddress;
	}

	@:noCompletion private inline function set_maxConnectionsPerAddress(value:Int):Int {
		return __server.maxConnectionsPerAddress = value;
	}

	@:noCompletion private inline function get_maxPendingHandshakesPerAddress():Int {
		return __server.maxPendingHandshakesPerAddress;
	}

	@:noCompletion private inline function set_maxPendingHandshakesPerAddress(value:Int):Int {
		return __server.maxPendingHandshakesPerAddress = value;
	}

	@:noCompletion private var __server:TServer;
	@:noCompletion private var __onAccept:INetConnection->Void = __noopAccept;
	@:noCompletion private var __onDisconnect:DisconnectHandler = __noopDisconnect;
	@:noCompletion private var __onError:Reason->Void = __noopError;
	@:noCompletion private var __listeningHooked:Bool = false;

	@:noCompletion private inline function new(server:TServer, protocol:Protocol) {
		__server = server;
		this.protocol = protocol;
	}

	public function bind(address:String, port:Int):Void {
		__server.bind(port, address);
	}

	public function listen():Void {
		if (isRunning) {
			__ensureListeningHooks();
			return;
		}

		// The system's largest backlog: maxConnections is what the host
		// serves, which the server holds it to, not a queue's length.
		__server.listen();
		__ensureListeningHooks();
	}

	public function close():Void {
		__removeListeningHooks();
		__server.close();
	}

	public function setCertificate(certificate:Certificate, key:Key):Void {
		if (!__server.secure) {
			throw new crossbyte.errors.IllegalOperationError("A " + (protocol == WEBSOCKET ? "ws://" : "tcp://")
				+ " host presents no certificate: only a tls:// or wss:// host terminates TLS.");
		}
		__server.setCertificate(certificate, key);
	}

	@:noCompletion private function __ensureListeningHooks():Void {
		if (__listeningHooked) {
			return;
		}

		__listeningHooked = true;
		__server.addEventListener(ServerSocketConnectEvent.CONNECT, __onConnect);
		__server.addEventListener(Event.CLOSE, __onServerClose);
	}

	@:noCompletion private function __removeListeningHooks():Void {
		if (!__listeningHooked) {
			return;
		}

		__listeningHooked = false;
		__server.removeEventListener(ServerSocketConnectEvent.CONNECT, __onConnect);
		__server.removeEventListener(Event.CLOSE, __onServerClose);
	}

	@:noCompletion private inline function get_isRunning():Bool {
		return __server.listening;
	}

	@:noCompletion private inline function get_localAddress():String {
		return __server.localAddress;
	}

	@:noCompletion private inline function get_localPort():Int {
		return __server.localPort;
	}

	@:noCompletion private inline function get_onAccept():INetConnection->Void {
		return __onAccept;
	}

	@:noCompletion private inline function set_onAccept(value:INetConnection->Void):INetConnection->Void {
		return __onAccept = (value != null) ? value : __noopAccept;
	}

	@:noCompletion private inline function get_onDisconnect():DisconnectHandler {
		return __onDisconnect;
	}

	@:noCompletion private inline function set_onDisconnect(value:DisconnectHandler):DisconnectHandler {
		return __onDisconnect = (value != null) ? value : __noopDisconnect;
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __onError;
	}

	@:noCompletion private inline function set_onError(value:Reason->Void):Reason->Void {
		return __onError = (value != null) ? value : __noopError;
	}

	@:noCompletion private function __onConnect(event:ServerSocketConnectEvent):Void {
		var connection = __wrapConnection(event.socket);
		__onAccept(connection);
	}

	@:noCompletion private function __onServerClose(_event:Event):Void {
		__removeListeningHooks();
		__onError(Reason.Closed);
	}

	@:noCompletion private function __wrapConnection(socket:Socket):INetConnection {
		return __bindConnectionCallbacks(NetConnection.fromSocket(socket));
	}

	@:noCompletion private function __bindConnectionCallbacks(connection:NetConnection):INetConnection {
		var wrapped:INetConnection = connection;
		var forwarded:NetConnection = connection;
		forwarded.onClose = reason -> __onDisconnect(wrapped, reason);
		forwarded.onError = reason -> __onError(reason);
		return wrapped;
	}

	@:noCompletion private static inline function __noopAccept(_:INetConnection):Void {}

	@:noCompletion private static inline function __noopDisconnect(_:INetConnection, _:Reason):Void {}

	@:noCompletion private static inline function __noopError(_:Reason):Void {}
}

@:allow(crossbyte.net.NetHost)
private class TCPHost extends BaseNetHost<ServerSocket> {
	@:noCompletion private inline function new(server:ServerSocket) {
		super(server, TCP);
	}
}

@:allow(crossbyte.net.NetHost)
private class WebSocketHost extends BaseNetHost<ServerWebSocket> {
	@:noCompletion private inline function new(server:ServerWebSocket) {
		super(server, WEBSOCKET);
	}

	override private function __wrapConnection(socket:Socket):INetConnection {
		if (Std.isOfType(socket, WebSocket)) {
			return __bindConnectionCallbacks(NetConnection.fromWebSocket(cast socket));
		}

		return super.__wrapConnection(socket);
	}
}

@:allow(crossbyte.net.NetHost)
private class RUDPHost implements INetHost {
	public var canDial(get, never):Bool;

	@:noCompletion private inline function get_canDial():Bool {
		return true;
	}

	/** The server's `connectTimeout`. See `INetHost.connectTimeout`. **/
	public var connectTimeout(get, set):Float;

	@:noCompletion private inline function get_connectTimeout():Float {
		return __server.connectTimeout;
	}

	@:noCompletion private inline function set_connectTimeout(value:Float):Float {
		return __server.connectTimeout = value;
	}

	/** The server's `stunTimeout`. See `INetHost.stunTimeout`. **/
	public var stunTimeout(get, set):Float;

	@:noCompletion private inline function get_stunTimeout():Float {
		return __server.stunTimeout;
	}

	@:noCompletion private inline function set_stunTimeout(value:Float):Float {
		return __server.stunTimeout = value;
	}

	/**
	 * Opens a reliable session from the port this host is bound to.
	 *
	 * The session is registered with the underlying server so its replies
	 * arrive through the same pump that feeds accepted ones. It does not
	 * surface through `onAccept`: it was initiated here, and the caller
	 * already holds it.
	 */
	public function dial(address:String, port:Int):INetConnection {
		return NetConnection.fromReliableDatagramSocket(__server.connect(address, port));
	}

	/**
	 * Asks through the socket this host listens on, so the answer describes the
	 * port peers actually dial.
	 */
	public function discoverPublicAddress(server:String, port:Int = 3478):Future<ReflexiveAddress> {
		return __server.discoverPublicAddress(server, port);
	}

	/**
	 * Delegated too, so the bound-and-listening check is the socket's own
	 * rather than a second copy of it here.
	 */
	public function localAddressFor(destination:String):Future<String> {
		return __server.localAddressFor(destination);
	}

	/**
	 * Through the socket this host listens on, so the relay's permissions
	 * describe the traffic its sessions send.
	 */
	public function allocateRelay(server:String, port:Int = 3478, username:String, password:String, useChannels:Bool = false,
			?transport:TurnTransport):Future<ReflexiveAddress> {
		return __server.allocateRelay(server, port, username, password, useChannels, transport);
	}

	/**
	 * A session dialled through the relay, surfacing no more through
	 * `onAccept` than one dialled directly.
	 */
	public function dialRelayed(address:String, port:Int):INetConnection {
		return NetConnection.fromReliableDatagramSocket(__server.connectRelayed(address, port));
	}

	public function permitRelayedPeer(address:String):Void {
		__server.permitRelayedPeer(address);
	}

	public var localAddress(get, never):String;
	public var localPort(get, never):Int;
	public var isRunning(get, never):Bool;
	public var protocol(default, null):Protocol = RUDP;
	/**
		The most sessions the host keeps open at once, counted here: one
		accepted at the limit is closed before `onAccept`, and its peer sees
		it connect and then close. See `INetHost.maxConnections`.
	**/
	public var maxConnections(get, set):Int;
	public var refusedConnections(get, never):Float;

	/**
		The most sessions one address keeps open, counted here as
		`maxConnections` is: see `INetHost.maxConnectionsPerAddress`.
	**/
	public var maxConnectionsPerAddress(get, set):Int;
	/** Kept, and of no use here: see `INetHost.maxPendingHandshakesPerAddress`. **/
	public var maxPendingHandshakesPerAddress(get, set):Int;

	@:noCompletion private var __maxConnections:Int = ServerSocket.DEFAULT_MAX_CONNECTIONS;
	@:noCompletion private var __open:Int = 0;
	@:noCompletion private var __refused:Float = 0.0;
	@:noCompletion private var __maxPerAddress:Int = 0;
	@:noCompletion private var __pendingPerAddress:Int = ServerSocket.DEFAULT_MAX_PENDING_HANDSHAKES_PER_ADDRESS;
	// The sessions open from each address, by RateLimiter.addressKey, while
	// maxConnectionsPerAddress is set.
	@:noCompletion private var __perAddress:Map<String, Int> = new Map();

	@:noCompletion private inline function get_maxConnectionsPerAddress():Int {
		return __maxPerAddress;
	}

	@:noCompletion private inline function set_maxConnectionsPerAddress(value:Int):Int {
		return __maxPerAddress = value;
	}

	@:noCompletion private inline function get_maxPendingHandshakesPerAddress():Int {
		return __pendingPerAddress;
	}

	@:noCompletion private inline function set_maxPendingHandshakesPerAddress(value:Int):Int {
		return __pendingPerAddress = value;
	}

	@:noCompletion private inline function get_maxConnections():Int {
		return __maxConnections;
	}

	@:noCompletion private inline function set_maxConnections(value:Int):Int {
		return __maxConnections = value;
	}

	@:noCompletion private inline function get_refusedConnections():Float {
		return __refused;
	}
	public var onAccept(get, set):INetConnection->Void;
	public var onDisconnect(get, set):DisconnectHandler;
	public var onError(get, set):Reason->Void;

	@:noCompletion private var __server:ReliableDatagramServerSocket;
	@:noCompletion private var __onAccept:INetConnection->Void = __noopAccept;
	@:noCompletion private var __onDisconnect:DisconnectHandler = __noopDisconnect;
	@:noCompletion private var __onError:Reason->Void = __noopError;
	@:noCompletion private var __listeningHooked:Bool = false;

	@:noCompletion private inline function new(server:ReliableDatagramServerSocket) {
		__server = server;
	}

	public function bind(address:String, port:Int):Void {
		__server.bind(port, address);
	}

	public function listen():Void {
		if (!isRunning) {
			__server.listen();
		}
		__ensureListeningHooks();
	}

	public function close():Void {
		__removeListeningHooks();
		__server.close();
	}

	public function setCertificate(certificate:Certificate, key:Key):Void {
		throw new crossbyte.errors.IllegalOperationError("An rudp:// host presents no certificate: it terminates no TLS.");
	}

	@:noCompletion private function __ensureListeningHooks():Void {
		if (__listeningHooked) {
			return;
		}

		__listeningHooked = true;
		__server.addEventListener(ReliableDatagramSocketConnectEvent.CONNECT, __onConnect);
		__server.addEventListener(Event.CLOSE, __onServerClose);
	}

	@:noCompletion private function __removeListeningHooks():Void {
		if (!__listeningHooked) {
			return;
		}

		__listeningHooked = false;
		__server.removeEventListener(ReliableDatagramSocketConnectEvent.CONNECT, __onConnect);
		__server.removeEventListener(Event.CLOSE, __onServerClose);
	}

	@:noCompletion private inline function get_localAddress():String {
		return __server.localAddress;
	}

	@:noCompletion private inline function get_localPort():Int {
		return __server.localPort;
	}

	@:noCompletion private inline function get_isRunning():Bool {
		return __server.listening;
	}

	@:noCompletion private inline function get_onAccept():INetConnection->Void {
		return __onAccept;
	}

	@:noCompletion private inline function set_onAccept(value:INetConnection->Void):INetConnection->Void {
		return __onAccept = (value != null) ? value : __noopAccept;
	}

	@:noCompletion private inline function get_onDisconnect():DisconnectHandler {
		return __onDisconnect;
	}

	@:noCompletion private inline function set_onDisconnect(value:DisconnectHandler):DisconnectHandler {
		return __onDisconnect = (value != null) ? value : __noopDisconnect;
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __onError;
	}

	@:noCompletion private inline function set_onError(value:Reason->Void):Reason->Void {
		return __onError = (value != null) ? value : __noopError;
	}

	@:noCompletion private function __onConnect(event:ReliableDatagramSocketConnectEvent):Void {
		var key:Null<String> = null;
		var refuse:Bool = __maxConnections > 0 && __open >= __maxConnections;
		if (!refuse && __maxPerAddress > 0) {
			key = RateLimiter.addressKey(event.socket.remoteAddress);
			var held:Null<Int> = __perAddress.get(key);
			refuse = held != null && held >= __maxPerAddress;
		}
		if (refuse) {
			__refused++;
			try {
				event.socket.close();
			} catch (_:Dynamic) {}
			return;
		}
		__open++;
		if (key != null) {
			var held:Null<Int> = __perAddress.get(key);
			__perAddress.set(key, held == null ? 1 : held + 1);
		}
		var connection = NetConnection.fromReliableDatagramSocket(event.socket);
		var wrapped:INetConnection = connection;
		var counted:Null<String> = key;
		connection.onClose = reason -> {
			if (__open > 0) {
				__open--;
			}
			if (counted != null) {
				var held:Null<Int> = __perAddress.get(counted);
				if (held == null || held <= 1) {
					__perAddress.remove(counted);
				} else {
					__perAddress.set(counted, held - 1);
				}
				counted = null;
			}
			__onDisconnect(wrapped, reason);
		};
		connection.onError = reason -> __onError(reason);
		__onAccept(wrapped);
	}

	@:noCompletion private function __onServerClose(_event:Event):Void {
		__removeListeningHooks();
		__onError(Reason.Closed);
	}

	@:noCompletion private static inline function __noopAccept(_:INetConnection):Void {}

	@:noCompletion private static inline function __noopDisconnect(_:INetConnection, _:Reason):Void {}

	@:noCompletion private static inline function __noopError(_:Reason):Void {}
}
/**
	A WebRTC host: peers signal over the connections its signalling host
	accepts (or that are handed to it), and their data channels share one
	`PeerConnectionHost`. See `NetHost.new` and `NetHost.fromPeerConnectionHost`.
**/
@:allow(crossbyte.net.NetHost)
private class WebRTCHost implements INetHost {
	public var canDial(get, never):Bool;

	@:noCompletion private inline function get_canDial():Bool {
		return false;
	}

	/**
		How long, in seconds, a peer has from its signalling connection's
		arrival to have both its data channels open: 30 unless changed
		(`PeerChannels.DEFAULT_CONNECT_TIMEOUT`), 0 for no deadline. Read as
		each peer arrives. One that runs out is closed, and its signalling
		connection with it, without reaching `onAccept`.
	**/
	public var connectTimeout(get, set):Float;

	@:noCompletion private var __connectTimeout:Float = PeerChannels.DEFAULT_CONNECT_TIMEOUT;

	@:noCompletion private function get_connectTimeout():Float {
		return __connectTimeout;
	}

	@:noCompletion private function set_connectTimeout(value:Float):Float {
		if (!(value >= 0)) {
			throw new crossbyte.errors.RangeError("A connect timeout cannot be negative.");
		}
		return __connectTimeout = value;
	}

	/** Kept, and never read: this host asks nothing. See `INetHost.stunTimeout`. **/
	public var stunTimeout(get, set):Float;

	@:noCompletion private var __stunTimeout:Float = StunClient.DEFAULT_TIMEOUT;

	@:noCompletion private function get_stunTimeout():Float {
		return __stunTimeout;
	}

	@:noCompletion private function set_stunTimeout(value:Float):Float {
		return __stunTimeout = value;
	}

	/** The signalling host's address. **/
	public var localAddress(get, never):String;
	/** The port peers dial: the signalling host's. `toPeerConnectionHost` has the one their data channels share. **/
	public var localPort(get, never):Int;
	public var isRunning(get, null):Bool;
	public var protocol(default, null):Protocol = WEBRTC;
	/**
		The most peers the host holds at once, counting those still coming
		up: one past it is told so over its signalling connection, which is
		then closed, and counted in `refusedConnections`. See
		`INetHost.maxConnections`.
	**/
	public var maxConnections(get, set):Int;
	/**
		The most peers one address holds at once, by the address its
		signalling connection came from, counted as `maxConnections` is. See
		`INetHost.maxConnectionsPerAddress`.
	**/
	public var maxConnectionsPerAddress(get, set):Int;
	/** The signalling host's; see `INetHost.maxPendingHandshakesPerAddress`. **/
	public var maxPendingHandshakesPerAddress(get, set):Int;
	/** The peers refused here for `maxConnections` and `maxConnectionsPerAddress`, and what the signalling host refused. **/
	public var refusedConnections(get, never):Float;
	public var onAccept(get, set):INetConnection->Void;
	public var onDisconnect(get, set):DisconnectHandler;
	public var onError(get, set):Reason->Void;

	@:noCompletion private var __peers:PeerConnectionHost;
	@:noCompletion private var __ownsPeers:Bool;
	@:noCompletion private var __signalling:Null<INetHost>;
	@:noCompletion private var __wildcard:Bool;
	@:noCompletion private var __announcing:Bool = false;
	@:noCompletion private var __closed:Bool = false;
	@:noCompletion private var __maxConnections:Int = ServerSocket.DEFAULT_MAX_CONNECTIONS;
	@:noCompletion private var __maxPerAddress:Int = 0;
	@:noCompletion private var __pendingPerAddress:Int = ServerSocket.DEFAULT_MAX_PENDING_HANDSHAKES_PER_ADDRESS;
	@:noCompletion private var __refused:Float = 0.0;
	/** Peers held, coming up or up, and the address key each is counted under. **/
	@:noCompletion private var __held:haxe.ds.ObjectMap<RTCConnection, String> = new haxe.ds.ObjectMap();
	@:noCompletion private var __heldCount:Int = 0;
	@:noCompletion private var __perAddress:Map<String, Int> = new Map();
	@:noCompletion private var __onAccept:INetConnection->Void = __noopAccept;
	@:noCompletion private var __onDisconnect:DisconnectHandler = __noopDisconnect;
	@:noCompletion private var __onError:Reason->Void = __noopError;

	@:noCompletion private function new(peers:PeerConnectionHost, ownsPeers:Bool, signalling:Null<INetHost>, wildcard:Bool) {
		__peers = peers;
		__ownsPeers = ownsPeers;
		__signalling = signalling;
		__wildcard = wildcard;
		if (signalling != null) {
			signalling.onAccept = __signal;
			signalling.onDisconnect = null;
			// Only the host's own failure: each signalling connection's
			// callbacks are its WebRTC connection's once it arrives.
			signalling.onError = reason -> __onError(reason);
			if (signalling.isRunning) {
				__announce();
			}
		}
	}

	public function bind(address:String, port:Int):Void {
		if (__signalling != null) {
			__signalling.bind(address, port);
		}
		if (__ownsPeers) {
			__peers.bind(port, address);
		}
	}

	public function listen():Void {
		if (__closed) {
			throw new crossbyte.errors.IllegalOperationError("This WebRTC host has been closed.");
		}
		if (__signalling != null) {
			__signalling.listen();
		}
		__announce();
	}

	/**
		Bound to a wildcard, the host's peers are told the address carrying
		the default route: once, as it starts.
	**/
	@:noCompletion private function __announce():Void {
		if (!__wildcard || __announcing) {
			return;
		}
		__announcing = true;
		LocalAddress.primary().then(function(address:String):Void {
			if (!__closed && __peers.localPort > 0) {
				__peers.addLocalCandidate(IceCandidate.host(address, __peers.localPort));
			}
		}, function(error:String):Void {
			__onError(Reason.Error("A WebRTC host bound to a wildcard found no address to give its peers: " + error
				+ ". Give it one with NetHost.toPeerConnectionHost(host).addLocalCandidate."));
		});
	}

	/**
		Stops taking peers: the signalling host closes, and those still coming
		up with it. Those accepted stay open, on the peers' socket, which a
		host made from a URI closes once the last of them has.
	**/
	public function close():Void {
		if (__closed) {
			return;
		}
		__closed = true;
		if (__signalling != null) {
			try {
				__signalling.close();
			} catch (_:Dynamic) {}
		}
		for (connection in [for (connection in __held.keys()) connection]) {
			if (!connection.connected) {
				connection.close();
			}
		}
		__closePeersWhenDone();
	}

	@:noCompletion private function __closePeersWhenDone():Void {
		if (__closed && __ownsPeers && __heldCount == 0) {
			__peers.close();
		}
	}

	public function setCertificate(certificate:Certificate, key:Key):Void {
		if (__signalling == null) {
			throw new crossbyte.errors.IllegalOperationError("This WebRTC host has no signalling host to present a certificate: its peers' data channels are DTLS, with certificates of their own.");
		}
		__signalling.setCertificate(certificate, key);
	}

	/** A peer's signalling connection: answered, if the host has room for it. **/
	@:noCompletion private function __signal(connection:INetConnection):Void {
		if (connection == null) {
			return;
		}
		var signalling:NetConnection = NetConnection.fromINetConnection(connection);
		if (__closed) {
			signalling.close();
			return;
		}
		var key:Null<String> = null;
		var refuse:Null<String> = null;
		if (__maxConnections > 0 && __heldCount >= __maxConnections) {
			refuse = "The host is holding all the peers it takes.";
		} else if (__maxPerAddress > 0) {
			key = RateLimiter.addressKey(__clientAddressOf(signalling));
			var held:Null<Int> = __perAddress.get(key);
			if (held != null && held >= __maxPerAddress) {
				refuse = "The host is holding all the peers it takes from this address.";
			}
		}
		if (refuse != null) {
			__refused++;
			RTCConnection.refuse(signalling, refuse);
			return;
		}
		if (key != null) {
			var held:Null<Int> = __perAddress.get(key);
			__perAddress.set(key, held == null ? 1 : held + 1);
		}
		#if cpp
		var rtc = RTCConnection.answer(signalling, __peers, __connectTimeout, __up, __release);
		__held.set(rtc, key == null ? "" : key);
		__heldCount++;
		#else
		// Unreachable: no WebRTC host is made where WebRTC cannot run.
		signalling.close();
		#end
	}

	/**
		Where a peer is, to count it by: the client's address a WebSocket
		upgraded through a trusted proxy read from its forwarded headers (see
		`ServerSocket.trustedProxies`), and otherwise the address the
		signalling came from. Behind a proxy that is the proxy, under which
		every peer would otherwise be counted.
	**/
	@:noCompletion private static function __clientAddressOf(signalling:NetConnection):String {
		final webSocket:Null<WebSocket> = NetConnection.toWebSocket(signalling);
		if (webSocket != null && webSocket.request != null && webSocket.request.clientAddress != null) {
			return webSocket.request.clientAddress;
		}
		return signalling.remoteAddress;
	}

	/**
		A peer is up: it is the application's, told of through `onAccept`.
		Its count comes back through `__release`, which the connection calls
		as it ends whatever `onClose` the application sets.
	**/
	@:noCompletion private function __up(connection:RTCConnection):Void {
		var wrapped:INetConnection = connection;
		connection.onClose = reason -> __onDisconnect(wrapped, reason);
		connection.onError = reason -> __onError(reason);
		__onAccept(wrapped);
	}

	/** A peer is gone, up or not: its count given back. **/
	@:noCompletion private function __release(connection:RTCConnection):Void {
		if (!__held.exists(connection)) {
			return;
		}
		var key:String = __held.get(connection);
		__held.remove(connection);
		__heldCount--;
		if (key != "") {
			var held:Null<Int> = __perAddress.get(key);
			if (held == null || held <= 1) {
				__perAddress.remove(key);
			} else {
				__perAddress.set(key, held - 1);
			}
		}
		__closePeersWhenDone();
	}

	/** Always refuses: a peer offers, and this host answers. **/
	public function dial(address:String, port:Int):INetConnection {
		throw new crossbyte.errors.IllegalOperationError("A WebRTC host cannot dial: its peers offer over signalling, and it answers. Use NetConnection with a webrtc+ws:// or webrtc+wss:// URI to dial one.");
	}

	/** Always fails: the peers' socket is shared, and its mapping is every peer's. **/
	public function discoverPublicAddress(server:String, port:Int = 3478):Future<ReflexiveAddress> {
		var refusal = new crossbyte.errors.IllegalOperationError("A WebRTC host's peers share one socket, so it asks no STUN server: give its public address to NetHost.toPeerConnectionHost(host).addLocalCandidate.");
		return Future.failed(refusal.message, refusal);
	}

	public function localAddressFor(destination:String):Future<String> {
		if (!isRunning) {
			var refusal = new crossbyte.errors.IllegalOperationError("Host is not running.");
			return Future.failed("A local address can only be reported for a running host, because otherwise there is no port to pair it with.", refusal);
		}
		return LocalAddress.forDestination(destination);
	}

	/** Always fails: connections on a shared socket have no relay. **/
	public function allocateRelay(server:String, port:Int = 3478, username:String, password:String, useChannels:Bool = false,
			?transport:TurnTransport):Future<ReflexiveAddress> {
		var refusal = __noRelay("allocateRelay");
		return Future.failed(refusal.message, refusal);
	}

	/** Always refuses; see `allocateRelay`. **/
	public function dialRelayed(address:String, port:Int):INetConnection {
		throw __noRelay("dialRelayed");
	}

	/** Always refuses; see `allocateRelay`. **/
	public function permitRelayedPeer(address:String):Void {
		throw __noRelay("permitRelayedPeer");
	}

	@:noCompletion private function __noRelay(what:String):crossbyte.errors.IllegalOperationError {
		return new crossbyte.errors.IllegalOperationError("A WebRTC host has no relay: " + what
			+ " needs a socket of its own, and the host's peers share one. A peer that needs a relay gathers its own.");
	}

	@:noCompletion private function get_localAddress():String {
		return __signalling != null ? __signalling.localAddress : "";
	}

	@:noCompletion private function get_localPort():Int {
		return __signalling != null ? __signalling.localPort : __peers.localPort;
	}

	@:noCompletion private function get_isRunning():Bool {
		if (__closed) {
			return false;
		}
		return __signalling != null ? __signalling.isRunning : __peers.localPort > 0;
	}

	@:noCompletion private inline function get_maxConnections():Int {
		return __maxConnections;
	}

	@:noCompletion private inline function set_maxConnections(value:Int):Int {
		return __maxConnections = value;
	}

	@:noCompletion private inline function get_maxConnectionsPerAddress():Int {
		return __maxPerAddress;
	}

	@:noCompletion private inline function set_maxConnectionsPerAddress(value:Int):Int {
		return __maxPerAddress = value;
	}

	@:noCompletion private function get_maxPendingHandshakesPerAddress():Int {
		return __signalling != null ? __signalling.maxPendingHandshakesPerAddress : __pendingPerAddress;
	}

	@:noCompletion private function set_maxPendingHandshakesPerAddress(value:Int):Int {
		if (__signalling != null) {
			__signalling.maxPendingHandshakesPerAddress = value;
		}
		return __pendingPerAddress = value;
	}

	@:noCompletion private function get_refusedConnections():Float {
		return __refused + (__signalling != null ? __signalling.refusedConnections : 0.0);
	}

	@:noCompletion private inline function get_onAccept():INetConnection->Void {
		return __onAccept;
	}

	@:noCompletion private inline function set_onAccept(value:INetConnection->Void):INetConnection->Void {
		return __onAccept = (value != null) ? value : __noopAccept;
	}

	@:noCompletion private inline function get_onDisconnect():DisconnectHandler {
		return __onDisconnect;
	}

	@:noCompletion private inline function set_onDisconnect(value:DisconnectHandler):DisconnectHandler {
		return __onDisconnect = (value != null) ? value : __noopDisconnect;
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __onError;
	}

	@:noCompletion private inline function set_onError(value:Reason->Void):Reason->Void {
		return __onError = (value != null) ? value : __noopError;
	}

	@:noCompletion private static inline function __noopAccept(_:INetConnection):Void {}

	@:noCompletion private static inline function __noopDisconnect(_:INetConnection, _:Reason):Void {}

	@:noCompletion private static inline function __noopError(_:Reason):Void {}
}
#end
