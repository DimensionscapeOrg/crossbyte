package crossbyte._internal.http;

import crossbyte.http.MultipartError;
import crossbyte.http.MultipartPart;
import crossbyte.io.ByteArray;
import haxe.ds.StringMap;

/**
	The framing of a `multipart/form-data` body (RFC 7578, over RFC 2046),
	read as its bytes arrive, in pieces of any size: what `MultipartReader`
	and `MultipartForm` share.

	A part's bytes go to `partData` where they lie in the piece fed, never
	copied. Only the start of what may be a delimiter is held over between
	pieces, and since it can only be the start of the delimiter, the delimiter
	itself is what is held: nothing is copied for it either.

	Its owner may `stop` it from any of its callbacks, and `feed` returns
	with what it took; the rest is fed again to go on.
**/
class MultipartParser {
	/** RFC 2046's longest boundary. */
	public static inline var MAX_BOUNDARY:Int = 70;

	private static inline var CR:Int = 13;
	private static inline var LF:Int = 10;

	// Reading a part's bytes, or the preamble's, for the next delimiter.
	private static inline var DATA:Int = 0;
	// Just past a delimiter: "--" closes the body, a line end opens a part.
	private static inline var AFTER:Int = 1;
	// One "-" past a delimiter.
	private static inline var CLOSING:Int = 2;
	// Spaces or tabs past a delimiter, which RFC 2046 lets a sender add.
	private static inline var PADDING:Int = 3;
	// The CR of the line end past a delimiter.
	private static inline var LINE_END:Int = 4;
	// A part's header block.
	private static inline var HEAD:Int = 5;
	// Past the closing delimiter: the epilogue, passed over.
	private static inline var DONE:Int = 6;
	private static inline var FAILED:Int = 7;

	/** A part's headers have been read: its bytes come next. */
	public var partBegun:MultipartPart->Void;

	/** `length` bytes of `part` in `data` from `offset`, only for the call. */
	public var partData:(part:MultipartPart, data:ByteArray, offset:Int, length:Int) -> Void;

	/** Every byte of `part` has been given. */
	public var partEnded:MultipartPart->Void;

	/** Parts a body may have, or `0` and below for no limit. */
	public var maxParts:Int;

	/** Bytes a part's header block may take, or `0` and below for no limit. */
	public var maxHeaderSize:Int;

	/** Bytes a part may have, or `0` and below for no limit. */
	public var maxPartSize:Int;

	/** Why the body could not be read, once it could not; nothing more is read. */
	public var error(default, null):Null<MultipartError> = null;

	/** Parts begun. */
	public var parts(default, null):Int = 0;

	/** Whether the closing delimiter has been read: a body that ends before it is cut short. */
	public var complete(get, never):Bool;

	// CRLF "--" boundary.
	private final __delimiter:ByteArray;
	private var __state:Int = DATA;
	// How much of the delimiter the bytes fed last ended with. The body's
	// first delimiter needs no line end before it, so it starts with that
	// much matched, and a body that does not open with one has it given to
	// the preamble, which nothing reads.
	private var __matched:Int = 2;
	private var __part:Null<MultipartPart> = null;
	private var __head:Null<ByteArray> = null;
	// Bytes of the line being read in a header block, its CR not counted.
	private var __lineLength:Int = 0;
	private var __lineCR:Bool = false;
	private var __padding:Int = 0;
	private var __stopped:Bool = false;

	/**
		@param boundary The body's boundary, as `boundaryOf` gives it.
	**/
	public function new(boundary:String, maxParts:Int, maxHeaderSize:Int, maxPartSize:Int) {
		this.maxParts = maxParts;
		this.maxHeaderSize = maxHeaderSize;
		this.maxPartSize = maxPartSize;
		var bytes:haxe.io.Bytes = Utf8.bytesOf("\r\n--" + boundary);
		__delimiter = ByteArray.fromBytes(bytes);
	}

	/**
		The boundary a `Content-Type` gives a `multipart/form-data` body.

		@throws MultipartError `415` for a type that is not
		        `multipart/form-data`, `400` for one whose boundary is missing
		        or not one RFC 2046 allows.
	**/
	public static function boundaryOf(contentType:Null<String>):String {
		if (contentType == null) {
			throw new MultipartError("The request has no Content-Type; multipart/form-data was expected.", 415);
		}
		var semicolon:Int = contentType.indexOf(";");
		var type:String = HttpSyntax.lowerAscii(StringTools.trim(semicolon < 0 ? contentType : contentType.substr(0, semicolon)));
		if (type != "multipart/form-data") {
			throw new MultipartError('The request is $type, not multipart/form-data.', 415);
		}
		var boundary:Null<String> = semicolon < 0 ? null : parameters(contentType, semicolon + 1).get("boundary");
		if (boundary == null || !__isBoundary(boundary)) {
			throw new MultipartError("The multipart/form-data body has no boundary RFC 2046 allows.", 400);
		}
		return boundary;
	}

	/**
		The parameters of a header's value from `from`, `name=value` pairs
		split by `;`, by lower-case name, a quoted value unquoted. A backslash
		escapes only a quote or a backslash: browsers send a file's name with
		its backslashes as they are, and a quote as `%22`.
	**/
	public static function parameters(value:String, from:Int):StringMap<String> {
		var found:StringMap<String> = new StringMap();
		var at:Int = from;
		var end:Int = value.length;
		while (at < end) {
			while (at < end && (StringTools.isSpace(value, at) || value.charCodeAt(at) == ";".code)) {
				at++;
			}
			var nameStart:Int = at;
			while (at < end && value.charCodeAt(at) != "=".code && value.charCodeAt(at) != ";".code) {
				at++;
			}
			var name:String = HttpSyntax.lowerAscii(StringTools.trim(value.substring(nameStart, at)));
			if (at >= end || value.charCodeAt(at) != "=".code) {
				continue;
			}
			at++;
			while (at < end && (value.charCodeAt(at) == " ".code || value.charCodeAt(at) == "\t".code)) {
				at++;
			}
			var text:String;
			if (at < end && value.charCodeAt(at) == '"'.code) {
				at++;
				var buffer:StringBuf = new StringBuf();
				while (at < end) {
					var code:Int = value.charCodeAt(at);
					if (code == '"'.code) {
						at++;
						break;
					}
					if (code == "\\".code && at + 1 < end) {
						var next:Int = value.charCodeAt(at + 1);
						if (next == '"'.code || next == "\\".code) {
							buffer.addChar(next);
							at += 2;
							continue;
						}
					}
					buffer.addChar(code);
					at++;
				}
				text = buffer.toString();
				while (at < end && value.charCodeAt(at) != ";".code) {
					at++;
				}
			} else {
				var valueStart:Int = at;
				while (at < end && value.charCodeAt(at) != ";".code) {
					at++;
				}
				text = StringTools.trim(value.substring(valueStart, at));
			}
			// The first of a name wins, as a header's first value would.
			if (name.length > 0 && !found.exists(name)) {
				found.set(name, text);
			}
		}
		return found;
	}

	/**
		Reads `length` bytes of `data` from `offset`, and answers how many it
		took: all of them, unless a callback stopped it, or the body could not
		be read (`error`), when it takes all and reads no more.
	**/
	public function feed(data:ByteArray, offset:Int, length:Int):Int {
		var at:Int = offset;
		var end:Int = offset + length;
		while (at < end) {
			switch (__state) {
				case DATA:
					at = __matched > 0 ? __goOnMatching(data, at, end) : __scan(data, at, end);
				case HEAD:
					at = __readHead(data, at, end);
				case DONE:
					at = end;
				case FAILED:
					return length;
				default:
					at = __afterDelimiter(data[at], at);
			}
			if (__state == FAILED) {
				return length;
			}
			if (__stopped) {
				__stopped = false;
				return at - offset;
			}
		}
		return length;
	}

	/** Stops `feed` once the callback calling this returns. */
	public inline function stop():Void {
		__stopped = true;
	}

	/** Gives up on the body: `error` says why, and nothing more is read. */
	public function fail(error:MultipartError):Void {
		if (this.error == null) {
			this.error = error;
		}
		__state = FAILED;
		__part = null;
		__head = null;
	}

	@:noCompletion private inline function get_complete():Bool {
		return __state == DONE;
	}

	/**
		A part's bytes up to the next delimiter, or up to what may be the
		start of one at the end of what has arrived. Only a CR can begin one,
		and the boundary holds none, so a CR is all that is looked for.
	**/
	@:noCompletion private function __scan(data:ByteArray, from:Int, end:Int):Int {
		var delimiter:ByteArray = __delimiter;
		var size:Int = delimiter.length;
		var at:Int = from;
		while (at < end) {
			if (data[at] != CR) {
				at++;
				continue;
			}
			var matched:Int = 1;
			var next:Int = at + 1;
			while (matched < size && next < end && data[next] == delimiter[matched]) {
				matched++;
				next++;
			}
			if (matched == size || next == end) {
				if (at > from) {
					__give(data, from, at - from);
					if (__stopped || __state == FAILED) {
						return at;
					}
				}
				if (matched == size) {
					__delimiterRead();
					return next;
				}
				__matched = matched;
				return end;
			}
			// Not a delimiter. What matched holds no CR, so the next can
			// begin no earlier than the byte that broke the match.
			at = next;
		}
		__give(data, from, end - from);
		return end;
	}

	/** Goes on with the start of a delimiter the last bytes fed ended with. */
	@:noCompletion private function __goOnMatching(data:ByteArray, from:Int, end:Int):Int {
		var delimiter:ByteArray = __delimiter;
		var size:Int = delimiter.length;
		var matched:Int = __matched;
		var at:Int = from;
		while (matched < size && at < end && data[at] == delimiter[matched]) {
			matched++;
			at++;
		}
		if (matched == size) {
			__matched = 0;
			__delimiterRead();
			return at;
		}
		if (at == end) {
			__matched = matched;
			return end;
		}
		// It was not one: what was held is the part's, and what matched
		// after it holds no CR, so it is read again from `from` as the part's.
		var held:Int = __matched;
		__matched = 0;
		__give(delimiter, 0, held);
		return from;
	}

	@:noCompletion private function __give(data:ByteArray, offset:Int, length:Int):Void {
		var part:Null<MultipartPart> = __part;
		if (part == null) {
			// The preamble, which nothing reads.
			return;
		}
		if (maxPartSize > 0 && part.size + length > maxPartSize) {
			fail(new MultipartError('A part of the body is larger than $maxPartSize bytes.', 413));
			return;
		}
		part.size += length;
		partData(part, data, offset, length);
	}

	@:noCompletion private function __delimiterRead():Void {
		__state = AFTER;
		__padding = 0;
		var part:Null<MultipartPart> = __part;
		if (part != null) {
			__part = null;
			partEnded(part);
		}
	}

	/** One byte of what follows a delimiter, at `at`: the next to read is answered. */
	@:noCompletion private function __afterDelimiter(code:Int, at:Int):Int {
		switch (__state) {
			case AFTER:
				if (code == "-".code) {
					__state = CLOSING;
				} else if (code == " ".code || code == "\t".code) {
					__state = PADDING;
					__padding = 1;
				} else if (code == CR) {
					__state = LINE_END;
				} else {
					__malformed("A boundary in the body is not followed by a line end.");
				}
			case CLOSING:
				if (code == "-".code) {
					__state = DONE;
				} else {
					__malformed("A boundary in the body is followed by a single \"-\".");
				}
			case PADDING:
				if (code == CR) {
					__state = LINE_END;
				} else if (code == " ".code || code == "\t".code) {
					if (++__padding > MAX_BOUNDARY) {
						__malformed("A boundary in the body is followed by too much space.");
					}
				} else {
					__malformed("A boundary in the body is not followed by a line end.");
				}
			case LINE_END:
				if (code == LF) {
					__beginHead();
				} else {
					__malformed("A boundary in the body is followed by a bare CR.");
				}
		}
		return at + 1;
	}

	@:noCompletion private function __beginHead():Void {
		parts++;
		if (maxParts > 0 && parts > maxParts) {
			fail(new MultipartError('The body has more than $maxParts parts.', 413));
			return;
		}
		__state = HEAD;
		__lineLength = 0;
		__lineCR = false;
		if (__head == null) {
			__head = new ByteArray();
		} else {
			__head.clear();
		}
	}

	/** A part's header block, to the blank line that ends it. */
	@:noCompletion private function __readHead(data:ByteArray, from:Int, end:Int):Int {
		var at:Int = from;
		var ended:Bool = false;
		while (at < end) {
			var code:Int = data[at++];
			if (__lineCR) {
				if (code != LF) {
					__malformed("A part's header line ends in a bare CR.");
					return end;
				}
				__lineCR = false;
				if (__lineLength == 0) {
					ended = true;
					break;
				}
				__lineLength = 0;
			} else if (code == CR) {
				__lineCR = true;
			} else if (code == LF) {
				__malformed("A part's header line ends in a bare LF.");
				return end;
			} else {
				__lineLength++;
			}
		}
		var head:ByteArray = __head;
		var taken:Int = at - from;
		if (maxHeaderSize > 0 && head.length + taken > maxHeaderSize) {
			fail(new MultipartError('A part of the body has headers larger than $maxHeaderSize bytes.', 413));
			return end;
		}
		head.writeBytes(data, from, taken);
		if (ended) {
			__headRead();
		}
		return at;
	}

	@:noCompletion private function __headRead():Void {
		var head:ByteArray = __head;
		// Its blank line's CRLF, and the CRLF of the line before it if any.
		var size:Int = head.length - 2;
		var headers:StringMap<String> = new StringMap();
		if (size > 0) {
			var text:String = Utf8.stringOf((head : haxe.io.Bytes), 0, size - 2);
			for (line in text.split("\r\n")) {
				var first:Int = line.charCodeAt(0);
				if (first == " ".code || first == "\t".code) {
					__malformed("A part's header is folded over two lines.");
					return;
				}
				var colon:Int = line.indexOf(":");
				if (colon <= 0) {
					__malformed("A part's header line has no name.");
					return;
				}
				var name:String = HttpSyntax.lowerAscii(StringTools.trim(line.substr(0, colon)));
				var value:String = StringTools.trim(line.substr(colon + 1));
				var had:Null<String> = headers.get(name);
				headers.set(name, had == null ? value : had + ", " + value);
			}
		}

		var name:Null<String> = null;
		var filename:Null<String> = null;
		var disposition:Null<String> = headers.get("content-disposition");
		if (disposition != null) {
			var semicolon:Int = disposition.indexOf(";");
			var type:String = HttpSyntax.lowerAscii(StringTools.trim(semicolon < 0 ? disposition : disposition.substr(0, semicolon)));
			if (type == "form-data" && semicolon >= 0) {
				var found:StringMap<String> = parameters(disposition, semicolon + 1);
				// exists() first: on js a missing key reads as undefined, which
				// prints as "undefined" where every other target says null.
				if (found.exists("name")) {
					name = found.get("name");
				}
				if (found.exists("filename")) {
					filename = found.get("filename");
				}
			}
		}
		var type:Null<String> = headers.get("content-type");
		var part:MultipartPart = new MultipartPart(headers, name, filename, type == null ? "text/plain" : type);
		__state = DATA;
		__matched = 0;
		__part = part;
		partBegun(part);
	}

	@:noCompletion private inline function __malformed(message:String):Void {
		fail(new MultipartError(message, 400));
	}

	/** Whether `text` is a boundary RFC 2046 allows: 1 to 70 of its characters, not ending in a space. */
	@:noCompletion private static function __isBoundary(text:String):Bool {
		var length:Int = text.length;
		if (length < 1 || length > MAX_BOUNDARY || text.charCodeAt(length - 1) == " ".code) {
			return false;
		}
		for (i in 0...length) {
			var code:Int = text.charCodeAt(i);
			var allowed:Bool = (code >= "0".code && code <= "9".code) || (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
				|| "'()+_,-./:=? ".indexOf(String.fromCharCode(code)) >= 0;
			if (!allowed) {
				return false;
			}
		}
		return true;
	}
}
