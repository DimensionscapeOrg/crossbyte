package crossbyte.net;

import crossbyte.io.ByteArrayInput;
import crossbyte.net.Protocol;
import crossbyte.io.ByteArray;

/**
 * Common connection contract shared by the concrete CrossByte stream transports.
 *
 * `INetConnection` exposes lightweight callbacks rather than event dispatch for
 * the hot path. `onData` receives a readable `ByteArrayInput`, while `onReady`,
 * `onClose`, and `onError` report lifecycle changes.
 */
interface INetConnection {
	/** Remote peer address. */
	public var remoteAddress(get, never):String;
	/** Remote peer port. */
	public var remotePort(get, never):Int;
	/** Local bound address. */
	public var localAddress(get, never):String;
	/** Local bound port. */
	public var localPort(get, never):Int;
	/** Transport protocol implemented by this connection. */
	public var protocol:Protocol;
	/** `true` after the transport is connected and usable. */
	public var connected(get, never):Bool;
	/** Enables or disables delivery to `onData`. */
	public var readEnabled(get, set):Bool;
	/** Timestamp of the most recent inbound payload, in CrossByte uptime seconds. */
	public var inTimestamp(default, null):Float;
	/** Timestamp of the most recent outbound payload, in CrossByte uptime seconds. */
	public var outTimestamp(default, null):Float;
	/**
		Every byte sent since the connection opened, CrossByte's own framing
		included where it frames, as a running `Float` total; see
		`NetConnectionBase.bytesSent`. A connection of the application's own
		counts what it can, or says 0.
	**/
	public var bytesSent(get, never):Float;
	/** Every byte received since the connection opened; see `NetConnectionBase.bytesReceived`. */
	public var bytesReceived(get, never):Float;
	/** How many messages were sent; see `NetConnectionBase.messagesSent`. */
	public var messagesSent(get, never):Float;
	/** How many times `onData` was called; see `NetConnectionBase.messagesReceived`. */
	public var messagesReceived(get, never):Float;
	/**
		Called when incoming data is available.

		What it is handed is the application's to keep, unlike an event's
		payload: over TCP and WebSocket the connection's own input, read
		from as bytes arrive, and over reliable UDP, WebRTC and local IPC a
		message of its own.
	**/
	public var onData(get, set):ByteArrayInput->Void;
	/**
		Called once, when the connection is over, however it ended (closed
		by either end, failed, or timed out), with why: `Reason.Closed` for a
		plain close, the reason `onError` was given when an error or a
		timeout ended it, and otherwise what the transport knows: the code
		and reason a WebSocket peer closed with as `Reason.Code`, for one.
		Nothing is called after it.
	**/
	public var onClose(get, set):Reason->Void;
	/**
		Called when a connect fails (`Reason.Timeout` when its deadline
		passed) or the transport reports an error. Reads stop, and
		`onClose` follows.
	**/
	public var onError(get, set):Reason->Void;
	/** Called once the connection becomes ready for I/O. */
	public var onReady(get, set):Void->Void;
	/** Exposes the concrete transport wrapper for transport-specific escapes. */
	public function expose():Transport;
	/**
		Sends `data`, all of its `length` bytes, over the active transport.

		`data` is valid only during the call: the caller may write over it, or
		reuse its storage, as soon as this returns. `RPCSession` does, writing
		every frame it sends in one buffer. A transport that keeps bytes to
		send later (queued behind a slow peer, gathered for the end of the
		runtime's pass, held for a retransmission) copies them before it
		returns, as every transport CrossByte ships does; keeping `data`
		itself would send whatever was written over it next.

		`-D crossbyte_check_events` poisons each RPC frame as soon as this
		returns, so a transport that kept one sends garbage that a test sees;
		`-D crossbyte_fresh_events` frames each in a buffer of its own, for a
		transport that cannot yet copy.
	**/
	public function send(data:ByteArray):Void;
	/**
		Closes the connection; `onClose` is told `Reason.Closed` if it had
		not already ended. On one that has, it does nothing.
	**/
	public function close():Void;
}
