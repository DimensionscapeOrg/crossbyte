package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	One QUIC stream (RFC 9000 §2, §3): an ordered, flow-controlled byte
	stream in one direction or both, multiplexed with the others on its
	connection.

	The low two bits of its ID say who opened it and which way it runs:
	bit 0 is the opener (0 client, 1 server), bit 1 the direction (0 both
	ways, 1 the opener's way only).

	Writing buffers; the connection sends what flow control and congestion
	allow. Reading takes what has arrived in order. Callbacks run on the
	connection's thread, during `receive` or `send`.
**/
final class QuicStream {
	public final id:Int;
	public final connection:QuicConnection;

	/** Whether this side may write: a bidirectional stream, or a unidirectional one it opened. **/
	public final canWrite:Bool;

	/** Whether this side may read: a bidirectional stream, or a unidirectional one the peer opened. **/
	public final canRead:Bool;

	/** Called when data, the end, or a reset arrives. **/
	public var onReadable:Null<QuicStream->Void> = null;

	/** Called when everything written, and the end, has been acknowledged. **/
	public var onComplete:Null<QuicStream->Void> = null;

	/**
		Called once some of what was written has gone out, so `unsent` has
		fallen: where a writer that waits for room writes more. Never in the
		middle of a send.
	**/
	public var onWritable:Null<QuicStream->Void> = null;

	/** Called when the peer asks this side to stop sending, which resets the stream's sending half. **/
	public var onStopped:Null<QuicStream->Void> = null;

	/** The peer's RESET_STREAM error code once it has reset its side; -1 otherwise. **/
	public var resetByPeer(default, null):Float = -1.0;

	/** The peer's STOP_SENDING error code once it has asked this side to stop; -1 otherwise. **/
	public var stopRequested(default, null):Float = -1.0;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private final __send:QuicSendBuffer = new QuicSendBuffer();

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private final __recv:QuicRecvBuffer = new QuicRecvBuffer();

	/** How far the peer lets this side write. **/
	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __peerMaxData:Float;

	/** How far this side lets the peer write, as last advertised. **/
	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __localMaxData:Float;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __window:Float;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __maxStreamDataPending:Bool = false;

	/** This side's reset: its code, and whether the frame still has to go (again). -1 when not reset. **/
	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __resetCode:Float = -1.0;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __resetPending:Bool = false;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __resetAcked:Bool = false;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __stopCode:Float = -1.0;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __stopPending:Bool = false;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __completeReported:Bool = false;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __closedCounted:Bool = false;

	/** Whether this is among the streams `onWritable` is to be called for. **/
	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private var __wentOut:Bool = false;

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private function new(connection:QuicConnection, id:Int, local:Bool, peerMaxData:Float, localMaxData:Float) {
		this.connection = connection;
		this.id = id;
		var bidirectional:Bool = (id & 2) == 0;
		canWrite = bidirectional || local;
		canRead = bidirectional || !local;
		__peerMaxData = peerMaxData;
		__localMaxData = localMaxData;
		__window = localMaxData;
	}

	public var isBidirectional(get, never):Bool;

	private inline function get_isBidirectional():Bool {
		return (id & 2) == 0;
	}

	/** Queues `length` bytes of `data` to send. **/
	public function write(data:Bytes, offset:Int = 0, length:Int = -1):Void {
		if (!canWrite || __resetCode >= 0) {
			throw 'stream $id cannot be written';
		}
		if (length < 0) {
			length = data.length - offset;
		}
		__send.write(data, offset, length);
		connection.__streamWritten(this);
	}

	/** Ends this side of the stream after what has been written. **/
	public function finish():Void {
		if (!canWrite || __resetCode >= 0 || __send.finWritten) {
			return;
		}
		__send.finish();
		connection.__streamWritten(this);
	}

	/** Bytes written and not yet acknowledged. **/
	public var buffered(get, never):Int;

	private inline function get_buffered():Int {
		return __send.buffered;
	}

	/** Bytes written that have never been sent: waiting for flow control or congestion control to let them go. **/
	public var unsent(get, never):Int;

	private inline function get_unsent():Int {
		return __send.unsent;
	}

	/** Bytes of what was written that have been sent at least once. **/
	public var sent(get, never):Float;

	private inline function get_sent():Float {
		return __send.sentOffset;
	}

	/** Whether this side has reset its sending half, so that it takes nothing more. **/
	public var isReset(get, never):Bool;

	private inline function get_isReset():Bool {
		return __resetCode >= 0;
	}

	/** Whether this side has asked the peer to stop sending: nothing more will be read. **/
	public var isStopped(get, never):Bool;

	private inline function get_isStopped():Bool {
		return __stopCode >= 0;
	}

	/** Bytes that can be read in order now. **/
	public var readable(get, never):Int;

	private inline function get_readable():Int {
		return __recv.readable;
	}

	/** Reads up to `length` bytes. Returns how many were read, 0 when none are waiting. **/
	public function read(target:Bytes, offset:Int, length:Int):Int {
		if (!canRead || resetByPeer >= 0) {
			return 0;
		}
		var n:Int = __recv.read(target, offset, length);
		if (n > 0) {
			connection.__streamRead(this, n);
		}
		return n;
	}

	/** Everything readable, as one `Bytes`. **/
	public function readAll():Bytes {
		var out:Bytes = Bytes.alloc(readable);
		read(out, 0, out.length);
		return out;
	}

	/** Whether the peer's side has ended and every byte of it has been read. **/
	public var finished(get, never):Bool;

	private inline function get_finished():Bool {
		return __recv.finished;
	}

	/** Abandons this side's sending with `errorCode`: RESET_STREAM (RFC 9000 §19.4). **/
	public function reset(errorCode:Float):Void {
		if (!canWrite || __resetCode >= 0 || __send.allAcked) {
			return;
		}
		__resetCode = errorCode;
		__resetPending = true;
		connection.__streamWritten(this);
	}

	/** Asks the peer to stop sending, with `errorCode`: STOP_SENDING (RFC 9000 §19.5). **/
	public function stopSending(errorCode:Float):Void {
		if (!canRead || __stopCode >= 0 || __recv.finished || resetByPeer >= 0) {
			return;
		}
		__stopCode = errorCode;
		__stopPending = true;
		connection.__streamDiscarded(this);
		connection.__streamWritten(this);
	}

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private function __peerReset(code:Float):Void {
		resetByPeer = code;
		__recv.discard();
	}

	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private function __peerStop(code:Float):Void {
		if (stopRequested >= 0) {
			return;
		}
		stopRequested = code;
		reset(code);
		if (onStopped != null) {
			onStopped(this);
		}
	}

	/** Whether the stream is done with in both directions, and its state can go. **/
	@:allow(crossbyte._internal.quic.QuicConnection)
	@:noCompletion private function __isClosed():Bool {
		var sendDone:Bool = !canWrite || __send.allAcked || __resetAcked;
		var recvDone:Bool = !canRead || __recv.finished || resetByPeer >= 0;
		return sendDone && recvDone;
	}
}
