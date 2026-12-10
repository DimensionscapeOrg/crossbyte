package crossbyte._internal.http;

// Not built for the browser, for the same reason as the rest of the server.
#if !(js && !nodejs)
import crossbyte._internal.http.h2.H2ServerRequest;
import crossbyte._internal.http.h2.H2StreamError;
import crossbyte._internal.http.h2.hpack.HpackHeader;
import crossbyte._internal.http.h3.H3Error;
import crossbyte._internal.http.h3.H3ErrorCode;
import crossbyte._internal.http.h3.H3Stream;
import crossbyte._internal.quic.QuicStream;
import crossbyte.http.HTTPRequestHandler;
import haxe.io.Bytes;

/**
	One request a client sends over HTTP/3, as it arrives, and its
	response's stream, until every byte of the response is acknowledged or
	one side gives it up.
**/
@:access(crossbyte.http.HTTPRequestHandler)
final class H3ServerStream extends H3Stream {
	public final owner:H3ConnectionHandler;

	/** Its head, once that has arrived; `H2ServerRequest`, whose rules HTTP/3 shares. **/
	public var request(default, null):Null<H2ServerRequest> = null;

	/** The handler it was given to at its head, its body still to come. **/
	public var handler:Null<HTTPRequestHandler> = null;

	public var writer:Null<H3ResponseWriter> = null;

	/** The client has given it up, or this side has. **/
	public var gone(default, null):Bool = false;

	/** Its response has been written to the end. **/
	public var responded(default, null):Bool = false;

	/** When it was opened, and when something last arrived for it; both moved on past a wait of this side's. **/
	public var openedAt:Float;

	public var heardAt:Float;

	/** Whether the body is stopped by whoever reads it. **/
	public var holding(default, null):Bool = false;

	private var __heldAt:Float = 0.0;

	/** Whether the body waits for room in what the connection, or the server, may hold. **/
	public var starved:Bool = false;

	/** What it has of `HTTPServerConfig.maxRequestBodyMemory`. **/
	public var charge:Int = 0;

	/** Bytes of header section held while the body arrives. **/
	public var sectionSize:Int = 0;

	/** The response's progress when the stall check last looked, and when it is given up if there has been none. **/
	public var sentMark:Float = 0.0;

	public var stallAt:Float = 0.0;

	private var __body:Null<Bytes> = null;
	private var __bodyLength:Int = 0;

	public function new(owner:H3ConnectionHandler, quic:QuicStream) {
		super(owner.connection, quic);
		this.owner = owner;
		openedAt = haxe.Timer.stamp();
		heardAt = openedAt;
		quic.onStopped = _ -> {
			// The client wants no response; what is left of its request is
			// of no use either.
			stopReading(H3ErrorCode.REQUEST_CANCELLED);
			giveUp(true);
		};
		quic.onComplete = _ -> owner.completed(this);
	}

	/** Whether the request is still arriving. **/
	public var receiving(get, never):Bool;

	private inline function get_receiving():Bool {
		return !ended && !gone;
	}

	private function onHead(fields:Array<HpackHeader>, truncated:Bool):Bool {
		heardAt = haxe.Timer.stamp();
		if (truncated) {
			request = H2ServerRequest.withHeadersTooLarge(id, fields);
			request.startedAt = openedAt;
			owner.serve(this);
			stopReading(H3ErrorCode.NO_ERROR);
			return true;
		}

		var partial:Bool = !quic.finished;
		try {
			request = H2ServerRequest.fromHeaders(id, fields, null, partial);
		} catch (error:H2StreamError) {
			throw new H3Error(MESSAGE_ERROR, error.message, false);
		}
		// RFC 9114 §4.3.1: one of the two, and no two that differ.
		var host:Null<String> = request.header("host");
		if (request.authority.length == 0 ? (host == null || host.length == 0) : (host != null && host != request.authority)) {
			throw new H3Error(MESSAGE_ERROR, "a request whose :authority and host do not say one host", false);
		}
		request.startedAt = openedAt;
		if (partial) {
			sectionSize = connection.decoder.sectionSize;
			owner.admit(this);
		}
		return true;
	}

	private function dataRoom(want:Int):Int {
		if (request.bodyStreamed) {
			return holding ? 0 : want;
		}
		return owner.room(this, want);
	}

	private function onData(bytes:Bytes, offset:Int, length:Int):Void {
		heardAt = haxe.Timer.stamp();
		__bodyLength += length;
		var limit:Int = owner.config.maxRequestBodySize;
		var tooLarge:Bool = limit >= 0 && __bodyLength > limit;
		if (request.bodyStreamed) {
			if (tooLarge) {
				__overflow();
				return;
			}
			try {
				request.holdToLength(__bodyLength, false);
			} catch (error:H2StreamError) {
				throw new H3Error(MESSAGE_ERROR, error.message, false);
			}
			if (handler != null && !handler.__takeBodyData(bytes, offset, length) && !ended) {
				__hold();
			}
			return;
		}
		if (tooLarge) {
			__body = null;
			owner.release(this);
			__overflow();
			return;
		}
		__append(bytes, offset, length);
	}

	private function __append(bytes:Bytes, offset:Int, length:Int):Void {
		var held:Null<Bytes> = __body;
		if (held == null || held.length < __bodyLength) {
			// The length the client declared, where it is within reach of what
			// has come; a declaration alone makes this hold nothing.
			var size:Int = held == null ? 4096 : held.length * 2;
			while (size < __bodyLength) {
				size *= 2;
			}
			var declared:Int = request.declaredLength;
			if (declared >= __bodyLength && declared < size) {
				size = declared;
			}
			var grown:Bytes = Bytes.alloc(size);
			if (held != null) {
				grown.blit(0, held, 0, __bodyLength - length);
			}
			__body = held = grown;
		}
		held.blit(__bodyLength - length, bytes, offset, length);
	}

	/** The body is larger than the server takes: answered `413`, and the rest of it not read. **/
	private function __overflow():Void {
		request.tooLarge = true;
		owner.serve(this);
		stopReading(H3ErrorCode.NO_ERROR);
	}

	private function onEnd():Void {
		try {
			if (request.bodyStreamed) {
				request.holdToLength(__bodyLength, true);
			} else {
				var body:Null<Bytes> = __body;
				if (body != null && body.length != __bodyLength) {
					body = body.sub(0, __bodyLength);
				}
				__body = null;
				request.attachBody(body);
			}
		} catch (error:H2StreamError) {
			throw new H3Error(MESSAGE_ERROR, error.message, false);
		}
		owner.serve(this);
	}

	private function onReset(code:Float):Void {
		quic.reset(H3ErrorCode.REQUEST_CANCELLED);
		giveUp(true);
	}

	private function onRefused(code:H3ErrorCode, reason:String):Void {
		giveUp(true);
	}

	public function onConnectionClosed():Void {
		gone = true;
		owner.release(this);
	}

	/** The request did not all arrive in time: answered `408`, unless the wait was this side's, for room. **/
	public function expire():Void {
		__body = null;
		owner.release(this);
		if (request == null) {
			// Not even its head: there is nothing to answer.
			refuse(REQUEST_INCOMPLETE, "its head did not arrive in time");
			return;
		}
		if (starved && !request.bodyStreamed) {
			reject();
			return;
		}
		request.timedOut = true;
		request.waitedForRoom = starved;
		owner.serve(this);
		stopReading(H3ErrorCode.NO_ERROR);
	}

	/** Turns the request away unserved, which tells its client it may send it again (RFC 9114 §4.1.1). **/
	public function reject():Void {
		cancel(H3ErrorCode.REQUEST_REJECTED);
		giveUp(false);
	}

	/** Stops a streamed body, or lets it go on; stopped, its clocks stop too. **/
	public function holdBody(hold:Bool):Void {
		if (request == null || !request.bodyStreamed || hold == holding) {
			return;
		}
		if (hold) {
			__hold();
			return;
		}
		holding = false;
		var now:Float = haxe.Timer.stamp();
		openedAt += now - __heldAt;
		heardAt = now;
		resume();
	}

	private inline function __hold():Void {
		holding = true;
		__heldAt = haxe.Timer.stamp();
	}

	/** Its body is to be read as it arrives, and begins held: nothing is ready to take it yet. **/
	public function streamBody():Void {
		request.bodyStreamed = true;
		__hold();
	}

	/** Its response has been written to the end. **/
	public function responseEnded():Void {
		responded = true;
		if (!ended) {
			// Answered before it was all sent: the rest is not wanted
			// (RFC 9114 §4.1.1).
			stopReading(H3ErrorCode.NO_ERROR);
		}
		owner.answered();
	}

	/**
		The stream is given up, by the client (`theirs`) or this side: whoever
		is answering it is told, and everything it held let go.
	**/
	public function giveUp(theirs:Bool):Void {
		if (gone) {
			return;
		}
		gone = true;
		owner.abandoned(this, theirs && !responded);
		if (writer != null && !responded) {
			writer.abandoned();
		}
	}
}
#end
