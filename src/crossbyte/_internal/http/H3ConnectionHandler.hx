package crossbyte._internal.http;

// Not built for the browser, for the same reason as the rest of the server.
#if !(js && !nodejs)
import crossbyte._internal.http.RequestBodyMemory.BodyRoomWaiter;
import crossbyte._internal.http.h2.H2ServerConnection;
import crossbyte._internal.http.h2.H2ServerRequest;
import crossbyte._internal.http.h3.H3Connection;
import crossbyte._internal.http.h3.H3ErrorCode;
import crossbyte._internal.http.h3.H3Stream;
import crossbyte._internal.php.PHPBridge;
import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicStream;
import crossbyte.core.CrossByte;
import crossbyte.http.HTTPRequestHandler;
import crossbyte.http.HTTPServerConfig;
import crossbyte.io.ByteArray;
import crossbyte.utils.Logger;

/**
	Serves one HTTP/3 connection through the ordinary request pipeline, as
	`H2ConnectionHandler` serves an HTTP/2 one: each request its client
	sends goes to an `HTTPRequestHandler` whose writer answers on that
	request's stream.

	QUIC does here what the HTTP/2 frame layer does there: a stream's
	window, and the connection's, are opened as what arrived is read, so to
	hold a client back this leaves a body unread.
**/
@:access(crossbyte.http.HTTPRequestHandler)
final class H3ConnectionHandler {
	public final connection:H3Connection;
	public final config:HTTPServerConfig;

	/** The server's sweep, which a response being pumped out registers its stall check with. **/
	public final sweepWith:Null<({}, Null<Float->Void>) -> Void>;

	/** The connection has ended. **/
	public var onClosed:Null<Void->Void> = null;

	private final __quic:QuicConnection;
	private final __php:Null<PHPBridge>;
	private final __onResponse:Null<(HTTPRequestHandler, Int) -> Void>;
	private final __origin:H3Origin;

	// The streams whose requests or responses are not done with.
	private final __open:Array<H3ServerStream> = [];

	// Handlers whose responses have ended, with their writers, kept for this
	// connection's next streams, as the HTTP/2 connection keeps its.
	private final __spares:Array<HTTPRequestHandler> = [];
	private static inline var SPARE_HANDLERS:Int = 8;

	// Requests waiting for the connection to hold less than __budget, in the
	// order they came, or null.
	private var __parked:Null<Array<H3ServerStream>> = null;

	// maxOutputBufferSize: the response bytes this connection may hold for
	// its client, across its streams, before its next requests wait.
	private final __budget:Int;

	// The body bytes held across its streams, whose requests are still
	// arriving, and the most of them there may be.
	private var __bodyHeld:Int = 0;
	private final __bodyBudget:Int;
	private var __sectionsHeld:Int = 0;

	// The configuration's count of request body held, room given by it and
	// not yet taken, and the handlers whose requests hold some unanswered.
	private final __bodies:RequestBodyMemory;
	private final __waiter:BodyRoomWaiter;
	private var __credit:Int = 0;
	private var __charged:Array<HTTPRequestHandler> = [];

	private var __served:Int = 0;
	private var __goingAway:Bool = false;
	private var __goAwayFrom:Int = 0;
	private var __idleSince:Float;
	private var __holding:Bool = false;
	private var __resetCount:Int = 0;
	private var __resetWindowStart:Float = -1.0;

	public function new(quic:QuicConnection, config:HTTPServerConfig, ?php:PHPBridge, ?onResponse:(HTTPRequestHandler, Int) -> Void,
			?sweepWith:({}, Null<Float->Void>) -> Void) {
		__quic = quic;
		this.config = config;
		this.sweepWith = sweepWith;
		__php = php;
		__onResponse = onResponse;
		__origin = new H3Origin(quic);
		__budget = config.maxOutputBufferSize > 0 ? config.maxOutputBufferSize : 0;
		var bodies:Int = config.http2MaxRequestBodyBuffer;
		__bodyBudget = bodies > 0 && bodies < config.maxRequestBodySize ? config.maxRequestBodySize : bodies;
		__bodies = @:privateAccess config.__bodyMemory;
		__waiter = new BodyRoomWaiter(CrossByte.current(), __onBodyRoom);
		__idleSince = haxe.Timer.stamp();

		connection = new H3Connection(quic, H2ServerConnection.DEFAULT_MAX_HEADER_LIST_SIZE);
		connection.onRequestStream = __accept;
		connection.onClosed = __onConnectionClosed;
		connection.start();
	}

	/** The response bytes held for the client: written and not yet acknowledged. **/
	public var heldBytes(get, never):Int;

	private function get_heldBytes():Int {
		var total:Int = 0;
		for (stream in __open) {
			total += stream.quic.buffered;
		}
		return total;
	}

	/** Whether the connection is going away and has nothing left to do. **/
	public var drained(get, never):Bool;

	private inline function get_drained():Bool {
		return __goingAway && __open.length == 0;
	}

	// ------------------------------------------------------------ requests

	private function __accept(quic:QuicStream):Null<H3Stream> {
		if (__goingAway && quic.id >= __goAwayFrom) {
			// The GOAWAY said so, and that it may be sent again elsewhere.
			return null;
		}
		var stream:H3ServerStream = new H3ServerStream(this, quic);
		__open.push(stream);
		// However quiet a long poll is, its connection is not idle.
		__quic.keepAlive = true;
		__served++;
		var limit:Int = config.keepAlive ? config.keepAliveMaxRequests : 1;
		if (limit > 0 && __served >= limit) {
			__goAwayAfter(quic.id);
		}
		return stream;
	}

	/** Weighs a request at its head, its body still to come, as the HTTP/1.1 parser weighs one at the end of its header block. **/
	public function admit(stream:H3ServerStream):Void {
		__sectionsHeld += stream.sectionSize;
		if (__bodyBudget > 0 && __sectionsHeld > __bodyBudget >> 2 && __sectionsHeld > stream.sectionSize) {
			// Flow control cannot hold a head back, so what they come to has
			// a limit of its own; the client may send it again.
			stream.refuse(REQUEST_REJECTED, "too many requests whose bodies are to come");
			return;
		}
		var request:H2ServerRequest = stream.request;
		var handler:HTTPRequestHandler = __handlerFor(stream);
		var mark:Int = request.path.indexOf("?");
		var admitted:Bool = false;
		handler.__requestTarget = request.path;
		try {
			admitted = handler.__admitDecodedRequest(request.method, mark >= 0 ? request.path.substr(0, mark) : request.path,
				mark >= 0 ? request.path.substr(mark + 1) : "", __fieldsOf(request, handler), request.startedAt, true, request.declaredLength,
				request.lengthPastInt);
			if (admitted) {
				stream.handler = handler;
				if (handler.__bodyReader != null) {
					stream.streamBody();
					handler.__beginBodyStream(true);
				}
			}
		} catch (error:Dynamic) {
			__serveFailed(handler, stream, error);
			admitted = false;
		}
		if (!admitted) {
			stream.stopReading(H3ErrorCode.NO_ERROR);
		}
	}

	/** Serves a request that has all arrived, or that is to be refused for what has. **/
	public function serve(stream:H3ServerStream):Void {
		__settleSection(stream);
		var request:H2ServerRequest = stream.request;
		var refused:Bool = request.tooLarge || request.timedOut || request.headersTooLarge;
		// What it was counted at goes on being counted until it is answered.
		if (!refused && !request.bodyStreamed && (__parked != null || __overBudget())) {
			if (__parked == null) {
				__parked = [];
			}
			__parked.push(stream);
			return;
		}
		__serveNow(stream);
	}

	private inline function __overBudget():Bool {
		return __budget > 0 && heldBytes >= __budget;
	}

	private function __serveParked():Void {
		while (__parked != null && !__overBudget()) {
			var stream:H3ServerStream = __parked.shift();
			if (__parked.length == 0) {
				__parked = null;
			}
			if (!stream.gone) {
				__serveNow(stream);
			}
		}
	}

	private function __serveNow(stream:H3ServerStream):Void {
		var request:H2ServerRequest = stream.request;
		// Its own bytes, taken as they are, with no copy.
		var body:Null<ByteArray> = request.body.length > 0 ? ByteArray.fromBytes(request.body) : null;
		var handler:Null<HTTPRequestHandler> = stream.handler;
		var admitted:Bool = handler != null;
		stream.handler = null;
		// Its reader was stopped, by the response ending first: nothing is
		// waiting to hear how the body came out.
		if (admitted && request.bodyStreamed && handler.__bodyReader == null) {
			return;
		}
		if (!admitted) {
			handler = __handlerFor(stream);
			handler.__requestTarget = request.path;
		}
		if (stream.charge > 0) {
			__bodyHeld -= stream.charge;
			handler.__adoptBodyCharge(stream.charge);
			stream.charge = 0;
		}
		try {
			if (admitted) {
				handler.__continueDecodedRequest(body, request.tooLarge, request.timedOut, request.waitedForRoom);
			} else {
				var mark:Int = request.path.indexOf("?");
				handler.__serveDecodedRequest(request.method, mark >= 0 ? request.path.substr(0, mark) : request.path,
					mark >= 0 ? request.path.substr(mark + 1) : "", __fieldsOf(request, handler), body, request.tooLarge, request.headersTooLarge,
					request.timedOut, request.startedAt);
			}
		} catch (error:Dynamic) {
			__serveFailed(handler, stream, error);
		}
		__resumeStarved();
	}

	private function __serveFailed(handler:HTTPRequestHandler, stream:H3ServerStream, error:Dynamic):Void {
		Logger.error("HTTP/3 request handling failed: " + error);
		if (!handler.__responded) {
			try {
				handler.__sendErrorResponse(500, "Internal Server Error");
			} catch (_:Dynamic) {}
		}
		if (!handler.__responded && !stream.gone) {
			// The answer threw as well. The stream still ends, or its client
			// waits on it for as long as the connection lasts.
			stream.cancel(H3ErrorCode.INTERNAL_ERROR);
			stream.giveUp(false);
		}
	}

	private function __handlerFor(stream:H3ServerStream):HTTPRequestHandler {
		var spare:Null<HTTPRequestHandler> = __spares.pop();
		if (spare != null) {
			(cast spare.__writer : H3ResponseWriter).reuse(stream);
			spare.__reopenForStream();
			return spare;
		}
		var handler:HTTPRequestHandler = new HTTPRequestHandler(__origin, config, __php, new H3ResponseWriter(this, stream));
		handler.__decodedVersion = "HTTP/3";
		handler.__onResponded = __onResponse;
		handler.__onSettled = __recycle;
		handler.__onBodyCharged = __noteCharged;
		return handler;
	}

	/** A handler's response has ended: it is kept for a later stream if it and its writer hold nothing of this one. **/
	private function __recycle(handler:HTTPRequestHandler):Void {
		if (__spares.length >= SPARE_HANDLERS || connection.closed) {
			return;
		}
		var writer:H3ResponseWriter = cast handler.__writer;
		if (!writer.idle || !handler.__recyclable()) {
			return;
		}
		handler.removeAllListeners();
		handler.__kept = true;
		__spares.push(handler);
	}

	/**
		A request's fields as the pipeline has them: by name, repeats joined,
		as the HTTP/1.1 parser joins them, but `cookie`'s with "; " (RFC 9114
		§4.2.1), and `:authority` under the name `host`.
	**/
	private static function __fieldsOf(request:H2ServerRequest, handler:HTTPRequestHandler):Map<String, String> {
		var headers:Map<String, String> = handler.__headers;
		if (headers == null) {
			headers = new Map();
		} else {
			headers.clear();
		}
		var repeats:Null<Map<String, Array<String>>> = null;
		for (field in request.headers) {
			var first:Null<String> = headers.get(field.name);
			if (first == null) {
				headers.set(field.name, field.value);
				continue;
			}
			if (repeats == null) {
				repeats = new Map();
			}
			// Collected, then joined once a name: appending each to the whole
			// so far is quadratic in the repeats.
			var values:Null<Array<String>> = repeats.get(field.name);
			if (values == null) {
				values = [first];
				repeats.set(field.name, values);
			}
			values.push(field.value);
		}
		if (repeats != null) {
			for (name => values in repeats) {
				headers.set(name, values.join(name == "cookie" ? "; " : ", "));
			}
		}
		if (request.authority.length > 0 && !headers.exists("host")) {
			headers.set("host", request.authority);
		}
		return headers;
	}

	// ------------------------------------------------- bodies, and room for them

	/** How much of `want` bytes of `stream`'s body may be read now and held until it has all come. **/
	public function room(stream:H3ServerStream, want:Int):Int {
		if (__bodyBudget > 0 && want > __bodyBudget - __bodyHeld && __eldest() != stream) {
			// The eldest always goes on, so that one of them always ends.
			stream.starved = true;
			return 0;
		}
		var given:Int = 0;
		if (__credit > 0) {
			given = __credit < want ? __credit : want;
			__credit -= given;
		}
		if (given < want) {
			given += __bodies.take(want - given, __waiter);
		}
		stream.starved = given == 0;
		stream.charge += given;
		__bodyHeld += given;
		return given;
	}

	/** The first opened of the streams whose bodies are held while they arrive. **/
	private function __eldest():Null<H3ServerStream> {
		for (stream in __open) {
			if (stream.receiving && stream.request != null && !stream.request.bodyStreamed) {
				return stream;
			}
		}
		return null;
	}

	/** There is room where there was none. **/
	private function __onBodyRoom():Void {
		__credit += __bodies.collect(__waiter);
		__resumeStarved();
		if (__credit > 0 && !__anyStarved()) {
			__bodies.release(__credit);
			__credit = 0;
		}
	}

	private function __anyStarved():Bool {
		for (stream in __open) {
			if (stream.starved && stream.receiving) {
				return true;
			}
		}
		return false;
	}

	private function __resumeStarved():Void {
		if (connection.closed) {
			return;
		}
		for (stream in __open.copy()) {
			if (stream.starved && stream.receiving) {
				stream.starved = false;
				// Its clock was stopped by this side.
				stream.heardAt = haxe.Timer.stamp();
				stream.resume();
			}
		}
	}

	/** Lets go what a stream holds of the request body counts. **/
	public function release(stream:H3ServerStream):Void {
		__settleSection(stream);
		if (stream.charge > 0) {
			__bodyHeld -= stream.charge;
			__bodies.release(stream.charge);
			stream.charge = 0;
		}
	}

	private inline function __settleSection(stream:H3ServerStream):Void {
		__sectionsHeld -= stream.sectionSize;
		stream.sectionSize = 0;
	}

	private function __noteCharged(handler:HTTPRequestHandler, charged:Bool):Void {
		if (charged) {
			__charged.push(handler);
		} else {
			__charged.remove(handler);
		}
	}

	// ----------------------------------------------------------- responses

	/** A response has been written to its end. **/
	public function answered():Void {
		hold();
	}

	/** Every byte of a response has been acknowledged. **/
	public function completed(stream:H3ServerStream):Void {
		__remove(stream);
	}

	/** A stream was given up; `early` when its client did it before it was answered. **/
	public function abandoned(stream:H3ServerStream, early:Bool):Void {
		release(stream);
		__remove(stream);
		if (early) {
			__noteReset();
		}
		__resumeStarved();
	}

	private function __remove(stream:H3ServerStream):Void {
		if (!__open.remove(stream)) {
			return;
		}
		connection.release(stream);
		__idleSince = haxe.Timer.stamp();
		__quic.keepAlive = __open.length > 0;
		if (__parked != null) {
			__serveParked();
		}
		if (__goingAway && __open.length == 0 && !connection.closed) {
			connection.close();
		}
	}

	/**
		A client that opens requests and gives them up costs the server their
		work and itself nothing, which is how HTTP/2's rapid reset attack
		went. Past the same allowance, the connection ends.
	**/
	private function __noteReset():Void {
		if (config.http2MaxResetStreams < 0) {
			return;
		}
		var now:Float = haxe.Timer.stamp();
		if (__resetWindowStart < 0 || now - __resetWindowStart >= config.http2ResetWindowSeconds) {
			__resetWindowStart = now;
			__resetCount = 0;
		}
		if (++__resetCount > config.http2MaxResetStreams) {
			connection.fail(EXCESSIVE_LOAD, "too many requests given up");
		}
	}

	// ------------------------------------------------------------- deadlines

	/** Registers the check on what is held for the client with the server's sweep, until nothing is. **/
	public function hold():Void {
		if (__holding || sweepWith == null || connection.closed) {
			return;
		}
		__holding = true;
		sweepWith(this, __checkHeld);
	}

	private function __unhold():Void {
		if (__holding) {
			__holding = false;
			sweepWith(this, null);
		}
	}

	/** Gives up a response whose client has taken none of it for too long. **/
	private function __checkHeld(now:Float):Void {
		if (connection.closed) {
			__unhold();
			return;
		}
		var held:Bool = false;
		for (stream in __open.copy()) {
			if (stream.quic.unsent <= 0) {
				stream.stallAt = 0.0;
				held = held || stream.quic.buffered > 0;
				continue;
			}
			held = true;
			var sent:Float = stream.quic.sent;
			if (stream.stallAt <= 0 || sent != stream.sentMark) {
				stream.sentMark = sent;
				stream.stallAt = now + HTTPRequestHandler.STREAM_STALL_SECONDS;
			} else if (now >= stream.stallAt) {
				Logger.info('HTTP/3 client took none of a response for ${HTTPRequestHandler.STREAM_STALL_SECONDS}s; it is given up.');
				stream.cancel(H3ErrorCode.INTERNAL_ERROR);
				stream.giveUp(false);
			}
		}
		if (__parked != null) {
			__serveParked();
		}
		if (!held && __parked == null) {
			__unhold();
		}
	}

	/** The deadlines of requests still arriving, and an idle connection's, at `now`. **/
	public function checkDeadline(now:Float):Void {
		if (connection.closed) {
			return;
		}
		if (__open.length == 0) {
			var limit:Float = config.keepAliveTimeout;
			if (__goingAway || (config.keepAlive && limit > 0 && now - __idleSince >= limit)) {
				connection.close();
			}
			return;
		}
		var timeout:Float = config.requestTimeout;
		var quiet:Float = config.requestIdleTimeout;
		if (timeout <= 0 && quiet <= 0) {
			return;
		}
		for (stream in __open.copy()) {
			if (stream.receiving && !stream.holding
				&& ((timeout > 0 && now - stream.openedAt >= timeout) || (quiet > 0 && !stream.starved && now - stream.heardAt >= quiet))) {
				if (stream.starved && __bodies.refusals != null) {
					__bodies.refusals.inc();
				}
				stream.expire();
			}
		}
	}

	// --------------------------------------------------------------- ending

	private function __goAwayAfter(id:Int):Void {
		if (__goingAway) {
			return;
		}
		__goingAway = true;
		__goAwayFrom = id + 4;
		connection.goAway(__goAwayFrom);
	}

	/** Takes no more requests, and ends the connection once those it has are answered. **/
	public function beginDrain():Void {
		var last:Int = -4;
		for (stream in __open) {
			if (stream.id > last) {
				last = stream.id;
			}
		}
		if (last < 0) {
			last = (__served - 1) * 4;
		}
		__goAwayAfter(last);
		if (drained) {
			connection.close();
		}
	}

	/** Ends the connection now. **/
	public function close():Void {
		connection.close();
	}

	private function __onConnectionClosed():Void {
		__parked = null;
		__bodies.cancel(__waiter);
		if (__credit > 0) {
			__bodies.release(__credit);
			__credit = 0;
		}
		__unhold();
		__origin.ended();
		__open.resize(0);
		var charged:Array<HTTPRequestHandler> = __charged;
		__charged = [];
		for (handler in charged) {
			handler.__releaseBodyMemory();
		}
		if (onClosed != null) {
			onClosed();
		}
	}
}
#end
