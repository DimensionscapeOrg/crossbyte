package crossbyte.net;

// Not built for the browser. A page cannot listen for inbound connections; there is no API for it and no port to bind. Run a server on Node or a native target.
#if !(js && !nodejs)

import haxe.Timer;
import crossbyte.core.CrossByte;
import crossbyte.events.TickEvent;
import haxe.io.Error;
import crossbyte.errors.ArgumentError;
import crossbyte.errors.IOError;
import crossbyte.errors.IllegalOperationError;
import crossbyte.errors.RangeError;
import crossbyte.errors.Error as CBError;
import crossbyte.events.Event;
import crossbyte.events.EventDispatcher;
import crossbyte.events.EventType;
import crossbyte.events.ServerSocketConnectEvent;
import crossbyte.net.Socket as CBSocket;
import crossbyte.net._internal.RuntimeHandOff;
#if (target.threaded && !js)
import crossbyte.net._internal.ServerSpread;
import sys.thread.Tls;
#end
import crossbyte.io.ByteArray;
#if nodejs
import js.node.Net;
import js.node.Tls;
import js.node.net.Server as NodeServer;
import js.node.net.Socket as NodeSocket;
#else
import crossbyte._internal.socket.IPollableSocket;
import sys.net.Host;
import sys.net.Socket;
#if (java || jvm)
import crossbyte._internal.socket._jvm.JvmSsl.JvmSslSocket as SSLSocket;
#else
import sys.ssl.Socket as SSLSocket;
#end
#if cpp
import crossbyte._internal.socket.AlpnSocket;
#end
#end

/**
	The ServerSocket class allows code to act as a server for Transport Control Protocol (TCP)
	connections.
	This feature is supported on all desktop operating systems, on iOS, and on Android.
	This feature is not supported on html5. You can test for support at run time using the
	ServerSocket.isSupported property.
	A TCP server listens for incoming connections from remote clients. When a client attempts
	to connect, the ServerSocket dispatches a connect event. The ServerSocketConnectEvent object
	dispatched for the event provides a Socket object representing the TCP connection between the
	server and the client. Use this Socket object for subsequent communication with the connected
	client. You can get the client address and port from the Socket object, if needed.
	Note: Your application is responsible for maintaining a reference to the client Socket object.
	If you don't, the object is eligible for garbage collection and may be destroyed by the runtime
	without warning.
	To put a ServerSocket object into the listening state, call the listen() method. In the
	listening state, the server socket object dispatches connect events whenever a client using the
	TCP protocol attempts to connect to the bound address and port. The ServerSocket object
	continues to listen for additional connections until you call the close() method.
	TCP connections are persistent: they exist until one side of the connection closes it (or a
	serious network failure occurs). Any data sent over the connection is broken into transmittable
	packets and reassembled on the other end. All packets are guaranteed to arrive (within reason):
	any lost packets are retransmitted. In general, the TCP protocol manages the available network
	bandwidth better than the UDP protocol. Most applications that require socket communications
	should use the ServerSocket and Socket classes rather than the DatagramSocket class.
	The ServerSocket class can only be used in targets that support TCP.
	@event close    Dispatched when the operating system closes this socket.
	@event connect  Dispatched when a remote socket seeks to connect to this server socket.
**/
// @:fileXml('tags="haxe,release"')
// @:noDebug
@:access(crossbyte.net.Socket)
class ServerSocket extends EventDispatcher implements crossbyte._internal.socket.OpenCounter {
	/**
		Indicates whether the socket is bound to a local address and port.
	**/
	public var bound(default, null):Bool;

	/**
		Indicates whether or not ServerSocket features are supported in the run-time environment.
		False on PHP, where CrossByte has no TCP socket.
	**/
	public static var isSupported(default, null):Bool = #if !(html5 || php) true #else false #end;

	/**
		Whether `setAlpn()` reaches the TLS handshake on this target.

		ALPN rides on hxcpp's mbedTLS natively and on Node's own TLS stack.
		Elsewhere `setAlpn()` is accepted and ignored, so a server can offer
		`h2` unconditionally and simply keep serving HTTP/1.1 where the
		handshake cannot advertise it.
	**/
	public static var alpnSupported(default, null):Bool = #if (cpp || nodejs || java || jvm) true #else false #end;

	/**
		Indicates whether the server socket is listening for incoming connections.
	**/
	public var listening(default, null):Bool;

	/**
		The IP address on which the socket is listening.
	**/
	public var localAddress(default, null):String;

	/**
		The port on which the socket is listening.
	**/
	public var localPort(default, null):Int;

	/**
		Indicates whether this server terminates TLS for accepted connections.
	**/
	public var secure(default, null):Bool;

	/**
		Maximum seconds an accepted TLS connection may spend completing its
		handshake before the server drops it. Guards against clients that
		open a connection and then stall, which would otherwise accumulate
		half-open sockets. 0 sets no deadline, as every timeout here does: a
		client that stalls then holds its connection until it closes it.
	**/
	public var handshakeTimeout:Float = 10.0;

	/**
		Most connections taken from the listen queue each time the listener is
		found to have some waiting.

		The listener sits in the runtime's poll set, so connections are taken
		as they arrive rather than at the next tick. The operating system holds
		connections that have finished their TCP handshake in the listen queue
		until they are accepted (as many as `listen()`'s backlog, up to the
		system's limit) and refuses any that arrive while it is full. Taking
		one a tick would spend 190 ticks clearing 190 waiting connections,
		and a login burst larger than the queue would be refused by the
		kernel before the server saw it. The cap keeps one wake
		from being spent entirely on arrivals: what is left is taken at the
		next.

		Node accepts as connections arrive, so it has no use for this.
	**/
	public var maxAcceptsPerTick:Int = 64;

	/**
		TLS handshakes allowed in flight at once. At the limit the server stops
		taking connections from the listen queue until some finish, which leaves
		the rest waiting in the kernel rather than costing a handshake each.
		Negative disables the check.

		A connection that never sends its half of the handshake costs a socket
		for `handshakeTimeout` seconds, and draining the queue quickly is what
		would otherwise let a flood of them pile up.

		Always inert on Node, which completes its own handshakes.
	**/
	public var maxPendingHandshakes:Int = 256;

	/**
		The most connections this server keeps open at once, as
		`connectionCount` counts them. `0` or less sets no limit. 10,000 by
		default.

		A connection arriving while this many are open is closed as soon as
		it is accepted (before any TLS handshake, before a `Socket` is made
		for it, before a `connect` event) and counted in
		`refusedConnections`. Its peer sees its connection accepted and then
		closed at once: an end of stream, or a reset if it had already sent
		something the server never read. Node's `net.Server.maxConnections`
		refuses the same way. nginx and HAProxy leave such a connection in
		the kernel's queue instead, which suits a cap that frees in
		milliseconds; a server's connections free on the scale of sessions,
		so a client queued behind them would wait without a word and time
		out, where one refused can go elsewhere or try again. A connection
		still in its TLS handshake is counted once the handshake is done, and
		meanwhile is bounded apart, by `maxPendingHandshakes`.

		The servers built on this one hold their own connections to it, each
		in its protocol's terms: a `ServerWebSocket` counts sessions, and
		answers an upgrade arriving at the limit `503 Service Unavailable`,
		without asking `upgrade`; an `HTTPServer` counts connections, takes
		its limit from `HTTPServerConfig.maxConnections` and answers an
		HTTP/1.1 request at the limit 503 too.

		10,000, as `HTTPServer` holds its connections: an idle connection
		holds 1.5 to 2 KB of heap natively (measured with 1,000, heap after a
		full collection), and the kernel's buffers besides (see
		`receiveBufferSize`), so the default bounds what a flood of
		connections can hold. A server built to hold more (a game server's
		lobby, a feed with many quiet subscribers) raises it, and the
		process's descriptor limit with it (see `acceptFailures`).

		On a server spread over `runtimes`, every runtime's connections
		together.
	**/
	public var maxConnections:Int = DEFAULT_MAX_CONNECTIONS;

	/** The default `maxConnections`: 10,000. **/
	public static inline var DEFAULT_MAX_CONNECTIONS:Int = 10000;

	/**
		The most connections one address may have still in their handshake
		(a TLS server's TLS handshake; a `ServerWebSocket`'s TLS and HTTP
		upgrade together) once half of `maxPendingHandshakes` are taken. A
		connection past it is closed as soon as it is accepted, before any
		handshake work, and counted in `refusedConnections`. `0` or less
		sets no limit per address. With `maxPendingHandshakes` negative, no
		limit overall, it holds at all times. A plain server waits on no
		handshake, and never reads it.

		16 by default. One address opening connections and saying nothing
		could otherwise hold every one of the 256 places, each for
		`handshakeTimeout`, with every real client waiting in the kernel's
		queue behind them: joins took 8-9 s for as long as such a flood went
		on, from one address at 40 connections a second. Here it holds at
		most half the places before
		the rest are shared out 16 to an address, and a client from anywhere
		else is taken at once.

		Only under pressure, where a per-address limit (nginx's
		`limit_conn`, HAProxy's `src_conn_cur`) refuses at all times: many
		real clients can share an address (a carrier's NAT, an office, a
		proxy in front of this server), and one that is not crowding anyone
		out is let in. Behind a proxy that forwards connections before their
		client has spoken, every connection has the proxy's address: set it
		to 0 there, and bound what each client can cost at the proxy.

		Keep `admit` too: a `RateLimiter` keyed by address bounds how often
		one address connects, which this does not.

		On a server spread over `runtimes`, the count is every runtime's.
		Not on a plain TLS server on Node, which completes its handshakes
		itself without saying how many are under way; a `ServerWebSocket`
		there counts the sessions waiting for their upgrade once Node has
		handed them over.
	**/
	public var maxPendingHandshakesPerAddress:Int = DEFAULT_MAX_PENDING_HANDSHAKES_PER_ADDRESS;

	/** The default `maxPendingHandshakesPerAddress`: 16. **/
	public static inline var DEFAULT_MAX_PENDING_HANDSHAKES_PER_ADDRESS:Int = 16;

	/**
		The most connections one address may hold open at once, its TLS
		handshakes included. `0` or less, the default, sets no limit.

		A connection past it is closed as soon as it is accepted (after
		`admit`, before any TLS handshake, before a `Socket` is made for it)
		and counted in `refusedConnections`, as `maxConnections` refuses
		one. Its place is given back as it closes, whichever end closes it,
		or as its handshake fails.

		Addresses are counted as `RateLimiter.addressKey` keys them: an IPv4
		address as itself, and an IPv6 address by its /64, which is what one
		subscriber is usually given, so a client cannot step round the limit
		by taking another address from its own block. An IPv4 address mapped
		into IPv6 is counted as the IPv4 address.

		This is nginx's `limit_conn` and HAProxy's `src_conn_cur`: a limit at
		all times, where `maxPendingHandshakesPerAddress` holds only while
		the handshakes are crowded. Many real clients can share an address (a
		carrier's NAT, an office, a proxy in front of this server), so set it
		to what the busiest legitimate address needs, and leave it at 0
		behind a proxy, where every connection has the proxy's address.

		Set it before `listen()`: a connection accepted while it was 0 is not
		counted, and so never refuses another. On a server spread over
		`runtimes`, every runtime's connections are counted together. A
		`ServerWebSocket` counts its sessions, from accept to close, and an
		`HTTPServer` its connections.
	**/
	public var maxConnectionsPerAddress:Int = 0;

	/**
		The proxies in front of this server (Caddy, nginx, a load balancer,
		or the machine's own processes), or `null` for none. Set before
		`listen()`.

		A connection from a trusted proxy speaks for others, so it is never
		counted under the proxy's own address for `maxConnectionsPerAddress`:
		a raw connection from one is held only by `maxConnections`, and a
		`ServerWebSocket` counts the session under the client's address its
		upgrade request was forwarded from (see
		`ServerWebSocket.trustedProxies`). A connection from any other
		address is counted as it is accepted.
	**/
	public var trustedProxies:Null<TrustedProxies> = null;

	/**
		Connections this server closed for its own limits: past
		`maxPendingHandshakesPerAddress` as they were accepted, and past
		`maxConnections`: as they were accepted, as a TLS handshake
		finished, or as a `ServerWebSocket`'s upgrade or an `HTTPServer`'s
		request arrived. Counted rather than reported one by one, since under
		a flood each would be a line in the log; `admit`'s refusals are the
		application's own, and not counted.

		On a server spread over `runtimes`, every runtime's together.

		A `Float`, as this server's other counts are, so a flood that goes on
		for long enough cannot wrap it past 2^31 into a negative number: it
		counts exactly to 2^53, as a JavaScript number does.
	**/
	public var refusedConnections(get, never):Float;

	@:noCompletion private var __refusedConnections:Float = 0.0;

	@:noCompletion private function get_refusedConnections():Float {
		var count:Float = __refusedConnections;
		#if (target.threaded && !js)
		if (__spread != null) {
			for (replica in __spread.replicas) {
				count += replica.__refusedConnections;
			}
		}
		#end
		return count;
	}

	/**
		The connections this server holds open: the count `maxConnections`
		holds it to, kept whether or not there is a limit. A connection is
		counted as its `connect` event is dispatched and let go of as it
		closes, whichever end closes it; one still in its TLS handshake is not
		counted yet (see `pendingHandshakeCount()`).

		The servers built on this one count in their protocol's terms: a
		`ServerWebSocket` its sessions that have finished their opening
		handshake, and an `HTTPServer` the connections it is serving.

		On a server spread over `runtimes`, every runtime's together. A
		`ServerWebSocket` adds up each runtime's sessions as it is read, so
		a session that opened or closed on another thread a moment ago may
		not be in it yet.
	**/
	public var connectionCount(get, never):Int;

	@:noCompletion private function get_connectionCount():Int {
		#if (target.threaded && !js)
		if (__spread != null) {
			return __spread.connections;
		}
		#end
		return __openCount;
	}

	// Connections still in their handshake, by address; shared with every
	// replica of a spread server. See maxPendingHandshakesPerAddress.
	@:noCompletion private var __addressCounts:crossbyte._internal.websocket.AddressCounts = new crossbyte._internal.websocket.AddressCounts();

	// Connections open, by RateLimiter.addressKey; shared with every replica
	// of a spread server. See maxConnectionsPerAddress.
	@:noCompletion private var __connectionCounts:crossbyte._internal.websocket.AddressCounts = new crossbyte._internal.websocket.AddressCounts();

	// Connections open, where this server counts them itself (see
	// __countsOpen): all of them on one runtime, this runtime's share on a
	// replica.
	@:noCompletion private var __openCount:Int = 0;

	/**
		`Socket.receiveBufferSize` for the listener and every connection this
		server accepts: how many bytes arriving for a connection the operating
		system holds until it is read, and so the window TCP offers its peer.
		`0`, the default, asks for nothing, and the system's own applies,
		growing with each connection's use (see `Socket.receiveBufferSize`).

		Set it before `listen()`: a connection's window is agreed as the
		system accepts it, from the listener's, which this sets as it is
		asked. Set later, it reaches what is accepted from then on, its
		window's scale aside.

		A server holding many connections bounds the kernel's memory for each
		with this and `sendBufferSize`: a connection whose application is not
		reading holds up to this much in the kernel, on top of what its
		`Socket` holds.

		@throws RangeError If set below 1.
		@throws IllegalOperationError Where `Socket.bufferSizeSupported` is
			false: on Node, which gives a server no way to size them.
	**/
	public var receiveBufferSize(get, set):Int;

	/**
		`Socket.sendBufferSize` for every connection this server accepts:
		how many bytes written to a connection the operating system holds
		until its peer has them. `0`, the default, asks for nothing, and the
		system's own applies. A smaller one keeps a slow peer's backlog in the
		connection's own output buffer, where `bytesPending` counts it and
		`maxOutputBufferSize` bounds it, rather than in the kernel.

		Natively a connection also takes it from the listener, which this sets
		as it is asked; on the jvm, whose listener has no send buffer, it is
		set on each connection as it is accepted; on a `ServerWebSocket`'s
		sessions there, not at all.

		@throws RangeError If set below 1.
		@throws IllegalOperationError Where `Socket.bufferSizeSupported` is
			false.
	**/
	public var sendBufferSize(get, set):Int;

	@:noCompletion private var __receiveBufferRequest:Int = 0;
	@:noCompletion private var __sendBufferRequest:Int = 0;

	@:noCompletion private function get_receiveBufferSize():Int {
		return __receiveBufferRequest;
	}

	@:noCompletion private function set_receiveBufferSize(value:Int):Int {
		__requestBuffer(true, value);
		return value;
	}

	@:noCompletion private function get_sendBufferSize():Int {
		return __sendBufferRequest;
	}

	@:noCompletion private function set_sendBufferSize(value:Int):Int {
		__requestBuffer(false, value);
		return value;
	}

	@:noCompletion private function __requestBuffer(receive:Bool, value:Int):Void {
		if (value < 1) {
			throw new RangeError('A socket buffer holds at least one byte, not $value.');
		}
		#if ((cpp || java || jvm) && !macro)
		if (receive) {
			__receiveBufferRequest = value;
		} else {
			__sendBufferRequest = value;
		}
		var listener:Null<Socket> = __listenerSocket();
		if (listener != null) {
			// What the listener refuses, each connection is asked again.
			@:privateAccess listener.__askBufferSize(receive, value);
		}
		#else
		throw new IllegalOperationError("This target cannot size a TCP socket's " + (receive ? "receive" : "send")
			+ " buffer: check Socket.bufferSizeSupported.");
		#end
	}

	#if ((cpp || java || jvm) && !macro)
	/**
		Gives a connection just accepted the buffer sizes the server (the
		front, on a server spread over runtimes) was asked for.
	**/
	@:noCompletion private function __applyAcceptedBuffers(accepted:Socket):Void {
		var source:ServerSocket = __front != null ? __front : this;
		if (source.__receiveBufferRequest > 0) {
			@:privateAccess accepted.__askBufferSize(true, source.__receiveBufferRequest);
		}
		if (source.__sendBufferRequest > 0) {
			@:privateAccess accepted.__askBufferSize(false, source.__sendBufferRequest);
		}
	}
	#end

	/**
		Connections this server failed to take from the listen queue, for a
		reason other than there being none to take: the process out of
		descriptors (`EMFILE`, `ENFILE`), the system out of memory. The server
		goes on listening. On Linux the connection waits in the kernel's
		queue meanwhile, and is taken once the system will hand it over;
		macOS drops a connection whose accept found no descriptor, so its
		client finds it closed, and each failure there costs one connection
		rather than a spinning listener.

		After a failure the listener is set aside (not polled) for a
		while, then asked again: 5 ms after the first, twice as long after
		each failure that follows, at most a second, and back to 5 ms once a
		connection is taken. That is what Go's `net/http` does, and libuv,
		Netty and nginx each set the listener aside the same way. A listener
		with a connection it cannot take stays readable, so a server out of
		descriptors that polled it on every pass would spend a whole core
		failing (85,000 to 95,000 accepts a second, measured) and serve
		nothing else meanwhile.

		The first failure after a success is also dispatched as an `ioError`
		event, and logged, so a run of them is reported once rather than
		every pass. On HashLink, whose accept answers nothing
		for any failure, a listener still readable after an accept that
		found nothing is taken for one.

		The descriptors a process may hold are its `RLIMIT_NOFILE` on Linux
		and macOS. Natively there CrossByte raises its soft limit to the hard
		one as the process starts, as Go and the JVM (`-XX:+MaxFDLimit`) do:
		a shell's soft limit of 1,024 would otherwise stop a server near a
		thousand connections whatever its hard limit allowed. A child process
		inherits the raised limit. Build with `-D crossbyte_keep_nofile` to
		keep the limit the process was started with. Where the limit is still
		below 4,096, the first server to listen logs a warning saying so,
		once. The JVM raises it itself; on Node, the interpreter, HashLink and
		Neko it is the process's as started (`ulimit -n`, systemd's
		`LimitNOFILE`). Windows has no such limit.

		On a server spread over `runtimes` with `reusePort`, where each
		runtime accepts for itself, the count is theirs together, and each
		runtime's listener is set aside on its own.

		A `Float`, exact to 2^53, as `refusedConnections` is.
	**/
	public var acceptFailures(get, never):Float;

	@:noCompletion private var __acceptFailures:Float = 0.0;

	/**
		TLS handshakes that failed, or were given up on at `handshakeTimeout`,
		and so never became a `connect` event. Counted rather than reported one
		by one: an open port sees a steady trickle of them from scanners and
		broken clients. Always 0 on a plain server, but a `ServerWebSocket`
		counts its sessions' TLS and upgrade together, plain or secure; see
		there.

		On a server spread over `runtimes`, the count is theirs together.

		A `Float`, exact to 2^53, as `refusedConnections` is.
	**/
	public var handshakeFailures(get, never):Float;

	@:noCompletion private var __handshakeFailures:Float = 0.0;

	/**
		Decides, from the peer's address alone, whether a connection is taken
		at all. Called as soon as it is accepted (before any TLS handshake,
		before a `Socket` is built for it, before a `connect` event), so a
		refusal costs almost nothing. Return `false` and the connection is
		closed on the spot. The default admits everything.

		The address is canonical, as `Socket.remoteAddress` reports it, so a
		list written against it on one target matches on every other.

		What to decide with is the application's: a block list, a
		`RateLimiter` keyed by address, a count of connections per address,
		`ConcurrencyLimiter.available` while the server is saturated. A hook
		that throws refuses the connection.

		It runs on the runtime that accepts: the one that called `listen()`,
		even on a server spread over `runtimes`, except with `reusePort`,
		where each of them accepts for itself and so asks this on its own
		thread, several at once.
	**/
	public dynamic function admit(address:String, port:Int):Bool {
		return true;
	}

	/**
		The runtimes this server's connections are served on, so that one
		listener uses more than one core. `null`, the default, serves every
		connection on the runtime that called `listen()`. Set before
		`listen()`.

		A runtime runs on one thread, so a server on one runtime uses one
		core however many the machine has. Spread over these, the listener
		stays where it was and accepts, and each connection it accepts is
		handed to one of them (the one `selectRuntime` names, or the next
		in turn) before anything else is done with it, its TLS handshake
		included. From then on it is that runtime's for its whole life: its
		socket is polled there, its events are dispatched there, its
		deadlines are kept there, and the `connect` listener that receives
		it runs there. A `close()` from any other thread is handed to it,
		as everywhere else.

		Which makes `connect` listeners, and whatever they share, code that
		runs on several threads at once. What one connection's handlers keep
		to themselves needs nothing; what they share across connections
		(a registry of players, a cache, a counter) must be thread-safe, or
		kept per runtime and reached through `CrossByte.current()`. Add
		`connect` listeners before `listen()`.

		Make them for a server with `CrossByte.make(POLL)`, whose loop serves
		a socket as soon as it is ready, or let `runtimeCount` make them; a
		`DEFAULT` runtime serves its sockets once a tick. The listener's own
		runtime may be one of them. A runtime that has exited is passed over,
		and once every one has, each connection is closed as it is accepted
		and that is logged once. The server never exits these runtimes: they
		are the caller's. One that exits while the server is open gives up
		its share: what is still in its handshake there is dropped and
		closed, and the places its connections held under `maxConnections`
		are given back.

		A runtime takes up what it is handed at its next pass, so one falls
		behind only when it is stalled (a handler that blocks, a long
		collection) or busy with a burst of arrivals. One with 256
		connections handed to it and not yet taken up is passed over for
		the next in turn, and once every runtime is that far behind, the
		server takes no more from the listen queue until one catches up:
		the rest wait in the kernel's queue (as many as `listen()`'s
		backlog), as at `maxPendingHandshakes`, and are served once there
		is room. A stalled runtime holds a bounded number of sockets, rather
		than every connection that came its way for as long as the stall
		lasted, and a burst larger than the runtimes can take up at once is
		served late rather than refused.

		`admit`, `maxAcceptsPerTick` and `maxPendingHandshakes` hold for the
		server as a whole: `admit` is asked, and `maxAcceptsPerTick` counted,
		on the listener's runtime (with `reusePort`, on each runtime as it
		accepts), and the handshakes under way are counted across every
		runtime.
		`handshakeFailures`, `pendingHandshakeCount()` and the counts of the
		servers built on this one are the sums across them.

		On the jvm and hl, as natively, each runtime is a thread of its own
		and they run at once. neko's do too, but contend for its allocator,
		so a server there gains little past two. On the interpreter they
		take turns, so it serves correctly and no faster. On Node every
		runtime shares the one thread there is, so there is nothing to spread
		over: setting this throws `IllegalOperationError`, and several
		processes (Node's `cluster`) are the way to use more cores there.

		@throws ArgumentError When the list holds `null`, or a runtime twice.
		@throws IllegalOperationError When the server is already listening,
			or on Node.
	**/
	public var runtimes(get, set):Null<Array<CrossByte>>;

	/**
		How many runtimes `listen()` makes for this server, to spread its
		connections over as `runtimes` would. `0`, the default, makes none.

		Each is a `POLL` runtime made with `CrossByte.make`, a child of the
		runtime that calls `listen()`, and `runtimes` lists them once they
		are made, to `post` per-runtime state to, say. They are the
		server's: `drain()` exits them once it has finished, where a server
		has one, and they exit with the runtime that made them in any case.
		After `close()` they go on serving the connections they hold, as a
		server's own runtime does.

		Setting this clears `runtimes`, and setting `runtimes` clears this.
		Everything `runtimes` says about where code runs holds for these.

		@throws ArgumentError When the count is negative.
		@throws IllegalOperationError When the server is already listening,
			or on Node with a count above `0`.
	**/
	public var runtimeCount(get, set):Int;

	/**
		Picks which of `runtimes` a connection is served on. Called on the
		listener's runtime as each connection is accepted (after `admit`,
		before any TLS handshake), with the peer's canonical address and
		port. Return one of `runtimes`, or `null` for the next in turn, which
		is what the default does.

		An answer that is not one of `runtimes`, or one that has exited, is
		replaced by the next in turn. A hook that throws refuses the
		connection, as `admit` does.

		Where the peer's address says which runtime it belongs on (a game
		server whose matchmaker has told it which match each player's
		address is joining, and runs each match on a runtime of its own),
		this sends the player to the runtime that owns their match, so the
		match's state is only ever touched from one thread:

		```haxe
		server.runtimes = matchRuntimes;
		server.selectRuntime = (address, port) -> joining.get(address);
		```

		Not asked with `reusePort`, where the system decides.
	**/
	public dynamic function selectRuntime(address:String, port:Int):Null<CrossByte> {
		return null;
	}

	/**
		Whether each of `runtimes` listens on the port for itself, the system
		sharing the connections out among them, rather than this server's
		runtime accepting them all and handing them on. `false` by default.
		Set before `bind()`.

		This is `SO_REUSEPORT`, on Linux: one listening socket per runtime,
		the kernel spreading arriving connections over them by a hash of each
		connection's addresses. No runtime accepts for the others, so an
		accept storm is spread too. In exchange the kernel, not
		`selectRuntime`, decides where a connection goes, and each runtime
		asks `admit` for itself, on its own thread.

		It needs `runtimes` or `runtimeCount`, and is refused by `listen()`
		without one. Natively on Linux, and on the jvm on Linux from Java 9,
		which first exposes the option. macOS and the BSDs accept the option
		without spreading anything (every connection goes to one of the
		sockets), and Windows has nothing like it, so there, and on every
		other target, setting this to `true` throws `IllegalOperationError`;
		the hand-off `runtimes` makes by default works everywhere.

		@throws IllegalOperationError Where the system or the target cannot
			do it, or when the server is already bound.
	**/
	public var reusePort(default, set):Bool = false;

	/**
		The backlog `listen()` asks for when given none: more than any system
		grants, so the system's own maximum is what applies: `somaxconn` on
		Linux, whichever value is asked; on Windows 65535, asked as
		`SOMAXCONN_HINT` (see `__nativeBacklog`), natively, on HashLink and on
		neko, and 200 on the jvm and the interpreter.
		`0x7FFFFFF` rather than the largest Int, which neko's 31-bit integers
		cannot carry, so `listen()` can start a server there.
	**/
	@:noCompletion private static inline var DEFAULT_BACKLOG:Int = 0x7FFFFFF;

	/**
		The number to hand the system's `listen()` for `backlog`.

		Windows grants at most 200 to a backlog asked as a number
		(`0x7FFFFFF` included) and refuses a connection arriving while 200
		wait. Asked as `SOMAXCONN_HINT(n)`, which is `-n`, it grants `n`, from
		200 to 65535. With nothing accepting, a listener asked for the default
		took 200 connections and refused the rest; asked this way, every one
		of 400. Natively, on HashLink and on neko the number reaches `listen()`
		as it is. The jvm's `bind` takes a negative backlog as "the default",
		50, and the interpreter's is not known to pass it on, so both ask
		plainly.
	**/
	@:noCompletion private static function __nativeBacklog(backlog:Int):Int {
		#if (cpp || hl || neko)
		if (backlog > 200 && crossbyte.sys.System.isWindows) {
			return -(backlog > 65535 ? 65535 : backlog);
		}
		#end
		return backlog;
	}

	@:noCompletion private var __serverSocket:#if nodejs NodeServer #else Socket #end;
	@:noCompletion private var __closed:Bool;
	@:noCompletion private var __cbInstance:CrossByte;
	@:noCompletion private var __hasListener:Bool = false;
	#if !nodejs
	// The accept tick, as one closure kept: on eval two reads of
	// `this_onTick` do not compare equal, so removing a fresh one removed
	// nothing.
	@:noCompletion private var __acceptTick:TickEvent->Void = null;
	// The runtime the accept tick is attached to, or null while it is not.
	// One attachment however many paths ask: the runtime's dispatcher keeps
	// every add, and each remove takes one away.
	@:noCompletion private var __tickRuntime:CrossByte = null;
	// The runtime this server is accepting on, or null while it is not.
	@:noCompletion private var __acceptRuntime:CrossByte = null;
	// The runtime whose poll set the listener is in, or null while it is
	// not: guarded the same way, so it is registered once and removed once.
	@:noCompletion private var __pollRuntime:CrossByte = null;
	// What the poll set calls when the listener has connections waiting.
	@:noCompletion private var __listenerPoll:ListenerPoll = null;
	#end
	// Whether the last accept failed, so a run of failures is reported once.
	@:noCompletion private var __acceptFailing:Bool = false;
	#if !nodejs
	// The accept back-off (see acceptFailures): how long the listener was
	// last set aside, 0 while connections are being taken; whether it is set
	// aside now; the timer that brings it back, -1 for none; and what that
	// timer calls, made once.
	@:noCompletion private var __acceptBackoff:Float = 0;
	@:noCompletion private var __acceptPaused:Bool = false;
	@:noCompletion private var __acceptResumeTimer:Int = -1;
	@:noCompletion private var __acceptResumeRuntime:CrossByte = null;
	@:noCompletion private var __acceptResume:Void->Void = null;
	// The first wait after an accept fails, and the longest.
	@:noCompletion private static inline var ACCEPT_BACKOFF_FIRST:Float = 0.005;
	@:noCompletion private static inline var ACCEPT_BACKOFF_MOST:Float = 1.0;
	// Below this many descriptors the first server to listen says so.
	@:noCompletion private static inline var LOW_DESCRIPTOR_LIMIT:Int = 4096;
	@:noCompletion private static var __descriptorLimitChecked:Bool = false;
	#end
	@:noCompletion private var __hasCertificate:Bool = false;
	#if !nodejs
	@:noCompletion private var __pendingHandshakes:Array<PendingHandshake>;
	// The peer `admit` was last asked about and agreed to; see __admits.
	@:noCompletion private var __admittedPeer:Null<{host:Host, port:Int}> = null;
	// Each TLS setting made on the listener, kept so a listener of each
	// runtime's own, with reusePort, can be given the same; see
	// __newListener.
	@:noCompletion private var __tlsReplay:Array<Socket->Void> = [];
	#end
	@:noCompletion private var __listenerReleased:Bool = false;

	// What `runtimes` and `runtimeCount` were set to, until listen() acts on
	// them.
	@:noCompletion private var __givenRuntimes:Array<CrossByte> = null;
	@:noCompletion private var __runtimeCount:Int = 0;

	// On a replica, the server it serves connections for; null on every
	// server an application makes. Declared everywhere, so the servers built
	// on this one can ask it on every target; set only where a server can be
	// spread.
	@:noCompletion private var __front:ServerSocket = null;

	// The subscription of the listener the class itself attaches for
	// `connect` (HTTPServer's, ServerWebSocket's), which on a spread server
	// runs on each replica rather than on this one; and the `connect`
	// listeners the application added, as an array no one changes once it is
	// published, which the replicas walk from their own threads. See
	// __dispatchShared. The class's own is told from the application's by its
	// subscription, not by comparing functions: on hl the dispatcher keeps a
	// listener wrapped for the generic signature it was added through, and
	// neither == nor Reflect.compareMethods matches the wrapper to the
	// function the class passed in, so the front would run its own listener
	// for every replica's connection too: a session counted twice, and two
	// handlers on two threads reading one socket.
	@:noCompletion private var __ownConnect:Null<emitter.Subscription> = null;
	@:noCompletion private var __sharedConnect:Null<Array<ServerSocketConnectEvent->Void>> = null;
	#if (target.threaded && !js)
	// The `once` listeners among them, as the replicas call them: each kept
	// from one publishing to the next, so it is called for one connection
	// however often the list is published again before it is taken out.
	@:noCompletion private var __sharedOnces:Null<Array<SharedOnce>> = null;
	#end
	#if (target.threaded && !js)
	// On the front of a spread server: the runtimes and their replicas.
	@:noCompletion private var __spread:ServerSpread = null;
	// On a replica: its front's.
	@:noCompletion private var __shared:ServerSpread = null;
	// On a replica: its handshakes in flight as last told to __shared.
	@:noCompletion private var __publishedPending:Int = 0;
	// The front a replica is being made for, on the thread making it; see
	// __makeReplica.
	@:noCompletion private static final __replicaOf:Tls<ServerSocket> = new Tls();
	#end
	#if nodejs
	// Collected as it arrives and handed to tls.createServer in listen(),
	// because that is the moment Node will take it.
	@:noCompletion private var __tlsCertificate:Certificate;
	@:noCompletion private var __tlsKey:Key;
	@:noCompletion private var __tlsAuthority:Certificate;
	@:noCompletion private var __tlsSni:Array<{match:String->Bool, certificate:Certificate, key:Key}> = [];
	@:noCompletion private var __tlsAlpn:Array<String>;
	// Each SNI name's secure context, as the server's SNICallback reads them:
	// made in listen(), and as names are added after it.
	@:noCompletion private var __nodeSni:Array<{match:String->Bool, context:Dynamic}> = [];
	// Whether Node has said the server is listening: an error before that is
	// the listen failing, and one after it a connection it could not take.
	@:noCompletion private var __nodeListening:Bool = false;

	/**
		What a secure context for `certificate` is made from, for the
		server's default and for each SNI name: the authority clients must
		be issued by, with `requireClientCertificate()`, belongs to each, and
		Node verifies a client against the context its handshake chose.
	**/
	@:noCompletion private function __nodeContextOptions(certificate:Certificate, key:Key):Dynamic {
		var options:Dynamic = {key: key.__pem, cert: certificate.__pem};
		if (key.__passphrase != null) {
			options.passphrase = key.__passphrase;
		}
		if (__tlsAuthority != null) {
			options.ca = [__tlsAuthority.__pem];
		}
		return options;
	}
	#end

	/**
		Creates a ServerSocket object.

		@param secure When `true`, the server terminates TLS: a certificate
			must be installed with `setCertificate()` before `bind()`, and
			`connect` events are dispatched only after each client's handshake
			completes. Handshakes progress across ticks and never block the
			runtime loop.
		@throws  Error On the eval target, when `secure` is true: eval's `sys.ssl.Socket`
				cannot install a certificate, so a TLS server there is refused at construction
				rather than several calls later.
	**/
	public function new(secure:Bool = false) {
		super();

		#if (target.threaded && !js)
		// Made by a front for one of its runtimes (see __makeReplica): it gets
		// no listener of its own, and serves what the front hands it.
		__front = __replicaOf.value;
		#end

		#if eval
		if (secure) {
			// eval's sys.ssl.Socket implements setCertificate and
			// addSNICertificate as stubs that throw, so a TLS server there
			// cannot present a certificate and never could. Refused here, at
			// construction, rather than several calls later from inside the
			// standard library with a bare "Not implemented" and no hint that
			// the target is the reason.
			throw new CBError("Secure ServerSocket is not supported on the eval target: sys.ssl.Socket cannot install a certificate there.");
		}
		#end

		this.secure = secure;
		#if !nodejs
		__pendingHandshakes = [];
		#end

		__init();
	}

	private function __init():Void {
		#if nodejs
		// Nothing is built here. A Node TLS server takes its key, certificate,
		// CA and SNI callback when it is created, and every one of those
		// arrives after this through setCertificate(), requireClientCertificate()
		// and addSniCertificate(). So the server is made in listen(), which is
		// the same instant the native path calls "the point TLS configuration
		// is materialized": it just has to be literal about it here.
		__serverSocket = null;
		__closed = false;
		bound = false;
		listening = false;
		#else
		if (__front != null) {
			// A replica accepts nothing: no listener, so no descriptor.
			__serverSocket = null;
			__closed = false;
			bound = false;
			listening = false;
			return;
		}
		#if (java || jvm)
		// JvmSslSocket extends sys.net.Socket, so the accept and select paths
		// below do not care which of the two this is: the same arrangement
		// sys.ssl.Socket gives every other sys target.
		__serverSocket = secure ? new SSLSocket() : new sys.net.Socket();

		if (secure) {
			// As natively, below: a server asks for client certificates only
			// once requireClientCertificate() says to, not by DEFAULT_VERIFY_CERT,
			// which is for the connections an application makes and would have
			// the server refuse every client with no certificate, which is
			// every browser.
			(cast __serverSocket : SSLSocket).verifyCert = false;
		}
		#else
		// sys.ssl.Socket extends sys.net.Socket, so the accept/select paths
		// below are identical for both modes.
		__serverSocket = secure ? __newSecureListener() : new sys.net.Socket();

		if (secure) {
			// sys.ssl.Socket leaves verifyCert null, which the stdlib maps to
			// mbedTLS VERIFY_REQUIRED. On a *server* config that demands a
			// client certificate, so every ordinary HTTPS client would fail
			// the handshake. Servers request client certificates only when
			// mTLS is explicitly enabled via requireClientCertificate().
			(cast __serverSocket : SSLSocket).verifyCert = false;
		}
		#end
		__serverSocket.setBlocking(false);
		__serverSocket.setFastSend(true);
		__closed = false;
		bound = false;
		listening = false;
		#end
	}

	/**
		Installs the certificate chain and private key this server presents to
		clients. `listen()` refuses a secure server that has none.

		Called again on a server already bound or listening, it replaces
		them: each handshake from then on presents the new certificate, and
		each connection already up keeps the one it began with. So a
		certificate renewed while the server runs (every 60 to 90 days, from
		Let's Encrypt) is taken without a restart and without dropping
		anyone:

		```hx
		server.setCertificate(Certificate.fromFile("fullchain.pem"), Key.fromFile("privkey.pem"));
		```

		A server spread over `runtimes` presents it on every one; with
		`reusePort`, each runtime's listener takes it on its own runtime, at
		that runtime's next pass, together with any other certificate change
		made in the same pass here.

		@param cert The certificate chain to present.
		@param key The matching private key.
		@throws Error When this server was not constructed with `secure` set,
			or is closed.
		@throws ArgumentError When the certificate or the key is missing.
	**/
	public function setCertificate(cert:Certificate, key:Key):Void {
		__requireSecureOpen("setCertificate");
		if (cert == null || key == null) {
			throw new ArgumentError("setCertificate needs a certificate and its key.");
		}

		#if nodejs
		if (__serverSocket != null) {
			// Node's own way to renew: the handshakes from here on use this
			// context, and each connection keeps the one it began with.
			// Material Node cannot read throws here, before anything changes.
			(cast __serverSocket : Dynamic).setSecureContext(__nodeContextOptions(cert, key));
		}
		__tlsCertificate = cert;
		__tlsKey = key;
		#else
		var setting:Socket->Void = socket -> (cast socket : SSLSocket).setCertificate(cert.__native, key.__native);
		__applyTls(setting);
		__certificatesChanged(setting);
		#end
		__hasCertificate = true;
	}

	#if !nodejs
	/**
		Makes a TLS setting on the listener, and keeps it for the listener of
		each runtime's own that `reusePort` makes.
	**/
	@:noCompletion private function __applyTls(setting:Socket->Void):Void {
		setting(__listenerSocket());
		__tlsReplay.push(setting);
	}

	// The certificate changes made on a bound server and not yet handed to
	// the listeners of its runtimes, with reusePort; see __certificatesChanged.
	@:noCompletion private var __certificatesPending:Null<Array<Socket->Void>> = null;

	/**
		After `setting`, already made on this server's listener by
		`__applyTls`: on a server already bound, the listener's next accepts
		use what is set now, and with `reusePort` each runtime's listener is
		given the change on its own runtime. Every change made in one pass
		goes to a runtime as one, so a handshake there never meets SNI
		certificates cleared and not yet added again.
	**/
	@:noCompletion private function __certificatesChanged(setting:Socket->Void):Void {
		if (!bound && !listening) {
			// Built at bind(), from everything set before it.
			return;
		}
		crossbyte._internal.socket.TlsListeners.refresh(__listenerSocket());
		#if (target.threaded && !js)
		if (!reusePort || __spread == null) {
			// Without reusePort every connection is accepted here, from the
			// listener just refreshed, whichever runtime then serves it.
			return;
		}
		if (__certificatesPending != null) {
			__certificatesPending.push(setting);
			return;
		}
		__certificatesPending = [setting];
		var posted:Bool = __cbInstance.post(__handCertificatesOn);
		if (!posted) {
			__handCertificatesOn();
		}
		#end
	}

	#if (target.threaded && !js)
	/** The changes of a pass, to each runtime's listener, with `reusePort`. **/
	@:noCompletion private function __handCertificatesOn():Void {
		var settings:Null<Array<Socket->Void>> = __certificatesPending;
		__certificatesPending = null;
		if (settings == null || __spread == null) {
			return;
		}
		for (replica in __spread.replicas) {
			var listener:Null<Socket> = replica.__listenerSocket();
			if (listener == null) {
				continue;
			}
			var runtime:CrossByte = replica.__cbInstance;
			runtime.post(() -> {
				var own:Null<Socket> = replica.__listenerSocket();
				if (own == null) {
					return;
				}
				for (setting in settings) {
					setting(own);
				}
				crossbyte._internal.socket.TlsListeners.refresh(own);
			});
		}
	}
	#end
	#end

	/**
		Adds an additional certificate selected by Server Name Indication,
		allowing one listener to serve several hostnames. On a server already
		bound, as `setCertificate()` does: for the handshakes from then on.

		A name two entries accept gets the first one's certificate, so to
		replace these, `clearSniCertificates()` and add them again, in the
		same pass.

		@param serverNameMatch Predicate matching the client-offered hostname.
		@param cert The certificate chain to present on a match.
		@param key The matching private key.
		@throws Error When this server was not constructed with `secure` set,
			or is closed.
		@throws ArgumentError When the predicate, the certificate or the key
			is missing.
	**/
	public function addSniCertificate(serverNameMatch:String->Bool, cert:Certificate, key:Key):Void {
		__requireSecureOpen("addSniCertificate");
		if (serverNameMatch == null || cert == null || key == null) {
			throw new ArgumentError("addSniCertificate needs a predicate, a certificate and its key.");
		}

		#if nodejs
		if (__serverSocket != null) {
			// Made now, as listen() made the others: material Node cannot
			// read throws here, before anything changes.
			__nodeSni.push({match: serverNameMatch, context: Tls.createSecureContext(__nodeContextOptions(cert, key))});
		}
		__tlsSni.push({match: serverNameMatch, certificate: cert, key: key});
		#else
		var setting:Socket->Void = socket -> (cast socket : SSLSocket).addSNICertificate(serverNameMatch, cert.__native, key.__native);
		__applyTls(setting);
		__certificatesChanged(setting);
		#end
		__hasCertificate = true;
	}

	/**
		Removes every certificate `addSniCertificate()` added, so that each
		name is presented `setCertificate()`'s, until others are added. On a
		server already bound, for the handshakes from then on: replacing a
		set of SNI certificates is clearing them and adding the new ones in
		the same pass, which every runtime takes as one change.

		@throws Error When this server was not constructed with `secure` set,
			or is closed.
	**/
	public function clearSniCertificates():Void {
		__requireSecureOpen("clearSniCertificates");

		#if nodejs
		__tlsSni = [];
		__nodeSni = [];
		#else
		var setting:Socket->Void = crossbyte._internal.socket.TlsListeners.clearSni;
		__applyTls(setting);
		__certificatesChanged(setting);
		#end
	}

	/**
		Requires connecting clients to present a certificate signed by `ca`
		(mutual TLS). Clients that present no certificate, or one outside this
		chain of trust, fail the handshake and are dropped before any
		`connect` event is dispatched.

		Must be called before `bind()`: the TLS configuration is materialized
		at bind time.

		@param ca The certificate authority that must have signed client
			certificates.
	**/
	public function requireClientCertificate(ca:Certificate):Void {
		__requireSecure("requireClientCertificate");

		if (ca == null) {
			throw new CBError("requireClientCertificate requires a certificate authority.");
		}
		if (bound) {
			throw new CBError("requireClientCertificate must be called before bind().");
		}

		#if nodejs
		__tlsAuthority = ca;
		#else
		__applyTls(function(socket:Socket):Void {
			var sslSocket:SSLSocket = cast socket;
			sslSocket.setCA(ca.__native);
			sslSocket.verifyCert = true;
		});
		#end
	}

	/**
		Advertises `protocols` to connecting clients during the TLS handshake,
		in descending order of preference.

		Server preference wins: a client offering `["http/1.1", "h2"]` against a
		server offering `["h2", "http/1.1"]` negotiates `h2`. Read the result
		for a given client from `Socket.alpnProtocol` on the socket carried by
		the `connect` event.

		Must be called before `bind()`: the TLS configuration is materialized
		at bind time. Does nothing when `alpnSupported` is `false`.

		@param protocols Protocol names such as `["h2", "http/1.1"]`. Passing
			`null` or an empty array disables ALPN.
		@throws Error When this server was not constructed with `secure` set,
			or when it is already bound.
	**/
	public function setAlpn(protocols:Null<Array<String>>):Void {
		__requireSecure("setAlpn");

		#if nodejs
		__tlsAlpn = protocols;
		#elseif cpp
		__applyTls(socket -> (cast socket : AlpnSocket).setAlpn(protocols));
		#elseif (java || jvm)
		__applyTls(socket -> (cast socket : SSLSocket).setAlpn(protocols));
		#end
	}

	/** For the certificates, which a server takes before `bind()` or after: a secure server not yet closed. **/
	@:noCompletion private function __requireSecureOpen(field:String):Void {
		if (!secure) {
			throw new CBError('$field is only available on a server constructed with secure = true.');
		}
		if (__closed || __listenerReleased) {
			throw new CBError('$field was called on a server already closed.');
		}
	}

	@:noCompletion private function __requireSecure(field:String):Void {
		if (!secure) {
			throw new CBError('$field is only available on a ServerSocket constructed with secure = true.');
		}
		// The underlying TLS configuration is materialized during bind(), so
		// installing material afterwards would silently have no effect.
		if (bound || listening) {
			throw new CBError('$field must be called before bind().');
		}
	}

	/**
		Binds this socket to the specified local address and port.
		@param localPort 	(default = 0) The number of the port to bind to on the local computer.
							If localPort, is set to 0 (the default), the next available system port is bound. Permission
							to connect to a port number below 1024 is subject to the system security policy. On Mac and
							Linux systems, for example, the application must be running with root privileges to connect
							to ports below 1024.
		@param localAddress (default = "0.0.0.0") The IP address on the local machine to bind
							to. This address can be an IPv4 or IPv6 address. If localAddress is set to 0.0.0.0 (the
							default), the socket listens on all available IPv4 addresses. To listen on all available IPv6
							addresses, you must specify "::" as the localAddress argument. To use an IPv6 address, the
							computer and network must both be configured to support IPv6. Furthermore, a socket bound to
							an IPv4 address cannot connect to a socket with an IPv6 address. Likewise, a socket bound to
							an IPv6 address cannot connect to a socket with an IPv4 address. The type of address must
							match.
		@throws RangeError    This error occurs when localPort is less than 0 or greater than 65535.
		@throws ArgumentError This error occurs when localAddress is not a syntactically well-formed IP address.
		@throws IOError 	  When the socket cannot be bound, such as when:
							  the underlying network socket (IP and port) is already in bound by another object or process.
							  the application is running under a user account that does not have the privileges necessary to bind to the port. Privilege issues typically occur when attempting to bind to well known ports (localPort < 1024)
							  this ServerSocket object is already bound. (Call close() before binding to a different socket.)
							  when localAddress is not a valid local address.

		On Node a server takes its address when it starts listening, and
		says whether it could only afterwards: this records the endpoint and
		cannot fail, and `listen()` claims it. A port in use, or an address
		that is not local, is then dispatched as an `ioError` saying so,
		followed by `close`, as a `DatagramSocket`'s bind is; `listening` is
		`true` from `listen()` until then. A port of 0 reads 0 in `localPort`
		until the server is listening.
	**/
	public function bind(localPort:Int = 0, localAddress:String = "0.0.0.0"):Void {
		if (localPort > 65535 || localPort < 0) {
			throw new RangeError("Invalid socket port number specified.");
		}

		#if nodejs
		// Node has no bind that is separate from listening: a server takes its
		// address when it starts, and reports a refusal (a port in use, an
		// address that is not local) as an event once it has tried. So this
		// records the endpoint and listen() is where it is claimed, which means
		// two visible differences on Node: a bind failure arrives as an
		// ioError and a close event rather than out of this call, and a port
		// of 0 stays 0 in localPort until listen() has been able to ask what
		// was assigned.
		this.localAddress = localAddress;
		this.localPort = localPort;
		bound = true;
		#else
		try {
			var host:Host = new Host(localAddress);
			__bindListener(__serverSocket, host, localPort, true);

			this.localAddress = localAddress;
			this.localPort = localPort == 0 ? __serverSocket.host().port : localPort;
			bound = true;
		} catch (e:Dynamic) {
			// Std.string rather than a bare switch on the value, and a
			// default that throws, so a failure the cases listed here do not
			// name still fails bind(), rather than leaving the caller to
			// listen on a socket that was never bound.
			switch (Std.string(e)) {
				case "Unresolved host":
					throw new ArgumentError("One of the parameters is invalid");
				default:
					// "Bind failed" included. The socket is not what was
					// invalid: the address or the port would not take.
					throw new IOError("Could not bind to " + localAddress + ":" + localPort + ": " + Std.string(e));
			}
		}
		#end
	}

	#if nodejs
	/**
	 * Builds the listener, plain or TLS, and wires what both need.
	 *
	 * `tls.Server` extends `net.Server`, so from here on the two are the same
	 * object to the rest of this class: listen, close, address and the error
	 * event are all inherited. The only thing that differs is what was handed
	 * to the constructor.
	 */
	@:noCompletion private function __makeNodeServer():Void {
		if (__serverSocket != null) {
			return;
		}

		var accept = function(connection:NodeSocket):Void {
			if (__closed || !listening || __cbInstance == null) {
				// Arrived after close() or stopAccepting(): a TLS handshake
				// that was under way finishes after Node has stopped
				// listening, and is let go of, as a handshake in flight is
				// natively, rather than announced as a connection to a server
				// that has stopped.
				connection.destroy();
				return;
			}

			if (!__hasListener) {
				// Node has already accepted this; there is no way to tell it
				// not to, the way a native server leaves a connection sitting
				// in the backlog it never calls accept() on. With nobody
				// listening for `connect` the socket would be handed to no one
				// and stay open, holding a descriptor and Node's event loop
				// with it, so it is refused here instead of leaked.
				connection.destroy();
				return;
			}

			// A TLS server asks on its raw `connection` event instead, below,
			// before a handshake is spent; by the time this runs, one has been.
			if (!secure && !__nodeAdmits(connection)) {
				connection.destroy();
				return;
			}

			__acceptFailing = false;
			// As many open as the server keeps: closed, and counted.
			if (__atOpenLimit()) {
				__refusedConnections++;
				connection.destroy();
				return;
			}
			// Its address holding as many as it may: a TLS server counted it
			// on the raw connection, below, and the place is carried here.
			var hold:Null<crossbyte._internal.websocket.AddressHold> = null;
			if (secure) {
				hold = __nodeHoldOf(connection);
			} else {
				if (__overNodeAddress(connection)) {
					__refusedConnections++;
					connection.destroy();
					return;
				}
				hold = __takeHeldAddress();
			}
			var socket:CBSocket = @:privateAccess CBSocket.__adoptNodeSocket(connection, __cbInstance);
			// Let go of as it closes, however it closes.
			socket.__addressHold = hold;
			if (__countsOpen()) {
				__claimOpen(socket);
			}
			// Said, as a native server's accepted socket says it: on Node one
			// a TLS listener accepted reported false.
			socket.secure = secure;

			// Contained: this runs from Node's event loop, and a connect
			// listener that threw would end the process, every connection
			// the server held with it, for a fault in handling one.
			try {
				__announce(new ServerSocketConnectEvent(ServerSocketConnectEvent.CONNECT, socket));
			} catch (e:Dynamic) {
				CrossByte.__socketListenerThrew(e, socket, 'A "connect" listener threw, and the connection it was handling was closed');
				try {
					socket.close();
				} catch (_:Dynamic) {}
			}
		};

		if (secure) {
			var options:Dynamic = __nodeContextOptions(__tlsCertificate, __tlsKey);

			if (__tlsAuthority != null) {
				// Both flags, deliberately. requestCert on its own asks for a
				// certificate and then accepts a client that declines to send
				// one, which is not what requireClientCertificate() promises.
				// The authority itself is in the context's options.
				options.requestCert = true;
				options.rejectUnauthorized = true;
			}

			if (__tlsAlpn != null && __tlsAlpn.length > 0) {
				options.ALPNProtocols = __tlsAlpn;
			}

			// Each name's context made once, here, with its key's passphrase,
			// rather than at every handshake for the name without it: an
			// encrypted key (which the default certificate's could be) would
			// fail every handshake that asked for its name, and an unencrypted
			// one would be parsed again for each. A key or certificate Node
			// cannot read throws from listen(), as the default certificate's
			// does; one added once the server listens, from
			// addSniCertificate().
			__nodeSni = [];
			for (entry in __tlsSni) {
				__nodeSni.push({match: entry.match, context: Tls.createSecureContext(__nodeContextOptions(entry.certificate, entry.key))});
			}
			// Asked whether or not there are names yet: the list is read at
			// each handshake, so names added once the server listens are
			// presented from then on.
			options.SNICallback = function(servername:String, callback:Dynamic):Void {
				for (entry in __nodeSni) {
					var matched:Bool = try entry.match(servername) catch (_:Dynamic) false;
					if (matched) {
						callback(null, entry.context);
						return;
					}
				}

				// An unmatched name is not a failure: the connection falls
				// back to the default certificate, which is what a native
				// server does with one too.
				callback(null, null);
			};

			// Half-open, so a peer's FIN is the accepted socket's to act on,
			// by its peerShutdownPolicy, rather than Node's to answer with its
			// own.
			options.allowHalfOpen = true;
			// handshakeTimeout, which Node takes in milliseconds. Not passed,
			// Node's own two minutes would apply, and a client that opened a
			// connection and never sent its half of the handshake would hold
			// it twelve times longer than the server is configured to allow.
			// 0 is no deadline, which Node takes as 0 too.
			options.handshakeTimeout = handshakeTimeout > 0 ? Std.int(Math.max(1, handshakeTimeout * 1000)) : 0;
			__serverSocket = Tls.createServer(options, accept);

			// The raw TCP connection, before TLS starts on it: the point where
			// a refusal still costs nothing. Node's own listener has already
			// put a TLS socket over it, which reports a refused connection's
			// end as a failed handshake ("socket hang up"); the mark tells
			// the two apart.
			__serverSocket.on("connection", function(raw:NodeSocket):Void {
				if (!__nodeAdmits(raw)) {
					__refuseNodeRaw(raw);
					return;
				}
				if (!__holdNodeRaw(raw)) {
					__refusedConnections++;
					__refuseNodeRaw(raw);
				}
			});

			// A handshake that failed, which Node reports here and nowhere
			// else. Counted, as natively, and the connection let go; not a
			// connection the server refused before its handshake began.
			__serverSocket.on("tlsClientError", function(_:Dynamic, connection:NodeSocket):Void {
				if (!__refusedByNode(connection)) {
					__handshakeFailures++;
				}
				try {
					connection.destroy();
				} catch (_:Dynamic) {}
			});
		} else {
			__serverSocket = Net.createServer({allowHalfOpen: true}, accept);
		}

		// A port already in use, or an address that is not local, reaches a
		// Node server as an event rather than as a failed call (see bind()).
		// So does a connection Node could not take once listening, a process
		// out of descriptors: natively and on the jvm the server goes on,
		// and so it does here.
		__serverSocket.on("error", function(error:Dynamic):Void {
			if (__closed) {
				return;
			}

			var message:Dynamic = error == null ? null : Reflect.field(error, "message");
			try {
				if (__nodeListening) {
					__onAcceptFailed(message == null ? "unknown error" : message);
					return;
				}

				// The listen failed, so there is no server: an ioError saying
				// why, then CLOSE, as a DatagramSocket's bind reports it.
				close();
				dispatchEvent(new crossbyte.events.IOErrorEvent(crossbyte.events.IOErrorEvent.IO_ERROR,
					"Could not listen on " + localAddress + ":" + localPort + ": " + Std.string(message)));
				dispatchEvent(new Event(Event.CLOSE));
			} catch (e:Dynamic) {
				// Contained: this runs from Node's own loop.
				CrossByte.__socketListenerThrew(e, this, "A listener of a server that failed threw");
			}
		});
	}

	/**
		Asks `admit` about a connection Node has just accepted. A hook that
		throws, or a socket already gone, is a refusal.
	**/
	@:noCompletion private function __nodeAdmits(connection:NodeSocket):Bool {
		try {
			return admit(crossbyte._internal.net.IPv6.compress(connection.remoteAddress), connection.remotePort);
		} catch (_:Dynamic) {
			return false;
		}
	}

	/**
		Whether the address of a connection Node has just accepted holds
		`maxConnectionsPerAddress` already, which refuses it; otherwise its
		place is counted and left for `__takeHeldAddress`, as natively.
	**/
	@:noCompletion private function __overNodeAddress(connection:NodeSocket):Bool {
		return __overAddressLimit(connection.remoteAddress == null ? null : crossbyte._internal.net.IPv6.compress(connection.remoteAddress));
	}

	/**
		A TLS server's raw connection, before its handshake: whether its
		address had room. Its place is kept on it for the TLS connection
		Node makes over it (`__nodeHoldOf`), and let go of when it closes,
		which it does once its handshake has failed or the TLS connection
		over it has ended.
	**/
	@:noCompletion private function __holdNodeRaw(raw:NodeSocket):Bool {
		if (__overNodeAddress(raw)) {
			return false;
		}
		var hold:Null<crossbyte._internal.websocket.AddressHold> = __takeHeldAddress();
		if (hold != null) {
			Reflect.setField(raw, NODE_HOLD, hold);
			raw.once("close", function(_:Dynamic):Void hold.release());
		}
		return true;
	}

	/** The place a TLS connection's raw connection was counted in, or null. **/
	@:noCompletion private static function __nodeHoldOf(connection:NodeSocket):Null<crossbyte._internal.websocket.AddressHold> {
		var raw:Dynamic = (cast connection : Dynamic)._parent;
		return raw == null ? null : Reflect.field(raw, NODE_HOLD);
	}

	@:noCompletion private static inline var NODE_HOLD:String = "__crossbyteAddressHold";

	/** Closes a TLS server's raw connection refused before its handshake, marked so its end is not counted as a failed one. **/
	@:noCompletion private static function __refuseNodeRaw(raw:NodeSocket):Void {
		Reflect.setField(raw, NODE_REFUSED, true);
		raw.destroy();
	}

	/** Whether a TLS connection Node reports is over a raw connection `__refuseNodeRaw` closed. **/
	@:noCompletion private static function __refusedByNode(connection:NodeSocket):Bool {
		var raw:Dynamic = (cast connection : Dynamic)._parent;
		return Reflect.field(connection, NODE_REFUSED) == true || (raw != null && Reflect.field(raw, NODE_REFUSED) == true);
	}

	@:noCompletion private static inline var NODE_REFUSED:String = "__crossbyteRefused";
	#end

	// The hold __overAddressLimit made for the connection it last let in;
	// null when there is no limit to hold it to.
	@:noCompletion private var __heldAddress:Null<crossbyte._internal.websocket.AddressHold> = null;

	/**
		Whether `address` has `maxConnectionsPerAddress` open already, which
		refuses the connection just accepted from it. Otherwise it is counted
		under its address, and the hold the connection is to carry until it
		ends is left for `__takeHeldAddress` (none with no limit). The
		front's limit and count, on a server spread over runtimes.
	**/
	@:noCompletion private function __overAddressLimit(address:Null<String>):Bool {
		__heldAddress = null;
		var front:ServerSocket = __front != null ? __front : this;
		var limit:Int = front.maxConnectionsPerAddress;
		if (limit <= 0 || address == null) {
			return false;
		}
		if (front.trustedProxies != null && front.trustedProxies.trusts(address)) {
			// Speaks for others: not counted under its own address.
			return false;
		}
		var key:String = RateLimiter.addressKey(address);
		if (!__connectionCounts.claim(key, limit)) {
			return true;
		}
		__heldAddress = new crossbyte._internal.websocket.AddressHold(__connectionCounts, key);
		return false;
	}

	/** The hold `__overAddressLimit` made, taken; null for none. **/
	@:noCompletion private inline function __takeHeldAddress():Null<crossbyte._internal.websocket.AddressHold> {
		var hold = __heldAddress;
		__heldAddress = null;
		return hold;
	}

	/**
		Closes the socket and stops listening for connections. A connection
		still completing its TLS handshake is dropped, and no `close` event is
		dispatched: that is for the system closing the listener.
		Closed sockets cannot be reopened. Create a new ServerSocket instance instead.

		It may be called from any thread, as `Socket.close()` may. From one
		that is not the runtime's the server listens on, the close is handed
		to the runtime, as `CrossByte.post` hands work over, and happens there
		after this returns: a connection may still be announced until then.
		A runtime's poll set and tick listeners are not thread-safe, and a
		close made elsewhere would take the listener out of them from the
		wrong thread, while the runtime might be polling it.
		@throws Error This error occurs if the socket could not be closed, or the socket was not open.
			From another thread nothing is thrown here: a close that fails on
			the runtime is reported as any posted callback's failure is.
	**/
	public function close():Void {
		var runtime:Null<CrossByte> = __cbInstance;
		if (RuntimeHandOff.offThread(runtime) && runtime.post(__closeOnRuntime)) {
			return;
		}

		#if (target.threaded && !js)
		if (__front != null) {
			// A replica: its share of the server stops, on its own runtime.
			__stopReplica();
			__closed = true;
			return;
		}
		#end

		#if !nodejs
		__dropPendingHandshakes();
		// Out of the poll set before the listener is closed; see
		// Socket.__cleanSocket.
		__detachAcceptTick();
		#end
		#if (target.threaded && !js)
		// Every runtime drops the handshakes it has under way, as this one
		// just did, and closes whatever reaches it from here on.
		if (__spread != null) {
			__spread.close();
		}
		#end

		// stopAccepting() may already have released the listening socket as
		// the first half of a graceful shutdown; closing it again is not an
		// error. On Node there is none until listen() makes it, and a server
		// closed before then threw from here.
		if (!__listenerReleased && __serverSocket != null) {
			try {
				__serverSocket.close();
			} catch (e:Dynamic) {
				throw new CBError("The listening socket could not be closed: " + Std.string(e));
			}
		}
		listening = false;
		bound = false;
		__closed = true;
		__cbInstance = null;
	}

	/**
		A close handed over from another thread, on the runtime: nothing if
		the server was closed there meanwhile.
	**/
	@:noCompletion private function __closeOnRuntime():Void {
		if (!__closed) {
			close();
		}
	}

	/**
		 Initiates listening for TCP connections on the bound IP address and port.
		The listen() method returns immediately. Once you call listen(), the ServerSocket
		object dispatches a connect event whenever a connection attempt is made. The socket
		property of the ServerSocketConnectEvent event object references a Socket object
		representing the server-client connection.
		The backlog parameter specifies how many pending connections are queued while the
		connect events are processed by your application. If the queue is full, additional
		connections are denied without a connect event being dispatched. If the default
		value of zero is specified, then the system-maximum queue length is used. This
		length varies by platform and can be configured per computer. If the specified
		value exceeds the system-maximum length, then the system-maximum length is used
		instead. No means for discovering the actual backlog value is provided. (The
		system-maximum value is determined by the SOMAXCONN setting of the TCP network
		subsystem on the host computer.)

		On Windows, natively, on HashLink and on neko, a backlog above 200 is
		granted up to 65535, and the default is 65535. Windows grants 200 to
		any larger number asked plainly, which is all the jvm and the
		interpreter can ask, so there a burst of connections past 200 is
		refused by the kernel before the server sees it.

		On Node a port that cannot be had is reported after this returns, as
		an `ioError` and then `close`; see `bind()`.
		@throws RangeError	The backlog is negative.
		@throws IOError		This error occurs if the socket is not open or bound.
							This error also occurs if the call to listen() fails for any
							other reason.
	**/
	public function listen(backlog:Int = 0):Void {
		__cbInstance = CrossByte.current();
		if (__cbInstance == null) {
			throw new IllegalOperationError("ServerSocket can only be initiated in a CrossByte threaded instance");
		} else {
			if (__closed) {
				throw new IOError("Operation attempted on invalid socket.");
			}
			// Natively too, rather than left to the system: Windows refuses
			// a listen on a socket never bound, and Linux and macOS bind it
			// to a port of their choosing and listen there, so the same call
			// would fail on one system and serve a port nobody asked for (and
			// that localPort did not report) on the others.
			if (!bound) {
				throw new IOError("Operation attempted on invalid socket: listen() needs bind() first.");
			}
			if (secure && !__hasCertificate) {
				throw new IOError("A secure ServerSocket requires setCertificate() before bind().");
			}
			if (backlog < 0) {
				throw new RangeError("A listen backlog cannot be negative: " + backlog + ".");
			} else if (backlog == 0) {
				backlog = DEFAULT_BACKLOG;
			}

			#if nodejs
			__makeNodeServer();
			__nodeListening = false;
			__serverSocket.listen({port: localPort, host: localAddress, backlog: backlog}, function():Void {
				__nodeListening = true;
				// Where a port of 0 becomes the port the operating system
				// picked. It cannot be known earlier: bind() only wrote the
				// request down, and nothing had asked for a port yet.
				var assigned:Dynamic = __serverSocket.address();

				if (assigned != null && assigned.port != null) {
					localPort = assigned.port;
				}
				__nodeListens();
			});

			listening = true;
			#else
			__checkSpread();
			__checkDescriptorLimit();
			if (reusePort) {
				__listenOnEachRuntime(backlog);
				return;
			}
			__serverSocket.listen(__nativeBacklog(backlog));
			/* @:privateAccess
				__cbInstance.beginSocketPolling();
				@:privateAccess
				__cbInstance.registerSocket(__serverSocket); */
			listening = true;
			__startSpread();
			if (__hasListener) {
				__attachAcceptTick();
			}
			#end
		}
	}

	#if nodejs
	/** The port is bound, and `localPort` is what it is. For a subclass. **/
	@:noCompletion private function __nodeListens():Void {}
	#end

	@:noCompletion private function get_runtimes():Null<Array<CrossByte>> {
		#if (target.threaded && !js)
		if (__spread != null) {
			return __spread.runtimes.copy();
		}
		#end
		return __givenRuntimes == null ? null : __givenRuntimes.copy();
	}

	@:noCompletion private function set_runtimes(value:Null<Array<CrossByte>>):Null<Array<CrossByte>> {
		__refuseSpreadChange("runtimes");
		if (value == null || value.length == 0) {
			__givenRuntimes = null;
			return value;
		}
		#if !(target.threaded && !js)
		throw new IllegalOperationError(#if nodejs "On Node every runtime shares the one thread, so a server cannot be spread over runtimes; run several processes (Node's cluster) to use more cores." #else "A server can be spread over runtimes only on a target with threads." #end);
		#else
		for (i in 0...value.length) {
			if (value[i] == null) {
				throw new ArgumentError("runtimes holds null at index " + i + ".");
			}
			if (value.indexOf(value[i]) != i) {
				throw new ArgumentError("runtimes holds the same runtime twice, at " + value.indexOf(value[i]) + " and " + i + ".");
			}
		}
		__givenRuntimes = value.copy();
		__runtimeCount = 0;
		return value;
		#end
	}

	@:noCompletion private function get_runtimeCount():Int {
		#if (target.threaded && !js)
		if (__spread != null) {
			return __spread.runtimes.length;
		}
		#end
		return __givenRuntimes != null ? __givenRuntimes.length : __runtimeCount;
	}

	@:noCompletion private function set_runtimeCount(value:Int):Int {
		__refuseSpreadChange("runtimeCount");
		if (value < 0) {
			throw new ArgumentError("runtimeCount cannot be negative: " + value + ".");
		}
		#if !(target.threaded && !js)
		if (value > 0) {
			throw new IllegalOperationError(#if nodejs "On Node every runtime shares the one thread, so a server cannot be spread over runtimes; run several processes (Node's cluster) to use more cores." #else "A server can be spread over runtimes only on a target with threads." #end);
		}
		#end
		__runtimeCount = value;
		if (value > 0) {
			__givenRuntimes = null;
		}
		return value;
	}

	@:noCompletion private function set_reusePort(value:Bool):Bool {
		if (value == reusePort) {
			return value;
		}
		if (bound || listening || __closed || __listenerReleased) {
			throw new IllegalOperationError("reusePort must be set before bind(): the option is the socket's before it takes its address.");
		}
		if (value) {
			var refusal:Null<String> = __reusePortRefusal();
			if (refusal != null) {
				throw new IllegalOperationError(refusal);
			}
		}
		return reusePort = value;
	}

	/** Why `reusePort` cannot be had here, or null where it can. **/
	@:noCompletion private static function __reusePortRefusal():Null<String> {
		#if (cpp && (linux || android))
		return null;
		#elseif (java || jvm)
		return crossbyte.net._internal.ReusePort.jvmRefusal();
		#elseif nodejs
		return "reusePort spreads a server over runtimes, which Node cannot do: its runtimes share one thread.";
		#elseif cpp
		return "reusePort is SO_REUSEPORT on Linux; macOS and the BSDs accept it without spreading connections, and Windows has nothing like it. Leave it off: runtimes hands connections out on every system.";
		#else
		return "reusePort is available natively and on the jvm, on Linux; this target cannot set the option. Leave it off: runtimes hands connections out on every target.";
		#end
	}

	/** Spreading is settled as the server starts listening. **/
	@:noCompletion private function __refuseSpreadChange(field:String):Void {
		if (listening || __closed || __listenerReleased) {
			throw new IllegalOperationError(field + " must be set before listen(): the server spreads its connections as it starts.");
		}
	}

	#if !nodejs
	/**
		Binds a listener of this server's: with `SO_REUSEPORT` set first when
		`reusePort` asks for it, so the listeners of every runtime can share
		the port. `front` is true for the server's own socket, which with
		`reusePort` holds the port and never listens (see `ReusePort.reserve`).
	**/
	@:noCompletion private function __bindListener(listener:Socket, host:Host, port:Int, front:Bool):Void {
		#if (target.threaded && !js)
		if (reusePort) {
			if (front) {
				crossbyte.net._internal.ReusePort.reserve(listener, host, port);
			} else {
				crossbyte.net._internal.ReusePort.bind(listener, host, port);
			}
			return;
		}
		#end
		listener.bind(host, port);
	}

	/**
		With `reusePort`: a listener for each runtime, each bound to this
		server's address with the option set, listening, and handed to that
		runtime's replica, which accepts from it on its own thread. This
		server's own socket stays bound and never listens: the system shares
		connections only among sockets that do.

		Each listener is opened here, so a port that cannot be shared is
		refused by this call rather than later on another thread.
	**/
	@:noCompletion private function __listenOnEachRuntime(backlog:Int):Void {
		#if (target.threaded && !js)
		__startSpread();
		var spread:ServerSpread = __spread;
		var host:Host = new Host(localAddress);
		var opened:Array<Socket> = [];
		try {
			for (_ in spread.replicas) {
				var listener:Socket = __newListener();
				opened.push(listener);
				__bindListener(listener, host, localPort, false);
				listener.listen(__nativeBacklog(backlog));
			}
		} catch (error:Dynamic) {
			for (listener in opened) {
				try {
					listener.close();
				} catch (_:Dynamic) {}
			}
			__spread = null;
			spread.exitOwned();
			throw new IOError("Could not give each runtime a listener on " + localAddress + ":" + localPort + " with reusePort: " + Std.string(error));
		}

		listening = true;
		for (i in 0...spread.replicas.length) {
			var replica:ServerSocket = spread.replicas[i];
			replica.__takeListener(opened[i]);
			if (!spread.runtimes[i].post(replica.__startListening)) {
				// Exited already: nothing will ever accept from it.
				replica.__takeListener(null);
				try {
					opened[i].close();
				} catch (_:Dynamic) {}
			}
		}
		#end
	}

	/**
		A new listener of this server's kind, set up as its own listener was:
		non-blocking, and with every TLS setting it was given.
	**/
	@:noCompletion private function __newListener():Socket {
		var listener:Socket = secure ? __newSecureListener() : new sys.net.Socket();
		if (secure) {
			// As the constructor does: a server asks for client certificates
			// only when told to, which the settings below may do.
			(cast listener : SSLSocket).verifyCert = false;
		}
		listener.setBlocking(false);
		listener.setFastSend(true);
		for (setting in __tlsReplay) {
			setting(listener);
		}
		#if ((cpp || java || jvm) && !macro)
		if (__receiveBufferRequest > 0) {
			@:privateAccess listener.__askBufferSize(true, __receiveBufferRequest);
		}
		if (__sendBufferRequest > 0) {
			@:privateAccess listener.__askBufferSize(false, __sendBufferRequest);
		}
		#end
		return listener;
	}

	/**
		A TLS listener of the kind this target needs. On neko and HashLink one
		that gives each connection it accepts a TLS configuration of its own,
		so a connection outlives its server's close (see `NekoTlsSocket`).
	**/
	@:noCompletion private static inline function __newSecureListener():Socket {
		#if cpp
		// AlpnSocket only adds a hook to buildSSLConfig; until setAlpn() is
		// called it is an ordinary SSLSocket.
		return new AlpnSocket();
		#elseif neko
		return new crossbyte._internal.socket.NekoTlsSocket();
		#elseif hl
		return new crossbyte._internal.socket.HlTlsSocket();
		#else
		return new SSLSocket();
		#end
	}

	/** Makes `listener` this server's own: a replica's, with `reusePort`. **/
	@:noCompletion private function __takeListener(listener:Null<Socket>):Void {
		__serverSocket = listener;
		bound = listener != null;
	}

	/** On a replica given a listener, on its runtime: starts accepting from it. **/
	@:noCompletion private function __startListening():Void {
		if (__closed || !listening) {
			return;
		}
		__attachAcceptTick();
	}

	/**
		What `listen()` refuses before the listener is opened: `reusePort`
		with no runtimes to give a listener each.
	**/
	@:noCompletion private function __checkSpread():Void {
		if (reusePort && __givenRuntimes == null && __runtimeCount <= 0) {
			throw new IOError("reusePort gives each of runtimes a listener of its own, and this server has none: set runtimes or runtimeCount.");
		}
	}

	/**
		Makes the replicas `runtimes` or `runtimeCount` ask for, once the
		listener is open; nothing for a server on one runtime.
	**/
	@:noCompletion private function __startSpread():Void {
		#if (target.threaded && !js)
		if (__spread != null || __front != null) {
			return;
		}

		var runtimes:Array<CrossByte> = null;
		var owned:Bool = false;
		if (__givenRuntimes != null) {
			runtimes = __givenRuntimes.copy();
		} else if (__runtimeCount > 0) {
			runtimes = [for (_ in 0...__runtimeCount) CrossByte.make(POLL)];
			owned = true;
		}
		if (runtimes == null) {
			return;
		}

		var spread:ServerSpread = new ServerSpread(this, runtimes, owned);
		for (runtime in runtimes) {
			spread.replicas.push(__makeReplica(runtime, spread));
		}
		__spread = spread;
		spread.watchExits();
		#end
	}
	#end

	#if (target.threaded && !js)
	/**
		A replica of this server for `runtime`, made here on this server's
		runtime and complete before any other thread sees it: every field it
		has is set by the time it is handed over, which neko needs of an
		object another thread writes.
	**/
	@:noCompletion private function __makeReplica(runtime:CrossByte, spread:ServerSpread):ServerSocket {
		__replicaOf.value = this;
		var replica:ServerSocket = null;
		try {
			replica = __replicate();
		} catch (error:Dynamic) {
			__replicaOf.value = null;
			#if cpp
			cpp.Lib.rethrow(error);
			#else
			throw error;
			#end
		}
		__replicaOf.value = null;

		replica.__shared = spread;
		replica.__cbInstance = runtime;
		replica.localAddress = localAddress;
		replica.localPort = localPort;
		replica.listening = true;
		replica.handshakeTimeout = handshakeTimeout;
		replica.maxAcceptsPerTick = maxAcceptsPerTick;
		// The limit is the front's, over every runtime together.
		replica.maxPendingHandshakes = -1;
		// One count of each address's handshakes, and of its connections, for
		// every runtime.
		replica.__addressCounts = __addressCounts;
		replica.__connectionCounts = __connectionCounts;
		// Asked by a replica only when it accepts for itself, with reusePort:
		// the front's hook, as it stands when each connection arrives.
		var front:ServerSocket = this;
		replica.admit = function(address:String, port:Int):Bool {
			return front.admit(address, port);
		};
		return replica;
	}

	/**
		A new server of this one's class, without a listener: one runtime's
		share of it. Overridden by the servers built on this one, which keep
		state of their own per connection.
	**/
	@:noCompletion private function __replicate():ServerSocket {
		return new ServerSocket(secure);
	}

	/**
		On a replica, on its runtime: `socket`, accepted by the front and
		handed here, becomes this runtime's. One that arrives once the server
		has stopped is closed.
	**/
	@:noCompletion private function __adopt(socket:Socket, peer:{host:Host, port:Int}):Void {
		var shared:ServerSpread = __shared;
		var tracked:Bool = __front.__tracksHandshakes();
		// Run as its runtime exits, too: what was posted before an exit still
		// runs. A connection taken up then would sit in a poll set about to be
		// let go of, open and never read, so it is closed instead.
		if (__closed || !listening || shared.stopped || !@:privateAccess __cbInstance.__getRunning()) {
			if (tracked) {
				shared.addInFlight(-1, __front.maxPendingHandshakes);
			}
			// Counted under its address as the front accepted it, and never
			// taken up: let go of here, or it stays counted for good.
			__releaseAddressClaim(socket);
			try {
				socket.close();
			} catch (_:Dynamic) {}
			return;
		}

		__attachAcceptTick();
		__adoptConnection(socket, peer);
	}

	/**
		What a replica does with a connection handed to it: a TLS handshake
		begins, as the front's would have; a plain connection is announced.
	**/
	@:noCompletion private function __adoptConnection(socket:Socket, peer:{host:Host, port:Int}):Void {
		// What the front counted it under, taken before its custom is this
		// runtime's.
		var claim:Null<AddressClaim> = __takeAddressClaim(socket);
		if (secure) {
			socket.setBlocking(false);
			var pending:PendingHandshake = new PendingHandshake(this, socket,
				handshakeTimeout > 0 ? haxe.Timer.stamp() + handshakeTimeout : Math.POSITIVE_INFINITY, peer);
			// The front counted it under its address; let go of as the
			// handshake ends, here.
			if (claim != null) {
				pending.address = claim.address;
				pending.hold = claim.hold;
			}
			__pendingHandshakes.push(pending);
			socket.custom = pending;
			pending.runtime = __cbInstance;
			@:privateAccess
			__cbInstance.registerSocket(socket);
			// It was counted in flight as it was handed over; now it is
			// counted here instead.
			__publishPending(1);
			// The client's first flight may be waiting already.
			__stepHandshake(pending);
			return;
		}

		var cbSocket:Null<CBSocket> = __fromSocket(socket, peer);
		if (cbSocket == null) {
			if (claim != null && claim.hold != null) {
				claim.hold.release();
			}
			try {
				socket.close();
			} catch (_:Dynamic) {}
			return;
		}
		if (claim != null) {
			cbSocket.__addressHold = claim.hold;
		}
		if (!__countOpen(cbSocket)) {
			return;
		}
		__announceHere(cbSocket);
	}

	/**
		A replica's `connect`, contained as a socket handler is: a listener
		that throws is reported on this runtime and its connection closed,
		rather than the failure ending the posted hand-off with the
		connection left open and announced to no one after it.
	**/
	@:noCompletion private function __announceHere(socket:CBSocket):Void {
		try {
			__announce(new ServerSocketConnectEvent(ServerSocketConnectEvent.CONNECT, socket));
		} catch (error:Dynamic) {
			if (__cbInstance != null) {
				__cbInstance.__uncaught(error, crossbyte.events.UncaughtErrorEvent.SOCKET, socket);
			}
			try {
				socket.close();
			} catch (_:Dynamic) {}
		}
	}

	/**
		A spread server's drain, for the servers built on this one: each
		replica drains what it holds on its own runtime, as a server on one
		runtime drains its own, by `drainOne`, which calls the function it is
		given once it has finished; `finish` runs here once every one has
		(or, should one never say so, a second after the deadline they were
		all given), so the wait ends either way.
	**/
	@:noCompletion private function __drainReplicas(timeoutSeconds:Float, drainOne:(ServerSocket, Void->Void) -> Void, finish:Void->Void):Void {
		var spread:ServerSpread = __spread;
		var runtime:CrossByte = __cbInstance;
		if (runtime == null) {
			// Closed already: nothing on this side to wait on, and nowhere to be
			// told. Each runtime still drains what it holds.
			spread.each(replica -> drainOne(replica, () -> {}));
			finish();
			return;
		}
		var waiting:Int = spread.replicas.length;
		var finished:Bool = false;
		var onTick:TickEvent->Void = null;

		function end():Void {
			if (finished) {
				return;
			}
			finished = true;
			if (onTick != null) {
				runtime.removeEventListener(TickEvent.TICK, onTick);
			}
			finish();
		}

		// Told on this runtime as each finishes. One whose runtime has
		// exited has nothing left to drain.
		function drained():Void {
			waiting--;
			if (waiting <= 0) {
				end();
			}
		}

		if (waiting <= 0) {
			end();
			return;
		}
		spread.each(replica -> drainOne(replica, () -> runtime.post(drained)), _ -> drained());
		if (finished) {
			return;
		}

		var deadline:Float = haxe.Timer.stamp() + (timeoutSeconds > 0 ? timeoutSeconds : 0) + 1.0;
		onTick = function(_:TickEvent):Void {
			if (haxe.Timer.stamp() >= deadline) {
				end();
			}
		};
		runtime.addEventListener(TickEvent.TICK, onTick);
	}

	/**
		On a replica, on its runtime: the front has stopped accepting, or
		closed. What is still handshaking here is dropped, as the front drops
		its own.
	**/
	@:noCompletion private function __stopReplica():Void {
		__dropPendingHandshakes();
		__detachAcceptTick();
		listening = false;
		__releaseReplicaListener();
		__publishPending();
	}

	/**
		On a replica, on its runtime, as the runtime exits: it stops, as it
		does when the front stops (what is still in its handshake here is
		dropped and its socket closed, and the front's count of handshakes
		told), and the places its open connections hold under
		`maxConnections` are given back, since they will never be served
		again.
	**/
	@:noCompletion public function __runtimeExited():Void {
		if (!__closed) {
			__stopReplica();
		}
		var shared:ServerSpread = __shared;
		if (shared != null && __openCount > 0) {
			shared.releaseConnections(__openCount);
			__openCount = 0;
		}
	}

	/**
		A replica's own listener, with `reusePort`, closed once it has left
		the poll set, which `__detachAcceptTick` takes it out of first.
	**/
	@:noCompletion private function __releaseReplicaListener():Void {
		var listener:Null<Socket> = __listenerSocket();
		if (listener == null) {
			return;
		}
		__takeListener(null);
		try {
			listener.close();
		} catch (_:Dynamic) {}
	}

	/**
		On a replica: tells the front how many handshakes are under way here,
		so `maxPendingHandshakes` counts every runtime's. `arrivals` were
		counted by the front as it handed them over, and are taken off that
		count as this one takes them up.
	**/
	@:noCompletion private function __publishPending(arrivals:Int = 0):Void {
		var shared:ServerSpread = __shared;
		if (shared == null || !__front.__tracksHandshakes()) {
			return;
		}
		var now:Int = __localPendingCount();
		var delta:Int = now - __publishedPending - arrivals;
		__publishedPending = now;
		if (delta != 0) {
			shared.addInFlight(delta, __front.maxPendingHandshakes);
		}
	}

	/**
		On the front, on the listener's runtime: hands `socket`, accepted and
		admitted, to one of the runtimes. Counted in flight on the way when
		the server waits on a handshake for it.
	**/
	@:noCompletion private function __handOff(socket:Socket, peer:{host:Host, port:Int}):Void {
		var spread:ServerSpread = __spread;
		var tracked:Bool = __tracksHandshakes();
		if (tracked) {
			spread.addInFlight(1, maxPendingHandshakes);
		}
		var address:String = crossbyte._internal.net.IPv6.compress(peer.host.toString());
		var outcome:Int = spread.handOff(socket, peer, address);
		if (outcome == ServerSpread.HANDED) {
			return;
		}
		if (outcome == ServerSpread.ALL_FULL) {
			// Every runtime that far behind: a limit of the server's.
			__refusedConnections++;
		}

		if (tracked) {
			spread.addInFlight(-1, maxPendingHandshakes);
		}
		__releaseAddressClaim(socket);
		try {
			socket.close();
		} catch (_:Dynamic) {}
	}

	/** What a hand-off was counted under by the front, taken off it; null for nothing. **/
	@:noCompletion private static function __takeAddressClaim(socket:Socket):Null<AddressClaim> {
		if (!Std.isOfType(socket.custom, AddressClaim)) {
			return null;
		}
		var claim:AddressClaim = cast socket.custom;
		socket.custom = null;
		return claim;
	}

	/**
		For the servers built on this one: `hold` goes with a hand-off to
		another runtime, as the front's own claims do.
	**/
	@:noCompletion private static function __carryHold(socket:Socket, hold:Null<crossbyte._internal.websocket.AddressHold>):Void {
		if (hold != null) {
			socket.custom = new AddressClaim(null, hold);
		}
	}

	/** The hold a hand-off carries, taken off it; null for none. **/
	@:noCompletion private static function __takeCarriedHold(socket:Socket):Null<crossbyte._internal.websocket.AddressHold> {
		var claim:Null<AddressClaim> = __takeAddressClaim(socket);
		return claim == null ? null : claim.hold;
	}

	/** A hand-off that will not be taken up lets go of its address's counts. **/
	@:noCompletion private function __releaseAddressClaim(socket:Socket):Void {
		var claim:Null<AddressClaim> = __takeAddressClaim(socket);
		if (claim == null) {
			return;
		}
		if (claim.address != null) {
			__addressCounts.release(claim.address);
		}
		if (claim.hold != null) {
			claim.hold.release();
		}
	}
	#end

	/**
		Whether this server waits on a handshake for each connection before
		announcing it: a TLS one's. What `maxPendingHandshakes` counts.
	**/
	@:noCompletion private function __tracksHandshakes():Bool {
		return secure;
	}

	/** Handshakes under way on this server itself, not counting replicas'. **/
	@:noCompletion private function __localPendingCount():Int {
		#if nodejs
		return 0;
		#else
		return __pendingHandshakes == null ? 0 : __pendingHandshakes.length;
		#end
	}

	/**
		Whether this server counts its connections here, as each is
		announced, for `connectionCount` and `maxConnections`: a server whose
		own class takes each connection as it is announced (an `HTTPServer`,
		a `ServerWebSocket`) counts them in its protocol's terms instead.
	**/
	@:noCompletion private inline function __countsOpen():Bool {
		var front:ServerSocket = __front != null ? __front : this;
		return front.__ownConnect == null;
	}

	/**
		Whether as many connections are open as `maxConnections` allows:
		asked as one is accepted, before any work is done for it. Counted
		for good by `__claimOpen` as it is announced.
	**/
	@:noCompletion private function __atOpenLimit():Bool {
		var front:ServerSocket = __front != null ? __front : this;
		if (!__countsOpen() || front.maxConnections <= 0) {
			return false;
		}
		#if (target.threaded && !js)
		var spread:ServerSpread = __spread != null ? __spread : __shared;
		if (spread != null) {
			return spread.connections >= front.maxConnections;
		}
		#end
		return __openCount >= front.maxConnections;
	}

	/**
		Counts a connection about to be announced against `maxConnections`:
		whether there was room (always, with no limit). On a spread server
		checked and counted in one step, across every runtime, so two cannot
		take the last place. The socket tells this server when it closes.
	**/
	@:noCompletion private function __claimOpen(socket:CBSocket):Bool {
		var front:ServerSocket = __front != null ? __front : this;
		var limit:Int = front.maxConnections > 0 ? front.maxConnections : 0x7FFFFFFF;
		#if (target.threaded && !js)
		if (__shared != null) {
			if (!__shared.claimConnection(limit)) {
				return false;
			}
			// This runtime's share too, given back should the runtime exit.
			__openCount++;
			socket.__openCounter = this;
			return true;
		}
		#end
		if (__openCount >= limit) {
			return false;
		}
		__openCount++;
		socket.__openCounter = this;
		return true;
	}

	/**
		Counts `socket`, about to be announced, against `maxConnections`
		where this server counts its connections: whether it may be
		announced. One past the limit is closed, unannounced, and counted in
		`refusedConnections`.
	**/
	@:noCompletion private function __countOpen(socket:CBSocket):Bool {
		if (!__countsOpen() || __claimOpen(socket)) {
			return true;
		}
		__refusedConnections++;
		@:privateAccess socket.__cleanSocket();
		return false;
	}

	#if !nodejs
	/** A connection a limit refuses as it is accepted: closed, and counted. **/
	@:noCompletion private function __refuseAccepted(accepted:Socket):Void {
		__refusedConnections++;
		try {
			accepted.close();
		} catch (_:Dynamic) {}
	}
	#end

	/** A connection counted by `__claimOpen` has closed. **/
	@:noCompletion public function __releaseOpen():Void {
		#if (target.threaded && !js)
		if (__shared != null) {
			if (__openCount > 0) {
				__openCount--;
				__shared.releaseConnections(1);
			}
			return;
		}
		#end
		if (__openCount > 0) {
			__openCount--;
		}
	}

	/**
		Counts a connection from `address` as in its handshake, unless the
		address has `maxPendingHandshakesPerAddress` already while half the
		places are taken: whether it was counted. The front's limits, and on
		a spread server every runtime's handshakes.
	**/
	@:noCompletion private function __claimPendingAddress(address:String):Bool {
		if (address == null) {
			return true;
		}
		var front:ServerSocket = __front != null ? __front : this;
		var limit:Int = front.maxPendingHandshakesPerAddress;
		if (limit > 0) {
			var places:Int = front.maxPendingHandshakes;
			var pending:Int = __localPendingCount();
			#if (target.threaded && !js)
			var spread:ServerSpread = __spread != null ? __spread : __shared;
			if (spread != null) {
				pending = spread.inFlight;
			}
			#end
			if (places >= 0 && pending * 2 < places) {
				// Room for everyone: counted, not held to the limit.
				limit = 0;
			}
		}
		return __addressCounts.claim(address, limit);
	}

	/**
		On the front of a spread server: dispatches `event` (a `connect`
		on one of the replicas, on its runtime) to the `connect` listeners
		the application added to this server. Walked from the published
		array, which nothing changes once it is published, rather than from
		the dispatcher's own lists, which this thread does not own.
	**/
	@:noCompletion private function __dispatchShared(event:ServerSocketConnectEvent):Bool {
		var listeners:Null<Array<ServerSocketConnectEvent->Void>> = __sharedConnect;
		if (listeners == null || listeners.length == 0) {
			return false;
		}
		@:privateAccess event.__targetAt(this);
		for (listener in listeners) {
			listener(event);
		}
		return true;
	}

	/**
		Publishes the `connect` listeners the application has added, in the
		order they run, leaving out the one this class attached for itself:
		read again whenever one is added or taken out, by whatever path.
	**/
	@:noCompletion private function __refreshSharedConnect():Void {
		var published:Null<Array<ServerSocketConnectEvent->Void>> = null;
		#if (target.threaded && !js)
		var onces:Null<Array<SharedOnce>> = null;
		#end
		for (subscription in listenersOf(ServerSocketConnectEvent.CONNECT)) {
			if (subscription == __ownConnect) {
				continue;
			}
			if (published == null) {
				published = [];
			}
			var listener:ServerSocketConnectEvent->Void = cast subscription.listener;
			#if (target.threaded && !js)
			if (subscription.once) {
				var shared:SharedOnce = __sharedOnceOf(subscription, listener);
				if (onces == null) {
					onces = [];
				}
				onces.push(shared);
				listener = shared.call;
			}
			#end
			published.push(listener);
		}
		#if (target.threaded && !js)
		__sharedOnces = onces;
		#end
		__sharedConnect = published;
	}

	#if (target.threaded && !js)
	/** The `once` listener's replica-side form: the one published before, or a new one. **/
	@:noCompletion private function __sharedOnceOf(subscription:emitter.Subscription, listener:ServerSocketConnectEvent->Void):SharedOnce {
		var onces:Null<Array<SharedOnce>> = __sharedOnces;
		if (onces != null) {
			for (shared in onces) {
				if (shared.subscription == subscription) {
					return shared;
				}
			}
		}
		return new SharedOnce(this, subscription, listener);
	}
	#end

	/**
		How a server built on this one attaches its own `connect` listener:
		as any listener, and noted, so a spread server runs it on each
		replica rather than among the application's.
	**/
	@:noCompletion private function __addOwnConnectListener(listener:ServerSocketConnectEvent->Void):Void {
		__ownConnect = events.on(ServerSocketConnectEvent.CONNECT, listener);
		// Published as it was added, before it was known to be the class's.
		__refreshSharedConnect();
	}

	/**
		Dispatches a connection's `connect`, as every place that announces one
		does: to this server's listeners, and on a replica, then to those the
		application added to the front (a replica's own listener is the
		class's).
	**/
	@:noCompletion public function __announce(event:ServerSocketConnectEvent):Bool {
		var handled:Bool = dispatchEvent(event);
		var front:ServerSocket = __front;
		if (front != null) {
			return front.__dispatchShared(event) || handled;
		}
		return handled;
	}

	@:noCompletion private function get_acceptFailures():Float {
		var total:Float = __acceptFailures;
		#if (target.threaded && !js)
		if (__spread != null) {
			for (replica in __spread.replicas) {
				total += replica.__acceptFailures;
			}
		}
		#end
		return total;
	}

	@:noCompletion private function get_handshakeFailures():Float {
		var total:Float = __handshakeFailures;
		#if (target.threaded && !js)
		if (__spread != null) {
			for (replica in __spread.replicas) {
				total += replica.__handshakeFailures;
			}
		}
		#end
		return total;
	}

	#if !nodejs
	@:noCompletion private function __fromSocket(socket:sys.net.Socket, ?accepted:{host:sys.net.Host, port:Int}):Null<CBSocket> {
		// Asked once, and first. A peer already gone has no address on Linux
		// and macOS (getpeername fails once a connection is reset, and
		// Linux hands over one reset before it was accepted), and peer()
		// answers null, which read through twice below would end the process
		// for any client that connected and reset at once. A TLS 1.3
		// client finishes its handshake before the server does, and one that
		// hangs up at once is often gone by the time its connection is
		// promoted: it is announced all the same, from the address it was
		// accepted with, as Windows announces it and as TLS 1.2 does,
		// and its first read finds it gone. With no address at all there is
		// nothing to announce; the caller closes the socket.
		var peer = socket.peer();
		if (peer == null) {
			peer = accepted;
		}
		if (peer == null) {
			return null;
		}

		socket.setFastSend(true);
		socket.setBlocking(false);

		var cbSocket = new CBSocket();
		cbSocket.__socket = socket;
		cbSocket.__connected = true;

		// A peer accepted by a TLS listener is a TLS connection, and `secure`
		// says so: read by `registryHasBufferedInput`, which has to know
		// whether asking the TLS layer about buffered bytes is even
		// meaningful.
		cbSocket.secure = secure;
		cbSocket.__timestamp = haxe.Timer.stamp();

		// Canonical for the same reason `Socket.localAddress` is: a peer
		// address that reads differently per target is one a whitelist written
		// on one of them silently fails to match on another.
		cbSocket.__host = crossbyte._internal.net.IPv6.compress(peer.host.toString());
		cbSocket.__port = peer.port;

		cbSocket.__output = new ByteArray();
		cbSocket.__output.endian = cbSocket.__endian;

		cbSocket.__input = new ByteArray();
		cbSocket.__input.endian = cbSocket.__endian;

		cbSocket.__cbInstance = __cbInstance;

		// No CLOSE is scheduled from here: every way a socket stops being
		// connected announces CLOSE itself, so a second would announce a
		// peer that connected and hung up within a tick (a load balancer's
		// health check) as closed twice, and a live-connection count would
		// fall by two for every one that went.

		socket.custom = cbSocket;

		@:privateAccess
		__cbInstance.registerSocket(socket);

		return cbSocket;
	}

	/**
		The tick a TLS server keeps: every handshake in flight is stepped once
		a tick, which ends one that has run past `handshakeTimeout` and
		finishes one whose next step the poll set cannot report (a flight
		this side could not write all at once).

		Connections are not taken here: the listener is in the poll set and
		is read when connections are waiting, and a plain server has no tick
		at all. Taken once a tick, a connection would wait 41 to 57 ms from
		connect to accept at twelve ticks a second, whatever the backend.
	**/
	@:noCompletion private function this_onTick(e:TickEvent):Void {
		__pumpHandshakes();
	}

	/**
		The listener has connections waiting: as many as `maxAcceptsPerTick`
		are taken, and the handshakes of those that need one begin at once.
	**/
	@:noCompletion private function __onListenerReadable():Void {
		var started:Int = __pendingHandshakes == null ? 0 : __pendingHandshakes.length;
		var limit:Int = maxAcceptsPerTick < 1 ? 1 : maxAcceptsPerTick;
		for (_ in 0...limit) {
			if (!__acceptOne()) {
				break;
			}
		}

		// Once for the lot rather than once per arrival: a pump steps every
		// handshake in flight, and there may be hundreds.
		if (__pendingHandshakes != null && __pendingHandshakes.length > started) {
			__pumpHandshakes();
		}
		__syncListenerWatch();
	}

	/**
		Takes one connection from the listen queue, if one is waiting and there
		is room for it. Answers whether it is worth looking for another.
	**/
	@:noCompletion private function __acceptOne():Bool {
		try {
			if (__serverSocket == null || !listening) {
				return false;
			}
			// Full: the rest wait in the kernel's queue, costing nothing here.
			if (__handshakesFull()) {
				return false;
			}
			// Asked even though the poll said so: this is called again for
			// the next connection until none is left, and on eval, whose
			// sockets block, an accept with none waiting would wait for one.
			var ready = Socket.select([__serverSocket], [], [], 0);
			if (ready.read.length == 0 || ready.read[0] != __serverSocket) {
				return false;
			}

			var sysSocket:Socket = null;
			try {
				sysSocket = __takeConnection();
			} catch (e:Dynamic) {
				if (!__isBlockedError(e)) {
					__onAcceptFailed(e);
				}
				return false;
			}
			__acceptFailing = false;
			#if ((cpp || java || jvm) && !macro)
			if (__receiveBufferRequest > 0 || __sendBufferRequest > 0 || __front != null) {
				__applyAcceptedBuffers(sysSocket);
			}
			#end

			if (!__admits(sysSocket)) {
				return true;
			}

			// The server's own limits, before any work is done for it: as many
			// open as it keeps, its address holding as many as it may, or its
			// address crowding the handshakes.
			if (__atOpenLimit()) {
				__refuseAccepted(sysSocket);
				return true;
			}
			var peerAddress:Null<String> = __admittedPeer == null ? null : crossbyte._internal.net.IPv6.compress(__admittedPeer.host.toString());
			if (__overAddressLimit(peerAddress)) {
				__refuseAccepted(sysSocket);
				return true;
			}
			var hold:Null<crossbyte._internal.websocket.AddressHold> = __takeHeldAddress();
			var address:Null<String> = null;
			if (__tracksHandshakes() && peerAddress != null) {
				address = peerAddress;
				if (!__claimPendingAddress(address)) {
					if (hold != null) {
						hold.release();
					}
					__refuseAccepted(sysSocket);
					return true;
				}
			}

			#if (target.threaded && !js)
			if (__spread != null) {
				// Another runtime's from here, TLS handshake and all; it lets
				// go of the address's counts once the handshake ends, and once
				// the connection does.
				var peer = __admittedPeer;
				__admittedPeer = null;
				if (address != null || hold != null) {
					sysSocket.custom = new AddressClaim(address, hold);
				}
				__handOff(sysSocket, peer);
				return true;
			}
			#end

			if (secure) {
				// Defer the connect event: the peer is not authenticated (and
				// no application bytes are readable) until TLS completes.
				sysSocket.setBlocking(false);
				var pending:PendingHandshake = new PendingHandshake(this, sysSocket,
					handshakeTimeout > 0 ? haxe.Timer.stamp() + handshakeTimeout : Math.POSITIVE_INFINITY, sysSocket.peer());
				pending.address = address;
				pending.hold = hold;
				__pendingHandshakes.push(pending);

				// In the poll set, so each flight the peer sends steps the
				// handshake as it lands. Stepped only by the tick, a handshake
				// waited up to a tick per round trip: a median of 132 ms to
				// secureConnect on the jvm at twelve ticks a second.
				sysSocket.custom = pending;
				if (__cbInstance != null) {
					pending.runtime = __cbInstance;
					@:privateAccess
					__cbInstance.registerSocket(sysSocket);
				}
				return true;
			}

			var socket:Null<CBSocket> = __fromSocket(sysSocket);
			if (socket == null) {
				// Gone already; the next one may not be.
				if (hold != null) {
					hold.release();
				}
				try {
					sysSocket.close();
				} catch (_:Dynamic) {}
				return true;
			}
			// Let go of as it closes, however it closes.
			socket.__addressHold = hold;
			if (!__countOpen(socket)) {
				return true;
			}
			__announce(new ServerSocketConnectEvent(ServerSocketConnectEvent.CONNECT, socket));
			return true;
		} catch (e:Error) {
			if (!__isBlockedError(e)) {
				close();
				dispatchEvent(new Event(Event.CLOSE));
			}
		} catch (e:Dynamic) {
			// Do nothing.
		}
		return false;
	}

	/** Takes one connection from the listen queue. **/
	@:noCompletion private function __takeConnection():Socket {
		return __serverSocket.accept();
	}

	/**
		Asks `admit` about a connection just accepted, and closes it if the
		answer is no, or if asking threw.
	**/
	@:noCompletion private function __admits(sysSocket:Socket):Bool {
		var admitted:Bool = false;
		__admittedPeer = null;
		try {
			// Null for a peer already gone (see __fromSocket), which the catch
			// below never caught: reading through null is no exception on hxcpp.
			var peer = sysSocket.peer();
			admitted = peer != null && admit(crossbyte._internal.net.IPv6.compress(peer.host.toString()), peer.port);
			if (admitted) {
				// Kept for the hand-off to another runtime, which asks again
				// otherwise.
				__admittedPeer = peer;
			}
		} catch (_:Dynamic) {
			admitted = false;
		}

		if (!admitted) {
			try {
				sysSocket.close();
			} catch (_:Dynamic) {}
		}
		return admitted;
	}

	#end

	/**
		A connection the system would not hand over, though one was waiting:
		counted, and reported once for a run of them. The server stays up. The
		connection stays in the kernel's queue and is asked for again next
		tick, which is all there is to do about a process out of descriptors.

		On Node it arrives as the server's error event, and is counted and
		reported here the same way.

		hxcpp raises this as a bare string and the jvm as an I/O error, and
		neither closes the server over a condition that passes as soon as a
		descriptor frees.
	**/
	@:noCompletion private function __onAcceptFailed(error:Dynamic):Void {
		__acceptFailures++;
		#if !nodejs
		__backOffAccepting();
		#end

		if (__acceptFailing) {
			return;
		}
		__acceptFailing = true;

		var message:String = "Could not accept a connection waiting on port " + localPort + ": " + Std.string(error)
			+ ". The server is still listening, and takes it once the system will hand it over" + __descriptorNote() + ".";
		crossbyte.utils.Logger.warn(message);
		#if (target.threaded && !js)
		var front:ServerSocket = __front;
		if (front != null) {
			// A replica accepting for itself, with reusePort: the application
			// listens on the front, which is told on its own runtime.
			var runtime:Null<CrossByte> = front.__cbInstance;
			if (runtime != null) {
				runtime.post(() -> front.dispatchEvent(new crossbyte.events.IOErrorEvent(crossbyte.events.IOErrorEvent.IO_ERROR, message)));
			}
			return;
		}
		#end
		dispatchEvent(new crossbyte.events.IOErrorEvent(crossbyte.events.IOErrorEvent.IO_ERROR, message));
	}

	/**
		Where the system can say, how many descriptors the process may hold,
		for the warning a failed accept logs: the likeliest reason.
	**/
	@:noCompletion private static function __descriptorNote():String {
		#if cpp
		var limit:Int = crossbyte._internal.socket.NativeSocketOptions.descriptorLimit();
		if (limit > 0) {
			return " (this process may hold " + limit + " descriptors: see ServerSocket.acceptFailures)";
		}
		#end
		return "";
	}

	#if !nodejs
	/**
		An accept failed: the listener leaves the poll set for a while, and a
		timer brings it back. A listener with a connection the system will
		not hand over stays readable, and polled on every pass it spun the
		runtime; see `acceptFailures`.
	**/
	@:noCompletion private function __backOffAccepting():Void {
		var runtime:Null<CrossByte> = __acceptRuntime != null ? __acceptRuntime : __cbInstance;
		if (runtime == null) {
			return;
		}
		__acceptBackoff = __acceptBackoff <= 0 ? ACCEPT_BACKOFF_FIRST : Math.min(ACCEPT_BACKOFF_MOST, __acceptBackoff * 2);
		__acceptPaused = true;
		__unwatchListener();
		if (__acceptResumeTimer >= 0) {
			return;
		}
		if (__acceptResume == null) {
			__acceptResume = __resumeAccepting;
		}
		__acceptResumeRuntime = runtime;
		__acceptResumeTimer = @:privateAccess runtime.__timer.setTimeout(__acceptBackoff, __acceptResume);
	}

	/** The back-off is over: the listener is polled again, and asked. **/
	@:noCompletion private function __resumeAccepting():Void {
		__acceptResumeTimer = -1;
		__acceptResumeRuntime = null;
		__acceptPaused = false;
		__syncListenerWatch();
	}

	/** Ends a back-off under way, with the listener: it is closing. **/
	@:noCompletion private function __cancelAcceptBackoff():Void {
		if (__acceptResumeTimer >= 0 && __acceptResumeRuntime != null) {
			@:privateAccess __acceptResumeRuntime.__timer.clear(__acceptResumeTimer);
		}
		__acceptResumeTimer = -1;
		__acceptResumeRuntime = null;
		__acceptPaused = false;
		__acceptBackoff = 0;
	}

	/**
		Once per process, as a server starts listening: a warning where the
		descriptors the process may hold are fewer than a server is likely to
		need. Natively on Linux and macOS, where the limit is raised to the
		hard one as the process starts; see `acceptFailures`.
	**/
	@:noCompletion private static function __checkDescriptorLimit():Void {
		if (__descriptorLimitChecked) {
			return;
		}
		__descriptorLimitChecked = true;
		#if cpp
		var limit:Int = crossbyte._internal.socket.NativeSocketOptions.descriptorLimit();
		if (limit > 0 && limit < LOW_DESCRIPTOR_LIMIT) {
			crossbyte.utils.Logger.warn("This process may hold at most " + limit
				+ " descriptors (RLIMIT_NOFILE, its hard limit): a server here fails to accept connections past about that many. Raise the hard limit (ulimit -Hn, or systemd's LimitNOFILE) to hold more.");
		}
		#end
	}
	#end

	/**
		Accepts while anyone listens for `connect`, and not otherwise: from
		the first listener, however it was added, to the last, however it
		went. Only once the last one goes, so one part of an application
		unsubscribing does not silence the server for the rest still
		listening for what it accepts.
	**/
	@:noCompletion override private function listenersChanged(type:String, present:Bool):Void {
		if (type != Event.CONNECT) {
			return;
		}
		__hasListener = present;
		#if !nodejs
		if (!present) {
			__detachAcceptTick();
		} else if (listening) {
			__attachAcceptTick();
		}
		#end
	}

	@:noCompletion override private function listenerAdded(type:String, listener:emitter.Subscription):Void {
		if (type == Event.CONNECT) {
			__refreshSharedConnect();
		}
	}

	@:noCompletion override private function listenerRemoved(type:String, listener:emitter.Subscription):Void {
		if (type == Event.CONNECT) {
			__refreshSharedConnect();
		}
	}

	#if !nodejs
	/** The accept tick, the same closure every time; see __acceptTick. **/
	@:noCompletion private inline function __onAcceptTick():TickEvent->Void {
		if (__acceptTick == null) {
			__acceptTick = this_onTick;
		}
		return __acceptTick;
	}

	/**
		Starts accepting, unless it has started already: the listener joins
		the runtime's poll set, and the accept tick goes on the runtime where
		this server needs one.

		Every path that wants it running comes here (`listen()` with a
		`connect` listener, a `connect` listener added while listening, and
		`ServerWebSocket`), and the tick is added once. The runtime's
		dispatcher keeps every add and each remove takes out one, so a second
		add would leave a tick running on after close, calling `accept()` on
		the closed listener every frame and keeping the server alive; on eval,
		which keeps a closed socket's descriptor number and cannot make a
		socket non-blocking, that accept would land on whichever socket took
		that number next and wait for a connection on it, stopping the
		runtime.
	**/
	@:noCompletion private function __attachAcceptTick():Void {
		if (__acceptRuntime != null || __cbInstance == null) {
			return;
		}

		__acceptRuntime = __cbInstance;
		if (__needsAcceptTick()) {
			__tickRuntime = __acceptRuntime;
			__tickRuntime.addEventListener(TickEvent.TICK, __onAcceptTick());
		}
		__syncListenerWatch();
	}

	/**
		Stops accepting: the accept tick comes off the runtime it was put on
		and the listener leaves its poll set, before the listener is closed,
		which every caller does after this.
	**/
	@:noCompletion private function __detachAcceptTick():Void {
		__cancelAcceptBackoff();
		if (__acceptRuntime == null) {
			return;
		}
		__acceptRuntime = null;

		if (__tickRuntime != null) {
			var runtime:CrossByte = __tickRuntime;
			__tickRuntime = null;
			runtime.removeEventListener(TickEvent.TICK, __onAcceptTick());
		}
		__unwatchListener();
	}

	/**
		Whether this server needs the accept tick: for the deadlines of the
		TLS handshakes it has in flight. A plain server needs none, since the
		poll set reports its connections.
	**/
	@:noCompletion private function __needsAcceptTick():Bool {
		return secure;
	}

	/**
		Whether as many connections are still arriving as `maxPendingHandshakes`
		allows, or on a spread server as many as its runtimes can hold
		waiting, so the rest are left in the kernel's queue.
	**/
	@:noCompletion private function __handshakesFull():Bool {
		#if (target.threaded && !js)
		if (__spread != null || __shared != null) {
			return __spreadFull();
		}
		#end
		return secure && maxPendingHandshakes >= 0 && __pendingHandshakes.length >= maxPendingHandshakes;
	}

	#if (target.threaded && !js)
	/**
		On a spread server's listener (the front's, or with `reusePort` a
		replica's own): whether the handshakes under way on every runtime, and
		on their way to one, reach the front's `maxPendingHandshakes`; and on
		the front, which hands its connections on, whether every runtime has
		as many handed to it and not yet taken up as it may hold. Either
		way, this listener is set aside until a runtime makes room, and
		meanwhile its connections wait in the kernel's listen queue.
	**/
	@:noCompletion private function __spreadFull():Bool {
		var spread:ServerSpread = __spread != null ? __spread : __shared;
		var front:ServerSocket = __front != null ? __front : this;
		if (front.__tracksHandshakes() && spread.parkIfFull(front.maxPendingHandshakes, this)) {
			return true;
		}
		return __spread != null && __spread.parkIfBehind(this);
	}
	#end

	/** The socket connections are accepted from. **/
	@:noCompletion private function __listenerSocket():Socket {
		return __serverSocket;
	}

	/**
		Keeps the listener in the poll set while this server is accepting and
		has room, and out of it otherwise: at the handshake limit the listener
		stays readable with nothing taken from it, and a poll would report it
		on every pass: a POLL loop spinning until a handshake finished.
	**/
	@:noCompletion private function __syncListenerWatch():Void {
		#if (target.threaded && !js)
		if (__front != null) {
			// A replica's handshakes are counted by the front, and this is
			// called wherever they change, so this is where the front hears
			// of it. Only a replica that listens for itself, with reusePort,
			// has a listener to keep in the poll set.
			__publishPending();
			if (__listenerSocket() == null) {
				return;
			}
		}
		#end
		if (!__acceptFailing) {
			// A connection was taken: the next failure waits the shortest
			// time again.
			__acceptBackoff = 0;
		}
		if (__acceptRuntime != null && !__closed && listening && !__acceptPaused && !__handshakesFull()) {
			__watchListener(__acceptRuntime);
		} else {
			__unwatchListener();
		}
	}

	@:noCompletion private function __watchListener(runtime:CrossByte):Void {
		if (__pollRuntime != null) {
			return;
		}

		var listener:Socket = __listenerSocket();
		if (listener == null) {
			return;
		}

		if (__listenerPoll == null) {
			__listenerPoll = new ListenerPoll(this);
		}
		listener.custom = __listenerPoll;
		__pollRuntime = runtime;
		@:privateAccess
		runtime.registerSocket(listener);
	}

	@:noCompletion private function __unwatchListener():Void {
		if (__pollRuntime == null) {
			return;
		}

		var runtime:CrossByte = __pollRuntime;
		__pollRuntime = null;
		var listener:Socket = __listenerSocket();
		if (listener != null) {
			@:privateAccess
			runtime.deregisterSocket(listener);
		}
	}
	#end

	private function get_isSupported():Bool {
		return true;
	}

	/**
		Number of connections currently completing their TLS handshake.
		Always `0` on a plain server, but a `ServerWebSocket` counts its
		sessions' TLS and upgrade together, plain or secure; see there.

		On Node always `0` as well, secure or not: Node completes each
		handshake itself and hands the server a connection only once it is
		done, without saying how many are under way. `handshakeTimeout`
		still bounds each, and `handshakeFailures` still counts the ones that
		fail or run out of time.

		On a server spread over `runtimes`, every runtime's together, with
		those accepted and on their way to one.
	**/
	public function pendingHandshakeCount():Int {
		#if (target.threaded && !js)
		if (__spread != null) {
			return __tracksHandshakes() ? __spread.inFlight : 0;
		}
		#end
		return __localPendingCount();
	}

	/**
		Stops accepting new connections while leaving already-established
		connections open and usable.

		This is the first half of a graceful shutdown: the listening socket
		is released (freeing the port for a successor process) and any
		connection still completing its TLS handshake is dropped, but
		application traffic on existing connections continues until the
		caller closes those connections itself.

		Safe to call more than once, and safe to call on a server that was
		never listening. Neither this nor `close()` dispatches `close`, which
		is for the system closing the listener; unlike `close()`, this does
		not mark the server closed.

		On Node a handshake under way finishes after the listener has
		stopped, and is closed as it does, as one in flight is natively.

		It may be called from any thread, as `close()` may, and is handed to
		the runtime the same way.
	**/
	public function stopAccepting():Void {
		if (!listening && !bound) {
			return;
		}

		var runtime:Null<CrossByte> = __cbInstance;
		if (RuntimeHandOff.offThread(runtime) && runtime.post(stopAccepting)) {
			return;
		}

		#if (target.threaded && !js)
		if (__front != null) {
			__stopReplica();
			return;
		}
		#end

		#if !nodejs
		__dropPendingHandshakes();
		__detachAcceptTick();
		#end
		#if (target.threaded && !js)
		if (__spread != null) {
			__spread.stop();
		}
		#end

		try {
			if (__serverSocket != null) {
				__serverSocket.close();
			}
		} catch (_:Dynamic) {
			// The listener may already be gone; releasing it is best-effort.
		}

		listening = false;
		bound = false;
		__listenerReleased = true;
	}

	/**
		Advances every in-flight TLS handshake by one non-blocking step.

		`handshake()` on a non-blocking socket raises a blocked error until
		enough of the peer's flight has arrived. Each handshake is stepped as
		its socket turns readable; this, from the tick, is what ends one that
		has run past `handshakeTimeout`, and finishes one waiting on a flight
		of its own it could not write whole. Connections that complete are
		promoted to ordinary `connect` events; those that fail or run out of
		time are closed without ever reaching application code.
	**/
	@:noCompletion private function __pumpHandshakes():Void {
		// Node terminates its own handshakes (tls.createServer does not hand
		// out a connection until one has completed), so there is nothing here
		// to pump and no pending set to pump it from.
		#if !nodejs
		if (__pendingHandshakes == null || __pendingHandshakes.length == 0) {
			return;
		}

		var now:Float = haxe.Timer.stamp();
		var stillPending:Array<PendingHandshake> = [];
		var completed:Array<PendingHandshake> = [];
		var failed:Array<PendingHandshake> = [];

		for (pending in __pendingHandshakes) {
			var outcome:Int = __stepOnce(pending);
			if (outcome > 0) {
				completed.push(pending);
			} else if (outcome < 0 || now >= pending.deadline) {
				failed.push(pending);
			} else {
				stillPending.push(pending);
			}
		}

		__pendingHandshakes = stillPending;

		for (pending in failed) {
			__abandonHandshake(pending);
		}

		// Dispatch only after the pending list is settled: a listener may
		// close this server, and must not observe a half-updated queue.
		for (pending in completed) {
			__promoteHandshake(pending);
		}
		__syncListenerWatch();
		#end
	}

	#if !nodejs
	/**
		One handshake's socket is readable: its step is taken now, rather than
		at the next tick.
	**/
	@:noCompletion private function __stepHandshake(pending:PendingHandshake):Void {
		var outcome:Int = __stepOnce(pending);
		if (outcome == 0) {
			return;
		}

		__pendingHandshakes.remove(pending);
		if (outcome > 0) {
			__promoteHandshake(pending);
		} else {
			__abandonHandshake(pending);
		}
		__syncListenerWatch();
	}

	/**
		Takes one non-blocking step of `pending`'s handshake: 1 when it has
		completed, 0 when it waits on the peer, -1 when it has failed.
	**/
	@:noCompletion private function __stepOnce(pending:PendingHandshake):Int {
		try {
			(cast pending.socket : SSLSocket).handshake();
			return 1;
		} catch (e:Dynamic) {
			// One predicate for every spelling of "come back later": the
			// typed error and the bare string the TLS layer raises before
			// anything maps it.
			return __isBlockedError(e) ? 0 : -1;
		}
	}

	/** A completed handshake becomes a connection, and is announced. **/
	@:noCompletion private function __promoteHandshake(pending:PendingHandshake):Void {
		pending.settled = true;
		__handshakeEnded(pending);
		try {
			// Its socket stays in the poll set, answering to the connection
			// from here on.
			var cbSocket:Null<CBSocket> = __fromSocket(pending.socket, pending.peer);
			if (cbSocket == null) {
				__closeHandshake(pending);
				return;
			}
			// Its address's count goes with the connection from here.
			cbSocket.__addressHold = pending.hold;
			pending.hold = null;
			if (!__countOpen(cbSocket)) {
				return;
			}
			__announce(new ServerSocketConnectEvent(ServerSocketConnectEvent.CONNECT, cbSocket));
		} catch (_:Dynamic) {
			__closeHandshake(pending);
		}
	}

	/** A handshake that failed or ran out of time is counted and closed. **/
	@:noCompletion private function __abandonHandshake(pending:PendingHandshake):Void {
		pending.settled = true;
		__handshakeEnded(pending);
		__handshakeFailures++;
		__closeHandshake(pending);
	}

	/** A handshake has ended, one way or the other: its address is counted no more. **/
	@:noCompletion private function __handshakeEnded(pending:PendingHandshake):Void {
		if (pending.address != null) {
			__addressCounts.release(pending.address);
			pending.address = null;
		}
	}

	/** Out of the poll set, and then closed. **/
	@:noCompletion private function __closeHandshake(pending:PendingHandshake):Void {
		if (pending.hold != null) {
			pending.hold.release();
			pending.hold = null;
		}
		if (pending.runtime != null) {
			@:privateAccess
			pending.runtime.deregisterSocket(pending.socket);
		}
		try {
			pending.socket.close();
		} catch (_:Dynamic) {}
	}

	@:noCompletion private function __dropPendingHandshakes():Void {
		if (__pendingHandshakes == null) {
			return;
		}

		var dropped:Array<PendingHandshake> = __pendingHandshakes;
		__pendingHandshakes = [];
		for (pending in dropped) {
			pending.settled = true;
			__handshakeEnded(pending);
			__closeHandshake(pending);
		}
	}

	@:noCompletion private inline function __isBlockedError(error:Dynamic):Bool {
		return crossbyte._internal.socket.BlockedError.isBlocked(error);
	}
	#end
}

#if !nodejs
/**
	A connection a TLS listener has accepted and is still handshaking with.
	It sits in the poll set as its own socket's handler, so each flight the
	peer sends steps the handshake the moment it lands.
**/
@:noCompletion @:dox(hide)
@:access(crossbyte.net.ServerSocket)
final class PendingHandshake implements IPollableSocket {
	public var socket(default, null):Socket;
	public var deadline(default, null):Float;

	// The peer's address when the connection was accepted: a client that
	// leaves the moment its handshake is done has none by the time the
	// connection is announced, on Linux and macOS. Null if it had none then.
	public var peer(default, null):Null<{host:sys.net.Host, port:Int}>;

	// The runtime whose poll set it is in, if it is in one.
	public var runtime:CrossByte = null;

	// Promoted, failed or dropped: nothing more for the poll set to do.
	public var settled:Bool = false;

	// The address it is counted under for maxPendingHandshakesPerAddress,
	// until the handshake ends; null for none.
	public var address:Null<String> = null;

	// Its place under maxConnectionsPerAddress, which the connection takes
	// over if the handshake completes; null for none.
	public var hold:Null<crossbyte._internal.websocket.AddressHold> = null;

	public var registryClosed(get, never):Bool;

	@:noCompletion private var __server:ServerSocket;

	public function new(server:ServerSocket, socket:Socket, deadline:Float, ?peer:{host:sys.net.Host, port:Int}) {
		__server = server;
		this.socket = socket;
		this.deadline = deadline;
		this.peer = peer;
	}

	@:noCompletion private inline function get_registryClosed():Bool {
		return settled;
	}

	public function registryOnReadable():Void {
		__server.__stepHandshake(this);
	}

	public function registryOnWritable():Void {}

	public function registryHasBufferedInput():Bool {
		return false;
	}
}

/**
	A connection the front of a spread server counted under its address for
	`maxPendingHandshakesPerAddress`, on its way to a runtime: carried as the
	socket's `custom` until the runtime takes it up, or lets go of it.
**/
@:noCompletion
private final class AddressClaim {
	// Under maxPendingHandshakesPerAddress, null for none.
	public final address:Null<String>;
	// Under maxConnectionsPerAddress, null for none.
	public final hold:Null<crossbyte._internal.websocket.AddressHold>;

	public function new(address:Null<String>, ?hold:crossbyte._internal.websocket.AddressHold) {
		this.address = address;
		this.hold = hold;
	}
}

/**
	What the poll set calls for a listening socket: readable means there are
	connections waiting to be taken.
**/
@:noCompletion
@:access(crossbyte.net.ServerSocket)
private final class ListenerPoll implements IPollableSocket {
	public var registryClosed(get, never):Bool;

	@:noCompletion private var __server:ServerSocket;

	public function new(server:ServerSocket) {
		__server = server;
	}

	@:noCompletion private inline function get_registryClosed():Bool {
		return __server.__closed || !__server.listening;
	}

	public function registryOnReadable():Void {
		__server.__onListenerReadable();
	}

	public function registryOnWritable():Void {}

	public function registryHasBufferedInput():Bool {
		return false;
	}
}
#end
#end

#if (target.threaded && !js)
/**
	A `once` `connect` listener as a spread server's replicas call it: for
	the first connection any of them announces, and then taken off the
	server on the server's own runtime, where its listeners are kept, as a
	dispatch there takes one out before it calls it.
**/
@:noCompletion
private final class SharedOnce {
	public final subscription:emitter.Subscription;

	final server:ServerSocket;
	final listener:ServerSocketConnectEvent->Void;
	final lock:sys.thread.Mutex = new sys.thread.Mutex();
	var taken:Bool = false;

	public function new(server:ServerSocket, subscription:emitter.Subscription, listener:ServerSocketConnectEvent->Void) {
		this.server = server;
		this.subscription = subscription;
		this.listener = listener;
	}

	public function call(event:ServerSocketConnectEvent):Void {
		lock.acquire();
		var first:Bool = !taken;
		taken = true;
		lock.release();
		if (!first) {
			return;
		}
		var runtime:Null<CrossByte> = @:privateAccess server.__cbInstance;
		var subscription:emitter.Subscription = this.subscription;
		if (runtime != null) {
			runtime.post(() -> subscription.cancel());
		}
		listener(event);
	}
}
#end
