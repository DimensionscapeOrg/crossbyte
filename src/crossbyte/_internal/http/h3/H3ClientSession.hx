package crossbyte._internal.http.h3;

import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicStream;
import crossbyte._internal.http.h2.hpack.HpackHeader;
import haxe.io.Bytes;

/**
	A client's HTTP/3 connection: the requests on it, and those waiting for
	it, from before its QUIC handshake is done.

	A request starts once the handshake is done and the server allows
	another stream. The connection is kept between requests, until either
	side lets it idle out or the server says it is going away.
**/
final class H3ClientSession {
	/** The largest response header section taken, as a connection tells its server. **/
	public static inline var MAX_FIELD_SECTION:Int = 64 * 1024;

	public final quic:QuicConnection;

	/** The HTTP/3 connection, once the handshake is done. **/
	public var connection(default, null):Null<H3Connection> = null;

	/** Whether it takes requests no more: it has ended, or the server is going away. **/
	public var retired(default, null):Bool = false;

	/**
		Asked once the handshake is done, before anything is sent: why the
		server is not to be spoken to after all, or null when it is.
	**/
	public var onConnected:Null<Void->Null<String>> = null;

	/** The connection has ended: every request on it has been told. **/
	public var onClosed:Null<Void->Void> = null;

	/** When the last request on it ended. **/
	public var idleSince(default, null):Float;

	private final __waiting:Array<H3ClientRequest> = [];
	private final __active:Array<H3ClientRequest> = [];

	public function new(quic:QuicConnection) {
		this.quic = quic;
		idleSince = haxe.Timer.stamp();
		quic.onHandshake = __onHandshake;
		quic.onClosed = __onClosedEarly;
		quic.onStreamsAllowed = __startWaiting;
	}

	/** How many requests are on it or waiting for it. **/
	public var active(get, never):Int;

	private inline function get_active():Int {
		return __waiting.length + __active.length;
	}

	/** Sends `request`, as soon as it may be. **/
	public function send(request:H3ClientRequest):Void {
		__waiting.push(request);
		__startWaiting();
	}

	/** Gives `request` up, for `reason`, whether or not it has been sent. **/
	public function cancel(request:H3ClientRequest, reason:String):Void {
		if (__waiting.remove(request)) {
			__settleIdle();
			request.fail(reason, false);
		} else if (request.stream != null) {
			request.stream.abandon(reason);
		}
	}

	/** Ends the connection. **/
	public function close():Void {
		retired = true;
		if (connection != null) {
			connection.close();
		} else {
			quic.close(H3ErrorCode.NO_ERROR, "");
		}
	}

	private function __onHandshake():Void {
		var refusal:Null<String> = onConnected == null ? null : onConnected();
		if (refusal != null) {
			retired = true;
			__failWaiting(refusal, false);
			quic.close(H3ErrorCode.NO_ERROR, "");
			return;
		}
		connection = new H3Connection(quic, MAX_FIELD_SECTION);
		connection.onClosed = __onConnectionClosed;
		connection.onGoAway = __onGoAway;
		connection.start();
		__startWaiting();
	}

	private function __startWaiting():Void {
		if (connection == null || connection.closed || retired) {
			return;
		}
		while (__waiting.length > 0) {
			var stream:Null<QuicStream> = quic.openStream(true);
			if (stream == null) {
				// The server's limit; more come as requests end.
				return;
			}
			var request:H3ClientRequest = __waiting.shift();
			__active.push(request);
			quic.keepAlive = true;
			var sent:H3ClientStream = new H3ClientStream(connection, stream, request.method);
			request.stream = sent;
			sent.maxBodySize = request.maxBodySize;
			sent.onDone = _ -> __finished(request);
			sent.send(request.scheme, request.authority, request.path, request.fields, request.body);
			request.sentAt = haxe.Timer.stamp();
		}
	}

	private function __finished(request:H3ClientRequest):Void {
		__active.remove(request);
		__settleIdle();
		if (request.onDone != null) {
			request.onDone(request);
		}
	}

	private function __settleIdle():Void {
		idleSince = haxe.Timer.stamp();
		if (__active.length == 0) {
			quic.keepAlive = false;
			if (retired && __waiting.length == 0 && connection != null) {
				connection.close();
			}
		}
	}

	/** The server takes no request from `id` up: those it never will are handed back, to go elsewhere. **/
	private function __onGoAway(id:Float):Void {
		retired = true;
		__failWaiting("The server is closing the connection", true);
		for (request in __active.copy()) {
			if (request.stream.id >= id) {
				request.stream.reject();
			}
		}
		__settleIdle();
	}

	private function __failWaiting(reason:String, retry:Bool):Void {
		var waiting:Array<H3ClientRequest> = __waiting.copy();
		__waiting.resize(0);
		for (request in waiting) {
			request.fail(reason, retry);
		}
	}

	/** The connection ended before its handshake was done. **/
	private function __onClosedEarly():Void {
		retired = true;
		__failWaiting("Connecting failed" + (quic.closeReason == "" ? "" : ": " + quic.closeReason), false);
		if (onClosed != null) {
			onClosed();
		}
	}

	private function __onConnectionClosed():Void {
		retired = true;
		__failWaiting("The connection closed", true);
		if (onClosed != null) {
			onClosed();
		}
	}
}
