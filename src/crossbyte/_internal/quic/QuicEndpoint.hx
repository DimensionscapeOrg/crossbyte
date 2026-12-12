package crossbyte._internal.quic;

#if !(js && !nodejs)
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import crossbyte.core.CrossByte;
import crossbyte.io.ByteArray;
import crossbyte.net.DatagramSocket;
import crossbyte.net._internal.DatagramReceiver;
import haxe.io.Bytes;

/**
	QUIC connections on one UDP socket: a server's, accepting, or a client's,
	connecting out. Every packet that arrives is routed to its connection by
	the destination connection ID it carries, which this endpoint issued;
	addresses play no part, so a client whose address changes keeps its
	connection (RFC 9000 §5.2, §9).

	A server endpoint answers what does not belong to a connection: a version
	it does not speak, with Version Negotiation; a client's first Initial, by
	making a connection, or when it is under pressure (more than
	`retryAbove` handshakes in progress) by asking it to Retry first; and a
	packet for a connection it no longer has, with a stateless reset.

	**Retry tokens** carry the client's original connection ID and when they
	were made, under an HMAC over those, the client's address and the
	connection ID the Retry gave it. The server keeps nothing: a client that
	returns the token has shown it receives at its address, as a SYN cookie
	shows for TCP, and as reliable UDP's join cookie does here.

	**Stateless reset tokens** are an HMAC of the connection ID under
	`resetKey`, so a server that restarts with the same key can tell a
	client its connection is gone rather than leaving it to time out.

	Everything runs on the runtime that made the endpoint.
**/
class QuicEndpoint implements DatagramReceiver implements QuicCidIssuer implements crossbyte._internal.net.DatagramSender {
	/** Seconds a Retry token stays good. **/
	public static inline var TOKEN_LIFETIME:Float = 10.0;

	/** The longest stateless reset sent, and how many a second at most. **/
	static inline var RESET_LENGTH:Int = 43;

	static inline var RESETS_PER_SECOND:Int = 100;

	/** A server's receive buffer, as its reliable UDP server asks for: the system drops what does not fit. **/
	static inline var RECEIVE_BUFFER:Int = 7 << 20;

	public final config:QuicConnectionConfig;

	/** Called with each connection a client makes to this server, once its handshake is done, before any of its streams. **/
	public var onConnection:Null<QuicConnection->Void> = null;

	/** Called on Node when the port could not be bound, with why: there that is known only later. **/
	public var onBindFailed:Null<String->Void> = null;

	/** Whether every client is asked to Retry, rather than only under pressure. **/
	public var alwaysRetry:Bool = false;

	/** Whether a new client is taken on; while not, one is left unanswered, as by a closed port. **/
	public var accepting:Bool = true;

	/** Handshakes in progress past which a new client is asked to Retry. **/
	public var retryAbove:Int = 256;

	@:noCompletion private var __socket:Null<DatagramSocket> = null;
	@:noCompletion private var __serverTls:Null<QuicTlsServerConfig> = null;
	@:noCompletion private final __connections:Array<QuicConnection> = [];
	@:noCompletion private final __routes:Map<Int, Array<Route>> = new Map();
	@:noCompletion private final __resetKey:Bytes;
	@:noCompletion private final __tokenKey:Bytes;
	@:noCompletion private final __runtime:CrossByte;
	@:noCompletion private final __out:ByteArray;
	@:noCompletion private final __header:QuicPacketHeader = new QuicPacketHeader();
	@:noCompletion private final __packets:QuicPacketPool = new QuicPacketPool();
	@:noCompletion private var __handshaking:Int = 0;
	// Whether the socket refuses to fragment, so path MTU discovery can work.
	@:noCompletion private var __dontFragment:Bool = false;
	@:noCompletion private var __closed:Bool = false;
	/** Whether this endpoint is already handling something that flushes when done: a wake then waits for it. **/
	@:noCompletion private var __busy:Bool = false;

	@:noCompletion private final __woken:Array<QuicConnection> = [];
	@:noCompletion private var __wakeTimer:Int = -1;

	@:noCompletion private var __resetSecond:Int = 0;
	@:noCompletion private var __resetsSent:Int = 0;

	/** An endpoint on the calling runtime. `resetKey` is the stateless reset key, to keep across restarts; random otherwise. **/
	public function new(config:QuicConnectionConfig, ?resetKey:Bytes) {
		this.config = config;
		__runtime = CrossByte.current();
		if (__runtime == null) {
			throw "a QUIC endpoint needs a CrossByte runtime";
		}
		__resetKey = resetKey == null ? __random(32) : resetKey;
		__tokenKey = __random(32);
		__out = new ByteArray(1500);
	}

	/** The local port the endpoint's socket is bound to. **/
	public var localPort(get, never):Int;

	private inline function get_localPort():Int {
		return __socket == null ? 0 : __socket.localPort;
	}

	/** The connections this endpoint has, open or closing. **/
	public var connections(get, never):Array<QuicConnection>;

	private inline function get_connections():Array<QuicConnection> {
		return __connections;
	}

	/** Accepts connections on `address` and `port` (0 for any free port). **/
	public function listen(port:Int, address:String, tls:QuicTlsServerConfig):Void {
		__serverTls = tls;
		__open(port, address, true);
	}

	/** Serves the handshakes from here on with `tls`. **/
	public function setTls(tls:QuicTlsServerConfig):Void {
		__serverTls = tls;
	}

	/** Connects to `host` at `port`, from this endpoint's socket, opened on any free port if it is not yet. **/
	public function connect(host:String, port:Int, tls:QuicTlsClientConfig):QuicConnection {
		if (__socket == null) {
			__open(0, host.indexOf(":") >= 0 ? "::" : "0.0.0.0", false);
		}
		var cid:Bytes = __freshCid();
		var c:QuicConnection = QuicConnection.client(config, tls, haxe.Timer.stamp(), cid);
		c.__setPeer(host, port);
		__adopt(c, cid);
		__flush(c);
		return c;
	}

	/**
		Moves to a new local port, as a client does that the network moved
		(NAT rebinding), or that means to leave a path it was seen on.
	**/
	public function rebind(address:String = "0.0.0.0"):Void {
		var old:Null<DatagramSocket> = __socket;
		__open(0, address, __serverTls != null);
		if (old != null) {
			old.__setReceiver(null);
			old.close();
		}
		for (c in __connections.copy()) {
			if (!c.isServer) {
				c.__useNextCid();
			}
			__flush(c);
		}
	}

	/** Closes every connection, letting each tell its peer, and the socket. **/
	public function close():Void {
		if (__closed) {
			return;
		}
		__closed = true;
		for (c in __connections.copy()) {
			c.close(0, "endpoint closed", true);
			__flush(c);
			__forget(c);
		}
		if (__socket != null) {
			__socket.__setReceiver(null);
			__socket.close();
			__socket = null;
		}
	}

	@:noCompletion private function __open(port:Int, address:String, server:Bool):Void {
		var socket:DatagramSocket = new DatagramSocket();
		#if nodejs
		socket.addEventListener(crossbyte.events.IOErrorEvent.IO_ERROR, (e) -> {
			if (socket.localPort == 0 && __socket == socket && onBindFailed != null) {
				onBindFailed(e.text);
			}
		});
		#end
		socket.bind(port, address);
		#if cpp
		__dontFragment = crossbyte._internal.net.NativeSocketAddress.dontFragment(@:privateAccess socket.__socket.__s);
		#else
		// Neither Node nor the JDK this runs on can set the DF bit: their
		// connections keep to 1200 bytes, which every path carries.
		__dontFragment = false;
		#end
		if (server && DatagramSocket.bufferSizeSupported) {
			socket.receiveBufferSize = RECEIVE_BUFFER;
		}
		socket.__setReceiver(this);
		socket.receive();
		__socket = socket;
	}

	// ------------------------------------------------------------- arrivals

	@:noCompletion public function __receiveDatagram(data:ByteArray, address:String, port:Int):Void {
		if (__closed) {
			return;
		}
		var length:Int = data.length;
		var bytes:Bytes = data;
		if (length == 0) {
			return;
		}
		var h:QuicPacketHeader = __header;
		if (!h.parse(bytes, 0, length, config.connectionIdLength)) {
			return;
		}
		var c:Null<QuicConnection> = __routeTo(bytes, h.dcidOffset, h.dcidLength);
		if (c != null) {
			__receive(c, bytes, length, haxe.Timer.stamp(), address, port);
			return;
		}
		if (!h.isLong) {
			// Perhaps a stateless reset of one of these: its connection ID is
			// random, so only its token says whose.
			for (c in __connections) {
				if (c.peerPort == port && c.peerAddress == address && c.__takeStatelessReset(bytes, 0, length, haxe.Timer.stamp())) {
					__flush(c);
					return;
				}
			}
			if (__serverTls != null) {
				__sendReset(bytes, h, length, address, port);
			}
			return;
		}
		if (__serverTls == null || !accepting) {
			return;
		}
		if (h.type == QuicPacketType.UNSUPPORTED_VERSION || config.versions.indexOf(h.version) < 0) {
			// Small datagrams are not answered: they could be a spoofed
			// address made to receive more than was sent.
			if (length >= QuicPacketHeader.MIN_INITIAL_DATAGRAM && h.type != QuicPacketType.VERSION_NEGOTIATION) {
				__sendVersions(bytes, h, address, port);
			}
			return;
		}
		if (h.type == QuicPacketType.INITIAL && length >= QuicPacketHeader.MIN_INITIAL_DATAGRAM) {
			__newConnection(bytes, h, length, address, port);
		}
	}

	@:noCompletion private function __newConnection(bytes:Bytes, h:QuicPacketHeader, length:Int, address:String, port:Int):Void {
		var dcid:Bytes = bytes.sub(h.dcidOffset, h.dcidLength);
		var scid:Bytes = bytes.sub(h.scidOffset, h.scidLength);
		var version:Int = h.version;
		var now:Float = haxe.Timer.stamp();
		var originalDcid:Null<Bytes> = null;
		if (h.tokenLength > 0) {
			originalDcid = __openToken(bytes.sub(h.tokenOffset, h.tokenLength), address, port, dcid, now);
			if (originalDcid == null) {
				// Not ours, or no longer good: the client can start again.
				return;
			}
		} else if (alwaysRetry || __handshaking >= retryAbove) {
			__sendRetry(version, dcid, scid, address, port, now);
			return;
		}
		var cid:Bytes = __freshCid();
		var c:QuicConnection = QuicConnection.server(config, __serverTls, version, dcid, scid, originalDcid, now, cid, __resetToken(cid));
		c.__setPeer(address, port);
		c.__handshaking = true;
		__handshaking++;
		__adopt(c, cid);
		// The client keeps sending to the connection ID it chose until it has ours.
		__route(dcid, c);
		c.onHandshake = () -> {
			__settleHandshake(c);
			__unroute(dcid, c);
			if (onConnection != null) {
				onConnection(c);
			}
		};
		__receive(c, bytes, length, now, address, port);
	}

	/** Hands a datagram to its connection, then sends what that gave it to send. **/
	@:noCompletion private function __receive(c:QuicConnection, bytes:Bytes, length:Int, now:Float, address:String, port:Int):Void {
		__busy = true;
		try {
			c.receive(bytes, 0, length, now, address, port);
		} catch (error:Dynamic) {
			__busy = false;
			__flush(c);
			__flushWoken();
			throw error;
		}
		__busy = false;
		__flush(c);
		__flushWoken();
	}

	@:noCompletion private function __adopt(c:QuicConnection, cid:Bytes):Void {
		c.__issuer = this;
		c.recovery.pool = __packets;
		c.pathMtuDiscovery = __dontFragment;
		c.onWake = () -> __wake(c);
		__connections.push(c);
		__route(cid, c);
		c.__onTimer = () -> __onTimer(c);
	}

	// ------------------------------------------------------------ routing

	/** A connection ID's hash: FNV-1a over its bytes. **/
	@:noCompletion private static function __hash(bytes:Bytes, offset:Int, length:Int):Int {
		var h:Int = 0x811c9dc5;
		for (i in 0...length) {
			h = h ^ bytes.get(offset + i);
			// h * 16777619, in shifts, so every target wraps alike.
			h = (h + (h << 1) + (h << 4) + (h << 7) + (h << 8) + (h << 24)) | 0;
		}
		return h;
	}

	@:noCompletion private function __routeTo(bytes:Bytes, offset:Int, length:Int):Null<QuicConnection> {
		var list:Null<Array<Route>> = __routes.get(__hash(bytes, offset, length));
		if (list == null) {
			return null;
		}
		for (r in list) {
			if (r.cid.length == length) {
				var same:Bool = true;
				for (i in 0...length) {
					if (r.cid.get(i) != bytes.get(offset + i)) {
						same = false;
						break;
					}
				}
				if (same) {
					return r.connection;
				}
			}
		}
		return null;
	}

	@:noCompletion private function __route(cid:Bytes, c:QuicConnection):Void {
		var key:Int = __hash(cid, 0, cid.length);
		var list:Null<Array<Route>> = __routes.get(key);
		if (list == null) {
			list = [];
			__routes.set(key, list);
		}
		list.push({cid: cid, connection: c});
	}

	@:noCompletion private function __unroute(cid:Bytes, c:QuicConnection):Void {
		var key:Int = __hash(cid, 0, cid.length);
		var list:Null<Array<Route>> = __routes.get(key);
		if (list == null) {
			return;
		}
		for (r in list) {
			if (r.connection == c && r.cid.compare(cid) == 0) {
				list.remove(r);
				break;
			}
		}
		if (list.length == 0) {
			__routes.remove(key);
		}
	}

	/** A connection ID of this endpoint's, not in use. **/
	@:noCompletion private function __freshCid():Bytes {
		var cid:Bytes;
		do {
			cid = __random(config.connectionIdLength);
		} while (__routeTo(cid, 0, cid.length) != null);
		return cid;
	}

	@:noCompletion public function issueCid(connection:QuicConnection):{cid:Bytes, token:Bytes} {
		var cid:Bytes = __freshCid();
		__route(cid, connection);
		return {cid: cid, token: __resetToken(cid)};
	}

	@:noCompletion public function retireCid(connection:QuicConnection, cid:Bytes):Void {
		__unroute(cid, connection);
	}

	// ------------------------------------------------------------- sending

	/** Sends everything `c` has to send, then sets its timer. **/
	@:noCompletion private function __flush(c:QuicConnection):Void {
		var out:Bytes = __out;
		for (_ in 0...10000) {
			var n:Int = c.send(out, haxe.Timer.stamp());
			if (n > 0) {
				__transmitFor(c, n);
			} else if (!__notifyWritable(c)) {
				// Nothing to send, and no one waiting for that to write more.
				break;
			}
		}
		if (c.isClosed) {
			__forget(c);
		} else {
			__arm(c);
		}
	}

	/** Tells `c`'s writers what has gone out; whether any was told. What they write waits for the flush under way. **/
	@:noCompletion private function __notifyWritable(c:QuicConnection):Bool {
		var busy:Bool = __busy;
		__busy = true;
		var told:Bool;
		try {
			told = @:privateAccess c.__notifyWritable();
		} catch (error:Dynamic) {
			__busy = busy;
			throw error;
		}
		__busy = busy;
		return told;
	}

	/**
		Sends the first `length` bytes of `__out` for `c`. Natively it goes
		with the rest of the pass's datagrams from this socket when the pass
		ends: on Linux many to a system call, and a run to one peer cut up by
		the kernel from one send (`DatagramSocket.__sendInPass`). The address
		is resolved once for the connection, not for each datagram.
	**/
	@:noCompletion private function __transmitFor(c:QuicConnection, length:Int):Void {
		#if cpp
		var address:Null<String> = c.sendAddress;
		var port:Int = c.sendPort;
		if (__socket != null && address != null) {
			if (c.__target == null || c.__targetPort != port || c.__targetAddress != address) {
				c.__target = __socket.__resolveTarget(address, port);
				c.__targetAddress = address;
				c.__targetPort = port;
			}
			if (c.__target != null) {
				__socket.__sendInPass(__out, 0, length, c.__target, this);
				return;
			}
		}
		#end
		__transmit(length, c.sendAddress, c.sendPort);
	}

	/** A datagram of the pass's batch could not go: lost, and QUIC sends what it carried again. **/
	@:noCompletion public function __datagramFailed(error:String):Void {}

	/** Sends the first `length` bytes of `__out` to `address` and `port`. **/
	@:noCompletion private function __transmit(length:Int, address:Null<String>, port:Int):Void {
		if (__socket == null || address == null) {
			return;
		}
		try {
			__socket.__send(__out, 0, length, address, port);
		} catch (_:Dynamic) {
			// A datagram that could not go is a lost one, and QUIC sends what
			// it carried again.
		}
	}

	/** Arms the timer for when `c` next wants `onTimeout`, if that has changed. **/
	@:noCompletion private function __arm(c:QuicConnection):Void {
		var at:Float = c.timeout();
		if (at == c.__timerAt && c.__timer >= 0) {
			return;
		}
		__disarm(c);
		if (at <= 0) {
			return;
		}
		c.__timerAt = at;
		var delay:Float = at - haxe.Timer.stamp();
		c.__timer = @:privateAccess __runtime.__timer.setTimeout(delay > 0 ? delay : 0.0, c.__onTimer);
	}

	@:noCompletion private function __disarm(c:QuicConnection):Void {
		if (c.__timer >= 0) {
			@:privateAccess __runtime.__timer.clear(c.__timer);
			c.__timer = -1;
		}
		c.__timerAt = 0.0;
	}

	@:noCompletion private function __onTimer(c:QuicConnection):Void {
		c.__timer = -1;
		var now:Float = haxe.Timer.stamp();
		if (c.__timerAt > now) {
			// The runtime's clock ran a hair ahead of the stamp's: wait it out.
			c.__timerAt = 0.0;
			__arm(c);
			return;
		}
		c.__timerAt = 0.0;
		__busy = true;
		try {
			c.onTimeout(now);
		} catch (error:Dynamic) {
			__busy = false;
			__flush(c);
			__flushWoken();
			throw error;
		}
		__busy = false;
		__flush(c);
		__flushWoken();
	}

	/**
		A connection has something to send. While this endpoint is handling an
		arrival or a timer it flushes when that is done; otherwise on the
		runtime's next turn, so a burst of writes goes out together.
	**/
	@:noCompletion private function __wake(c:QuicConnection):Void {
		if (__woken.indexOf(c) < 0) {
			__woken.push(c);
		}
		if (!__busy && __wakeTimer < 0) {
			__wakeTimer = @:privateAccess __runtime.__timer.setTimeout(0.0, () -> {
				__wakeTimer = -1;
				__flushWoken();
			});
		}
	}

	@:noCompletion private function __flushWoken():Void {
		if (__woken.length == 0) {
			return;
		}
		var list:Array<QuicConnection> = __woken.copy();
		__woken.resize(0);
		for (c in list) {
			if (!c.isClosed || __connections.indexOf(c) >= 0) {
				__flush(c);
			}
		}
	}

	/** Sends what `c` has to send now. **/
	public function flush(c:QuicConnection):Void {
		if (__connections.indexOf(c) >= 0) {
			__flush(c);
		}
	}

	@:noCompletion private function __settleHandshake(c:QuicConnection):Void {
		if (c.__handshaking) {
			c.__handshaking = false;
			__handshaking--;
		}
	}

	/** Lets a closed connection go: its timer, its routes, its place. **/
	@:noCompletion private function __forget(c:QuicConnection):Void {
		__disarm(c);
		__settleHandshake(c);
		__connections.remove(c);
		for (i in c.__issued) {
			__unroute(i.cid, c);
		}
		if (c.isServer) {
			__unroute(@:privateAccess c.__initialDcid, c);
		}
	}

	// ----------------------------------------------- answers without state

	@:noCompletion private function __sendVersions(bytes:Bytes, h:QuicPacketHeader, address:String, port:Int):Void {
		var w:QuicWriter = new QuicWriter(__out, 0, 1500);
		// The client's IDs swapped, and the versions, with one no one speaks
		// to keep clients honest (RFC 9000 §6.3).
		var versions:Array<Int> = config.versions.concat([0x0a1a2a3a]);
		QuicPacketHeader.writeVersionNegotiation(w, bytes, h.scidOffset, h.scidLength, bytes, h.dcidOffset, h.dcidLength, versions, Std.random(128));
		if (!w.failed) {
			__transmit(w.position, address, port);
		}
	}

	@:noCompletion private function __sendRetry(version:Int, odcid:Bytes, clientCid:Bytes, address:String, port:Int, now:Float):Void {
		var newCid:Bytes = __freshCid();
		var token:Bytes = __makeToken(address, port, odcid, newCid, now);
		var w:QuicWriter = new QuicWriter(__out, 0, 1500);
		QuicRetry.write(w, version, clientCid, 0, clientCid.length, newCid, 0, newCid.length, token, 0, token.length, odcid, 0, odcid.length,
			Std.random(16));
		if (!w.failed) {
			__transmit(w.position, address, port);
		}
	}

	/** A Retry token: the original connection ID and the time, then an HMAC over them, the address and the connection ID given. **/
	@:noCompletion private function __makeToken(address:String, port:Int, odcid:Bytes, newCid:Bytes, now:Float):Bytes {
		var body:Bytes = Bytes.alloc(1 + odcid.length + 8);
		body.set(0, odcid.length);
		body.blit(1, odcid, 0, odcid.length);
		body.setDouble(1 + odcid.length, now);
		var mac:Bytes = __tokenMac(body, address, port, newCid);
		var token:Bytes = Bytes.alloc(body.length + 16);
		token.blit(0, body, 0, body.length);
		token.blit(body.length, mac, 0, 16);
		return token;
	}

	/** The original connection ID a token carries, if it is this endpoint's, fresh, and for this address and connection ID; null otherwise. **/
	@:noCompletion private function __openToken(token:Bytes, address:String, port:Int, dcid:Bytes, now:Float):Null<Bytes> {
		var length:Int = token.length;
		if (length < 1 + 8 + 8 + 16) {
			return null;
		}
		var odcidLength:Int = token.get(0);
		if (length != 1 + odcidLength + 8 + 16) {
			return null;
		}
		var body:Bytes = token.sub(0, length - 16);
		var mac:Bytes = __tokenMac(body, address, port, dcid);
		var difference:Int = 0;
		for (i in 0...16) {
			difference |= mac.get(i) ^ token.get(length - 16 + i);
		}
		if (difference != 0) {
			return null;
		}
		var made:Float = body.getDouble(1 + odcidLength);
		if (now < made || now - made > TOKEN_LIFETIME) {
			return null;
		}
		return body.sub(1, odcidLength);
	}

	@:noCompletion private function __tokenMac(body:Bytes, address:String, port:Int, cid:Bytes):Bytes {
		var where:Bytes = Bytes.ofString(address + "|" + port);
		var all:Bytes = Bytes.alloc(body.length + 1 + cid.length + where.length);
		all.blit(0, body, 0, body.length);
		all.set(body.length, cid.length);
		all.blit(body.length + 1, cid, 0, cid.length);
		all.blit(body.length + 1 + cid.length, where, 0, where.length);
		return QuicCrypto.hmac(SHA256, __tokenKey, all);
	}

	/** The stateless reset token for a connection ID: the first 16 bytes of its HMAC under the reset key. **/
	@:noCompletion private function __resetToken(cid:Bytes):Bytes {
		return QuicCrypto.hmac(SHA256, __resetKey, cid).sub(0, 16);
	}

	/** Answers a packet for a connection this endpoint does not have: a stateless reset (RFC 9000 §10.3). **/
	@:noCompletion private function __sendReset(bytes:Bytes, h:QuicPacketHeader, length:Int, address:String, port:Int):Void {
		// Shorter than what it answers, so two endpoints cannot reset each
		// other forever.
		var size:Int = length > RESET_LENGTH ? RESET_LENGTH : length - 1;
		if (size < 21) {
			return;
		}
		var second:Int = Std.int(haxe.Timer.stamp());
		if (second != __resetSecond) {
			__resetSecond = second;
			__resetsSent = 0;
		}
		if (++__resetsSent > RESETS_PER_SECOND) {
			return;
		}
		var token:Bytes = __resetToken(bytes.sub(h.dcidOffset, h.dcidLength));
		var filler:Bytes = __random(size - 16);
		var out:Bytes = __out;
		out.blit(0, filler, 0, size - 16);
		// A short header's form: the fixed bit set, the rest random.
		out.set(0, 0x40 | (filler.get(0) & 0x3f));
		out.blit(size - 16, token, 0, 16);
		__transmit(size, address, port);
	}

	@:noCompletion private static function __random(length:Int):Bytes {
		var random:Bytes = crossbyte.crypto.SecureRandom.getSecureRandomBytes(length);
		var out:Bytes = Bytes.alloc(length);
		out.blit(0, random, 0, length);
		return out;
	}
}

private typedef Route = {
	var cid:Bytes;
	var connection:QuicConnection;
}
#end
