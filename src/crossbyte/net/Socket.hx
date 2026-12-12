package crossbyte.net;

import haxe.ds.StringMap;
import haxe.ds.IntMap;
import crossbyte.core.CrossByte;
import crossbyte.events.TickEvent;
#if nodejs
import js.node.net.Socket as NodeSocket;
import js.node.net.Socket.SocketEvent;
import js.lib.Uint8Array;
#end
#if (js && !nodejs)
import js.Browser;
import js.lib.ArrayBuffer;
import js.html.WebSocket;
#elseif nodejs
#end
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
#if target.threaded
import sys.thread.Tls;
#end
import haxe.io.Eof;
import haxe.io.Error;
import haxe.Serializer;
import haxe.Timer;
import haxe.Unserializer;
import crossbyte._internal.socket.IPollableSocket;
#if cpp
import crossbyte._internal.socket.AlpnSocket;
#end
import crossbyte.net._internal.RuntimeHandOff;
import crossbyte.errors.ArgumentError;
import crossbyte.errors.IllegalOperationError;
import crossbyte.errors.IOError;
import crossbyte.errors.RangeError;
import crossbyte.errors.SecurityError;
import crossbyte.events.Event;
import crossbyte.events.EventDispatcher;
import crossbyte.events.IOErrorEvent;
import crossbyte.events.OutputProgressEvent;
import crossbyte.events.ProgressEvent;
import crossbyte.events._internal.Arrivals;
import crossbyte.io.ByteArray;
import crossbyte.io.Endian;
import crossbyte.io.IDataInput;
import crossbyte.io.IDataOutput;
#if sys
#if !js
import sys.net.Host;
import sys.net.Socket as SysSocket;
#end
#end

/**
	High-level TCP socket with binary read/write helpers, event dispatch, and
	CrossByte runtime integration.

	What a connection dispatches, once each where it says so:

	- `connect` once it is up (and, for a `secure` one, its TLS handshake
	  done).
	- `ioError` for a connect that failed (refused, a name that does not
	  resolve, a handshake that failed, or not made within `connectTimeout`,
	  whose event's `errorId` is then `IOErrorEvent.TIMEOUT_ERROR_ID`), and
	  nothing after it, since no connection came up: no `close` follows.
	  Once connected, for a write that failed; the connection's `close`
	  follows.
	- `close` once, when a connection that came up ends, whichever end ended
	  it (`close()` included), after any data that arrived with the end.
	- `peerClose` when the peer stops sending and `peerShutdownPolicy` is
	  `HALF_OPEN`.
@event close    Dispatched once when a connection that came up ends, from either end.
@event connect  Dispatched when the connection is up.
@event ioError  Dispatched when a connect fails, or a write on a connection fails.
**/
#if !debug
@:fileXml('tags="haxe,release"')
@:noDebug
#end
class Socket extends EventDispatcher implements IDataInput implements IDataOutput implements IPollableSocket implements crossbyte._internal.socket.InputPauseCheck implements crossbyte._internal.socket.QuietRelease #if nodejs implements crossbyte.core._internal.PassFlush #end {
	/**
		A slot for whatever the application wants this connection to carry.

		Untouched by the framework, and it goes when the connection does.
		Without one, an application holding per-connection state (a session,
		a player, a room membership) keeps a `Map` beside the connection and
		has to remember to remove the entry on close. Forgetting is not
		noisy: the connection is gone, the traffic stops, and the entry stays
		until the process does.

		Typed as `Any` rather than `Dynamic` so reading it back needs an
		explicit cast, and a wrong one is a compile error rather than a field
		access on whatever happened to be there.

		```haxe
		// Given connection:crossbyte.net.Socket.
		connection.userData = new Map<String, Int>();
		var scores:Map<String, Int> = cast connection.userData;
		```
	**/
	public var userData:Any = null;

	/**
		The number of bytes of data available for reading in the input buffer.
		Your code must access `bytesAvailable` to ensure that sufficient data
		is available before trying to read it with one of the `read` methods.
	**/
	public var bytesAvailable(get, never):Int;

	/**
		Indicates the number of bytes remaining in the write buffer.
		Use this property in combination with with the OutputProgressEvent. An
		OutputProgressEvent is thrown whenever data is written from the write buffer to
		the network. In the event handler, you can check bytesPending to see how much data
		is still left in the buffer waiting to be written. When bytesPending returns 0, it
		means that all the data has been transferred from the write buffer to the network,
		and it is safe to do things like remove event handlers, null out socket
		references, start the next upload in a queue, etc.
	**/
	public var bytesPending(get, never):Int;

	/**
		Indicates whether this Socket object is currently connected. A call to
		this property returns a value of `true` if the socket is currently
		connected, or `false` otherwise.
	**/
	public var connected(get, never):Bool;

	/**
		Indicates the byte order for the data. Possible values are constants
		from the crossbyte.io.Endian class, `Endian.BIG_ENDIAN` or
		`Endian.LITTLE_ENDIAN`.

		`ByteArray.defaultEndian` when the socket is made, as every CrossByte
		socket's is (little-endian unless the application changed it), so a
		number written into a new ByteArray at one end reads back as itself at
		the other. Set `Endian.BIG_ENDIAN` for a protocol in network byte order.
		@default ByteArray.defaultEndian
	**/
	public var endian(get, set):Endian;

	/**
	 * The IP address this socket is bound to on the local machine: null until
	 * it has one: before `connect()`, after `close()`, and on the jvm, hl
	 * and neko while a connect is still under way.
	**/
	public var localAddress(get, never):String;

	/**
		The port this socket is bound to on the local machine; 0 until it has
		one, as for `localAddress`.
	 */
	public var localPort(get, never):Int;

	/**
		Which serialization format `readObject` and `writeObject` use, a
		constant from `ObjectEncoding`: `ObjectEncoding.DEFAULT` (HXSF) when
		the socket is made, accepted ones included. `JSON` is always
		available too; `AMF0` and `AMF3` only on a build with `-lib format`.
	**/
	public var objectEncoding:ObjectEncoding;

	/**
		The IP address of the remote machine to which this socket is connected.

		You can use this property to determine the IP address of a client socket 
		dispatched in a ServerSocketConnectEvent by a ServerSocket object.

		Null while the socket is not connected: before `connect()` has
		finished, and after `close()`.
	 */
	public var remoteAddress(get, never):String;

	/**
		The port on the remote machine to which this socket is connected.

		You can use this property to determine the port number of a client socket 
		dispatched in a ServerSocketConnectEvent by a ServerSocket object.

		0 while the socket is not connected, as for `remoteAddress`.
	 */
	public var remotePort(get, never):Int;

	/**
		The application protocol this connection negotiated over TLS, such as
		`"h2"` or `"http/1.1"`, or `null` when none was negotiated.

		Read this on the socket carried by a `ServerSocketConnectEvent` to see
		what a client agreed to during the handshake. It is `null` on a plain
		TCP connection, before the handshake completes, when the server never
		called `ServerSocket.setAlpn()`, and on targets where
		`ServerSocket.alpnSupported` is `false`.
	**/
	public var alpnProtocol(get, never):Null<String>;

	public var registryClosed(get, never):Bool;

	/**
		Whether this connection runs over TLS.

		Set it before `connect()` to connect over TLS: once TCP is up the
		client handshakes, and `connect` is dispatched when the handshake has
		finished, within `connectTimeout`, which counts it with the connect. The
		server's certificate is checked against the host given to
		`connect()`, see `verifyCert` and `certAuthority`, and a host name
		goes to the server as SNI. A handshake that fails, a certificate
		refused among the ways, is an `ioError`, as a refused connection is.

		On a `WebSocket` it dials `wss://` rather than `ws://`. In a browser a
		socket always uses `wss://` on a page served over HTTPS, since the
		page may not open anything less. On a socket a `ServerSocket`
		accepted, it says whether the listener terminated TLS for it.

		On eval the handshake holds the runtime's thread until it is done,
		as eval's connect already does: its sockets cannot be made
		non-blocking, so a server on the same runtime cannot answer it.
	**/
	public var secure:Bool;

	#if !(js && !nodejs)
	/**
		Whether a secure connection checks the server's certificate: that it
		chains to an authority this client trusts, and that it names the host
		being connected to. For a `Socket` with `secure` set, and for a
		`wss://` `WebSocket`.

		On by default. Turn it off only for a development server presenting a
		self-signed certificate, and prefer `certAuthority` even then. With
		verification off the traffic is still encrypted, but anyone able to
		sit between the two ends can present a certificate of their own and
		read all of it.

		Read when `connect()` is called.
	**/
	public var verifyCert:Bool = true;

	// Not in the macro context, where Socket is typed too: a Certificate is
	// the jvm's own there, and naming it pulls in java.nio, which a macro
	// cannot reach.
	#if !macro
	/**
		The authority this client trusts, in place of the system's, for a
		secure connection.

		Set it to a private CA's certificate, or to a server's own self-signed
		certificate, to verify a server the system's trust store does not know
		without turning verification off. `null`, the default, trusts the
		system's store.

		Read when `connect()` is called.
	**/
	public var certAuthority:Certificate = null;

	// The certificate this client presents, and its key; see setCertificate.
	@:noCompletion private var __certificate:Null<Certificate> = null;
	@:noCompletion private var __key:Null<Key> = null;

	/**
		The certificate this client presents to a server that asks for one,
		and its private key: mutual TLS, to a server that requires a client
		certificate (`ServerSocket.requireClientCertificate`). Both, or
		neither: `null` for both presents nothing again. For a `Socket` with
		`secure` set, and for a `wss://` `WebSocket`; read when `connect()` is
		called. Natively, on the jvm and on Node.

		```haxe
		// Given hostCertificate:crossbyte.net.Certificate, hostKey:crossbyte.net.Key, clusterAuthority:crossbyte.net.Certificate.
		var socket = new crossbyte.net.Socket();
		socket.secure = true;
		socket.certAuthority = clusterAuthority;
		socket.setCertificate(hostCertificate, hostKey);
		socket.connect("hub.internal", 7000);
		```

		@throws crossbyte.errors.ArgumentError When one is given without the
			other.
	**/
	public function setCertificate(certificate:Null<Certificate>, key:Null<Key>):Void {
		if ((certificate == null) != (key == null)) {
			throw new ArgumentError("A client certificate needs its key, and a key its certificate.");
		}
		__certificate = certificate;
		__key = key;
	}

	/**
		The certificate the peer presented in the TLS handshake: on a client,
		the server's; on a socket a secure `ServerSocket` accepted, the
		client's, which it presents only when the server asked for one
		(`requireClientCertificate`). `null` on a plain connection, before the
		handshake has finished, for a peer that presented none, and on
		targets whose TLS gives no access to it (HashLink, Neko, the
		interpreter); natively, on the jvm and on Node it is read from the
		connection. Its `commonName` and `der` say who the peer is:

		```haxe
		// Given socket:crossbyte.net.Socket.
		var peer = socket.peerCertificate;
		var host:Null<String> = peer == null ? null : peer.commonName;
		```
	**/
	public var peerCertificate(get, never):Null<Certificate>;

	@:noCompletion private function get_peerCertificate():Null<Certificate> {
		return secure ? __peerCertificateOf(__socket) : null;
	}

	/** The certificate the peer of `socket`, a TLS socket of this target's, presented, or null. **/
	@:noCompletion private static function __peerCertificateOf(socket:Dynamic):Null<Certificate> {
		if (socket == null) {
			return null;
		}
		try {
			#if cpp
			if (!Std.isOfType(socket, sys.ssl.Socket)) {
				return null;
			}
			var context:Dynamic = @:privateAccess (cast socket : sys.ssl.Socket).ssl;
			var der:Null<Array<cpp.UInt8>> = crossbyte._internal.http.NativeTlsPeer.der(context);
			return der == null ? null : @:privateAccess Certificate.__fromDer(Bytes.ofData(der));
			#elseif (java || jvm)
			if (!Std.isOfType(socket, crossbyte._internal.socket._jvm.JvmSsl.JvmSslSocket)) {
				return null;
			}
			var certificate = (cast socket : crossbyte._internal.socket._jvm.JvmSsl.JvmSslSocket).peerCertificate();
			return certificate == null ? null : @:privateAccess Certificate.__fromDer(Bytes.ofData(certificate.native.getEncoded()));
			#elseif nodejs
			if (socket.getPeerCertificate == null) {
				return null;
			}
			var peer:Dynamic = socket.getPeerCertificate(false);
			var raw:Dynamic = peer == null ? null : peer.raw;
			if (raw == null) {
				return null;
			}
			var buffer:js.node.Buffer = raw;
			return @:privateAccess Certificate.__fromDer(Bytes.ofData(buffer.buffer.slice(buffer.byteOffset, buffer.byteOffset + buffer.byteLength)));
			#else
			return null;
			#end
		} catch (_:Dynamic) {
			return null;
		}
	}
	#end
	#end

	/**
		How long, in seconds, a connect may take before it fails with an
		`ioError` whose `errorId` is `IOErrorEvent.TIMEOUT_ERROR_ID`: 20
		unless set.

		0 means no deadline: the connect is waited on for as long as the
		system keeps trying, on every target.

		It counts a secure connection's TLS handshake, and a name's lookup,
		with the connect. Read when `connect()` is called. Not kept in a
		browser, whose WebSocket has its own.
	**/
	public var connectTimeout:Float;

	/**
		Maximum bytes allowed to accumulate in the outgoing buffer, or `0`
		for no limit.

		Writes are buffered until the operating system accepts them, so a
		peer that stops reading (a stalled phone, a half-open connection,
		a deliberately slow client) makes that buffer grow without bound.
		On a server fanning out to many connections, one such peer can
		exhaust process memory.

		Setting a limit bounds that exposure. When the buffer exceeds it
		after a flush, `outputOverflowPolicy` decides what happens.

		Defaults to `0`, no limit. Servers should
		set a limit sized to the largest message they legitimately send,
		with headroom: a few megabytes suits most protocols.

		A property rather than a plain field so subclasses that do not use
		this buffer can redirect it to the one they do use, instead of
		silently accepting a limit that never applies.
	**/
	public var maxOutputBufferSize(get, set):Int;

	@:noCompletion private var __maxOutputBufferSize:Int = 0;

	@:noCompletion private function get_maxOutputBufferSize():Int {
		return __maxOutputBufferSize;
	}

	@:noCompletion private function set_maxOutputBufferSize(value:Int):Int {
		return __maxOutputBufferSize = value;
	}

	/**
		What to do when the outgoing buffer exceeds `maxOutputBufferSize`.

		Defaults to `CLOSE`, which is what a server wants for a slow
		consumer: the connection is dropped and its memory reclaimed
		without every call site having to handle an error.
	**/
	public var outputOverflowPolicy:OutputOverflowPolicy = CLOSE;

	/**
		The most bytes this socket holds that have arrived and that the
		application has not read (`bytesAvailable`), before
		`inputOverflowPolicy` decides what happens: by default it stops
		reading until the application has read below this, and the peer is
		held back by TCP's own window. `0` or less holds any amount.

		`DEFAULT_MAX_INPUT_BUFFER_SIZE`, 16 MiB, by default: twice the largest
		message any of CrossByte's transports takes as it comes (8 MiB, an
		RPC frame or a reliable UDP message), so an application waiting for
		a whole one is never held short. Without one, a peer sending to a
		connection whose application reads a message a tick made a server
		hold 664 MB in a second. HTTP, WebSocket, RPC and
		`NetConnection` read what arrives as it arrives, and never reach it.

		Size it to the largest message the application waits for whole
		before reading any, with room to spare: a game server that reads a
		message a tick sets a few of its messages. What a peer can make this
		socket hold is this, plus the system's receive buffer
		(`receiveBufferSize`) beyond it.

		A secure socket reads a whole TLS record at a time once it reads at
		all, so it may pass the limit by up to one record, 16 KB; on Node by
		up to one of Node's reads, 64 KB. In a browser, whose WebSocket
		cannot be told to stop, a message past the limit closes the
		connection whatever `inputOverflowPolicy` says. A `WebSocket` frames
		its own input and is bounded by its `maxMessageSize` instead, and
		does not read this.
	**/
	public var maxInputBufferSize:Int = DEFAULT_MAX_INPUT_BUFFER_SIZE;

	/** The default `maxInputBufferSize`: 16 MiB. **/
	public static inline var DEFAULT_MAX_INPUT_BUFFER_SIZE:Int = 16 * 1024 * 1024;

	/**
		What happens when what this socket holds unread reaches
		`maxInputBufferSize`: `PAUSE`, the default, stops reading until the
		application has read below it, and the peer waits on TCP's window:
		nothing lost, nothing more held; `CLOSE` closes the connection, with
		an `ioError` saying why, as soon as a byte arrives past it. See
		`InputOverflowPolicy` for when each fits.
	**/
	public var inputOverflowPolicy:InputOverflowPolicy = PAUSE;

	// Whether reading has stopped at maxInputBufferSize, waiting for the
	// application to read; see __pauseInput.
	@:noCompletion private var __inputPaused:Bool = false;
	// Whether its owner has stopped its reading, whatever it holds; see
	// __holdInput.
	@:noCompletion private var __inputHeld:Bool = false;
	// Whether the registry (on Node the tick) is asking it about a pause, so
	// a pause that comes and goes between two askings is asked about once.
	@:noCompletion private var __inputWatched:Bool = false;
	// The server that counted this connection against its maxConnections,
	// told once as it closes; null for one no server counts.
	@:noCompletion private var __openCounter:crossbyte._internal.socket.OpenCounter = null;
	// The count of its address's connections a server holds this one in,
	// for its maxConnectionsPerAddress, let go of as it closes; null for one
	// no such limit counts.
	@:noCompletion private var __addressHold:crossbyte._internal.websocket.AddressHold = null;
	// Whether the registry asks this socket, every few seconds, whether it
	// has been quiet; and whether it has read or written since it was last
	// asked. See __releaseIfQuiet.
	@:noCompletion private var __holdingStorage:Bool = false;
	@:noCompletion private var __touched:Bool = false;
	#if nodejs
	// The tick a paused Node socket is asked on, made once.
	@:noCompletion private var __inputPauseTick:TickEvent->Void = null;
	#end

	/**
		Whether `receiveBufferSize` and `sendBufferSize` reach the operating
		system here: natively and on the jvm. Node gives a TCP socket no way
		to size them, and the interpreter, HashLink and Neko none to ask; a
		page's connection is a WebSocket the browser holds.
	**/
	public static var bufferSizeSupported(default, null):Bool = #if (cpp || java || jvm) true #else false #end;

	/**
		How many bytes arriving for this connection the operating system holds
		until the application reads them (`SO_RCVBUF`), which sets the window
		TCP offers the peer: once it is full, the peer stops sending. `0`
		until one is asked for, when the system's own applies: Linux starts
		at 128 KB and grows it as the connection is used, to 6 MB by default
		(`net.ipv4.tcp_rmem`); Windows grows its window the same way.

		Asking for a size fixes it, and turns the system's growing off for
		this socket. That bounds what a peer can make the kernel hold for the
		connection while the application is not reading (the memory of a
		server with many connections lies mostly here, outside the heap)
		and how far ahead of the reader it can send. Smaller is cheaper and
		slower over a long path: a connection moves at most one buffer per
		round trip.

		Set it before `connect()`: the window a connection starts with is
		agreed as it connects, and a receive buffer asked for afterwards
		changes what is held but not the window's scale. The size is asked
		for again once the connection is up, since macOS sizes a connecting
		socket's buffers from its route over what was asked. A socket a
		`ServerSocket` accepted takes its server's `receiveBufferSize`.

		What is granted may not be what was asked. Linux keeps twice what is
		asked, counting its own bookkeeping, and reports that; every system
		rounds and caps it (Linux at `net.core.rmem_max`). Read it once
		connected to know: before then it reads what was asked.

		@throws RangeError If set below 1.
		@throws IOError If the system refuses it.
		@throws IllegalOperationError Where `bufferSizeSupported` is false.
	**/
	public var receiveBufferSize(get, set):Int;

	/**
		How many bytes written to this connection the operating system holds
		until the peer has acknowledged them (`SO_SNDBUF`). What the system
		will not hold waits in this socket's own output buffer (see
		`bytesPending` and `maxOutputBufferSize`), so a smaller one moves the
		backlog of a slow peer from the kernel to where the application can
		see and bound it. `0` until one is asked for, when the system's own
		applies: Linux starts at 16 KB and grows it to 4 MB
		(`net.ipv4.tcp_wmem`); Windows grows it with the connection's
		bandwidth.

		As `receiveBufferSize`, set it before `connect()`, read it back to
		know what was granted, and a socket a `ServerSocket` accepted takes
		its server's.

		@throws RangeError If set below 1.
		@throws IOError If the system refuses it.
		@throws IllegalOperationError Where `bufferSizeSupported` is false.
	**/
	public var sendBufferSize(get, set):Int;

	// The buffer sizes asked for, 0 for none: applied to each socket this
	// one makes, as it makes it.
	@:noCompletion private var __receiveBufferRequest:Int = 0;
	@:noCompletion private var __sendBufferRequest:Int = 0;

	@:noCompletion private function get_receiveBufferSize():Int {
		return __bufferSize(true);
	}

	@:noCompletion private function set_receiveBufferSize(value:Int):Int {
		__setBufferSize(true, value);
		return value;
	}

	@:noCompletion private function get_sendBufferSize():Int {
		return __bufferSize(false);
	}

	@:noCompletion private function set_sendBufferSize(value:Int):Int {
		__setBufferSize(false, value);
		return value;
	}

	@:noCompletion private function __bufferSize(receive:Bool):Int {
		#if ((cpp || java || jvm) && !macro)
		if (__socket != null) {
			var size:Int = @:privateAccess __socket.__grantedBufferSize(receive);
			if (size > 0) {
				return size;
			}
		}
		#end
		return receive ? __receiveBufferRequest : __sendBufferRequest;
	}

	@:noCompletion private function __setBufferSize(receive:Bool, value:Int):Void {
		if (value < 1) {
			throw new RangeError('A socket buffer holds at least one byte, not $value.');
		}
		var which:String = receive ? "receive" : "send";
		#if ((cpp || java || jvm) && !macro)
		if (receive) {
			__receiveBufferRequest = value;
		} else {
			__sendBufferRequest = value;
		}
		if (__socket != null && !@:privateAccess __socket.__askBufferSize(receive, value)) {
			throw new IOError('The system refused a $which buffer of $value bytes.');
		}
		#else
		throw new IllegalOperationError('This target cannot size a TCP socket\'s $which buffer: check Socket.bufferSizeSupported.');
		#end
	}

	#if ((cpp || java || jvm) && !macro)
	/**
		Gives `socket`, just made for this connection, the buffer sizes asked
		for. Quiet about a refusal: the request was taken when it was made,
		and reading the size says what was granted.
	**/
	@:noCompletion private function __applyBufferRequests(socket:SysSocket):Void {
		if (__receiveBufferRequest > 0) {
			@:privateAccess socket.__askBufferSize(true, __receiveBufferRequest);
		}
		if (__sendBufferRequest > 0) {
			@:privateAccess socket.__askBufferSize(false, __sendBufferRequest);
		}
	}
	#end

	/**
		What happens when the peer stops sending: see `PeerShutdownPolicy`.

		Defaults to `CLOSE`. Set
		`HALF_OPEN` for a protocol where a half-close marks the end of a
		request rather than the end of the conversation, and read the hazard
		on that value first: a departed peer is indistinguishable from a
		half-closed one, so `HALF_OPEN` needs a bound of your own.

		Not consulted by a `WebSocket`, which has no half-close: a peer's FIN
		ends its session, as 1006.
	**/
	public var peerShutdownPolicy:PeerShutdownPolicy = CLOSE;

	/**
		Whether the peer has stopped sending.

		Set when a read ends in `Eof`, under either policy, so that a consumer
		on `CLOSE` can still tell a graceful end from an error one. Once set,
		nothing further will arrive and the socket stops attempting reads.

		It does **not** mean the peer is still listening. A peer that shut only
		its write side and a peer that vanished both land here; see
		`PeerShutdownPolicy.HALF_OPEN`.
	**/
	public var peerShutdown(get, never):Bool;

	/**
		Bytes currently waiting to be written to the operating system.

		A value that keeps climbing across flushes means the peer is not
		draining as fast as this side is producing. Useful as a metrics
		gauge and as a signal to stop enqueueing more work.
	**/
	public var outputBufferLength(get, never):Int;

	@:noCompletion private function get_outputBufferLength():Int {
		var buffered:Int = __output == null ? 0 : __output.length - __outputSent;

		#if nodejs
		// Node takes every write whole and queues what the kernel will not,
		// so this side's buffer is empty after each flush and the backlog is
		// Node's, counted here too: counting only ours would read 0 for a
		// peer that had stopped reading with megabytes queued, and
		// maxOutputBufferSize, measured against this, could never be reached
		// on Node.
		if (__socket != null) {
			buffered += __socket.writableLength;
		}
		#elseif (js && !nodejs)
		// The same in a page, whose WebSocket queues what the network has not
		// taken yet and reports it as bufferedAmount.
		if (__socket != null) {
			buffered += __socket.bufferedAmount;
		}
		#end

		return buffered;
	}

	/**
		Invoked after a queued flush attempt, for a writer that produces its
		body incrementally instead of all at once.

		A writer that hands the socket a whole response has nothing to wait
		for, but one that streams needs to know when to offer the next
		piece, and polling for that on a timer couples the transfer's pace
		to the clock rather than to the peer. Every write queues the socket
		on the registry's writable queue, which the runtime drains each
		pass, so this fires whether the flush completed or blocked, and
		only for sockets with something in flight.

		Set it to `null` when the transfer ends. The callback runs inside
		the registry's drain, so it must not close this socket's registry
		registration out from under the loop; closing the socket is fine.

		On Node it runs after each pass's flush, and from the tick while it is
		set: the one thing a Node socket is ticked for.
	**/
	@:noCompletion public var __onWritableDrain(default, set):Void->Void;

	@:noCompletion private function set___onWritableDrain(value:Void->Void):Void->Void {
		__onWritableDrain = value;
		#if nodejs
		__syncNodeTick();
		#end
		return value;
	}

	#if nodejs
	// The runtime this socket's writes are flushed by; whether a flush is
	// already asked for this pass; and whether it is being ticked.
	@:noCompletion private var __nodeRuntime:CrossByte = null;
	@:noCompletion private var __flushQueued:Bool = false;
	@:noCompletion private var __ticking:Bool = false;
	// The timer that ends a connect still not open at `connectTimeout`; see
	// __armNodeConnectDeadline.
	@:noCompletion private var __nodeConnectDeadline:Dynamic = null;
	#end

	/**
	 * Bytes handed to one `readBytes` call: 64 KB rather than 4 KB, which
	 * would cost a syscall every 4 KB, a megabyte in 256 reads where this
	 * takes 16.
	 */
	@:noCompletion private static inline var READ_CHUNK:Int = 64 * 1024;

	/**
	 * What one readable socket may take in one pass: sixteen full reads, as
	 * Netty's sixteen reads a wakeup and libuv's thirty-two. Whatever is left
	 * is still in the kernel, which reports the socket readable again on the
	 * next pass.
	 *
	 * The loop read for as long as reads came back full, which a peer
	 * sending faster than the server copies keeps them doing: one uploader
	 * over loopback held the runtime inside its socket, with no timer run
	 * and no other socket read, while its unread backlog grew to 365 MB.
	 */
	@:noCompletion private static inline var READ_BUDGET:Int = 16 * READ_CHUNK;

	/**
	 * The most plaintext one TLS record carries (RFC 8446 5.1, and mbedTLS's
	 * input buffer). A TLS read returns one record at most, so one that
	 * returned this much was cut off by the record, not by the end of what
	 * had arrived, and is read on from as a full plain read is.
	 */
	@:noCompletion private static inline var TLS_RECORD:Int = 16 * 1024;

	/**
	 * Consumed bytes tolerated at the front of `__input` before the unread
	 * tail is moved down, and not before they are a quarter of its storage.
	 * Compacting on every arrival costs a copy of the whole unread backlog
	 * each time, so a consumer that reads slower than the peer writes would
	 * pay for its backlog again on every event: 50x the arriving bytes after
	 * 200 events, and rising, because the cost is quadratic in the number of
	 * arrivals. Waiting for a quarter moves at most three bytes for each one
	 * read, however large the backlog: a fixed 64 KB alone would move the
	 * whole of an 8 MB backlog for every 64 KB read.
	 */
	@:noCompletion private static inline var INPUT_COMPACT_THRESHOLD:Int = 64 * 1024;
	@:noCompletion private static inline var OUTPUT_COMPACT_THRESHOLD:Int = 64 * 1024;

	/**
	 * Storage past which a buffer lets go as soon as it empties, rather than
	 * once the connection has gone quiet: what a large message made it grow
	 * to is not kept for the small ones that follow. Its storage goes to its
	 * runtime's `StoragePool` natively and on the jvm, which the next buffer
	 * to grow that far takes it from. Below it the storage is
	 * kept while the connection is busy, so a message read or written
	 * allocates nothing, and let go of once it has been quiet for a sweep of
	 * its registry (see `__releaseIfQuiet`).
	 */
	@:noCompletion private static inline var KEEP_WHILE_BUSY:Int = 64 * 1024;

	/**
	 * One read buffer per thread rather than one per socket.
	 *
	 * It holds bytes only between a `readBytes` and the append that follows
	 * it, and nothing is dispatched in between, so no listener can re-enter
	 * and find it changed underneath. Sharing it is what makes a large buffer
	 * affordable: per socket, 64 KB across the default 256 connections would
	 * be 16 MB of idle buffer, where one shared buffer is 64 KB no matter how
	 * many connections a thread carries.
	 */
	#if target.threaded
	@:noCompletion private static final __readScratch:Tls<Bytes> = new Tls();
	#else
	@:noCompletion private static var __readScratch:Bytes;
	#end

	/**
	 * Drops bytes already read out of `__input`, so appending does not grow
	 * the buffer past what is still unread.
	 *
	 * A fully drained buffer (the common case, since most protocols consume
	 * what they are given) resets in constant time. Otherwise the tail is
	 * moved only once the consumed prefix is worth the move, which is what
	 * turns compaction from a per-arrival cost into an amortised one.
	 */
	@:noCompletion private function __compactInput():Void {
		var consumed:Int = __input.position;

		if (consumed == 0) {
			return;
		}

		if (consumed >= __input.length) {
			if (@:privateAccess (__input : ByteArrayData).__length > KEEP_WHILE_BUSY) {
				#if ((cpp || jvm) && !macro)
				if (__cbInstance != null) {
					// Its storage back to the runtime's pool for the next burst,
					// and 64 KB of the pool's for this one's, as output does.
					var pool:crossbyte._internal.socket.StoragePool = __cbInstance.__storagePool();
					var held:Int = __input.length;
					__inputHint = held > __inputPeak ? held : __inputPeak;
					__inputPeak = 0;
					__input.clear();
					pool.give((__input : ByteArrayData).__adoptStorage(pool.take(KEEP_WHILE_BUSY), 0));
					return;
				}
				#end
				__input = __emptyBuffer();
			} else {
				__input.clear();
				__input.endian = __endian;
			}
			return;
		}

		if (consumed < INPUT_COMPACT_THRESHOLD || consumed < (@:privateAccess (__input : ByteArrayData).__length >> 2)) {
			return;
		}

		var remaining:Int = __input.length - consumed;
		#if ((cpp || jvm) && !macro)
		// Moved down within the buffer: hxcpp's blit is a memmove where the
		// ranges overlap, and Java's arraycopy is defined for them, so a reader
		// behind a backlog makes no new buffer each time the front is let go.
		var data:ByteArrayData = __input;
		if (data.length > __inputPeak) {
			__inputPeak = data.length;
		}
		data.blit(0, data, consumed, remaining);
		__input.length = remaining;
		__input.position = 0;
		#else
		// Elsewhere copied into a new buffer: a blit whose source and
		// destination overlap is not defined on every target.
		var carried:ByteArray = new ByteArray();
		carried.writeBytes(__input, consumed, remaining);
		carried.position = 0;
		carried.endian = __endian;
		__input = carried;
		#end
	}

	@:noCompletion private static function __scratch():Bytes {
		var buffer:Bytes = #if target.threaded __readScratch.value #else __readScratch #end;

		if (buffer == null) {
			buffer = Bytes.alloc(READ_CHUNK);
			#if target.threaded
			__readScratch.value = buffer;
			#else
			__readScratch = buffer;
			#end
		}

		return buffer;
	}
	@:noCompletion private var __connected:Bool;
	@:noCompletion private var __closed:Bool;
	@:noCompletion private var __endian:Endian;
	@:noCompletion private var __host:String;
	@:noCompletion private var __input:ByteArray;
	@:noCompletion private var __output:ByteArray;
	#if ((cpp || jvm) && !macro)
	// The most each buffer has held since it last emptied, and the most it
	// held in the last burst that took it past 64 KB: the size its next such
	// burst takes from the pool at once (see __growOutput and __growInput).
	// Small traffic between bursts leaves it as it was.
	@:noCompletion private var __inputPeak:Int = 0;
	@:noCompletion private var __inputHint:Int = 0;
	@:noCompletion private var __outputPeak:Int = 0;
	@:noCompletion private var __outputHint:Int = 0;
	#end
	// How much of the front of __output the system has already taken; see
	// __retainPendingOutput.
	@:noCompletion private var __outputSent:Int = 0;
	// What the network has taken from this socket since it connected (on
	// Node and in a page, what was handed to the platform's own queue, which
	// outputBufferLength counts as still pending), for
	// OutputProgressEvent.bytesTotal. 0.0, not 0, as in connect().
	@:noCompletion private var __bytesSent:Float = 0.0;
	// What has been read from the network since it connected (in a page,
	// each message's payload, the page's WebSocket having taken its frame
	// off), for a NetConnection's bytesReceived: an add a read pass.
	@:noCompletion private var __bytesReceived:Float = 0.0;
	// An OUTPUT_PROGRESS owed for bytes that moved; whether one is queued for
	// the end of the pass, or being dispatched now. See __noteProgress.
	@:noCompletion private var __progressOwed:Bool = false;
	@:noCompletion private var __progressQueued:Bool = false;
	@:noCompletion private var __progressRunning:Bool = false;
	@:noCompletion private var __progressFlush:SocketProgressFlush = null;
	#if nodejs
	// Handed to Node's write for as long as anyone listens for progress:
	// Node calls it once the bytes have gone to the system.
	@:noCompletion private var __nodeWritten:Void->Void = null;
	#elseif js
	// What the page's WebSocket still held at the last tick: progress is it
	// shrinking, which the page reports no other way.
	@:noCompletion private var __pageBuffered:Int = 0;
	#end
	@:noCompletion private var __port:Int;
	@:noCompletion private var __socket:#if sys SysSocket #else Dynamic #end;
	@:noCompletion private var __timestamp:Float;
	@:noCompletion private var __peerShutdown:Bool = false;
	@:noCompletion private var __cbInstance:CrossByte;
	@:noCompletion private var __isConnecting:Bool;
	// Whether the name connect() was given is still being looked up.
	@:noCompletion private var __resolving:Bool = false;
	// Whether a secure connect is up to its TLS handshake: TCP is connected,
	// and CONNECT waits for the handshake to finish.
	@:noCompletion private var __tlsHandshaking:Bool = false;
	// The tick listener a connect in progress is driven by; see
	// __startConnecting.
	@:noCompletion private var __connectingTick:TickEvent->Void = null;
	@:noCompletion private var __isDirty = false;
	@:noCompletion private var flushFull:Bool = false;
	// What was written is waiting for the system to take it, and the poll is
	// watching for when it can: see __waitForRoom.
	@:noCompletion private var __waitingForRoom:Bool = false;
	// The poll reported room and the system took nothing, so what waits is
	// asked after once a pass until it takes something: see __flushReported.
	@:noCompletion private var __roomNotReported:Bool = false;
	// How much a write on a secure socket was refused for; 0 for none: see
	// flush.
	@:noCompletion private var __refusedLength:Int = 0;
	// Whether the close underway throws unsent output away rather than
	// sending it first: set when the output limit closes a peer that is not
	// reading, which is the case the limit exists to reclaim memory from.
	@:noCompletion private var __discardOnClose:Bool = false;

	// Whether CLOSE has been dispatched for the connection this socket holds.
	// A connection ends once, and is announced once: several paths can see
	// the end of the same one (the read that met its FIN, a close() from a
	// listener, Node's close event after its end event), and two of them
	// firing would turn one hang-up into two, so an application counting
	// live connections would drift by one each time.
	@:noCompletion private var __closeAnnounced:Bool = false;

	@:noCompletion private function __announceClose():Void {
		if (__closeAnnounced) {
			return;
		}
		__closeAnnounced = true;
		__dispatchPooledSimpleEvent(Event.CLOSE);
	}

	/** The server that counted this connection is told it has closed, once. **/
	@:noCompletion private inline function __releaseCount():Void {
		if (__openCounter != null) {
			var counter:crossbyte._internal.socket.OpenCounter = __openCounter;
			__openCounter = null;
			counter.__releaseOpen();
		}
		if (__addressHold != null) {
			var hold:crossbyte._internal.websocket.AddressHold = __addressHold;
			__addressHold = null;
			hold.release();
		}
	}
	// The socket's connect, close, ioError and socketData events, one of each,
	// made when first dispatched and handed out again for every dispatch
	// after: valid only during the listener call, as every event is (see
	// Event). Each is taken afresh while it is out (a listener that pumps
	// the runtime can be handed the next inside its own call) and made
	// afresh every time under -D crossbyte_fresh_events or
	// -D crossbyte_check_events, the second killing it after its call.
	@:noCompletion private var __pooledConnectEvent:Event;
	@:noCompletion private var __pooledConnectEventInUse:Bool = false;
	@:noCompletion private var __pooledCloseEvent:Event;
	@:noCompletion private var __pooledCloseEventInUse:Bool = false;
	@:noCompletion private var __pooledSocketDataEvent:ProgressEvent;
	@:noCompletion private var __pooledSocketDataEventInUse:Bool = false;
	@:noCompletion private var __pooledIOErrorEvent:IOErrorEvent;
	@:noCompletion private var __pooledIOErrorEventInUse:Bool = false;

	/**
		Creates a new Socket object. If no parameters are specified, an
		initially disconnected socket is created. If parameters are specified,
		a connection is attempted to the specified host and port.

		**Note:** It is strongly advised to use the constructor form **without
		parameters**, then add any event listeners, then call the `connect`
		method with `host` and `port` parameters. This sequence guarantees
		that all event listeners will work properly.

		@param host A fully qualified DNS domain name or an IP address. IPv4
		            addresses are in dot-decimal notation, such as _192.0.2.0_;
		            IPv6 addresses in hexadecimal-colon notation, such as
		            _2001:db8:ccc3:ffff:0:444d:555e:666f_.
		@param port The TCP port number on the target host. A connection is
		            attempted only when this is between 1 and 65535; leave it
		            at 0 for the disconnected socket recommended above.
		@throws SecurityError The port is outside 0-65535.
		@event connect       Dispatched when a network connection has been
		                     established.
		@event ioError       Dispatched when an input/output error occurs that
		                     causes the connection to fail, including a host
		                     that cannot be resolved.
	**/
	public function new(host:String = null, port:Int = 0) {
		super();

		endian = ByteArray.defaultEndian;
		// Set here: unset, it is 0 natively and on the jvm, which is AMF0 and
		// throws without -lib format, and null elsewhere, which throws too.
		objectEncoding = ObjectEncoding.DEFAULT;
		connectTimeout = 20.0;
		__connected = false;
		__closed = false;
		__isConnecting = false;

		// 65535 inclusive, which is what connect() accepts; any port out of
		// range is refused with the SecurityError above, not quietly.
		if (port < 0 || port > 65535) {
			throw new SecurityError("Invalid socket port number specified.");
		}
		if (port > 0) {
			connect(host, port);
		}
	}

	/**
		Closes the socket. You cannot read or write any data after the
		`close()` method has been called.

		The `close` event is dispatched for it, before this returns, if the
		connection had come up (once, as for a close by the peer), so code
		that lets go of a connection's resources on `close` does so whichever
		end closed it. A connect still under way is abandoned, with no event.
		(From AIR: AIR dispatches `close` only for the peer's close.)

		What was written and not yet sent goes first, as far as the system
		takes it without waiting; to know all of it reached the network,
		close once `bytesPending` is 0 (see `OutputProgressEvent`).

		You can reuse the Socket object by calling the `connect()` method on
		it again.

		It may be called from any thread. From one that is not its runtime's,
		the close is handed to the runtime, as `CrossByte.post` hands work
		over, and happens there after this returns: `close` is dispatched on
		the runtime's thread, and a connection that has ended meanwhile is
		left as it is. A runtime's sockets and listeners are not thread-safe,
		and a close made elsewhere would tell the listeners on the wrong thread.
		@throws IOError The socket could not be closed, or the socket was not
						open.
	**/
	public function close():Void {
		if (__socket != null) {
			var runtime:Null<CrossByte> = __runtime();
			if (RuntimeHandOff.offThread(runtime)) {
				var socket = __socket;
				if (runtime.post(function():Void {
					if (__socket == socket) {
						close();
					}
				})) {
					return;
				}
			}

			// Mirror the remote-close path (see the read loop): an app-initiated
			// close must also notify listeners via Event.CLOSE, otherwise code
			// that releases per-connection resources on CLOSE (e.g. HTTPServer's
			// connection counter) leaks every time it closes a socket itself.
			var wasConnected:Bool = __connected;
			if (wasConnected && !__discardOnClose) {
				__sendBeforeClose();
			}
			__cleanSocket();
			if (wasConnected) {
				__announceClose();
			}
		} else {
			throw new IOError("Operation attempted on invalid socket.");
		}
	}

	/**
		What was written goes before the connection closes, as far as the
		system takes it now. Every write is sent at the end of the pass on its
		own, and a close() in the same pass comes first, so what was written
		just before it would otherwise be thrown away.
	**/
	@:noCompletion private function __sendBeforeClose():Void {
		if (__output == null || __output.length <= __outputSent) {
			return;
		}
		try {
			// Asked now even when a retry is queued: that retry finds the
			// socket gone.
			flushFull = false;
			flush();
		} catch (_:Dynamic) {
			// A peer gone already takes nothing, and the close goes on.
		}
	}

	/**
		Sets where the next `connect()` leaves from, as `ServerSocket.bind` sets
		where a listener takes connections: a connection from `localAddress`,
		rather than the one the system picks, and from `localPort`, or a
		port of the system's choosing at `0`. For a machine with several
		addresses, or a peer that tells its clients apart by address:

		```haxe
		// Given port:Int.
		var socket = new crossbyte.net.Socket();
		// 127.0.0.2 is this machine too, and nothing else on it uses it.
		socket.bind(0, "127.0.0.2");
		socket.connect("127.0.0.1", port);
		```

		It holds for every `connect()` after it, until it is called again;
		`bind()` itself, any address and any port, leaves the choice to the
		system again. Nothing happens until then, so an address this machine
		does not have, or a port in use, is reported as `connect()` reports
		any failure, by an `ioError`, and so is an address of one family and
		a host of the other, since an IPv4 address cannot reach an IPv6 host.
		A port given here stays taken for a while once a connection closes
		(`TIME_WAIT`), so a socket that connects again usually wants `0`.

		Natively, on the jvm and on Node, with or without `secure`. On the
		interpreter, HashLink and Neko too, IPv4 only, as their sockets are.
		A page's connection is a WebSocket the browser holds, so in a browser
		this throws an `IllegalOperationError`.

		@param localPort The port to connect from, or 0 for one the system
		       chooses.
		@param localAddress The address to connect from, as an IP address.
		@throws RangeError `localPort` is outside 0-65535.
		@throws ArgumentError `localAddress` is not an IP address.
		@throws IllegalOperationError The socket is connected or connecting,
		        or this is a browser.
	**/
	public function bind(localPort:Int = 0, localAddress:String = "0.0.0.0"):Void {
		#if (js && !nodejs)
		throw new IllegalOperationError("A socket in a browser is a WebSocket the browser holds, and leaves from wherever it chooses.");
		#else
		if (localPort < 0 || localPort > 65535) {
			throw new RangeError("Invalid socket port number specified.");
		}
		if (localAddress == null || #if nodejs js.node.Net.isIP(localAddress) == 0 #else crossbyte._internal.net.Resolver.needsLookup(localAddress) #end) {
			throw new ArgumentError(localAddress + " is not an IP address, which is what a socket binds to.");
		}
		if (__connected || __isConnecting) {
			throw new IllegalOperationError("bind() sets where the next connect() leaves from, so it is called before one.");
		}
		var any:Bool = localPort == 0 && localAddress == "0.0.0.0";
		__bindAddress = any ? null : localAddress;
		__bindPort = localPort;
		#end
	}

	// Where the next connect leaves from; null for wherever the system picks.
	@:noCompletion private var __bindAddress:Null<String> = null;
	@:noCompletion private var __bindPort:Int = 0;

	/**
		Connects the socket to the specified host and port.

		The outcome is reported by an event, not by this call returning. If the
		socket is already connected, the existing connection is closed first.

		A host that cannot be resolved is reported as an `ioError` event rather
		than thrown, so a listener is the only way to see it. A connect that
		fails is reported by `ioError` alone; no `close` follows it.

		A name is looked up off the runtime's thread, so nothing else on the
		runtime waits on the resolver, and `connectTimeout` counts the lookup as part
		of the attempt.

		@param host The name or IP address of the host to connect to.
		@param port The port number to connect to.
		@throws SecurityError The port is outside 0-65535.
		@event connect       Dispatched when a network connection has been
		                     established.
		@event ioError       Dispatched when an input/output error occurs that
		                     causes the connection to fail, including a host
		                     that cannot be resolved.
	**/
	public function connect(host:String, port:Int):Void {
		if (__socket != null) {
			close();
		}

		if (port < 0 || port > 65535) {
			throw new SecurityError("Invalid socket port number specified.");
		}

		#if js
		// Node resolves the hostname itself when connecting, and a browser has
		// no resolver to offer, so neither needs a Host looked up first.
		__timestamp = Timer.stamp();
		#else
		// An address is taken as it is. A name is looked up off the runtime's
		// thread (see below), so no socket or timer on the runtime waits on
		// the resolver: a second, for a name that does not exist.
		var h:Host = null;

		if (!crossbyte._internal.net.Resolver.needsLookup(host)) {
			try {
				h = new Host(host);
			} catch (e:Dynamic) {
				if (hasEventListener(IOErrorEvent.IO_ERROR)) {
					dispatchEvent(new IOErrorEvent(IOErrorEvent.IO_ERROR, "Invalid host"));
				}
				return;
			}
		}

		__timestamp = haxe.Timer.stamp();
		#end

		__host = host;
		__port = port;
		__connected = false;
		__closed = false;
		__isDirty = false;
		flushFull = false;
		__waitingForRoom = false;
		__roomNotReported = false;
		__refusedLength = 0;
		__discardOnClose = false;
		__tlsHandshaking = false;
		// A new connection, which has neither ended nor been announced as
		// ending; a socket reused after a half-close otherwise never read
		// again.
		__closeAnnounced = false;
		__peerShutdown = false;
		__inputPaused = false;
		__inputHeld = false;

		__output = new ByteArray();
		__output.endian = __endian;
		__outputSent = 0;
		// 0.0, not 0: eval and neko keep a Float set from an Int an Int, and
		// adding the Int byte counts to it wrapped bytesTotal negative at 2 GB.
		__bytesSent = 0.0;
		__bytesReceived = 0.0;
		__progressOwed = false;

		__input = new ByteArray();
		__input.endian = __endian;

		#if (js && !nodejs)
		if (Browser.location.protocol == "https:") {
			secure = true;
		}

		var schema = secure ? "wss" : "ws";
		// An IPv6 literal too, bracketed or bare, as crossbyte.net.WebSocket
		// takes one; the pattern here took only names and IPv4 addresses.
		var target = crossbyte._internal.websocket.WebSocketHost.split(host);
		if (target == null) {
			if (hasEventListener(IOErrorEvent.IO_ERROR)) {
				dispatchEvent(new IOErrorEvent(IOErrorEvent.IO_ERROR, "Invalid host"));
			}
			return;
		}

		__socket = new WebSocket(schema + "://" + crossbyte._internal.websocket.WebSocketHost.forUrl(target.host) + ":" + port + "/" + target.path);
		__socket.binaryType = "arraybuffer";
		__socket.onopen = socket_onOpen;
		__socket.onmessage = socket_onMessage;
		__socket.onclose = socket_onClose;
		__socket.onerror = socket_onError;

		CrossByte.current().addEventListener(TickEvent.TICK, this_onTick);
		#elseif nodejs
		// Node gives an asynchronous socket, which is the same shape the browser
		// WebSocket path above already has: events feed __input and the tick
		// only drains what has arrived. There is no descriptor to poll and
		// nothing to register with the runtime.
		// Half-open, so the peer's FIN is this socket's to act on; see
		// socket_onEnd.
		var node:NodeSocket = null;
		var opened = function() {
			// Only while this is the connection held: one given up for
			// another (by close(), or connect() again) still opens.
			if (__socket != node) {
				return;
			}
			try {
				socket_onOpen(null);
			} catch (e:Dynamic) {
				__contain(e, Event.CONNECT);
			}
		};
		if (secure) {
			// Node's TLS, which starts connecting as it is made; opened once
			// the handshake is done rather than when TCP is.
			node = __connectNodeTls(host, port, opened);
			__socket = node;
			__bindNodeSocket(node);
		} else {
			node = new NodeSocket({allowHalfOpen: true});
			__socket = node;
			node.on(SocketEvent.Connect, opened);
			__bindNodeSocket(node);
			var options:Dynamic = {port: port, host: host};
			__nodeBindOptions(options);
			node.connect(options);
		}
		__armNodeConnectDeadline(node);

		// Not ticked: a write asks for a flush at the end of the pass, and
		// Node reports everything else as an event. See __syncNodeTick.
		__nodeRuntime = CrossByte.current();
		#else
		#if macro
		__socket = new SysSocket();
		#else
		__socket = secure ? __newTlsSocket(host) : new SysSocket();
		#if (cpp || java || jvm)
		// Before the connect, to set the window it starts with.
		__applyBufferRequests(__socket);
		#end
		#end
		@:privateAccess
		__cbInstance = CrossByte.current();
		if (__cbInstance == null) {
			__cleanupFailedConnect();
			throw new IllegalOperationError("Socket can only be initiated in a CrossByte threaded instance");
		}

		if (h == null) {
			// The socket exists while the name is looked up, so close() works
			// meanwhile; the answer is acted on only if this is still the
			// connection it was asked for. The tick runs meanwhile too, for
			// the deadline: the attempt's timeout counts the lookup.
			var asked:SysSocket = __socket;
			__resolving = true;
			__startConnecting();
			crossbyte._internal.net.Resolver.resolve(host, function(resolved:Null<Host>, failure:Null<String>):Void {
				if (__socket != asked || !__resolving) {
					return;
				}
				__resolving = false;
				__stopConnecting();

				if (resolved == null) {
					__cleanupFailedConnect();
					if (hasEventListener(IOErrorEvent.IO_ERROR)) {
						dispatchEvent(new IOErrorEvent(IOErrorEvent.IO_ERROR, "Invalid host: " + host + " did not resolve (" + failure + ")"));
					}
					return;
				}

				__beginConnect(resolved, port);
			});
			return;
		}

		__beginConnect(h, port);
		#end
	}

	#if !js
	/** Connects to an address already resolved; the rest of `connect()`. **/
	@:noCompletion private function __beginConnect(h:Host, port:Int):Void {
		if (__bindAddress != null) {
			try {
				var local:Host = new Host(__bindAddress);
				#if ((java || jvm) && !macro)
				@:privateAccess __socket.__bindForConnect(local, __bindPort);
				#else
				__socket.bind(local, __bindPort);
				#end
			} catch (e:Dynamic) {
				__cleanupFailedConnect();
				if (hasEventListener(IOErrorEvent.IO_ERROR)) {
					dispatchEvent(new IOErrorEvent(IOErrorEvent.IO_ERROR, "Connection failed: could not bind to " + __bindAddress + ":" + __bindPort + ": "
						+ Std.string(e)));
				}
				return;
			}
		}

		try {
			__socket.setBlocking(false);
			// Before the connect rather than once it is under way: Windows
			// refuses TCP_NODELAY on a socket whose connect is in progress,
			// and hxcpp does not report the refusal, so set afterwards it would
			// be lost on every connect that took any time (every one over a
			// network), and Nagle's algorithm would hold each small write
			// behind the acknowledgement of the last.
			__socket.setFastSend(true);
			__socket.connect(h, port);
		} catch (e:Error) {
			if (!__isBlockedError(e)) {
				__cleanupFailedConnect();
				if (hasEventListener(IOErrorEvent.IO_ERROR)) {
					dispatchEvent(new IOErrorEvent(IOErrorEvent.IO_ERROR, "Connection failed"));
				}
				return;
			}
			// A would-block is the normal case on a target with real non-blocking
			// sockets: the connect is in flight, and the tick below waits for it to
			// become writable. Nothing to record: both completions defer there.
		} catch (e:Dynamic) {
			// A TLS socket's connect reports the would-block as its TLS layer
			// spells it, a string, which is as ordinary; anything else failed.
			if (!__isBlockedError(e)) {
				__cleanupFailedConnect();
				if (hasEventListener(IOErrorEvent.IO_ERROR)) {
					dispatchEvent(new IOErrorEvent(IOErrorEvent.IO_ERROR, "Connection failed"));
				}
				return;
			}
		}

		#if ((cpp || java || jvm) && !macro)
		if (__receiveBufferRequest > 0 || __sendBufferRequest > 0) {
			// Again: a connect to an IPv6 address natively makes the socket
			// anew, and a TLS socket's does not carry them over.
			__applyBufferRequests(__socket);
		}
		#end
		__socket.custom = this;

		#if eval
		// eval's sockets are blocking (setBlocking is a no-op there; see the
		// read loop), so a connect that returns has genuinely completed and the
		// socket is writable now. There is no tick-driven writability signal to
		// defer to, and forcing the connect through one hangs: the first read the
		// completion tick makes would block on a socket with nothing to say yet.
		// Announce the connect here, as eval needs.
		#if !macro
		if (secure) {
			// And the TLS handshake the same way, held until it is done.
			__tlsHandshaking = true;
			var failure:Null<String> = __stepTlsHandshake();
			if (failure != null || __tlsHandshaking) {
				__cleanupFailedConnect();
				__dispatchPooledIOError("Connection failed: " + (failure != null ? failure : "the TLS handshake did not finish"));
				return;
			}
		}
		#end
		__connected = true;
		@:privateAccess
		__cbInstance.registerSocket(__socket);
		__dispatchPooledSimpleEvent(Event.CONNECT);
		#else
		// Both completions (pending, and the immediate one a loopback connect
		// can return on Windows) wait for the tick to confirm the socket is
		// writable before CONNECT is dispatched. The tick gates that dispatch on
		// a select() for writability (see this_onTick); a non-blocking connect
		// that returns success has not necessarily finished the handshake, so a
		// write from a CONNECT listener fired synchronously here could reach a
		// socket the OS was not yet ready to send on and fail with an end-of-file
		// the connect raced. Deferring makes the two completions behave
		// identically and the notification tick-driven like every other socket
		// event, instead of re-entering user code from inside connect() on a
		// socket that has never been pumped.
		__startConnecting();

		// And watched in the poll set, so the connect is announced as soon as
		// the system finishes it: the tick alone left every connect waiting
		// for the next frame, 41 to 57 ms on average at twelve ticks a second.
		// For reading too, which is where a refused connect is reported on
		// Windows: in the exception set, which the native poll folds into
		// the read results. The tick stays, for the deadline and as the
		// check of last resort.
		@:privateAccess __cbInstance.registerSocket(__socket);
		@:privateAccess __cbInstance.watchWritable(__socket);
		#end
	}

	#if !macro
	// Kept from the macro context: on jvm the TLS socket is the jvm's own,
	// and naming it pulls java.nio in, which a macro cannot reach.

	/**
		A TLS client socket for `host`: the name goes to the server as SNI,
		and is the one its certificate has to carry unless `verifyCert` is
		off.
	**/
	@:noCompletion private function __newTlsSocket(host:String):SysSocket {
		var tls:crossbyte._internal.socket.FlexSocket = new crossbyte._internal.socket.FlexSocket(true);
		tls.verifyCert = verifyCert;
		if (certAuthority != null) {
			tls.setCA(certAuthority.__native);
		}
		if (__certificate != null && __key != null) {
			tls.setCertificate(__certificate.__native, __key.__native);
		}
		tls.setHostname(host);
		return tls;
	}

	/**
		TCP is up on a secure connect: the TLS handshake starts, and CONNECT
		waits for it. From here the socket is watched for reading alone. Each
		flight the server sends is what steps the handshake, and a socket
		watched for writing would be reported writable the whole time,
		spinning the loop; the tick stays, for the deadline and for a flight
		of this side's that could not all be written at once.
	**/
	@:noCompletion private function __beginTlsHandshake():Void {
		__tlsHandshaking = true;
		if (__cbInstance != null) {
			@:privateAccess __cbInstance.unwatchWritable(__socket);
		}
	}

	/**
		One step of the TLS handshake: null while it waits on the server, and
		once it is done, when `__tlsHandshaking` is clear; otherwise why it
		failed.
	**/
	@:noCompletion private function __stepTlsHandshake():Null<String> {
		try {
			(__socket : crossbyte._internal.socket.FlexSocket).handshake();
		} catch (e:Dynamic) {
			if (__isBlockedError(e)) {
				return null;
			}
			__tlsHandshaking = false;
			return "TLS handshake failed: " + Std.string(e);
		}
		__tlsHandshaking = false;
		return null;
	}
	#end
	#end

	#if nodejs
	/**
		A TLS connection through Node's own TLS, checked as `verifyCert` and
		`certAuthority` say, which Node starts as it is made; `opened` runs
		once the handshake is done.
	**/
	@:noCompletion private function __connectNodeTls(host:String, port:Int, opened:Void->Void):NodeSocket {
		var options:Dynamic = {
			port: port,
			host: host,
			allowHalfOpen: true,
			rejectUnauthorized: verifyCert
		};
		// The SNI name, which may not be an address (RFC 6066 3); for one,
		// Node checks the certificate against `host` itself.
		if (js.node.Net.isIP(host) == 0) {
			options.servername = host;
		}
		if (certAuthority != null) {
			options.ca = [certAuthority.__pem];
		}
		if (__certificate != null && __key != null) {
			options.cert = __certificate.__pem;
			options.key = __key.__pem;
			if (__key.__passphrase != null) {
				options.passphrase = __key.__passphrase;
			}
		}
		__nodeBindOptions(options);
		return cast js.node.Tls.connect(options, opened);
	}

	/** What `bind` asked for, in the options Node connects with. **/
	@:noCompletion private function __nodeBindOptions(options:Dynamic):Void {
		if (__bindAddress != null) {
			options.localAddress = __bindAddress;
			if (__bindPort > 0) {
				options.localPort = __bindPort;
			}
		}
	}

	/**
		Keeps `connectTimeout` on Node, which has no deadline of its own for a
		connect: one that has not opened (a TLS one's handshake counted with
		it, as natively) would be waited on for as long as the system kept
		trying, and a handshake the server never answered, for good. At the
		deadline the attempt is ended and reported as an `ioError`, as a
		refused one is.
	**/
	@:noCompletion private function __armNodeConnectDeadline(node:NodeSocket):Void {
		__clearNodeConnectDeadline();
		if (connectTimeout <= 0) {
			return;
		}

		var limit:Float = connectTimeout;
		__nodeConnectDeadline = js.Node.setTimeout(function() {
			__nodeConnectDeadline = null;
			if (__socket != node || __connected) {
				return;
			}
			try {
				node.destroy();
			} catch (_:Dynamic) {}
			__releaseNode();
			// Contained, as every Node callback is: this runs from Node's own
			// loop, where a listener that threw would end the process.
			try {
				__dispatchPooledIOError("Connection failed: " + __host + (secure ? " was not connected over TLS within " : " was not connected within ")
					+ limit + " s", IOErrorEvent.TIMEOUT_ERROR_ID);
			} catch (e:Dynamic) {
				__contain(e, IOErrorEvent.IO_ERROR);
			}
		}, Math.ceil(limit * 1000));
	}

	@:noCompletion private function __clearNodeConnectDeadline():Void {
		if (__nodeConnectDeadline != null) {
			js.Node.clearTimeout(__nodeConnectDeadline);
			__nodeConnectDeadline = null;
		}
	}
	#end

	/**
		Sends what has been written and not yet sent, now.

		There is no need to call it for data to go. Every write is sent by
		the runtime on its own, on every target and operating system
		(natively the next time the runtime services its sockets, which its
		own loop does within the frame, and on Node at the end of the pass),
		with the writes made meanwhile sent together. `flush()` sends straight
		away instead, for a caller that wants the bytes handed to the system
		before it goes on. Natively what the system will not take yet waits,
		and goes as it makes room; `bytesPending` says how much is left.

		A `WebSocket` is the exception: its writes go as a message only when
		it is flushed.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function flush():Void {
		if (flushFull) {
			// Already blocked with a retry pending; the limit still applies
			// because callers may keep enqueueing while it drains.
			__enforceOutputLimit();
			return;
		}

		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		#if !js
		if (!__connected) {
			// Still connecting, or still looking the name up: what was
			// written waits, and goes from the tick that announces CONNECT.
			// Written now it would fail ("not connected", on Windows), and the
			// tick's own flush would report that as an ioError on every tick
			// until the connect finished.
			__enforceOutputLimit();
			return;
		}
		#end

		if (__output.length > __outputSent) {
			#if (js && !nodejs)
			// A page's WebSocket sends only once open. Until then (and it is
			// what connect() leaves it as) the bytes wait here: send() on a
			// connecting WebSocket throws, and this runs from the tick.
			if (__socket.readyState != WebSocket.OPEN) {
				return;
			}
			#end
			try {
				#if (js && !nodejs)
				// Sent, then cleared, or the tick, which flushes every pass,
				// would send one write again for as long as the connection
				// lasted. send() copies what it is given, so a view is enough.
				var pending:Int = __output.length;
				__socket.send(new js.lib.Uint8Array((__output : haxe.io.Bytes).getData(), 0, pending));
				__bytesSent += pending;
				__retainPendingOutput(pending, pending);
		#elseif nodejs
				// Copied, not viewed. Node holds what it is handed until the
				// kernel takes it, and __output is cleared and refilled by the
				// very next write (clear() resets the length and keeps the
				// storage), so a view would let later writes overwrite bytes
				// still queued, and a reader slower than the writer would get
				// the wrong data. __output keeps its capacity for the next write.
				//
				// Two ways to copy, by size, from measuring the write-and-flush
				// loop over loopback: a small copy from Node's own pool costs
				// half what a fresh one does, and from a kilobyte up a native
				// slice is the quicker. Handing over __output's storage and
				// starting a new one is slower than either.
				var pending:Int = __output.length;
				var view = new Uint8Array((__output : haxe.io.Bytes).getData(), 0, pending);
				// Told when Node has passed them on to the system, which is
				// the progress a listener is waiting for; asked only while
				// someone listens, since it costs Node a callback a write.
				var written:Void->Void = null;
				if (hasEventListener(OutputProgressEvent.OUTPUT_PROGRESS)) {
					if (__nodeWritten == null) {
						__nodeWritten = __noteProgress;
					}
					written = __nodeWritten;
				}
				if (pending < 1024) {
					var copy:js.node.Buffer = js.node.Buffer.allocUnsafe(pending);
					copy.set(view);
					__socket.write(copy, null, written);
				} else {
					__socket.write(view.slice(), null, written);
				}
				__bytesSent += pending;
				__retainPendingOutput(pending, pending);
				#else
				// From where the last partial write stopped; the JavaScript
				// branches above take everything, so there it is always 0.
				//
				// And written until the socket will take no more, not once: a
				// TLS socket takes one record a write (16 KB), so a single write
				// a flush would send 16 KB a pass whatever room the kernel had,
				// and leave the rest to wait for the next.
				//
				// A full send buffer is -1 here, not an exception: thrown
				// natively, caught and thrown again as Blocked, and caught again
				// below, it cost 6.2 us for every pass that found a slow peer's
				// window still shut, where the refused send itself is a few
				// hundred ns. A real failure still throws, to the catch below.
				var pendingLength:Int = __output.length - __outputSent;
				var bytesWritten:Int = 0;
				var refused:Bool = false;
				while (bytesWritten < pendingLength) {
					var asked:Int = pendingLength - bytesWritten;
					// A refused TLS write is finished from the record it made,
					// and answers the length it is given then, so it is given
					// the one it was refused for. Given more, because more has
					// been written since, the bytes past that record would be
					// counted as sent, and dropped, without a word.
					if (__refusedLength > 0 && __refusedLength < asked) {
						asked = __refusedLength;
					}
					var took:Int = __tryWrite(__output, __outputSent + bytesWritten, asked);
					if (took < 0) {
						refused = true;
						if (secure) {
							__refusedLength = asked;
						}
						break;
					}
					__refusedLength = 0;
					if (took == 0) {
						break;
					}
					bytesWritten += took;
				}
				if (refused && bytesWritten == 0) {
					// Nothing taken: it waits for room, as the catch below
					// arranges for the other targets.
					flushFull = true;
					__waitForRoom();
				} else {
					// A refusal after some was taken is the kernel filling up:
					// what was taken is kept and the rest waits.
					__retainPendingOutput(bytesWritten, pendingLength);
					if (bytesWritten > 0) {
						__bytesSent += bytesWritten;
						__noteProgress();
					}
				}
				#end
			} catch (e:Dynamic) {
				var throwError = false;
				if (__isBlockedError(e)) {
					flushFull = true;
					// As a partial write waits: per-socket work stays with the
					// registry rather than going through the global timer, where
					// an exception would unwind through the tick dispatch instead
					// of failing the one connection.
					__waitForRoom();
				} else {
					throwError = true;
				}
				if (throwError) {
					// The real write error, not a fabricated one, so an
					// intermittent write failure says what actually happened.
					throw new IOError("Socket write failed: " + Std.string(e));
				}
			}

			__enforceOutputLimit();
		}

		#if ((java || jvm) && !macro)
		__sendHeldRecord();
		#end
	}

	#if ((java || jvm) && !macro)
	/**
		A TLS record the system took part of is finished by the TLS socket, and
		what it was made from has left the output buffer, so nothing here would
		write again to send the rest. It waits for room as what is written
		does: left alone, the end of what was written stayed behind until
		something more was written or read.
	**/
	@:noCompletion private function __sendHeldRecord():Void {
		if (!secure || __socket == null) {
			return;
		}

		var tls = Std.downcast(__socket, crossbyte._internal.socket._jvm.JvmSsl.JvmSslSocket);
		if (tls == null) {
			return;
		}

		var sent:Bool = try {
			@:privateAccess tls.__flush();
		} catch (e:Dynamic) {
			__flushFailed(Std.string(e));
			return;
		}

		if (!sent) {
			__waitForRoom();
		} else if (__output.length <= __outputSent) {
			__stopWaitingForRoom();
		}
	}
	#end

	#if (cpp && !macro)
	/**
		The first half of `flush`, for a write the runtime makes with the
		pass's others (see `crossbyte._internal.socket.SendBatch`): what waits
		to go, put in `batch` for `item`. False, with nothing done, where
		`flush` would not write straight to the system: nothing waiting, not
		connected, already waiting for room, or TLS. Reads the socket and
		changes nothing of it, and calls nobody.
	**/
	@:noCompletion public function __gatherFlush(batch:crossbyte._internal.socket.SendBatch, item:crossbyte.core._internal.PassSend):Bool {
		if (flushFull || __socket == null || !__connected || secure || __refusedLength > 0) {
			return false;
		}
		var pending:Int = __output.length - __outputSent;
		if (pending <= 0) {
			return false;
		}
		var handle:Dynamic = @:privateAccess __socket.__sendHandle();
		if (handle == null) {
			return false;
		}
		batch.add(item, handle, (__output : Bytes).getData(), __outputSent, pending);
		return true;
	}

	/**
		The rest of `flush` once the batch it was gathered into has gone, as
		its native branch goes on after its writes: `took` is what the system
		took, `SendBatch.REFUSED` for nothing and no room, `SendBatch.FAILED`
		for a failed write. Changes this socket's own state, and calls nobody:
		the output limit, which `flush` applies last, is the caller's to apply
		once the whole batch has been taken in. True for a failed write, for
		which `flush` would have thrown, and gone no further.
	**/
	@:noCompletion public function __settleFlush(took:Int):Bool {
		if (took == crossbyte._internal.socket.SendBatch.FAILED || __socket == null) {
			return true;
		}
		var pendingLength:Int = __output.length - __outputSent;
		if (took == crossbyte._internal.socket.SendBatch.REFUSED) {
			flushFull = true;
			__waitForRoom();
		} else {
			__retainPendingOutput(took, pendingLength);
			if (took > 0) {
				__bytesSent += took;
				__noteProgress();
			}
		}
		return false;
	}
	#end

	/**
		Applies `maxOutputBufferSize` once a flush has moved whatever the
		operating system would accept. Anything still buffered is data the
		peer is not draining.
	**/
	@:noCompletion private function __enforceOutputLimit():Void {
		// Read the property once: it is overridable, so a subclass may
		// redirect it to a buffer of its own.
		var limit:Int = maxOutputBufferSize;

		if (limit <= 0 || __output == null) {
			return;
		}

		// Everything not yet taken by the kernel, which on Node is mostly in
		// Node's queue rather than in __output.
		var buffered:Int = outputBufferLength;

		if (buffered <= limit) {
			return;
		}

		var message:String = 'Socket output buffer reached $buffered bytes, exceeding the $limit byte limit; the peer is not reading.';

		switch (outputOverflowPolicy) {
			case CLOSE:
				if (hasEventListener(IOErrorEvent.IO_ERROR)) {
					dispatchEvent(new IOErrorEvent(IOErrorEvent.IO_ERROR, message, IOErrorEvent.OVERFLOW_ERROR_ID));
				}
				// Dropped, not flushed: the point is to reclaim the memory a
				// peer that is not reading is holding. Ending a Node socket
				// instead would keep its whole queue waiting for that peer.
				__discardOnClose = true;
				close();

			case THROW:
				throw new IOError(message);
		}
	}

	/**
		Reads a Boolean value from the socket. After reading a single byte,
		the method returns `true` if the byte is nonzero, and `false`
		otherwise.
		@return A value of `true` if the byte read is nonzero, otherwise
				`false`.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readBoolean():Bool {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readBoolean();
	}

	/**
		Reads a signed byte from the socket.
		@return A value from -128 to 127.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readByte():Int {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readByte();
	}

	/**
		Reads the number of data bytes specified by the length parameter from
		the socket. The bytes are read into the specified byte array, starting
		at the position indicated by `offset`.
		@param bytes  The ByteArray object to read data into.
		@param offset The offset at which data reading should begin in the
					  byte array.
		@param length The number of bytes to read. The default value of 0
					  causes all available data to be read.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readBytes(bytes:ByteArray, offset:Int = 0, length:Int = 0):Void {
		__readBytes(bytes, offset, length);
	}

	/**
		What `readBytes` does, its arguments without defaults: on the jvm an
		argument with a default is an `Integer`, and one past 127 was
		allocated at every call. CrossByte's own readers call this, and a
		subclass that changes how a socket reads overrides it, which
		`readBytes` comes through too.
	**/
	@:noCompletion public function __readBytes(bytes:ByteArray, offset:Int, length:Int):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__input.readBytes(bytes, offset, length);
	}

	/**
		Reads an IEEE 754 double-precision floating-point number from the
		socket.
		@return An IEEE 754 double-precision floating-point number.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readDouble():Float {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readDouble();
	}

	/**
		Reads an IEEE 754 single-precision floating-point number from the
		socket.
		@return An IEEE 754 single-precision floating-point number.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readFloat():Float {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readFloat();
	}

	/**
		Reads a signed 32-bit integer from the socket.
		@return A value from -2147483648 to 2147483647.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readInt():Int {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readInt();
	}

	/**
		Reads `length` bytes from the socket and decodes them as UTF-8.
		@param length  The number of bytes from the byte stream to read.
		@param charSet Accepted for source compatibility and **ignored**. No
					   character set conversion happens: the bytes are decoded
					   as UTF-8, exactly as `readUtfBytes` would. Passing
					   "shift-jis" does not decode Shift-JIS. Transcode the
					   bytes yourself if you need another encoding.
		@return A UTF-8 encoded string.
		@throws EOFError There is insufficient data available to read.
	**/
	public function readMultiByte(length:Int, charSet:String):String {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readMultiByte(length, charSet);
	}

	/**
		Reads an object from the socket, in whichever format `objectEncoding`
		names: HXSF unless it was changed, not AMF.
		@return The deserialized object
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readObject():Dynamic {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		// As a ByteArray reads one, in every encoding a ByteArray can (JSON
		// always, AMF with -lib format), and one this build cannot do throws.
		__input.objectEncoding = objectEncoding;
		return __input.readObject();
	}

	/**
		Reads a signed 16-bit integer from the socket.
		@return A value from -32768 to 32767.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readShort():Int {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readShort();
	}

	/**
		Reads an unsigned byte from the socket.
		@return A value from 0 to 255.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readUnsignedByte():Int {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}
		return __input.readUnsignedByte();
	}

	/**
		Reads an unsigned 32-bit integer from the socket.
		@return A value from 0 to 4294967295.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readUnsignedInt():Int {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readUnsignedInt();
	}

	/**
		Reads an unsigned 16-bit integer from the socket.
		@return A value from 0 to 65535.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readUnsignedShort():Int {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readUnsignedShort();
	}

	/**
		Reads a UTF-8 string from the socket. The string is assumed to be
		prefixed with an unsigned short integer that indicates the length in
		bytes.
		@return A UTF-8 string.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readUtf():String {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readUtf();
	}

	/**
		Reads the number of UTF-8 data bytes specified by the `length`
		parameter from the socket, and returns a string.
		@param length The number of bytes to read.
		@return A UTF-8 string.
		@throws EOFError There is insufficient data available to read.
		@throws IOError  An I/O error occurred on the socket, or the socket is
						 not open.
	**/
	public function readUtfBytes(length:Int):String {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readUtfBytes(length);
	}

	public function readVarUInt():Int {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		return __input.readVarUInt();
	}

	/**
		Writes a Boolean value to the socket. This method writes a single
		byte, with either a value of 1 (`true`) or 0 (`false`).
		@param value The value to write to the socket: 1 (`true`) or 0
					 (`false`).
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeBoolean(value:Bool):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeBoolean(value);
		__queueWrite();
	}

	/**
		Writes a byte to the socket.
		@param value The value to write to the socket. The low 8 bits of the
					 value are used; the high 24 bits are ignored.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeByte(value:Int):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeByte(value);
		__queueWrite();
	}

	/**
		Writes a sequence of bytes from the specified byte array. The write
		operation starts at the position specified by `offset`.
		If you omit the `length` parameter the default length of 0 causes the
		method to write the entire buffer starting at `offset`.
		If you also omit the `offset` parameter, the entire buffer is written.
		@param bytes  The ByteArray object to write data from.
		@param offset The zero-based offset into the `bytes` ByteArray object
					  at which data writing should begin.
		@param length The number of bytes to write. The default value of 0
					  causes the entire buffer to be written, starting at the
					  value specified by the `offset` parameter.
		@throws IOError    An I/O error occurred on the socket, or the socket
						   is not open.
		@throws RangeError If `offset` is negative or greater than the length
						   of the ByteArray specified in `bytes`, or if the
						   amount of data specified to be written by `offset`
						   plus `length` exceeds the data available.
		@throws ArgumentError If `bytes` is null.
	**/
	public function writeBytes(bytes:ByteArray, offset:Int = 0, length:Int = 0):Void {
		__writeBytes(bytes, offset, length);
	}

	/**
		What `writeBytes` does, its arguments without defaults, as
		`__readBytes` is to `readBytes`: CrossByte's own writers (an HTTP/1.1
		response, a cluster link) call this, with lengths past 127 that the
		jvm allocated an `Integer` for at every call.
	**/
	@:noCompletion public function __writeBytes(bytes:ByteArray, offset:Int, length:Int):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}
		if (bytes == null) {
			throw new ArgumentError("writeBytes needs bytes to write.");
		}

		// Checked as DatagramSocket.send checks, against what is left after
		// the offset (`offset + length` overflows), so an offset or length
		// past the bytes is the RangeError promised rather than clamped, as
		// ByteArray.writeBytes would. The whole of
		// `bytes`, the usual call, has nothing to check; and the length is
		// the field itself, not ByteArray's getter, which is a call.
		if (offset != 0 || length != 0) {
			var available:Int = (bytes : ByteArrayData).length;
			if (offset < 0 || length < 0 || offset > available || length > available - offset) {
				throw new RangeError("The supplied index is out of bounds.");
			}
		}

		#if ((cpp || jvm) && !macro)
		__makeOutputRoom(length == 0 ? (bytes : ByteArrayData).length - offset : length);
		#end
		__output.writeBytes(bytes, offset, length);
		__queueWrite();
	}

	#if ((cpp || jvm) && !macro)
	/**
		Room in the output for `count` more bytes, from storage the runtime
		keeps (`StoragePool`) once that reaches what a buffer keeps while busy
		(64 KB), the storage the output had given back: a connection sending a large
		burst a pass grew its output from nothing past the burst each time it
		drained, allocating about three times what it sent.
	**/
	@:noCompletion private inline function __makeOutputRoom(count:Int):Void {
		var data:ByteArrayData = __output;
		var needed:Int = data.position + count;
		if (needed > @:privateAccess data.__length && needed >= KEEP_WHILE_BUSY && __cbInstance != null) {
			__growOutput(count);
		}
	}

	/**
		A full output, `count` more bytes to write: what has been sent goes
		from its front, by moving what waits down in place if that leaves a
		quarter of its storage spare, as the input does, and otherwise by
		carrying only what waits into storage from the pool. Without this a
		slow reader's output held what had been sent as well as what waited,
		up to twice its backlog, until the sent part outgrew the rest.

		The storage taken is the size needed, but at least what the output
		held at most in its last burst. The pool's sizes are a quarter apart,
		so storage taken for what is needed is never much more than that; but
		a first burst grows through them a size at a time, copying what it
		holds into each, and the pool keeps each size it passed through for a
		while. A burst like the last takes its size at once: a connection
		sending 1 MB bursts takes 1 MB at its first write past 64 KB.
	**/
	@:noCompletion private function __growOutput(count:Int):Void {
		var data:ByteArrayData = __output;
		var sent:Int = __outputSent;
		var waiting:Int = data.length - sent;
		var capacity:Int = @:privateAccess data.__length;
		var needed:Int = waiting + count;
		if (data.length > __outputPeak) {
			__outputPeak = data.length;
		}
		if (sent > 0 && needed <= capacity - (capacity >> 2)) {
			data.blit(0, data, sent, waiting);
			__output.length = waiting;
			__output.position = waiting;
			__outputSent = 0;
			return;
		}
		// The next size up at least: storage of the same size would only move
		// what waits, as the move in place above does without taking any.
		var pool:crossbyte._internal.socket.StoragePool = __cbInstance.__storagePool();
		var storage:Null<haxe.io.BytesData> = pool.takeFor(needed > capacity ? needed : capacity + 1, __outputHint);
		if (storage == null) {
			return;
		}
		pool.giveGrown(data.__adoptStorage(storage, sent));
		__outputSent = 0;
	}

	/**
		Room at the end of the input for `count` more bytes, its unread bytes
		starting at `readFrom`: where they start once it has made room. From
		what a buffer keeps while busy (64 KB) up, a full input moves its
		unread bytes down in place if that leaves a quarter of its storage
		spare, and otherwise takes storage of the next size up from the
		runtime's pool (`StoragePool`), the unread bytes carried to its front
		and its own given back: a connection receiving a large burst a pass
		grew its input from nothing past the burst each time it drained,
		allocating about three times what it received. Whatever it does, the
		input's position is left where the next byte goes.
	**/
	@:noCompletion private inline function __inputRoomFor(readFrom:Int, count:Int):Int {
		var data:ByteArrayData = __input;
		if (data.length + count > @:privateAccess data.__length && data.length - readFrom + count >= KEEP_WHILE_BUSY && __cbInstance != null) {
			readFrom = __growInput(readFrom, count);
		}
		return readFrom;
	}

	/**
		Storage past what a buffer keeps while busy back to the runtime's pool
		as the connection closes: the output's, whose bytes can no longer be
		sent, and the input's once it has all been read (what is unread stays
		readable). A connection that received a large upload and was closed
		would otherwise take its storage with it, and the next would make its
		own.
	**/
	@:noCompletion private function __storageBackOnClose():Void {
		var pool:Null<crossbyte._internal.socket.StoragePool> = @:privateAccess __cbInstance.__storage;
		if (pool == null) {
			return;
		}
		if (__output != null && @:privateAccess (__output : ByteArrayData).__length > KEEP_WHILE_BUSY) {
			var storage:haxe.io.BytesData = (__output : ByteArrayData).getData();
			__output = __emptyBuffer();
			__outputSent = 0;
			pool.give(storage);
		}
		if (__input != null && __input.position >= __input.length
			&& @:privateAccess (__input : ByteArrayData).__length > KEEP_WHILE_BUSY) {
			var storage:haxe.io.BytesData = (__input : ByteArrayData).getData();
			__input = __emptyBuffer();
			pool.give(storage);
		}
	}

	@:noCompletion private function __growInput(readFrom:Int, count:Int):Int {
		var data:ByteArrayData = __input;
		var unread:Int = data.length - readFrom;
		var capacity:Int = @:privateAccess data.__length;
		var needed:Int = unread + count;
		if (data.length > __inputPeak) {
			__inputPeak = data.length;
		}
		if (needed <= capacity - (capacity >> 2)) {
			data.blit(0, data, readFrom, unread);
			__input.length = unread;
			__input.position = unread;
			return 0;
		}
		// The next size up at least, and what it held at most in its last
		// burst, as output takes (see __growOutput).
		var pool:crossbyte._internal.socket.StoragePool = __cbInstance.__storagePool();
		var storage:Null<haxe.io.BytesData> = pool.takeFor(needed > capacity ? needed : capacity + 1, __inputHint);
		if (storage == null) {
			// Past the largest size the pool keeps: grown as it would be without one.
			return readFrom;
		}
		pool.giveGrown(data.__adoptStorage(storage, readFrom));
		data.position = data.length;
		return 0;
	}
	#end

	/**
		Writes `length` bytes of `bytes` from `offset`, as `writeBytes` does,
		from a plain `Bytes`: for CrossByte's own framers, which hold their
		frames as `Bytes` and wrapped each in a new ByteArray to write it.
		@throws IOError The socket is not open.
		@throws RangeError The range is not within `bytes`.
	**/
	@:noCompletion public function __writeRawBytes(bytes:Bytes, offset:Int, length:Int):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}
		if (offset < 0 || length < 0 || offset > bytes.length || length > bytes.length - offset) {
			throw new RangeError("The supplied index is out of bounds.");
		}

		#if ((cpp || jvm) && !macro)
		__makeOutputRoom(length);
		#end
		@:privateAccess (__output : ByteArrayData).__writeRange(bytes, offset, length);
		__queueWrite();
	}

	/**
		Writes an IEEE 754 double-precision floating-point number to the
		socket.
		@param value The value to write to the socket.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeDouble(value:Float):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeDouble(value);
		__queueWrite();
	}

	/**
		Writes an IEEE 754 single-precision floating-point number to the
		socket.
		@param value The value to write to the socket.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeFloat(value:Float):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeFloat(value);
		__queueWrite();
	}

	/**
		Writes a 32-bit signed integer to the socket.
		@param value The value to write to the socket.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeInt(value:Int):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeInt(value);
		__queueWrite();
	}

	/**
		Writes a string to the socket as UTF-8.
		@param value   The string value to be written.
		@param charSet Accepted for source compatibility and **ignored**. The
					   string is encoded as UTF-8, exactly as `writeUtfBytes`
					   would. Transcode the bytes yourself if you need another
					   encoding.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeMultiByte(value:String, charSet:String):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeUtfBytes(value);
		__queueWrite();
	}

	/**
		Writes an object to the socket, in whichever format `objectEncoding`
		names: HXSF unless it was changed, not AMF.
		@param object The object to be serialized.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeObject(object:Dynamic):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		// As a ByteArray writes one; see readObject. Anything but HXSF wrote
		// nothing, and said nothing.
		__output.objectEncoding = objectEncoding;
		__output.writeObject(object);
		__queueWrite();
	}

	/**
		Writes a 16-bit integer to the socket. The bytes written are as
		follows:
		```
		(v >> 8) & 0xff v & 0xff
		```
		The low 16 bits of the parameter are used; the high 16 bits are
		ignored.
		@param value The value to write to the socket.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeShort(value:Int):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeShort(value);
		__queueWrite();
	}

	/**
		Writes a 32-bit unsigned integer to the socket.
		@param value The value to write to the socket.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeUnsignedInt(value:Int):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeUnsignedInt(value);
		__queueWrite();
	}

	/**
		Writes the following data to the socket: a 16-bit unsigned integer,
		which indicates the length of the specified UTF-8 string in bytes,
		followed by the string itself.
		Before writing the string, the method calculates the number of bytes
		that are needed to represent all characters of the string.
		@param value The string to write to the socket.
		@throws IOError    An I/O error occurred on the socket, or the socket
						   is not open.
		@throws RangeError The length is larger than 65535.
	**/
	public function writeUtf(value:String):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		__output.writeUtf(value);
		__queueWrite();
	}

	/**
		Writes a UTF-8 string to the socket.
		@param value The string to write to the socket.
		@throws IOError An I/O error occurred on the socket, or the socket is
						not open.
	**/
	public function writeUtfBytes(value:String):Void {
		if (__socket == null) {
			throw new IOError("Operation attempted on invalid socket.");
		}

		#if ((cpp || jvm) && !macro)
		__makeOutputRoom(value.length);
		#end
		__output.writeUtfBytes(value);
		__queueWrite();
	}

	@:noCompletion private function __cleanSocket():Void {
		#if !js
		// Out of the poll set before the socket is closed, not after. A poll
		// backend that holds each descriptor with the system (libuv's) must
		// let go of one while it is still open: closed first, a descriptor a
		// child process had inherited would keep its registration, and the
		// loop would wake for it without sleeping, for good.
		if (__cbInstance != null && __socket != null) {
			@:privateAccess
			__cbInstance.deregisterSocket(__socket);
		}
		#end

		try {
			#if nodejs
			// A js.node.net.Socket has no close(). end() flushes what Node
			// still has queued, sends the FIN, and releases the handle once the
			// peer answers, unless the queue is what is being reclaimed, when
			// it goes at once.
			if (__discardOnClose) {
				__socket.destroy();
			} else {
				__socket.end();
			}
			#elseif (js && !nodejs)
			// Detached first, so the close the page reports afterwards does
			// not arrive at a socket already cleaned up and announce it again.
			var page:WebSocket = __socket;
			page.onopen = null;
			page.onmessage = null;
			page.onclose = null;
			page.onerror = null;
			page.close();
			#else
			// Guarded, not left to the catch: natively a call on null is no
			// exception but the end of the process.
			if (__socket != null) {
				__socket.close();
			}
			#end
		} catch (e:Dynamic) {}

		__stopConnecting();
		__resolving = false;
		__tlsHandshaking = false;

		#if !js
		if (__holdingStorage && __cbInstance != null) {
			// Out of the registry's sweep now, or it keeps the connection
			// until the next one.
			__holdingStorage = false;
			@:privateAccess __cbInstance.__socketRegistry.unwatchQuiet(this);
		}
		#end
		#if ((cpp || jvm) && !macro)
		if (__cbInstance != null) {
			__storageBackOnClose();
		}
		#end
		__cbInstance = null;
		__socket = null;
		__connected = false;
		__isDirty = false;
		flushFull = false;
		__waitingForRoom = false;
		__roomNotReported = false;
		__releaseCount();
		#if (js && !nodejs)
		CrossByte.current().removeEventListener(TickEvent.TICK, this_onTick);
		#elseif nodejs
		__clearNodeConnectDeadline();
		__syncNodeTick();
		#else
		__closed = true;
		#end
	}

	/**
		The runtime this socket's connection runs on: the one polling it
		natively, the one flushing its writes on Node, the page's in a
		browser. `__cbInstance` is set only natively, and a WebSocket's on
		Node, so read on its own it would be null on a Node client.
	**/
	@:noCompletion private inline function __runtime():Null<CrossByte> {
		#if nodejs
		return __nodeRuntime != null ? __nodeRuntime : __cbInstance;
		#elseif (js && !nodejs)
		return CrossByte.current();
		#else
		return __cbInstance;
		#end
	}

	@:noCompletion private inline function __stopConnecting():Void {
		if (__isConnecting && __cbInstance != null) {
			__cbInstance.removeEventListener(TickEvent.TICK, __connectingTick);
			__isConnecting = false;
		}
	}

	@:noCompletion private inline function __startConnecting():Void {
		__isConnecting = true;
		// One closure, kept, so the one removed is the one added. On eval two
		// reads of `this_onTick` are two closures that do not compare equal,
		// so removing a fresh one would remove nothing and the socket would
		// go on being ticked (a blocking read there, on a socket with nothing
		// to say), and the runtime would hang.
		if (__connectingTick == null) {
			__connectingTick = this_onTick;
		}
		__cbInstance.addEventListener(TickEvent.TICK, __connectingTick);
	}

	/**
		Bytes have left this socket's buffer for the network, so an
		OUTPUT_PROGRESS is owed. It goes out once the pass ends, one for the
		pass, rather than from inside the flush that moved them: a handler
		that answers by writing the next piece flushes again, and told from
		inside that flush it would write again, as deep as the stack went.

		What a progress handler itself sends is reported at the next pass,
		not this one. The runtime finishes everything a pass asked for before
		it polls again, so otherwise a writer feeding a socket that never
		fills (TLS, slower to encrypt than its reader is to read) would be
		told and write again until it had nothing left, with every other
		connection waiting.
	**/
	@:noCompletion private function __noteProgress():Void {
		if (!hasEventListener(OutputProgressEvent.OUTPUT_PROGRESS)) {
			return;
		}

		__progressOwed = true;
		if (__progressQueued) {
			return;
		}

		var runtime:CrossByte = #if nodejs __nodeRuntime #else __cbInstance #end;
		if (runtime == null) {
			runtime = CrossByte.current();
		}
		if (runtime == null) {
			return;
		}

		__progressQueued = true;
		if (__progressFlush == null) {
			__progressFlush = new SocketProgressFlush(this);
		}
		if (__progressRunning) {
			runtime.__queueNextPassFlush(__progressFlush);
		} else {
			runtime.__queuePassFlush(__progressFlush);
		}
	}

	/** The end of a pass that owes OUTPUT_PROGRESS. **/
	@:noCompletion private function __dispatchProgress():Void {
		__progressQueued = false;
		if (!__progressOwed || __closed) {
			return;
		}
		__progressOwed = false;

		if (!hasEventListener(OutputProgressEvent.OUTPUT_PROGRESS)) {
			return;
		}

		var pending:Int = bytesPending;
		__progressRunning = true;
		try {
			dispatchEvent(new OutputProgressEvent(OutputProgressEvent.OUTPUT_PROGRESS, pending, __sentTotal() + __unsentOwn()));
		} catch (e:Dynamic) {
			__progressRunning = false;
			throw e;
		}
		__progressRunning = false;
	}

	/**
		What the network has taken since the connection opened (on Node
		and in a page, what the platform's queue has), for bytesTotal.
	**/
	@:noCompletion private function __sentTotal():Float {
		return __bytesSent;
	}

	/** What has been read from the network since the connection opened. **/
	@:noCompletion private function __receivedTotal():Float {
		return __bytesReceived;
	}

	/**
		What this side still holds, not yet handed to the system or to the
		platform's queue: with __sentTotal, every byte written, each once.
	**/
	@:noCompletion private function __unsentOwn():Int {
		return __output == null ? 0 : __output.length - __outputSent;
	}

	@:noCompletion private function __tryFlush():Void {
		flushFull = false;

		// This is the retry half of a blocked write, dispatched from the
		// registry's writable queue, so the socket may have been closed in
		// between: by the peer, by the application, or by the overflow
		// policy. There is nothing left to retry, and throwing here would
		// escape into the runtime's dispatch and take down the caller's
		// loop rather than the one connection.
		if (__socket == null) {
			return;
		}

		try {
			flush();
		} catch (e:Dynamic) {
			// Same reasoning, for the error flush() raises itself: a peer
			// that resets the connection makes this throw from inside the
			// registry drain, where an escape costs every other connection
			// in the loop rather than this one. The IO error is dispatched
			// so the owner can react; the connection is left for the read
			// side to reap, unless it has none: see __flushFailed.
			__flushFailed(Std.string(e));
			return;
		}

		if (__onWritableDrain != null) {
			__onWritableDrain();
		}
	}

	/**
		Accounts for a write that took `bytesWritten` of the `pendingLength`
		bytes waiting, from `__outputSent` on.

		What the system took is stepped over rather than cut off: copying
		everything still waiting into a new buffer on every partial write
		would cost, for a peer reading slowly behind a large backlog, a copy
		of the whole backlog per write the kernel only partly took, quadratic
		in the backlog. The buffer
		is compacted only once what has gone is past the threshold and at
		least as large as what remains, so moving the rest down costs no more
		than the writes that emptied the front.
	**/
	@:noCompletion private function __retainPendingOutput(bytesWritten:Int, pendingLength:Int):Void {
		if (bytesWritten > 0) {
			__roomNotReported = false;
		}
		if (bytesWritten >= pendingLength) {
			var waited:Bool = __waitingForRoom;
			__stopWaitingForRoom();
			__isDirty = false;
			if (@:privateAccess (__output : ByteArrayData).__length > KEEP_WHILE_BUSY) {
				#if ((cpp || jvm) && !macro)
				// Its storage back to the runtime's pool for the next burst, and
				// 64 KB of the pool's for this one's, as a buffer keeps while busy.
				if (__cbInstance != null) {
					var pool:crossbyte._internal.socket.StoragePool = __cbInstance.__storagePool();
					var held:Int = __output.length;
					__outputHint = held > __outputPeak ? held : __outputPeak;
					__outputPeak = 0;
					__output.clear();
					pool.give((__output : ByteArrayData).__adoptStorage(pool.take(KEEP_WHILE_BUSY), 0));
				} else {
					__output = __emptyBuffer();
				}
				#else
				__output = __emptyBuffer();
				#end
			} else {
				__output.clear();
			}
			__outputSent = 0;
			// Taken by a flush that was not the poll's, whoever waits on the
			// drain is told by the queue, as it was before it waited.
			if (waited) {
				__queueWrite();
			}
			return;
		}

		if (bytesWritten > 0) {
			__outputSent += bytesWritten;

			var remaining:Int = pendingLength - bytesWritten;
			if (__outputSent >= OUTPUT_COMPACT_THRESHOLD && __outputSent >= remaining) {
				// As __compactInput does: moved down in place natively and on
				// the jvm, copied into a new buffer elsewhere.
				#if ((cpp || jvm) && !macro)
				var data:ByteArrayData = __output;
				if (data.length > __outputPeak) {
					__outputPeak = data.length;
				}
				data.blit(0, data, __outputSent, remaining);
				__output.length = remaining;
				__output.position = remaining;
				#else
				var carried = new ByteArray();
				carried.endian = __endian;
				carried.writeBytes(__output, __outputSent, remaining);
				__output = carried;
				#end
				__outputSent = 0;
			}
		}
		// Left alone while it waits, or each write made meanwhile would add
		// another retry to the queue, for a socket with no room.
		if (!__waitingForRoom) {
			__isDirty = false;
		}
		__waitForRoom();
	}

	/**
		What is written and the system will not take yet waits for the system
		to have room, watched in the poll, which is what wakes the runtime for
		it. On the writable queue alone it would be retried when the runtime
		next woke for something else: on a `POLL` runtime with nothing to read,
		the next frame, which with a body's reader stopped behind this write is
		all there is. A connection then moved what the system held once a
		frame however fast its peer read.

		Off the queue meanwhile, so a peer that has stopped reading costs
		nothing: the poll does not report a socket with no room. A write made
		meanwhile still goes on the queue, which is what holds it to
		`maxOutputBufferSize`.
	**/
	@:noCompletion private function __waitForRoom():Void {
		#if !js
		if (__cbInstance != null && __socket != null && !__roomNotReported) {
			if (!__waitingForRoom) {
				__waitingForRoom = true;
				@:privateAccess __cbInstance.watchWritable(__socket);
			}
			return;
		}
		#end
		__queueWrite();
	}

	/** Nothing is left waiting for room, or nothing that could use it: reported writable, this would wake the poll for good. **/
	@:noCompletion private inline function __stopWaitingForRoom():Void {
		#if !js
		if (__waitingForRoom) {
			__waitingForRoom = false;
			if (__cbInstance != null && __socket != null) {
				@:privateAccess __cbInstance.unwatchWritable(__socket);
			}
		}
		#end
	}

	/**
		The poll said there is room. Written, and nothing taken, the report
		will be made again at once, and the runtime would never sleep: a TLS
		session waiting to read before it can write is one such socket. What
		waits goes back to being asked after once a pass until something is
		taken, which is slower and cannot spin.
	**/
	@:noCompletion private function __flushReported():Void {
		var sent:Float = __bytesSent;
		__tryFlush();
		if (__waitingForRoom && __bytesSent == sent) {
			__stopWaitingForRoom();
			__roomNotReported = true;
			__queueWrite();
		}
	}

	@:noCompletion private inline function __queueWrite():Void {
		#if nodejs
		// Flushed once, at the end of the pass; see __flushPass. Only for a
		// socket of Node's own: a WebSocket's writes wait for its flush().
		if (!__flushQueued && __socket != null && __nodeRuntime != null) {
			__flushQueued = true;
			__nodeRuntime.__queuePassFlush(this);
		}
		#else
		if (__cbInstance == null) {
			return;
		}
		__touched = true;
		if (!__holdingStorage) {
			__holdStorage();
		}
		if (__isDirty == false) {
			__isDirty = true;
			#if !js
			@:privateAccess
			__cbInstance.queueWritable(this.__socket);
			#end
		}
		#end
	}

	public inline function registryOnReadable():Void {
		this_onTick();
	}

	public inline function registryOnWritable():Void {
		#if !js
		// The poll's report rather than the queue's retry, which a write made
		// meanwhile, or one left from before the wait, can still bring here.
		var reported:Bool = __waitingForRoom && __cbInstance != null && @:privateAccess __cbInstance.__socketRegistry.__reportingWritable;
		#end

		// `__isDirty` means "a writable retry is queued", so it is cleared
		// as the queue dispatches. Without this a socket that blocks twice
		// in a row never re-queues (__queueWrite() would see itself as
		// already pending), and its buffered data is stranded silently.
		__isDirty = false;

		#if !js
		if (__isConnecting && !__resolving && !__connected) {
			// The poll reporting a connect that has finished, one way or the
			// other: the tick's own check decides which, as it would have
			// at the next frame. Whatever was written meanwhile goes from
			// there too.
			this_onTick();
			return;
		}
		#end

		// __tryFlush rather than flush: flush() returns early while
		// `flushFull` is set, so calling it here could never recover a
		// fully blocked socket; only clearing that flag first does.
		#if !js
		if (reported) {
			__flushReported();
			return;
		}
		#end
		__tryFlush();
	}

	// Event Handlers
	@:noCompletion private function socket_onClose(_):Void {
		#if (js && !nodejs)
		// The page's WebSocket has closed, from either end. It is cleaned up
		// the way a native socket is, and CLOSE is announced only for a
		// connection that came up: one that never opened has had its
		// ioError, as it would natively.
		var wasConnected:Bool = __connected;
		if (__socket != null) {
			__cleanSocket();
		}
		if (wasConnected) {
			__announceClose();
		}
		#elseif nodejs
		// Node's handle is gone, from either end. Released now as a native
		// socket is, leaving no tick listener behind, and announced once,
		// and only for a connection that came up: a connect that failed has
		// had its ioError.
		var wasConnected:Bool = __connected;
		if (__socket != null) {
			__releaseNode();
		}
		if (wasConnected) {
			__announceClose();
		}
		#else
		__announceClose();
		#end
	}

	@:noCompletion private function socket_onError(e):Void {
		#if nodejs
		// The attempt is over, if it was one: reported here, and not again
		// by its deadline before Node's close arrives.
		__clearNodeConnectDeadline();
		// What Node says went wrong (a refused connection, a certificate its
		// TLS would not accept), for the ioError.
		var message:Dynamic = e == null ? null : Reflect.field(e, "message");
		__dispatchPooledIOError(message == null ? "" : Std.string(message));
		#else
		__dispatchPooledIOError();
		#end
	}

	@:noCompletion private function socket_onMessage(msg:Dynamic):Void {
		// bytesLoaded is what arrived, as natively, not everything still
		// unread.
		#if (js && !nodejs)
		if (__input.position == __input.length) {
			__input.clear();
		}
		var before:Int = __input.length;

		if ((msg.data is String)) {
			__input.position = __input.length;
			var cachePosition = __input.position;
			__input.writeUtfBytes(msg.data);
			__input.position = cachePosition;
		} else {
			var newData:ByteArray = (msg.data : ArrayBuffer);
			newData.readBytes(__input, __input.length);
		}

		var arrived:Int = __input.length - before;
		if (arrived > 0) {
			__bytesReceived += arrived;
			__dispatchPooledSocketData(arrived, 0);
			__checkInputLimit();
		}
		#elseif nodejs
		if (__input.position == __input.length) {
			__input.clear();
		}

		// Node hands out Buffers backed by a shared pool, so only the chunk's
		// own region is read (taking .buffer whole would pick up unrelated
		// data either side of it), and it is copied straight into the input,
		// once.
		var chunk:Uint8Array = cast msg;
		@:privateAccess (__input : ByteArrayData).__appendView(chunk);

		if (chunk.length > 0) {
			__bytesReceived += chunk.length;
			__dispatchPooledSocketData(chunk.length, 0);
			__checkInputLimit();
		}
		#end
	}

	#if nodejs
	/**
	 * The handlers every Node socket needs, whether this side dialled it or
	 * `ServerSocket` accepted it. Shared so the two cannot come to report
	 * arriving data, a failure or a close differently, which is the whole of
	 * what a socket is from a caller's side.
	 *
	 * A connect handler is not among them: an accepted socket is connected
	 * already, and there is no second event to wait for.
	 */
	@:noCompletion private function __bindNodeSocket(node:NodeSocket):Void {
		node.setNoDelay(true);

		// Each one contained. These run from Node's event loop, not from
		// anything of CrossByte's, so a listener that threw (a data handler
		// meeting input it could not parse, say) would throw into Node,
		// which ends the process, and every other connection with it.
		//
		// And each one only while `node` is the connection held. A socket let
		// go of goes on reporting (its close comes a turn after its error,
		// and after close() or connect() its end and close), which must not
		// be taken for the connection that replaced it: a connect retried
		// from the ioError of a refused one would be released by the refused
		// one's close, and connected with nothing to write to.
		node.on(SocketEvent.Data, function(chunk) {
			if (__socket != node) {
				return;
			}
			try {
				socket_onMessage(chunk);
			} catch (e:Dynamic) {
				__contain(e, ProgressEvent.SOCKET_DATA);
			}
		});
		node.on(SocketEvent.End, function() {
			if (__socket != node) {
				return;
			}
			try {
				socket_onEnd();
			} catch (e:Dynamic) {
				__contain(e, Event.PEER_CLOSE);
			}
		});
		node.on(SocketEvent.Error, function(error:Dynamic) {
			if (__socket != node) {
				return;
			}
			try {
				socket_onError(error);
			} catch (e:Dynamic) {
				__contain(e, IOErrorEvent.IO_ERROR);
			}
		});
		node.on(SocketEvent.Close, function(_) {
			if (__socket != node) {
				return;
			}
			try {
				socket_onClose(null);
			} catch (e:Dynamic) {
				__contain(e, Event.CLOSE);
			}
		});
	}

	/**
		The peer's FIN: it will send nothing more. What happens next is
		`peerShutdownPolicy`'s, as it is at the Eof a native read meets.

		Node makes the choice itself unless asked not to: a socket without
		`allowHalfOpen` ends its own side as soon as the peer does, ignoring
		`HALF_OPEN`, so a peer that half-closed to say "that is my request"
		would never get its answer. Every socket is made half-open, and this
		decides.
	**/
	@:noCompletion private function socket_onEnd():Void {
		if (__socket == null) {
			return;
		}

		__peerShutdown = true;

		if (peerShutdownPolicy == HALF_OPEN) {
			__dispatchPooledSimpleEvent(Event.PEER_CLOSE);
			return;
		}

		// CLOSE: the end of the connection, as natively. end() sends what is
		// still queued, then this side's FIN.
		var wasConnected:Bool = __connected;
		__cleanSocket();
		if (wasConnected) {
			__announceClose();
		}
	}

	/**
		Lets go of a socket Node has already closed: the bookkeeping of
		`__cleanSocket`, without asking Node to close it again.
	**/
	@:noCompletion private function __releaseNode():Void {
		__stopConnecting();
		__releaseCount();
		__clearNodeConnectDeadline();
		__cbInstance = null;
		__socket = null;
		__connected = false;
		__isDirty = false;
		flushFull = false;
		__syncNodeTick();
	}

	/**
		A listener threw from inside one of Node's callbacks: logged, and this
		connection closed, since whatever it was in the middle of cannot be
		trusted to be finished. The rest of the process carries on.
	**/
	@:noCompletion private function __contain(error:Dynamic, event:String):Void {
		CrossByte.__socketListenerThrew(error, this, 'A "$event" listener threw, and the connection it was handling was closed');

		try {
			if (__socket != null) {
				close();
			}
		} catch (_:Dynamic) {}
	}

	/**
	 * Wraps a connection Node has already accepted.
	 *
	 * `ServerSocket` reaches the same place on a native target by setting these
	 * fields itself, because there the accepted thing is a `sys.net.Socket` and
	 * has to be registered for polling. Here there is nothing to register
	 * (Node delivers the bytes), so what is left is the state a connected
	 * socket has, and it is set here rather than there so that `connect()` and
	 * `accept` produce the same object.
	 *
	 * @param node The socket Node handed to the server's connection listener.
	 * @param cbInstance The runtime whose ticks will flush this socket's writes.
	 */
	@:allow(crossbyte.net.ServerSocket)
	@:noCompletion private static function __adoptNodeSocket(node:NodeSocket, cbInstance:CrossByte):Socket {
		var socket = new Socket();

		socket.__socket = node;
		socket.__connected = true;
		socket.__closed = false;
		socket.__timestamp = Timer.stamp();
		socket.__host = node.remoteAddress;
		socket.__port = node.remotePort;

		socket.__output = new ByteArray();
		socket.__output.endian = socket.__endian;

		socket.__input = new ByteArray();
		socket.__input.endian = socket.__endian;

		socket.__cbInstance = cbInstance;
		socket.__nodeRuntime = cbInstance;
		socket.__bindNodeSocket(node);

		return socket;
	}

	/**
		Ticked only while a writer is feeding the socket through
		`__onWritableDrain`, which it expects to be asked again whether or not
		anything drained, rather than every Node socket for as long as it is
		open (a visit a tick for each of thousands of idle connections): a
		write asks for its own flush at the end of the pass.
	**/
	@:noCompletion private function __syncNodeTick():Void {
		var wanted:Bool = __socket != null && __onWritableDrain != null && __nodeRuntime != null;
		if (wanted && !__ticking) {
			__ticking = true;
			__nodeRuntime.addEventListener(TickEvent.TICK, this_onTick);
		} else if (!wanted && __ticking) {
			__ticking = false;
			if (__nodeRuntime != null) {
				__nodeRuntime.removeEventListener(TickEvent.TICK, this_onTick);
			}
		}
	}

	/**
		The end of a pass in which something was written: flushed, and the
		streaming writer, if there is one, offered the room (what the
		registry's writable queue does natively). Contained, since this runs
		from Node's own loop.
	**/
	@:noCompletion public function __flushPass():Void {
		__flushQueued = false;
		if (__socket == null) {
			return;
		}

		try {
			try {
				flush();
			} catch (e:Dynamic) {
				// As the registry's retry does natively: the owner is told,
				// and the connection left for the read side to reap.
				__dispatchPooledIOError(Std.string(e));
				return;
			}
			if (__onWritableDrain != null) {
				__onWritableDrain();
			}
		} catch (e:Dynamic) {
			__contain(e, "writable");
		}
	}
	#end

	@:noCompletion private function socket_onOpen(_):Void {
		#if nodejs
		__clearNodeConnectDeadline();
		#end
		__connected = true;
		__closed = false;
		__dispatchPooledSimpleEvent(Event.CONNECT);
	}

	@:noCompletion private function this_onTick(?event:TickEvent):Void {
		#if (js && !nodejs)
		if (__socket != null) {
			// The page sends what its WebSocket holds without a word, so
			// progress is that shrinking between ticks: read before this
			// tick's flush adds to it.
			if (__socket.bufferedAmount < __pageBuffered) {
				__noteProgress();
			}
			flush();
			__pageBuffered = __socket.bufferedAmount;
		}
		#elseif nodejs
		// Data arrives on Node through the data event, not by polling, and a
		// write asks for its own flush at the end of the pass, so a Node
		// socket is ticked only while a writer is feeding it through
		// __onWritableDrain (see __syncNodeTick). The flush pushes what that
		// writer wrote since the last one.
		if (__socket != null) {
			flush();

			// And then whoever is feeding this socket in slices. On the native
			// targets that call comes from `registryOnWritable`, which the poll
			// registry makes when the descriptor reports writable; Node has no
			// registry and no descriptor, so it is made here, or a streamed
			// response would write its head and first slice and then wait
			// forever on a drain that could not arrive.
			//
			// Once per tick rather than per write: the pump bounds itself by
			// the watermark and by a burst budget, so it writes only what the
			// peer has made room for however often it is asked.
			if (__onWritableDrain != null) {
				__onWritableDrain();
			}
		}
		#else
		if (__socket == null) {
			return;
		}

		if (__resolving) {
			// The name is still being looked up, so there is no connect to
			// ask the socket about yet: only the attempt's deadline, which
			// counts the lookup. A resolver that never answers is not waited
			// on past it.
			if (__pastDeadline()) {
				__cleanSocket();
				__dispatchPooledIOError("Connection failed: " + __host + " was not looked up within " + connectTimeout + " s", IOErrorEvent.TIMEOUT_ERROR_ID);
			}
			return;
		}

		var doConnect = false;
		var doClose = false;
		var doPeerClose = false;
		// Why a connect failed, where there is more to say than that it did,
		// and whether what failed it was the deadline.
		var failure:Null<String> = null;
		var timedOut:Bool = false;

		if (!connected && !__tlsHandshaking) {
			// Asked about on both sets. A connect that fails is reported in the
			// exception set on Windows and never becomes writable, so watching
			// writability alone would leave a refused connection here until
			// the connect timeout (twenty seconds by default, for a refusal
			// the operating system reported in two).
			//
			// POSIX reports a failed connect as writable instead, so there the
			// connect is announced and the failure surfaces on the first read.
			// Watching the exception set costs nothing there and closes the gap
			// on Windows.
			var r = SysSocket.select([], [__socket], [__socket], 0);

			#if ((java || jvm) && !macro)
			// Settled by whichever select reached it first (the runtime's
			// poll as often as this one), and that one filed the reason on the
			// socket: NIO closes a channel whose connect failed, so this select
			// finds nothing, and the refusal would wait out the connect deadline.
			if (r.write.length == 0 && r.others.length == 0 && __socket.__connectFailure != null) {
				failure = __socket.__connectFailure;
				doClose = true;
			}
			#end

			#if (cpp && !macro)
			// Writable is not connected. POSIX makes a refused or unreachable
			// connect writable too, so on Linux and macOS a refusal would be
			// announced as CONNECT and then, at the first read, a CLOSE (a
			// hangup, which a caller does not retry), where Windows, which
			// reports it in the exception set, says ioError. SO_ERROR tells
			// the two apart, and says why.
			if (r.write.length > 0 && r.write[0] == __socket) {
				failure = crossbyte._internal.net.NativeSocketAddress.connectError(__socket);
				if (failure != null) {
					r.write.resize(0);
					doClose = true;
				}
			}
			#end

			if (r.write.length > 0 && r.write[0] == __socket) {
				#if !macro
				if (secure) {
					// TCP is up, and TLS is next: CONNECT once it is done.
					__beginTlsHandshake();
				} else {
					doConnect = true;
				}
				#else
				doConnect = true;
				#end
			} else if (r.others.length > 0 && r.others[0] == __socket) {
				// Never came up, so closeWasConnected stays false below and this
				// leaves as an ioError rather than a CLOSE. A connection that
				// failed is a different fact from one that hung up.
				doClose = true;
				#if (cpp && !macro)
				if (failure == null) {
					failure = crossbyte._internal.net.NativeSocketAddress.connectError(__socket);
				}
				#elseif ((java || jvm) && !macro)
				if (failure == null) {
					failure = __socket.__connectFailure;
				}
				#end
			}
		}

		#if !macro
		if (!connected && __tlsHandshaking) {
			// Stepped from the tick and from the poll alike; a failure is
			// terminal, and closes the attempt now rather than at its deadline.
			failure = __stepTlsHandshake();
			if (failure != null) {
				doClose = true;
			} else if (!__tlsHandshaking) {
				doConnect = true;
			}
		}
		#end

		if (!connected && !doConnect && !doClose && __pastDeadline()) {
			// The deadline counts the TLS handshake with the connect.
			doClose = true;
			timedOut = true;
			failure = __tlsHandshaking ? "the TLS handshake did not finish within " + connectTimeout + " s" : __host + " was not connected within "
				+ connectTimeout + " s";
		}

		var bLength = 0;
		var readPos:Int = 0;
		var appending:Bool = false;
		// What this pass may take under maxInputBufferSize.
		var room:Int = 0x7FFFFFFF;

		if ((connected || doConnect) && !__peerShutdown && !__inputPaused) {
			// Arrivals are appended to the existing buffer, which grows
			// geometrically and keeps its capacity, rather than a fresh Bytes
			// per arrival with the whole unread backlog copied into it.
			__compactInput();
			readPos = __input.position;
			room = __inputRoom(__input.length - readPos);
		}

		if (room <= 0) {
			// Full, and the application has not read: nothing more is read
			// until it does, and TCP's window holds the peer back.
			__pauseInput();
		} else if ((connected || doConnect) && !__peerShutdown && !__inputPaused) {
			__input.position = __input.length;
			appending = true;

			var scratch:Bytes = __scratch();

			try {
				var l:Int;
				var want:Int;

				do {
					want = room - bLength;
					if (want > scratch.length) {
						want = scratch.length;
					}
					#if !eval
					if (secure && want < TLS_RECORD) {
						// A whole record or none: a TLS read asked for less
						// leaves the rest of its record decrypted inside the
						// session, where no poll can see it, and the socket
						// would wait on the peer for bytes it already holds.
						want = TLS_RECORD;
					}
					#end
					// Nothing waiting is -1 rather than an exception: the read
					// that finds the socket dry ends every pass that fills the
					// buffer, and every TLS pass that ends on a whole record.
					l = __tryRead(scratch, 0, want);
					if (l < 0) {
						break;
					}
					if (l == 0) {
						throw new Eof();
					}

					if (l > 0) {
						#if ((cpp || jvm) && !macro)
						readPos = __inputRoomFor(readPos, l);
						#end
						// As Bytes: writeBytes takes a ByteArray, which would be
						// made around the scratch for every read.
						@:privateAccess (__input : ByteArrayData).__writeRange(scratch, 0, l);
						bLength += l;
					}
					// The eval gate below runs inside this try on purpose: a
					// select failure on a dying socket lands in the catches and
					// closes the connection, the same as a failed read.
					//
					// A full TLS record reads on as a full buffer does: it
					// never fills the buffer, so otherwise every TLS read would
					// end its pass, and an upload be read a record a pass. Not on
					// eval, whose sockets block: a read past the last record
					// there waits for the peer's next one.
				} while (bLength < READ_BUDGET && bLength < room
					&& (l == want #if !eval || (secure && l >= TLS_RECORD) #end)
					#if eval && __evalShouldKeepReading() #end);
			} catch (e:Eof) {
				// The peer sent FIN. That is all this says: it will send no
				// more. Whether it is still reading (half-closed and waiting
				// for an answer) or gone entirely is not knowable here, and
				// a write would succeed either way by reaching only the kernel
				// send buffer. So the fact is recorded and the policy decides.
				__peerShutdown = true;

				if (peerShutdownPolicy == HALF_OPEN) {
					doPeerClose = true;
				} else {
					doClose = true;
				}
			} catch (e:Error) {
				if (!__isBlockedError(e)) {
					doClose = true;
				}
			} catch (e:Dynamic) {
				doClose = true;
			}

			// Stopped with its share of the pass taken, or at the input limit
			// with the application perhaps about to read: what is left is
			// read before the loop waits, not after it.
			if ((bLength >= READ_BUDGET || bLength >= room) && !doClose && __cbInstance != null) {
				@:privateAccess __cbInstance.__noteMoreToRead();
			}
		}

		if (bLength > 0) {
			__bytesReceived += bLength;
			__touched = true;
			if (!__holdingStorage) {
				__holdStorage();
			}
		}
		if (appending) {
			// Restored whether the loop ended cleanly, at EOF, or on a throw:
			// leaving the write cursor in place would make the next read look
			// like consumed data to every reader below.
			__input.position = readPos;
		}

		// The lifecycle verdict is taken from the state this tick observed,
		// before anything below mutates it, so that ordering the three
		// dispatches does not change which of them fires. A close decided
		// while still connected is a peer hangup (CLOSE); one decided before
		// the connection ever came up is a failure (ioError).
		// A connect that completes this tick counts as connected for the verdict
		// below: the peer sent data, so the connection came up. Without the
		// `|| doConnect` a one-shot peer (accept, write, close) whose data and
		// FIN arrive in the same tick the connect completes would be reported as a
		// failed connection (ioError) rather than a hangup after a clean exchange
		// (CLOSE).
		var closeWasConnected:Bool = connected || doConnect;

		// CONNECT, then any data, then CLOSE. A tick can legitimately carry
		// all three: the handshake completes, the peer's first burst is
		// already buffered, and its FIN is right behind it. The connect is
		// announced even when the close is decided in the same tick: the
		// connection did come up, and a listener that sets up its data
		// handling on CONNECT must run before the data and the close reach
		// it, and without CONNECT the close would read as an ioError.
		if (doConnect) {
			__connected = true;
			__stopConnecting();
			#if ((cpp || java || jvm) && !macro)
			if (__receiveBufferRequest > 0 || __sendBufferRequest > 0) {
				// Once more, now the handshake is done: macOS sizes a socket's
				// buffers from its route as it connects, over what was asked
				// before (loopback: 326,640 B where 24 KB was asked).
				__applyBufferRequests(__socket);
			}
			#end
			@:privateAccess
			__cbInstance.registerSocket(__socket);
			// Connected: from here it is watched for reading only.
			@:privateAccess
			__cbInstance.unwatchWritable(__socket);
			__dispatchPooledSimpleEvent(Event.CONNECT);
			// Closed by a listener: nothing more is announced, and what this
			// tick decided (a close the peer's hangup asked for, in the same
			// tick on macOS) is not acted on a second time, which would
			// natively call close() on the socket the listener's close had let
			// go: a null dereference that ends the process.
			if (__socket == null) {
				return;
			}
		}

		// Data is delivered before the close is announced, or the last bytes
		// of every connection whose final payload arrived in the same tick as
		// its FIN would be lost: a listener that tears down on CLOSE would
		// never see them, and one that tried to read them from the CLOSE
		// handler would hit a socket already nulled by __cleanSocket() and
		// throw IOError out of the tick dispatch, taking down the runtime
		// loop rather than the one connection.
		if (bLength > 0) {
			__dispatchPooledSocketData(bLength, 0);
			// As after CONNECT: a data listener may close it.
			if (__socket == null) {
				return;
			}
		}

		// Announced after the data for the same reason CLOSE is: the peer's
		// last bytes and its FIN routinely arrive in one tick, and a listener
		// that tears down here must have seen them first.
		if (doPeerClose && !doClose) {
			__dropReadInterest();
			__dispatchPooledSimpleEvent(Event.PEER_CLOSE);
			if (__socket == null) {
				return;
			}
		}

		if (bLength > 0 && !doClose && !__peerShutdown) {
			// Once the application has had what arrived: still holding the
			// limit unread, it is not reading.
			if (__checkInputLimit()) {
				return;
			}
		}

		if (doClose) {
			__cleanSocket();
			if (closeWasConnected) {
				__announceClose();
			} else {
				__dispatchPooledIOError(failure != null ? "Connection failed: " + failure : "Connection failed", timedOut ? IOErrorEvent.TIMEOUT_ERROR_ID : 0);
			}
		}

		if (__socket != null) {
			try {
				flush();
			} catch (e:IOError) {
				__flushFailed(e.message);
			}
		}
		#end
	}

	#if !js
	/**
		The socket's read without an exception for "would block": -1 then, 0
		at the end of the stream. Through the std override's own, except in
		the macro context, where this class is typed against Haxe's std
		socket and never runs.
	**/
	@:noCompletion private inline function __tryRead(buf:Bytes, pos:Int, len:Int):Int {
		#if macro
		return try __socket.input.readBytes(buf, pos, len) catch (_:Eof) 0;
		#else
		return @:privateAccess __socket.__tryRead(buf, pos, len);
		#end
	}

	/** The socket's write as `__tryRead` reads: the bytes taken, or -1 for a full send buffer. **/
	@:noCompletion private inline function __tryWrite(buf:Bytes, pos:Int, len:Int):Int {
		#if macro
		return __socket.output.writeBytes(buf, pos, len);
		#else
		return @:privateAccess __socket.__tryWrite(buf, pos, len);
		#end
	}

	/**
		Whether the attempt under way has run past `connectTimeout`. A
		timeout of 0 or less is no deadline, on every target.
	**/
	@:noCompletion private inline function __pastDeadline():Bool {
		return connectTimeout > 0 && haxe.Timer.stamp() - __timestamp > connectTimeout;
	}

	/**
		Takes the socket out of the poll set's reads, once nothing more will
		be read from it. It stays open, and what is written to it still goes:
		the writable queue does not ask the poll set.

		A peer's end of stream is readable for good, so a half-open socket
		left in the set would be reported on every poll (a POLL loop spinning
		a whole core per connection held that way, re-entering a handler
		that had nothing to read), and each report would flush again, so a
		write that failed would be reported again every time: 25,566
		ioErrors in half a second on a TLS 1.2 connection.
	**/
	@:noCompletion private function __dropReadInterest():Void {
		if (__cbInstance != null && __socket != null) {
			@:privateAccess
			__cbInstance.deregisterSocket(__socket);
			// Out of the poll altogether, and only its reads are to go: what
			// was written still waits for room, whether or not this reads.
			if (__waitingForRoom) {
				@:privateAccess __cbInstance.watchWritable(__socket);
			}
		}
	}
	#end

	/** A buffer of no storage, in this socket's byte order. **/
	@:noCompletion private inline function __emptyBuffer():ByteArray {
		var empty:ByteArray = new ByteArray();
		empty.endian = __endian;
		return empty;
	}

	/**
		This socket's buffers hold storage from its traffic: its registry
		asks it every few seconds whether it has been quiet. Natively and on
		the jvm; Node's sockets, which no registry holds, keep theirs.
	**/
	@:noCompletion private function __holdStorage():Void {
		#if !js
		if (__cbInstance != null) {
			__holdingStorage = true;
			@:privateAccess __cbInstance.__socketRegistry.watchQuiet(this);
		}
		#end
	}

	/**
		Asked by the registry every few seconds while this socket holds
		buffer storage. One that has read and written nothing since it was
		last asked lets go of what its buffers hold (an idle connection
		would otherwise keep the largest message it had ever sent and
		received, about 49 KB after one of 16 KB each way, for as long as it
		was open), unless the application has left something unread or the
		peer has not taken something written. Its pooled events go too. False once there is
		nothing more to let go of, or the socket has closed.
	**/
	@:noCompletion public function __releaseIfQuiet():Bool {
		if (__socket == null) {
			__holdingStorage = false;
			return false;
		}
		if (__touched) {
			__touched = false;
			return true;
		}
		var kept:Bool = false;
		if (__input != null) {
			if (__input.position >= __input.length) {
				if (@:privateAccess (__input : ByteArrayData).__length > 0) {
					__input = __emptyBuffer();
				}
			} else {
				kept = true;
			}
		}
		if (__output != null) {
			if (__output.length <= __outputSent && !flushFull) {
				if (@:privateAccess (__output : ByteArrayData).__length > 0) {
					__output = __emptyBuffer();
					__outputSent = 0;
				}
			} else {
				kept = true;
			}
		}
		#if ((java || jvm) && !macro)
		// The jvm socket's views over the storage let go of, or they keep it.
		@:privateAccess __socket.__forgetViews();
		#end
		if (!__pooledConnectEventInUse) {
			__pooledConnectEvent = null;
		}
		if (!__pooledCloseEventInUse) {
			__pooledCloseEvent = null;
		}
		if (!__pooledSocketDataEventInUse) {
			__pooledSocketDataEvent = null;
		}
		if (!__pooledIOErrorEventInUse) {
			__pooledIOErrorEvent = null;
		}
		__holdingStorage = kept;
		return kept;
	}

	/**
		How many bytes this pass may read with `held` unread, under
		`maxInputBufferSize`: all it likes with no limit; 0 at the limit, to
		stop reading (`PAUSE`); and at the limit under `CLOSE`, one, to see
		whether the peer sent past it.
	**/
	@:noCompletion private inline function __inputRoom(held:Int):Int {
		var limit:Int = maxInputBufferSize;
		if (limit <= 0) {
			return 0x7FFFFFFF;
		}
		if (held < limit) {
			return limit - held;
		}
		return inputOverflowPolicy == CLOSE ? 1 : 0;
	}

	/**
		Applies `maxInputBufferSize` once the application has had what
		arrived: at it, reading stops (`PAUSE`); past it, the connection is
		closed (`CLOSE`). True when the connection was closed.
	**/
	@:noCompletion private function __checkInputLimit():Bool {
		var limit:Int = maxInputBufferSize;
		if (limit <= 0 || __socket == null || __input == null) {
			return false;
		}
		var held:Int = __input.length - __input.position;
		#if (js && !nodejs)
		// A page's WebSocket cannot be told to stop.
		if (held > limit) {
			__overflowInput(held, limit);
			return true;
		}
		#else
		if (inputOverflowPolicy == CLOSE) {
			if (held > limit) {
				__overflowInput(held, limit);
				return true;
			}
		} else if (held >= limit) {
			__pauseInput();
		}
		#end
		return false;
	}

	/**
		A peer sent past `maxInputBufferSize` under `CLOSE`: the owner is told
		why, and the connection closed, what was written going first.
	**/
	@:noCompletion private function __overflowInput(held:Int, limit:Int):Void {
		__dispatchPooledIOError('Socket input reached $held bytes unread, past its $limit byte limit (maxInputBufferSize): the application is not reading what arrives.');
		if (__socket != null) {
			close();
		}
	}

	/**
		Stops reading at `maxInputBufferSize` until the application has read
		below it. Natively the socket leaves the poll set's reads (it would
		be reported readable on every pass, with nothing read, and spin a POLL
		loop), and its registry asks it once a pass whether to go on; on Node
		Node's socket is paused, and asked each tick. What arrives meanwhile
		waits in the system's buffer, and TCP's window holds the peer back.
		What is written still goes: the writable queue does not ask the poll
		set.
	**/
	@:noCompletion private function __pauseInput():Void {
		if (__inputPaused || __socket == null) {
			return;
		}
		__inputPaused = true;
		#if nodejs
		(__socket : NodeSocket).pause();
		if (__inputPauseTick == null) {
			__inputPauseTick = __nodeInputTick;
		}
		if (__nodeRuntime != null && !__inputWatched) {
			__inputWatched = true;
			__nodeRuntime.addEventListener(TickEvent.TICK, __inputPauseTick);
		}
		#elseif !js
		__dropReadInterest();
		if (__cbInstance != null && !__inputWatched) {
			__inputWatched = true;
			@:privateAccess __cbInstance.__socketRegistry.watchInputPause(this);
		}
		#end
	}

	/**
		Stops this socket's reading for as long as `hold` is set, whatever it
		holds, and lets it go on. What `__pauseInput` does at the limit, for an
		owner reading as it goes that has somewhere it cannot put more: an
		HTTP request's body with its reader paused. Waiting for
		`maxInputBufferSize` would hold 16 MiB more for each such connection.
		Reading goes on from here, not from the next time the registry asks.
	**/
	@:noCompletion public function __holdInput(hold:Bool):Void {
		__inputHeld = hold;
		if (hold) {
			__pauseInput();
			return;
		}
		if (__inputPaused && __socket != null && __input != null) {
			var limit:Int = maxInputBufferSize;
			if (limit <= 0 || __input.length - __input.position < limit) {
				__resumeInput();
			}
		}
	}

	#if nodejs
	@:noCompletion private function __nodeInputTick(_:TickEvent):Void {
		if (!__inputStillPaused() && __nodeRuntime != null) {
			__nodeRuntime.removeEventListener(TickEvent.TICK, __inputPauseTick);
		}
	}
	#end

	/**
		Whether reading still waits on the application: asked once a pass by
		the registry, and on Node each tick. Below the limit again (or the
		connection gone) it reads again, and says so.
	**/
	@:noCompletion public function __inputStillPaused():Bool {
		if (!__inputPaused) {
			__inputWatched = false;
			return false;
		}
		if (__socket == null || __input == null) {
			__inputPaused = false;
			__inputWatched = false;
			return false;
		}
		if (__inputHeld) {
			return true;
		}
		var limit:Int = maxInputBufferSize;
		if (limit > 0 && __input.length - __input.position >= limit) {
			return true;
		}
		__resumeInput();
		__inputWatched = false;
		return false;
	}

	/** Reading goes on, after `__pauseInput`. **/
	@:noCompletion private function __resumeInput():Void {
		__inputPaused = false;
		#if nodejs
		(__socket : NodeSocket).resume();
		#elseif !js
		if (__cbInstance != null && !__peerShutdown) {
			// Back in the poll set, read in this pass's poll if anything is
			// waiting (in the kernel, or on the jvm in the TLS session, which
			// the registry asks every socket it polls about).
			@:privateAccess __cbInstance.registerSocket(__socket);
			@:privateAccess __cbInstance.__noteMoreToRead();
		}
		#end
	}

	/**
		A flush that failed for a reason other than a full send buffer, from
		inside the runtime's own dispatch: the owner is told. A socket still
		reading is left for its read side to reap: that side sees the same
		end and reads whatever arrived before it. One that reads nothing more
		is closed here, since nothing else ever would: it would be reported
		again at every chance, and held for good.
	**/
	@:noCompletion private function __flushFailed(message:String):Void {
		// Nothing more goes, and the poll reports a dead socket as writable.
		__stopWaitingForRoom();
		__dispatchPooledIOError(message);

		if (__socket == null || !__peerShutdown) {
			return;
		}

		var wasConnected:Bool = __connected;
		__cleanSocket();
		if (wasConnected) {
			__announceClose();
		}
	}

	#if eval
	/**
		Whether the read loop above may safely go round again after a read
		that filled the shared read buffer.

		That loop re-reads whenever a read fills the buffer. On targets with
		real non-blocking sockets the extra read raises `Blocked` once the
		burst is exhausted; on eval `setBlocking` is a no-op (see the vendored
		sys.net.Socket), the descriptor stays blocking, and that same extra
		read parks the whole runtime thread until the peer sends more or
		closes. Any inbound burst of exactly a multiple of the read buffer size
		bytes would therefore hang the interpreter. A zero-timeout select is the
		only non-blocking readability signal the eval target offers, so loop
		continuation is gated on it there, and on it alone, leaving the
		Blocked-driven exit untouched everywhere else.

		TLS is the exception, and deliberately keeps the Blocked-driven exit: a
		select on the raw descriptor reports the *socket*, not the TLS
		session. mbedtls reads whole records at a time, so plaintext already
		decrypted into its buffer is invisible to select: gating on it would
		report "nothing pending" while a complete message sat decrypted and
		unread, stranding it until the peer happened to send more. A read
		that may block is recoverable; silently withheld payload is not.
	**/
	@:noCompletion private function __evalShouldKeepReading():Bool {
		if (secure) {
			return true;
		}

		return SysSocket.select([__socket], [], [], 0).read.length > 0;
	}
	#end

	@:noCompletion private function __dispatchPooledSimpleEvent(type:String):Void {
		if (!hasEventListener(type)) {
			return;
		}

		#if (crossbyte_fresh_events || crossbyte_check_events)
		__dispatchFresh(new Event(type));
		#else
		var pooledEvent:Event;
		var inUse:Bool;
		switch (type) {
			case Event.CONNECT:
				pooledEvent = __pooledConnectEvent;
				inUse = __pooledConnectEventInUse;
			case Event.CLOSE:
				pooledEvent = __pooledCloseEvent;
				inUse = __pooledCloseEventInUse;
			default:
				dispatchEvent(new Event(type));
				return;
		}

		if (inUse) {
			dispatchEvent(new Event(type));
			return;
		}

		if (pooledEvent == null) {
			pooledEvent = new Event(type);
			switch (type) {
				case Event.CONNECT: __pooledConnectEvent = pooledEvent;
				case Event.CLOSE: __pooledCloseEvent = pooledEvent;
				default:
			}
		} else {
			pooledEvent.reuse();
		}

		switch (type) {
			case Event.CONNECT: __pooledConnectEventInUse = true;
			case Event.CLOSE: __pooledCloseEventInUse = true;
			default:
		}

		try {
			dispatchEvent(pooledEvent);
		} catch (error:Dynamic) {
			switch (type) {
				case Event.CONNECT: __pooledConnectEventInUse = false;
				case Event.CLOSE: __pooledCloseEventInUse = false;
				default:
			}
			Arrivals.rethrow(error);
		}

		switch (type) {
			case Event.CONNECT: __pooledConnectEventInUse = false;
			case Event.CLOSE: __pooledCloseEventInUse = false;
			default:
		}
		#end
	}

	/**
		An event of its own, dispatched: what the pooled dispatches below do
		under `-D crossbyte_fresh_events` or `-D crossbyte_check_events`, the
		second killing it once it has been dispatched, or a listener threw.
	**/
	@:noCompletion private function __dispatchFresh(event:Event):Void {
		try {
			dispatchEvent(event);
		} catch (error:Dynamic) {
			Arrivals.doneWith(event);
			Arrivals.rethrow(error);
		}
		Arrivals.doneWith(event);
	}

	@:noCompletion private function __dispatchPooledSocketData(bytesLoaded:UInt, bytesTotal:UInt):Void {
		if (!hasEventListener(ProgressEvent.SOCKET_DATA)) {
			return;
		}

		#if (crossbyte_fresh_events || crossbyte_check_events)
		__dispatchFresh(new ProgressEvent(ProgressEvent.SOCKET_DATA, bytesLoaded, bytesTotal));
		#else
		if (__pooledSocketDataEventInUse) {
			dispatchEvent(new ProgressEvent(ProgressEvent.SOCKET_DATA, bytesLoaded, bytesTotal));
			return;
		}

		if (__pooledSocketDataEvent == null) {
			__pooledSocketDataEvent = new ProgressEvent(ProgressEvent.SOCKET_DATA, bytesLoaded, bytesTotal);
		} else {
			__pooledSocketDataEvent.bytesLoaded = bytesLoaded;
			__pooledSocketDataEvent.bytesTotal = bytesTotal;
			__pooledSocketDataEvent.reuse();
		}

		__pooledSocketDataEventInUse = true;
		try {
			dispatchEvent(__pooledSocketDataEvent);
		} catch (error:Dynamic) {
			__pooledSocketDataEventInUse = false;
			Arrivals.rethrow(error);
		}
		__pooledSocketDataEventInUse = false;
		#end
	}

	@:noCompletion private function __dispatchPooledIOError(text:String = "", id:Int = 0):Void {
		if (!hasEventListener(IOErrorEvent.IO_ERROR)) {
			return;
		}

		#if (crossbyte_fresh_events || crossbyte_check_events)
		__dispatchFresh(new IOErrorEvent(IOErrorEvent.IO_ERROR, text, id));
		#else
		if (__pooledIOErrorEventInUse) {
			dispatchEvent(new IOErrorEvent(IOErrorEvent.IO_ERROR, text, id));
			return;
		}

		if (__pooledIOErrorEvent == null) {
			__pooledIOErrorEvent = new IOErrorEvent(IOErrorEvent.IO_ERROR, text, id);
		} else {
			@:privateAccess {
				__pooledIOErrorEvent.text = text;
				__pooledIOErrorEvent.errorId = id;
			}
			__pooledIOErrorEvent.reuse();
		}

		__pooledIOErrorEventInUse = true;
		try {
			dispatchEvent(__pooledIOErrorEvent);
		} catch (error:Dynamic) {
			__pooledIOErrorEventInUse = false;
			Arrivals.rethrow(error);
		}
		__pooledIOErrorEventInUse = false;
		#end
	}

	// Get & Set Methods
	@:noCompletion private function get_bytesAvailable():Int {
		return __input.bytesAvailable;
	}

	@:noCompletion private function get_bytesPending():Int {
		return outputBufferLength;
	}

	@:noCompletion private function get_connected():Bool {
		return __connected;
	}

	@:noCompletion private function get_endian():Endian {
		return __endian;
	}

	@:noCompletion private function set_endian(value:Endian):Endian {
		__endian = value;

		if (__input != null)
			__input.endian = value;
		if (__output != null)
			__output.endian = value;

		return __endian;
	}

	// The ends read null and 0 until the socket has them (before connect(),
	// after close(), and on the jvm, hl and neko while a connect is still
	// under way, where the system has no local end to report yet) rather
	// than dereferencing what is not there: on the jvm an RPC session
	// started on a connection still connecting would throw.

	@:noCompletion private function get_localAddress():String {
		#if nodejs
		return __socket == null ? null : __socket.localAddress;
		#elseif (js && !nodejs)
		return __refuseEndpoint("localAddress");
		#else
		// Canonical, because the platforms disagree: hxcpp renders `::1` and
		// the jvm `0:0:0:0:0:0:0:1` for the same address. DatagramSocket
		// compresses too (its doc names this very difference), so an
		// application comparing what it bound against what it was told back
		// gets the same over UDP and TCP.
		var local = __localEnd();
		return local == null ? null : crossbyte._internal.net.IPv6.compress(local.host.toString());
		#end
	}

	@:noCompletion private function get_localPort():Int {
		#if nodejs
		var port:Null<Int> = __socket == null ? null : __socket.localPort;
		return port == null ? 0 : port;
		#elseif (js && !nodejs)
		return __refuseEndpoint("localPort");
		#else
		var local = __localEnd();
		return local == null ? 0 : local.port;
		#end
	}

	@:noCompletion private function get_remoteAddress():String {
		#if nodejs
		return __socket == null ? null : __socket.remoteAddress;
		#elseif (js && !nodejs)
		return __refuseEndpoint("remoteAddress");
		#else
		__readPeer();
		return __peerAddress;
		#end
	}

	#if !js
	// The far end of the connection, read once: it does not change while the
	// connection lasts, and reading it is a getpeername call, a Host and a
	// string each time (for every response an HTTP server sends). Kept
	// against the socket it was read from, so a new connection, which is a
	// new socket, reads it afresh; and only once connected, so an address
	// asked for mid-connect is not the one kept.
	@:noCompletion private var __peerOf:Null<SysSocket> = null;
	@:noCompletion private var __peerAddress:String = null;
	@:noCompletion private var __peerPort:Int = 0;

	// The local end as the system reports it, or null when it has none to
	// report: no socket, or one whose connect has not given it an end yet.
	@:noCompletion private function __localEnd():Null<{host:sys.net.Host, port:Int}> {
		return __socket == null ? null : try __socket.host() catch (_:Dynamic) null;
	}

	@:noCompletion private function __readPeer():Void {
		if (__peerOf != null && __peerOf == __socket) {
			return;
		}
		var peer = __socket == null ? null : try __socket.peer() catch (_:Dynamic) null;
		if (peer == null) {
			__peerAddress = null;
			__peerPort = 0;
			__peerOf = null;
			return;
		}
		__peerAddress = crossbyte._internal.net.IPv6.compress(peer.host.toString());
		__peerPort = peer.port;
		__peerOf = __connected ? __socket : null;
	}
	#end

	@:noCompletion private function get_alpnProtocol():Null<String> {
		if (__socket == null) {
			return null;
		}

		#if nodejs
		// Only a TLS socket carries the field, and Node reports `false` rather
		// than null when the handshake negotiated nothing.
		var negotiated:Dynamic = (cast __socket : Dynamic).alpnProtocol;
		return Std.isOfType(negotiated, String) ? negotiated : null;
		#elseif cpp
		// A plain TCP client reaches here too; sys.ssl.Socket extends
		// sys.net.Socket, so the cast is only safe for a secure one, which
		// `secure` says, without asking the socket's type each time.
		return secure ? AlpnSocket.negotiated(cast __socket) : null;
		#elseif ((java || jvm) && !macro)
		// Through the type, kept from the macro context as
		// registryHasBufferedInput is: naming JvmSslSocket pulls its java.nio
		// imports into the initialisation macro's context, where the java
		// package is unreachable. A plain client socket is not one, and
		// answers null.
		var tls = Std.downcast(__socket, crossbyte._internal.socket._jvm.JvmSsl.JvmSslSocket);
		if (tls == null) {
			return null;
		}
		return try {
			tls.getAlpn();
		} catch (e:Dynamic) {
			null;
		}
		#else
		return null;
		#end
	}

	@:noCompletion private function get_remotePort():Int {
		#if nodejs
		var port:Null<Int> = __socket == null ? null : __socket.remotePort;
		return port == null ? 0 : port;
		#elseif (js && !nodejs)
		return __refuseEndpoint("remotePort");
		#else
		__readPeer();
		return __peerPort;
		#end
	}

	#if (js && !nodejs)
	/**
	 * The four endpoint accessors refuse here in a browser, whose WebSocket
	 * has no `host()` or `peer()`, saying what is wrong rather than throwing
	 * a TypeError about a missing method.
	 *
	 * Typed as returning whatever the caller expects so one helper serves both
	 * the String and the Int accessors. It never returns.
	 */
	@:noCompletion private function __refuseEndpoint<T>(what:String):T {
		throw new IllegalOperationError("Socket." + what
			+ " is not available in a browser: the connection is a WebSocket held by the page, and a page is not told either end of it.");
	}
	#end

	/**
		Whether the TLS layer is holding bytes `select` cannot see.

		Asked through the jvm socket's type, kept from the macro context
		(where naming `JvmSslSocket` would pull `java.nio` in, and the build
		fail on "cannot access the java package while in a macro"), rather
		than dynamically: the registry asks every TLS socket this on every
		pump, and at 2,001 idle ones a dynamic call costs 150 to 245 us a
		pump.
	**/
	@:noCompletion public function registryHasBufferedInput():Bool {
		#if ((java || jvm) && !macro)
		if (!secure || __socket == null) {
			return false;
		}

		var tls = Std.downcast(__socket, crossbyte._internal.socket._jvm.JvmSsl.JvmSslSocket);
		if (tls == null) {
			return false;
		}
		return try {
			tls.hasBufferedInput();
		} catch (e:Dynamic) {
			false;
		}
		#else
		return false;
		#end
	}

	@:noCompletion private function get_registryClosed():Bool {
		return __closed || __socket == null;
	}

	@:noCompletion private inline function __cleanupFailedConnect():Void {
		#if !js
		// Watched in the poll set once the connect was under way; out of it
		// before the socket closes, as in __cleanSocket.
		if (__cbInstance != null && __socket != null) {
			@:privateAccess
			__cbInstance.deregisterSocket(__socket);
		}
		#end
		if (__socket != null) {
			try {
				#if nodejs
				// destroy() rather than the end() a clean close uses: a connect
				// that failed has nothing queued worth flushing, and there may
				// be no peer to send a FIN to.
				__socket.destroy();
				#else
				__socket.close();
				#end
			} catch (_:Dynamic) {}
		}
		__socket = null;
		__cbInstance = null;
		__connected = false;
		__isConnecting = false;
		__resolving = false;
		__tlsHandshaking = false;
		__isDirty = false;
		flushFull = false;
		__closed = true;
		#if nodejs
		__clearNodeConnectDeadline();
		#end
	}

	@:noCompletion private inline function __isBlockedError(error:Dynamic):Bool {
		return crossbyte._internal.socket.BlockedError.isBlocked(error);
	}

	@:noCompletion private inline function get_peerShutdown():Bool {
		return __peerShutdown;
	}

	/**
		Shuts down one or both directions of the connection.

		`shutdown(false, true)` is the half-close: it sends FIN, telling the
		peer this side will write nothing further, while leaving this side able
		to read whatever the peer still has to say. It is how a great many
		hand-rolled TCP protocols mark the end of a request, and the only
		end-of-request signal available to one that does not length-prefix.

		The socket stays open either way. Closing is still `close()`.
	**/
	public function shutdown(read:Bool, write:Bool):Void {
		if (__socket == null) {
			return;
		}

		if (read) {
			// Nothing more will be read, and the read loop must stop trying:
			// on some targets a shut read direction reports Eof forever, which
			// would otherwise re-enter the policy branch every tick, and it is
			// readable for good, so it leaves the poll set's reads too.
			__peerShutdown = true;
			#if !js
			__dropReadInterest();
			#end
		}

		#if (js && !nodejs)
		throw new IllegalOperationError("Socket.shutdown() is not available in a browser: a WebSocket closes both directions at once, so there is no half to close.");
		#end

		try {
			#if nodejs
			// end() is the write half, and it is the half that matters: it is
			// the FIN that tells a peer no more requests are coming. Node has
			// no read half to shut (there is no shutdown(SHUT_RD) on a
			// stream), so pausing is the closest thing, and it at least stops
			// data arriving for a direction the caller has declared finished.
			if (write) {
				__socket.end();
			}

			if (read) {
				__socket.pause();
			}
			#else
			__socket.shutdown(read, write);
			#end
		} catch (e:Dynamic) {
			// A peer that has already gone makes this fail, and there is
			// nothing to recover: the direction being asked for is closed
			// either way. Reported as a close rather than raised, so tearing
			// down a dead connection is not itself an error path.
			close();
		}
	}
}

/**
	Sends a socket's owed OUTPUT_PROGRESS when the runtime's pass ends; see
	`Socket.__noteProgress`. A holder of its own, so that on Node, where the
	socket already flushes its writes at the end of the pass, the two stay
	apart.
**/
@:noCompletion @:dox(hide)
private class SocketProgressFlush implements crossbyte.core._internal.PassFlush {
	private final __socket:Socket;

	public function new(socket:Socket) {
		__socket = socket;
	}

	public function __flushPass():Void {
		@:privateAccess __socket.__dispatchProgress();
	}
}
