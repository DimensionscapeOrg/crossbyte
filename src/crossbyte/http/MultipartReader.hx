package crossbyte.http;

// Not built for the browser, like the HTTPBodyReader it reads from.
#if !(js && !nodejs)
import crossbyte._internal.http.MultipartParser;
import crossbyte.core.CrossByte;
import crossbyte.io.ByteArray;
import crossbyte.utils.Logger;

/**
 * A `multipart/form-data` body read part by part as it arrives, from the
 * request's `HTTPBodyReader`: uploads written out as they come, however
 * large, with a form's fields beside them.
 *
 * ```haxe
 * // Given config:crossbyte.http.HTTPServerConfig.
 * config.onRequestHead = handler -> {
 *     if (handler.requestPath != "/upload") {
 *         return true;
 *     }
 *     var form = new MultipartReader(handler);
 *     form.maxPartSize = 100 * 1024 * 1024;
 *     form.onPart = part -> {
 *         if (part.isFile) {
 *             var out = sys.io.File.write("uploads/" + haxe.crypto.Sha256.encode(part.filename + Sys.time()));
 *             part.onData = (data, offset, length) -> {
 *                 out.writeBytes(data, offset, length);
 *                 return true;
 *             };
 *             part.onEnd = () -> out.close();
 *         }
 *     };
 *     form.onEnd = () -> handler.respond(200, "text/plain", "stored");
 *     return true;
 * };
 * ```
 *
 * Made from `HTTPServerConfig.onRequestHead`, as `streamRequestBody` is,
 * and it takes the request as the body reader does: it is the
 * application's to answer. Nothing is read until `onPart` is set.
 *
 * A part's `onData` answering `false`, or `pause`, stops the body until
 * `resume`, and the client is held back as `HTTPBodyReader` holds it. What
 * the reader holds meanwhile is what was left of the piece the part stopped
 * in, counted with the server's other request bodies
 * (`HTTPServerConfig.maxRequestBodyMemory`). Between pieces it holds only
 * the part's headers as they arrive, up to `maxHeaderSize`.
 *
 * A body that is not `multipart/form-data` (`415`), is not well formed
 * (`400`), or is past `maxParts`, `maxHeaderSize` or `maxPartSize` (`413`)
 * is answered with that status, unless a response had begun, which is cut
 * short; then `onAbort` is given the `MultipartError`. The body's own
 * limits and timeouts still apply. A body sent with a `Content-Encoding`
 * cannot be read as it arrives, and is answered `415`.
 *
 * Callbacks run on the runtime serving the connection. `pause` and `resume`
 * may be called from any thread.
 */
class MultipartReader {
	/**
	 * Called with each part once its headers have arrived, before any of its
	 * bytes: set its `onData` and `onEnd` here. A part given no `onData` is
	 * passed over.
	 *
	 * Nothing of the body is read until this is set.
	 */
	public var onPart(default, set):Null<MultipartPart->Void> = null;

	/** Called once, when every part has ended and the body has. Set after that, it is called in a later turn. */
	public var onEnd(default, set):Null<Void->Void> = null;

	/**
	 * Called once, when the body will not be read to its end: with the
	 * `MultipartError` that stopped it, once the server has answered it, or
	 * with null when the body itself was given up, for any of the reasons
	 * `HTTPBodyReader.onAbort` gives. The part being read then gets no
	 * `onEnd`. Set after that, it is called in a later turn.
	 */
	public var onAbort(default, set):Null<Null<MultipartError>->Void> = null;

	/** Parts the body may have, or `0` and below for no limit. Defaults to `MultipartForm.DEFAULT_MAX_PARTS`. */
	public var maxParts(default, set):Int = MultipartForm.DEFAULT_MAX_PARTS;

	/** Bytes a part's header block may take, or `0` and below for no limit. Defaults to `MultipartForm.DEFAULT_MAX_HEADER_SIZE`. */
	public var maxHeaderSize(default, set):Int = MultipartForm.DEFAULT_MAX_HEADER_SIZE;

	/** Bytes one part may have, or `0` and below, the default, for none but the body's `maxRequestBodySize`. */
	public var maxPartSize(default, set):Int = 0;

	/** Whether the body is stopped, waiting for `resume`. */
	public var paused(get, never):Bool;

	@:noCompletion private final __handler:HTTPRequestHandler;
	@:noCompletion private final __body:HTTPBodyReader;
	@:noCompletion private final __owner:Null<CrossByte>;
	@:noCompletion private final __parser:Null<MultipartParser>;
	@:noCompletion private var __error:Null<MultipartError> = null;
	// What was left of the piece a part stopped in, from __restAt.
	@:noCompletion private var __rest:Null<ByteArray> = null;
	@:noCompletion private var __restAt:Int = 0;
	// What of __rest is counted with the server's request bodies.
	@:noCompletion private var __restCharge:Int = 0;
	@:noCompletion private var __pauseAsked:Bool = false;
	@:noCompletion private var __feeding:Bool = false;
	@:noCompletion private var __ended:Bool = false;
	@:noCompletion private var __aborted:Bool = false;
	@:noCompletion private var __told:Bool = false;

	/**
	 * @param handler The request, from `HTTPServerConfig.onRequestHead`.
	 * @throws crossbyte.errors.IllegalOperationError Made anywhere else, where
	 *         the body has been read: see `HTTPRequestHandler.streamRequestBody`.
	 */
	public function new(handler:HTTPRequestHandler) {
		__handler = handler;
		__body = handler.streamRequestBody();
		__owner = @:privateAccess __body.__owner;
		var parser:Null<MultipartParser> = null;
		try {
			var encoding:Null<String> = handler.getHeader("content-encoding");
			if (encoding != null && StringTools.trim(encoding).length > 0 && crossbyte._internal.http.HttpSyntax.lowerAscii(StringTools.trim(encoding)) != "identity") {
				throw new MultipartError("A multipart/form-data body sent with a Content-Encoding cannot be read as it arrives.", 415);
			}
			parser = new MultipartParser(MultipartParser.boundaryOf(handler.getHeader("content-type")), maxParts, maxHeaderSize, maxPartSize);
		} catch (error:MultipartError) {
			__error = error;
		}
		__parser = parser;
		__body.onEnd = __onBodyEnd;
		__body.onAbort = __onBodyAbort;
		if (parser == null) {
			// Refused as soon as the body may be read, whatever is set here.
			__body.onData = __onBodyData;
			return;
		}
		parser.partBegun = __partBegun;
		parser.partData = __partData;
		parser.partEnded = __partEnded;
	}

	/** Stops the body after the part's bytes being delivered, as a part's `onData` answering `false` does. From any thread. */
	public function pause():Void {
		__pauseAsked = true;
		if (__feeding) {
			__parser.stop();
		} else {
			__body.pause();
		}
	}

	/** Goes on with a body that `pause` or a part's `onData` stopped. From any thread. */
	public function resume():Void {
		var owner:Null<CrossByte> = __owner;
		if (owner != null && CrossByte.__currentOrNull() != owner && owner.post(__resumeHere)) {
			return;
		}
		__resumeHere();
	}

	@:noCompletion private function get_paused():Bool {
		return __pauseAsked || __rest != null || __body.paused;
	}

	@:noCompletion private function set_onPart(value:Null<MultipartPart->Void>):Null<MultipartPart->Void> {
		onPart = value;
		if (value != null && __body.onData == null) {
			__body.onData = __onBodyData;
		}
		return value;
	}

	@:noCompletion private function set_onEnd(value:Null<Void->Void>):Null<Void->Void> {
		onEnd = value;
		if (__ended && value != null) {
			__tellLater();
		}
		return value;
	}

	@:noCompletion private function set_onAbort(value:Null<Null<MultipartError>->Void>):Null<Null<MultipartError>->Void> {
		onAbort = value;
		if (__aborted && value != null) {
			__tellLater();
		}
		return value;
	}

	@:noCompletion private function set_maxParts(value:Int):Int {
		if (__parser != null) {
			__parser.maxParts = value;
		}
		return maxParts = value;
	}

	@:noCompletion private function set_maxHeaderSize(value:Int):Int {
		if (__parser != null) {
			__parser.maxHeaderSize = value;
		}
		return maxHeaderSize = value;
	}

	@:noCompletion private function set_maxPartSize(value:Int):Int {
		if (__parser != null) {
			__parser.maxPartSize = value;
		}
		return maxPartSize = value;
	}

	@:noCompletion private function __partBegun(part:MultipartPart):Void {
		var callback:Null<MultipartPart->Void> = onPart;
		if (callback != null) {
			callback(part);
		}
		__stopIfAsked();
	}

	@:noCompletion private function __partData(part:MultipartPart, data:ByteArray, offset:Int, length:Int):Void {
		var callback:Null<(ByteArray, Int, Int) -> Bool> = part.onData;
		if (callback != null && !callback(data, offset, length)) {
			__pauseAsked = true;
		}
		__stopIfAsked();
	}

	@:noCompletion private function __partEnded(part:MultipartPart):Void {
		var callback:Null<Void->Void> = part.onEnd;
		if (callback != null) {
			callback();
		}
		__stopIfAsked();
	}

	/** Stops the parse once a callback has paused the body, or answered the request, which cuts the body loose. */
	@:noCompletion private inline function __stopIfAsked():Void {
		if (__pauseAsked || __cutLoose()) {
			__parser.stop();
		}
	}

	@:noCompletion private inline function __cutLoose():Bool {
		return @:privateAccess __body.__handler == null;
	}

	/** Whether a response to the request has begun. */
	@:noCompletion private inline function __answered():Bool {
		return @:privateAccess (__handler.__headOut || __handler.__responded);
	}

	/** A piece of the body, and whether to go on: what a part stopped in is kept, and fed again on `resume`. */
	@:noCompletion private function __onBodyData(data:ByteArray, offset:Int, length:Int):Bool {
		if (__error != null) {
			__fail(__error, true);
			return true;
		}
		if (__ended || __aborted) {
			return true;
		}
		var taken:Int = __feed(data, offset, length);
		if (__parser.error != null) {
			__fail(__parser.error, true);
			return true;
		}
		if (__cutLoose()) {
			return true;
		}
		if (taken < length) {
			__keep(data, offset + taken, length - taken);
			return false;
		}
		return !__pauseAsked;
	}

	@:noCompletion private function __feed(data:ByteArray, offset:Int, length:Int):Int {
		__feeding = true;
		var taken:Int;
		try {
			taken = __parser.feed(data, offset, length);
		} catch (error:Dynamic) {
			__feeding = false;
			throw error;
		}
		__feeding = false;
		return taken;
	}

	@:noCompletion private function __keep(data:ByteArray, offset:Int, length:Int):Void {
		var rest:ByteArray = new ByteArray();
		rest.writeBytes(data, offset, length);
		__rest = rest;
		__restAt = 0;
		__restCharge = length;
		@:privateAccess __handler.__bodyMemory().charge(length);
	}

	@:noCompletion private function __letGoOfRest():Void {
		__rest = null;
		if (__restCharge > 0) {
			@:privateAccess __handler.__bodyMemory().release(__restCharge);
			__restCharge = 0;
		}
	}

	/** `resume`, on the runtime serving the connection. */
	@:noCompletion private function __resumeHere():Void {
		__pauseAsked = false;
		if (__feeding || __ended || __aborted) {
			return;
		}
		var rest:Null<ByteArray> = __rest;
		if (rest != null) {
			var length:Int = rest.length - __restAt;
			var taken:Int;
			try {
				taken = __feed(rest, __restAt, length);
			} catch (error:Dynamic) {
				Logger.error("A MultipartReader callback threw: " + Std.string(error), ["path" => __handler.requestPath]);
				__letGoOfRest();
				@:privateAccess __handler.__failBody(500, "Internal Server Error", true, true);
				return;
			}
			if (__parser.error != null) {
				__fail(__parser.error, true);
				return;
			}
			if (__cutLoose()) {
				__letGoOfRest();
				return;
			}
			if (taken < length) {
				__restAt += taken;
				return;
			}
			__letGoOfRest();
			if (__pauseAsked) {
				return;
			}
		}
		__body.resume();
	}

	/**
	 * Gives up on the body for `error`: it is answered with its status, and
	 * `onAbort` told, by the body's own abort when it was still coming.
	 */
	@:noCompletion private function __fail(error:MultipartError, coming:Bool):Void {
		__error = error;
		__letGoOfRest();
		@:privateAccess __handler.__failBody(error.status, @:privateAccess __handler.__statusMessage(error.status), coming, true);
	}

	@:noCompletion private function __onBodyEnd():Void {
		if (__ended || __aborted) {
			return;
		}
		var parser:Null<MultipartParser> = __parser;
		if (__error == null && parser != null && parser.error == null && !parser.complete && __answered()) {
			// Answered before it was all read, which ended the body where the
			// parse stopped: given up, as a body the response ended first is.
			__letGoOfRest();
			__aborted = true;
			__tell();
			return;
		}
		if (__error == null && parser != null && parser.error == null && !parser.complete) {
			parser.fail(new MultipartError("The multipart/form-data body ended before its closing boundary.", 400));
		}
		if (__error == null && parser != null && parser.error != null) {
			__error = parser.error;
		}
		if (__error != null) {
			// The body has ended, so nothing aborts it to tell: told here.
			__fail(__error, false);
			__aborted = true;
		} else {
			__ended = true;
		}
		__tell();
	}

	@:noCompletion private function __onBodyAbort():Void {
		if (__ended || __aborted) {
			return;
		}
		__letGoOfRest();
		__aborted = true;
		__tell();
	}

	@:noCompletion private function __tell():Void {
		if (__told) {
			return;
		}
		if (__ended) {
			var callback:Null<Void->Void> = onEnd;
			if (callback != null) {
				__told = true;
				callback();
			}
		} else if (__aborted) {
			var callback:Null<Null<MultipartError>->Void> = onAbort;
			if (callback != null) {
				__told = true;
				callback(__error);
			}
		}
	}

	@:noCompletion private function __tellLater():Void {
		if (__told) {
			return;
		}
		if (__owner == null || !__owner.post(__tell)) {
			__tell();
		}
	}
}
#end
