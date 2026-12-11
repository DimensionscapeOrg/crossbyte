package crossbyte.http;

// Not built for the browser: it answers requests on an accepted connection and streams files from disk.
#if !(js && !nodejs)

import haxe.ds.StringMap;
import haxe.io.BytesBuffer;
import haxe.io.Path;
import crossbyte.events.Event;
import crossbyte.events.EventDispatcher;
import crossbyte.events.HTTPStatusEvent;
import crossbyte.events.IOErrorEvent;
import crossbyte.events.ProgressEvent;
import crossbyte.io.ByteArray;
import crossbyte.io.ByteArray.ByteArrayData;
import crossbyte.io.File;
import crossbyte.io.FileMode;
import crossbyte.io.FileStream;
import crossbyte.net.RateLimiter;
import crossbyte.net.Socket;
import crossbyte.http.HTTPContentCoding;
import crossbyte.http.HTTPServerConfig.ErrorPage;
import crossbyte.url.URL;
import crossbyte.url.URLRequestHeader;
import crossbyte.utils.CompressionAlgorithm;
import crossbyte.utils.IntParse;
import crossbyte.utils.LogCategory;
import crossbyte.utils.Logger;
import crossbyte.utils.LogLevel;
import crossbyte._internal.http.headers.AcceptEncoding;
import crossbyte._internal.http.headers.Connection;
import crossbyte._internal.http.DirectoryListings;
import crossbyte._internal.http.HttpSyntax;
import crossbyte._internal.php.PHPBridge;
import crossbyte._internal.php.PHPBusy;
import crossbyte._internal.php.PHPRequest;
import crossbyte._internal.php.PHPResponse;
import crossbyte._internal.php.PHPTimeout;
import crossbyte._internal.http.Http;
import crossbyte._internal.http.RewriteEngine;
import crossbyte._internal.http.FileFacts;
import crossbyte._internal.http.HTTP1ResponseWriter;
import crossbyte._internal.http.HTTPResponseWriter;
import crossbyte._internal.http.HTTPResponseHead;
import crossbyte._internal.http.TextBody;

/**
 * Incrementally parses and responds to HTTP requests over a `Socket`.
 *
 * The handler buffers incoming bytes until a complete request is available,
 * normalizes headers and request metadata, decodes supported request body
 * encodings before middleware/PHP routing, and dispatches
 * `HTTPStatusEvent.HTTP_RESPONSE_STATUS` whenever it sends a response. A
 * request `HTTPServerConfig.onRequestHead` chose to read as it arrives
 * (`streamRequestBody`) goes to the middleware at its head instead, its body
 * following through an `HTTPBodyReader`.
 *
 * One handler serves a connection's whole life, not a single request.
 * Under HTTP/2, which carries many requests on a connection at once, a
 * handler serves one stream at a time, and may be given a later stream once
 * its response has ended. Either way, keep nothing of a request in its
 * handler past its response: what it says then is the next request's.
 * The phases are encoded by fields rather than an enum: receiving
 * (request bytes arriving, `__awaitingBody` the body sub-state, deadline
 * armed with `requestTimeout`), dispatching (request fully consumed,
 * response being produced, deadline zeroed), idle (`__idle`, response
 * finished and kept alive, the same deadline field re-armed with
 * `keepAliveTimeout`), closed. With `keepAlive` off every response
 * closes and the handler collapses back to one-shot behavior.
 */
final class HTTPRequestHandler extends EventDispatcher {
	/**
	 * The access log's own category, one line per response at `INFO`. An
	 * operator quiets it with `Logger.setLevel("http.access", WARN)` and keeps
	 * everything else at `INFO`.
	 * Its lines are written off the runtime: see `AccessLog`.
	 */
	@:noCompletion private static final ACCESS_LOG:LogCategory = crossbyte._internal.http.AccessLog.CATEGORY;

	/**
	 * Bytes a request's header block may take before it is answered `431`.
	 * The body has its own limit, `HTTPServerConfig.maxRequestBodySize`.
	 */
	@:noCompletion private static inline var MAX_HEADER_BYTES:Int = 64 * 1024;

	/** The largest chunk-size read at all: seven hex digits' worth. */
	@:noCompletion private static inline var MAX_CHUNK_SIZE:Int = 0xFFFFFFF;

	/**
	 * Room asked for ahead of the body a `100 Continue` invites, under
	 * HTTP/1.1 with `maxRequestBodyMemory` set: a read's worth, or the body
	 * when it is smaller. See `__roomForContinue`.
	 */
	@:noCompletion private static inline var CONTINUE_ROOM:Int = 64 * 1024;

	// __chunkBytesRemaining, reading a chunked body, where it is not a count:
	// past a chunk's data, at the end of its line, and in the
	// trailer section.
	@:noCompletion private static inline var CHUNK_TAIL:Int = -2;
	@:noCompletion private static inline var CHUNK_TRAILERS:Int = -3;

	/** Content codings one request body may stack. */
	@:noCompletion private static inline var MAX_REQUEST_CODINGS:Int = 2;
	@:noCompletion private static final ALLOWED_METHODS:Array<String> = ["GET", "HEAD", "OPTIONS", "POST"];

	/** A request with no content codings: shared, and only ever read. */
	@:noCompletion private static final NO_CODINGS:Array<CompressionAlgorithm> = [];

	/**
	 * Files at or below this size keep the buffered single-write path: the
	 * per-tick pump only pays for itself once a body is large enough that
	 * holding it whole is the greater cost.
	 */
	@:noCompletion private static inline var STREAM_THRESHOLD:Int = 256 * 1024;

	/**
	 * Bytes read from disk per pump iteration. Kept small because a partial
	 * socket flush re-copies the entire unsent tail on every retry; slices
	 * this size keep that recopy cheap where one huge write would price it
	 * at the whole body per attempt.
	 */
	@:noCompletion private static inline var STREAM_SLICE:Int = 64 * 1024;

	/**
		What a streamed response written while a read is handled may hold for
		the end of that read before it goes anyway; see __writeOpenStream.
	**/
	@:noCompletion private static inline var STREAM_FLUSH_BATCH:Int = 64 * 1024;

	/**
	 * Stop feeding slices while at least this much is already buffered on
	 * the socket. This is the bound that makes streaming streaming: peak
	 * per-transfer memory is the watermark plus one slice, not the file.
	 */
	@:noCompletion private static inline var STREAM_WATERMARK:Int = 256 * 1024;

	/**
	 * Most one pump invocation will write before returning to the runtime.
	 * The watermark alone does not bound work: a peer fast enough to take
	 * everything offered keeps the buffer below the watermark forever, so
	 * without a budget a single burst would sit in the loop until the whole
	 * file was written, starving every other connection the runtime owns.
	 */
	@:noCompletion private static inline var STREAM_BURST:Int = 512 * 1024;

	/**
	 * How long a transfer may make no progress before it is closed. The
	 * pump is drain-driven, so a peer that stops reading produces no drains
	 * and would otherwise hold its file handle and connection forever.
	 */
	@:noCompletion private static inline var STREAM_STALL_SECONDS:Float = 30;

	/**
	 * How long a connection closed over a request it did not read whole goes
	 * on reading, and dropping, what its client still sends, before it is
	 * closed all the same: see `__closeOrLinger`.
	 */
	@:noCompletion private static inline var LINGER_SECONDS:Float = 5;

	@:noCompletion private var __origin:Socket;
	@:noCompletion private var __writer:HTTPResponseWriter;
	@:noCompletion private var __incomingBuffer:ByteArray;
	@:noCompletion private var __config:HTTPServerConfig;
	@:noCompletion private var __headers:Map<String, String>;
	@:noCompletion private var __method:String;
	@:noCompletion private var __filePath:String;
	@:noCompletion private var __httpVersion:String;

	// What __httpVersion is for a request given already decoded: HTTP/2's
	// connection gives those, and HTTP/3's, which says so here.
	@:noCompletion private var __decodedVersion:String = "HTTP/2";
	@:noCompletion private var __php:PHPBridge;
	@:noCompletion private var __queryString:String = "";
	@:noCompletion private var __requestPath:String = "/";
	@:noCompletion private var __requestTarget:Null<String> = null;
	@:noCompletion private var __requestContentEncodings:Array<CompressionAlgorithm> = null;
	@:noCompletion private var __awaitingBody:Bool = false;
	@:noCompletion private var __expectBody:Int = 0;
	@:noCompletion private var __bodyBuf:ByteArray = null;
	@:noCompletion private var __bodyComplete:Void->Void = null;
	@:noCompletion private var __bodyIsChunked:Bool = false;
	@:noCompletion private var __chunkBytesRemaining:Int = -1;
	@:noCompletion private var __requestBody:ByteArray = null;
	// The Content-Length was digits past what an Int holds: see __readFraming.
	@:noCompletion private var __lengthPastInt:Bool = false;
	// Set while HTTPServerConfig.onRequestHead is asked, which is when a
	// body can still be chosen to be read as it arrives.
	@:noCompletion private var __askingHead:Bool = false;
	// The reader of a body read as it arrives (streamRequestBody), until it
	// has ended or been given up. __awaitingBody says whether any of it is
	// still to come, and __bodyRead counts what has gone to it.
	@:noCompletion private var __bodyReader:Null<HTTPBodyReader> = null;
	@:noCompletion private var __bodyRead:Int = 0;
	// Its reader asked it to stop, until resume.
	@:noCompletion private var __bodyPaused:Bool = false;
	// Reading has stopped: its reader asked, or has no onData yet. From
	// __bodyHeldAt, and its deadlines stop with it.
	@:noCompletion private var __bodyHolding:Bool = false;
	@:noCompletion private var __bodyHeldAt:Float = 0;
	// The request was let through to be read: nothing has refused it, so a
	// body not still arriving has all gone to its reader.
	@:noCompletion private var __bodyBegun:Bool = false;
	// The chain has been handed the request, so a body can go to its reader.
	@:noCompletion private var __bodyStarted:Bool = false;
	// Someone has set a callback on its reader, so the request is theirs to
	// answer: see __serveUnrouted.
	@:noCompletion private var __bodyTaken:Bool = false;
	// Set while a piece of it is with its reader, or on its way there.
	@:noCompletion private var __bodyPumping:Bool = false;
	// Set during the call of onData itself: a reader stopped from inside it
	// is told how the body came out once it has returned.
	@:noCompletion private var __bodyInCallback:Bool = false;
	// Bytes of a chunked body's trailer section read so far.
	@:noCompletion private var __trailerBytes:Int = 0;
	// Its reader was cut loose with some of it still to come, which its client
	// may be sending: the connection lingers (__closeOrLinger).
	@:noCompletion private var __bodyCutShort:Bool = false;
	// What this request holds of HTTPServerConfig.maxRequestBodyMemory, given
	// back as a whole once it is answered (__releaseBodyMemory); and of that,
	// room given and not filled yet, which __bodyRoom spends first.
	@:noCompletion private var __bodyCharge:Int = 0;
	@:noCompletion private var __bodyCredit:Int = 0;
	// Waiting for room, with reading stopped: see __starveBody.
	@:noCompletion private var __bodyStarved:Bool = false;
	@:noCompletion private var __bodyWaiter:Null<crossbyte._internal.http.RequestBodyMemory.BodyRoomWaiter> = null;
	// A 100 Continue held back until there is room for the body it invites.
	@:noCompletion private var __continueOwed:Bool = false;
	// What a body read as it arrives holds while its reader has it stopped,
	// counted until it goes on.
	@:noCompletion private var __pausedCharge:Int = 0;
	// Told when this handler first holds room, and when it has let all of it
	// go: an HTTP/2 connection keeps the handlers that hold some, to give it
	// back if it closes with them unanswered.
	@:noCompletion private var __onBodyCharged:Null<(HTTPRequestHandler, Bool) -> Void> = null;
	// __dispatchParsedRequest as a value, made once rather than per request:
	// what a request's body read finishes into.
	@:noCompletion private var __dispatchHook:Void->Void;
	// The server's per-response hook (its metrics), told the status of each
	// response as it goes out. It listened for HTTP_RESPONSE_STATUS, which
	// made and dispatched an event for every response whether or not anyone
	// else listened, and under HTTP/2 a listener and its closure per stream.
	@:noCompletion private var __onResponded:Null<(HTTPRequestHandler, Int) -> Void> = null;
	// Under HTTP/2, the connection's call once this handler's response has
	// ended and it is ready for another request: the connection keeps it for
	// a later stream (see __reopenForStream). Set while it is so kept.
	@:noCompletion private var __onSettled:Null<HTTPRequestHandler->Void> = null;
	@:noCompletion private var __kept:Bool = false;
	// What the resolver found at a request's own path; see RewriteEngine.decide.
	@:noCompletion private final __seen:FileSeen = new FileSeen();
	// The Accept-Encoding the connection last sent, as read; see __acceptedCodings.
	@:noCompletion private var __acceptedFrom:Null<String> = null;
	@:noCompletion private var __accepted:Null<AcceptedCodings> = null;
	@:noCompletion private var __scanA:Int = -1;
	@:noCompletion private var __scanB:Int = -1;
	@:noCompletion private var __scanC:Int = -1;
	@:noCompletion private var __scanned:UInt = 0;
	@:noCompletion private var __receiveDeadline:Float = 0;
	// When this connection last delivered a byte, read only with
	// requestIdleTimeout set: a request is given up when that was too long ago.
	@:noCompletion private var __heardAt:Float = 0;
	// Waiting between requests on a kept-alive connection. While set,
	// __receiveDeadline means "how long may this connection sit idle".
	@:noCompletion private var __idle:Bool = false;
	// True once the current request's framing (headers AND body) has been
	// fully read out of __incomingBuffer. The load-bearing safety bit: a
	// response written before this is set leaves unread request bytes
	// behind, and keeping the connection would parse them as the next
	// request.
	@:noCompletion private var __requestConsumed:Bool = false;
	// A response has been written for the current request slot; a second
	// one would corrupt the stream. Cleared only where a new slot opens.
	@:noCompletion private var __responded:Bool = false;
	// The current request's head has gone to the writer, until the request
	// after it. Set ahead of __responded, which waits for the response to be
	// written: a write that throws between the two leaves a head out with
	// no response finished behind it, and a second head would go in after.
	@:noCompletion private var __headOut:Bool = false;
	// The keep/close decision, made once at header-write time and acted
	// on at finish, so the Connection header and the socket action can
	// never disagree.
	@:noCompletion private var __responseKeepAlive:Bool = false;
	@:noCompletion private var __requestsServed:Int = 0;
	@:noCompletion private var __processing:Bool = false;
	@:noCompletion private var __reprocess:Bool = false;
	// Which request slot the connection is on; bumped by every reset. A
	// middleware continuation carries the value it was created under, so
	// a stale next() from an already-answered request (even one that
	// fires asynchronously, ticks after its slot was reset) cannot
	// route its dispatch into a later request's state.
	@:noCompletion private var __requestGeneration:Int = 0;
	// When the current request's first byte arrived; the duration metric
	// measures from here, never from connection accept, so request N is
	// not billed for the idle time since request N-1.
	@:noCompletion private var __requestStartedAt:Float = 0;
	// An HTTP/2 request weighed at its headers, ahead of its body: see
	// __admitDecodedRequest. Its body then continues it.
	@:noCompletion private var __admitted:Bool = false;
	// Pushed in by the server's drain(): the in-flight response goes out
	// with Connection: close so shutdown does not sever it mid-work.
	@:noCompletion private var __closeAfterResponse:Bool = false;
	// Whether this connection has sent a single byte. One that has not (a
	// browser's preconnect) has nothing in flight, and drain() closes it at
	// once rather than waiting out its requestTimeout.
	@:noCompletion private var __receivedAny:Bool = false;
	@:noCompletion private var __streamSource:FileStream;
	// A body already in memory, fed by the same pump as a file: one too large
	// for the socket's output buffer, which writing whole overflowed.
	@:noCompletion private var __streamBytes:ByteArray;
	@:noCompletion private var __streamOffset:Int = 0;
	@:noCompletion private var __streamRemaining:Int = 0;
	@:noCompletion private var __streamSlice:ByteArray;
	@:noCompletion private var __streamLastBuffered:Int = 0;
	@:noCompletion private var __streamStallDeadline:Float = 0;
	@:noCompletion private var __streamPending:Bool = false;

	// The body begun with beginResponse and not yet ended. An object of its
	// own because a handler serves every request on its connection: a
	// producer still writing after its response ended must reach nothing, not
	// the next request's.
	@:noCompletion private var __openStream:Null<HTTPResponseStream> = null;
	// What the open stream's body is compressed through, when it is.
	@:noCompletion private var __openEncoder:Null<crossbyte._internal.deflatex.StreamEncoder> = null;
	@:noCompletion private var __watchingClient:Bool = false;
	// Set once this handler has heard its client go. On Node a socket the
	// peer has closed can still read as connected.
	@:noCompletion private var __clientLeft:Bool = false;

	// Set while the sweep holds this connection's unsent bytes to the stall
	// deadline (see __holdOutput), with the socket's progress as the check
	// last saw it and when they are given up if it has not moved.
	@:noCompletion private var __heldWatch:Bool = false;
	@:noCompletion private var __heldMark:Float = 0;
	@:noCompletion private var __heldDeadline:Float = 0;

	// Whether the connection, closed after its response, should linger
	// (__closeOrLinger): set as the response settles, when part of a request
	// it did not read whole had arrived, or pipelined requests were given up.
	// Kept, since what arrives meanwhile is dropped as it is read.
	@:noCompletion private var __lingerWanted:Bool = false;
	// When a lingering close gives up waiting for the client to close; 0
	// while the connection is not lingering.
	@:noCompletion private var __lingerUntil:Float = 0;

	// Set once requests pipelined behind the one being answered outgrew what
	// the connection holds: they are dropped, and so is what arrives after,
	// and it closes once the answer has gone. See __dropSurplus.
	@:noCompletion private var __surplusDropped:Bool = false;

	// The response said Connection: close and its bytes are still going:
	// the connection closes once they have.
	@:noCompletion private var __closeWhenSent:Bool = false;

	/**
	 * Largest socket output-buffer size observed while pumping a streamed
	 * response; zero when nothing streamed. Exists for tests: the
	 * bounded-memory guarantee (peak buffering near the watermark no
	 * matter the file size) is otherwise unobservable from outside, and
	 * whole-file buffering would pass every byte-equality assertion while
	 * defeating the point.
	 */
	@:noCompletion private var __streamPeakBuffered(default, null):Int = 0;
	/** Uppercased request method, for example `GET` or `POST`. */
	public var method(get, null):String;
	/**
	 * The request path without the query string, percent-decoded once and
	 * settled: repeated `/` collapsed, `.` and `..` steps applied, and a
	 * backslash read as `/`. `//private/a`, `/./private/a` and
	 * `/x/../private/a` all read `/private/a`.
	 *
	 * It is the path static files are served under, so a middleware guard
	 * that checks it checks what would be served. A request whose `..` steps
	 * climb above the root is answered `400` before middleware sees it.
	 */
	public var requestPath(get, null):String;
	/** Raw query string without the leading `?`. */
	public var queryString(get, null):String;
	/**
	 * The request target as it arrived, nothing decoded or settled: the
	 * request line's second word under HTTP/1.1, whichever form it took
	 * (`/a%2Fb/../c?x=1`, or `http://host/a` from a client that sends the
	 * absolute form), and `:path` under HTTP/2. `null` before a request has
	 * arrived.
	 *
	 * What a proxy forwards, so the server behind it reads the path the client
	 * wrote: `requestPath` cannot give that back, since a `%2F` and a `/` read
	 * the same there, and its `..` steps have been applied. Nothing checked
	 * `requestPath` has checked this: a guard reads `requestPath`, and a file
	 * is served under it. A byte past 0x7F reads as the code point of its
	 * value, as in a header's value.
	 */
	public var requestTarget(get, never):Null<String>;
	/**
	 * Fully buffered request body after supported content decoding. Empty for
	 * a request whose body is read as it arrives (`streamRequestBody`).
	 */
	public var requestBody(get, null):ByteArray;
	/** Convenience UTF-8 string view of `requestBody`. */
	public var requestText(get, null):String;

	/**
	 * The address the request came from, as the connection's socket reports
	 * it: the client's, or a proxy's when one sits in front. What the rate
	 * limiter keys on unless `HTTPServerConfig.rateLimitKey` says otherwise.
	 */
	public var remoteAddress(get, never):String;

	/**
	 * The port the request came from, as the connection's socket reports it,
	 * beside `remoteAddress`: for a proxy's `Forwarded`, and a log that tells
	 * two clients behind one address apart.
	 */
	public var remotePort(get, never):Int;

	/**
	 * Creates a request handler for one accepted client socket.
	 *
	 * @param socket Connected client socket supplying request bytes.
	 * @param config Server configuration used for routing and response behavior.
	 * @param php Optional PHP bridge used when routing requests into PHP handlers.
	 */
	public function new(socket:Socket, config:HTTPServerConfig, ?php:PHPBridge, ?writer:HTTPResponseWriter) {
		super();
		__origin = socket;
		__writer = writer != null ? writer : new HTTP1ResponseWriter(socket);
		__config = config;
		__dispatchHook = __dispatchParsedRequest;

		__php = php;

		// Only the HTTP/1.1 path parses this socket. Under HTTP/2 the frame
		// layer owns every read and hands whole requests over already decoded,
		// so subscribing here would have two readers racing one socket. Its
		// request is timed from its HEADERS, which the frame layer stamped,
		// and its deadline is the stream's, which the frame layer keeps.
		// Asked of the writer, not of whether one was given: the server gives
		// an HTTP/1.1 handler its writer too, to hear from its sweep.
		//
		// The read buffer and the header map are the parser's, so an HTTP/2
		// handler (one a stream, its fields given to it as a map) makes
		// neither.
		if (!__writer.ownsConnection) {
			__incomingBuffer = new ByteArray();
			__headers = new Map<String, String>();
			__setup();
			__requestStartedAt = haxe.Timer.stamp();
			__heardAt = __requestStartedAt;
			__receiveDeadline = config.requestTimeout > 0 ? __requestStartedAt + config.requestTimeout : 0;
		}
	}

	/** Returns the named cookie value, or `null` when the cookie is absent. */
	public function getCookie(name:String):String {
		var h:String = __getCookieHeader();
		if (h == null) {
			return null;
		}

		var parts:Array<String> = h.split(";");
		for (p in parts) {
			var kv:String = StringTools.trim(p);
			var eq:Int = kv.indexOf("=");
			if (eq > 0) {
				var k:String = StringTools.trim(kv.substr(0, eq));
				var v:String = StringTools.trim(kv.substr(eq + 1));
				if (k == name) {
					return v;
				}
			}
		}
		return null;
	}

	/** Returns a request header by case-insensitive name, or `null` when absent. */
	public function getHeader(name:String):String {
		if (name == null) {
			return null;
		}

		if (__headers == null) {
			return null;
		}
		var key:String = HttpSyntax.lowerAscii(name);
		if (key.length > 0 && (StringTools.isSpace(key, 0) || StringTools.isSpace(key, key.length - 1))) {
			key = StringTools.trim(key);
		}
		return __header(key);
	}

	/**
		The request header `key` (lower case), or null. On js a missing key
		reads `undefined`, which a concatenation prints as "undefined" where
		every other target prints "null": made null here, in one lookup.
	**/
	@:noCompletion private inline function __header(key:String):Null<String> {
		var value:Null<String> = __headers.get(key);
		#if js
		if (value == null) {
			return null;
		}
		#end
		return value;
	}

	/** Returns `true` when a request header exists. */
	public function hasHeader(name:String):Bool {
		return getHeader(name) != null;
	}

	@:noCompletion private function get_remoteAddress():String {
		return __origin.remoteAddress;
	}

	@:noCompletion private function get_remotePort():Int {
		return __origin.remotePort;
	}

	public function get_method():String {
		return __method;
	}

	public function get_requestPath():String {
		return __requestPath;
	}

	public function get_queryString():String {
		return __queryString;
	}

	@:noCompletion private function get_requestTarget():Null<String> {
		return __requestTarget;
	}

	public function get_requestBody():ByteArray {
		// Made when asked for, for a request that brought none, rather than
		// for every request and every stream under HTTP/2.
		if (__requestBody == null) {
			__requestBody = new ByteArray();
		}
		return __requestBody;
	}

	public function get_requestText():String {
		return __requestBody != null ? __requestBody.toString() : "";
	}

	/** Returns all parsed cookies keyed by cookie name. */
	public function getAllCookies():StringMap<String> {
		var out:StringMap<String> = new StringMap();
		var h:String = __getCookieHeader();
		if (h == null)
			return out;
		var parts:Array<String> = h.split(";");
		for (p in parts) {
			var kv:String = StringTools.trim(p);
			var eq:Int = kv.indexOf("=");
			if (eq > 0) {
				var k:String = StringTools.trim(kv.substr(0, eq));
				var v:String = StringTools.trim(kv.substr(eq + 1));
				out.set(k, v);
			}
		}
		return out;
	}

	@:noCompletion private function __setup():Void {
		__origin.addEventListener(ProgressEvent.SOCKET_DATA, __onData);
	}

	@:noCompletion private inline function __getCookieHeader():String {
		return __headers != null ? __header("cookie") : null;
	}

	@:noCompletion private function __onData(e:ProgressEvent):Void {
		// What a read is answered with as it is handled goes out together
		// when it is done: see __writeOpenStream.
		__reading = true;
		try {
			__onRead();
		} catch (error:Dynamic) {
			__reading = false;
			__flushHeldStream();
			throw error;
		}
		__reading = false;
		__flushHeldStream();
	}

	/** Set while a read is handled; a streamed write made then waits for its end. */
	@:noCompletion private var __reading:Bool = false;

	/** A streamed write is waiting for the end of the read. */
	@:noCompletion private var __streamFlushHeld:Bool = false;

	@:noCompletion private function __flushHeldStream():Void {
		if (__streamFlushHeld) {
			__streamFlushHeld = false;
			if (__writer.connected) {
				__writer.flush();
			}
		}
	}

	@:noCompletion private function __onRead():Void {
		__receivedAny = true;
		if (__config.requestIdleTimeout > 0) {
			__heardAt = haxe.Timer.stamp();
		}
		try {
			__origin.readBytes(__incomingBuffer, __incomingBuffer.length);

			if (__closeWhenSent || __surplusDropped) {
				// The last response said Connection: close, and is still going
				// out, or the one being given will: what comes after it is not
				// read.
				__incomingBuffer.clear();
				return;
			}

			// A body going to its reader as it arrives, which a response may
			// be going out beside: these bytes are that body, whatever else is
			// under way.
			if (__bodyReader != null && __awaitingBody) {
				__pumpBody();
				return;
			}

			// A response body is streaming out. Bytes arriving now are the
			// next request on a kept-alive connection, and they are kept
			// rather than parsed: answering one now would interleave a second
			// response into the body going out. They are picked up when the
			// transfer finishes and the connection settles, through the same
			// surplus path a pipelined request takes after a buffered
			// response, up to what one request may be (__dropSurplus).
			if (__streaming || __openStream != null) {
				if (__incomingBuffer.length - __incomingBuffer.position > __bufferLimit()) {
					__dropSurplus();
				}

				return;
			}

			// A request read whole and still being answered (an
			// asynchronous middleware holds it): what arrives behind it is
			// the next request, held for when the answer has gone, as above.
			// Held to what one request may be, and counted alone: counted
			// with the request being answered, pipelined uploads each under
			// the limit would have the first answered 413 over its own answer.
			if (__requestConsumed && !__responded && !__idle) {
				if (__incomingBuffer.length - __incomingBuffer.position > __bufferLimit()) {
					__dropSurplus();
				}

				return;
			}

			if (__idle) {
				// Any data while idle is by definition the first byte of
				// the next request: leave the idle phase, stamp the
				// request's start, and swap the deadline back to meaning
				// "how long may this request take to arrive".
				__idle = false;
				__requestStartedAt = haxe.Timer.stamp();
				__receiveDeadline = __config.requestTimeout > 0 ? haxe.Timer.stamp() + __config.requestTimeout : 0;
				// This edge is a request-slot boundary just like a driver
				// iteration, and clears the previous slot's flag itself.
				__responded = false;
			}

			if (__awaitingBody) {
				if (__readRequestBodyFromBuffer()) {
					__finishRequestBody();
				}
			} else {
				__processBuffer();
			}

			// Parsed first, then held to what one request may be. What is
			// left behind a request being answered, or a body going out, is
			// the next request, given up past it (__dropSurplus); a request
			// still arriving past it (a chunk-size or trailer line that never
			// ends, say) is answered 413. Holding the whole buffer to this
			// before parsing would answer 413 to a read that brings the end of
			// one request and the ones pipelined behind it, as Linux reads do.
			if (!__surplusDropped && !__closeWhenSent && __origin.connected) {
				if (__streaming || __openStream != null || (__requestConsumed && !__responded)) {
					if (__incomingBuffer.length - __incomingBuffer.position > __bufferLimit()) {
						__dropSurplus();
					}
				} else if (!__requestConsumed && __bodyReader == null && __incomingBuffer.length > __bufferLimit()) {
					__sendErrorResponse(413, "Payload Too Large");
				}
			}
		} catch (error:Dynamic) {
			Logger.error("Error reading data: " + error);
			__sendErrorResponse(500, "Internal Server Error");
		}
	}

	/**
	 * Drives request parsing as a flat loop rather than recursion.
	 *
	 * A response tail that re-parsed pipelined surplus directly would
	 * recurse request->response->request and overflow the stack on a
	 * pipelined flood; and a re-parse starting before request N's
	 * dispatch stack unwinds would let a contract-violating middleware
	 * (respond() followed by next()) route its stale continuation
	 * through request N+1's freshly reset state. So the funnel only
	 * requests another pass, and the pass runs here, after the previous
	 * iteration's stack has unwound. The iteration boundary is the guard
	 * boundary: __responded opens a new request slot at the top of each
	 * pass. Bounded because each iteration either consumes a complete
	 * request from the buffer or returns without asking to go again.
	 */
	/**
	 * Adopts bytes read before this handler existed.
	 *
	 * A cleartext listener serving both versions has to look at the first
	 * bytes to tell them apart, so by the time the right handler is chosen
	 * those bytes are already off the socket. Dropping them would corrupt the
	 * first request on every connection.
	 */
	@:noCompletion private function __adoptBuffered(data:ByteArray):Void {
		if (data == null || data.length == 0) {
			return;
		}
		__receivedAny = true;

		// Appended at the end without moving the read cursor, exactly as
		// __onData does. writeBytes writes at the current position and
		// advances it, so doing this the obvious way leaves the parser looking
		// past everything it was just given.
		var resume:Int = __incomingBuffer.position;
		__incomingBuffer.position = __incomingBuffer.length;
		__incomingBuffer.writeBytes(data, 0, data.length);
		__incomingBuffer.position = resume;

		// Behind the same catch as __onData. Without it, whatever serving the
		// first request on a cleartext HTTP/2 listener threw went up through
		// the socket's data dispatch into the runtime's pump, not to a 500.
		try {
			__processBuffer();
		} catch (error:Dynamic) {
			Logger.error("Error reading data: " + error);
			__sendErrorResponse(500, "Internal Server Error");
		}
	}

	@:noCompletion private function __processBuffer():Void {
		if (__processing) {
			__reprocess = true;
			return;
		}

		__processing = true;
		do {
			__reprocess = false;
			if (__requestConsumed && !__responded) {
				// A fully consumed request is mid-dispatch: an
				// asynchronous middleware still holds the continuation.
				// Parsing now would overwrite the in-flight request's
				// state with the next request's; the bytes stay buffered
				// and the response funnel collects them as pipelined
				// surplus once the dispatch completes.
				break;
			}
			__responded = false;
			// Behind a catch of its own, rather than only the read handler's:
			// a pipelined request is also parsed from the end of the answer
			// before it, which an asynchronous middleware gives from a later
			// tick, with no read handler on the stack. Without it, what parsing
			// threw would go to the runtime's timer, the request would never be
			// answered, and __processing would stay set.
			try {
				__parseRequest();
			} catch (error:Dynamic) {
				Logger.error("Error reading data: " + error);
				__sendErrorResponse(500, "Internal Server Error");
			}
		} while (__reprocess && __origin.connected);
		__processing = false;
	}

	@:noCompletion private inline function __sendMethodNotAllowed():Void {
		var hdrs:Array<URLRequestHeader> = [new URLRequestHeader("Allow", ALLOWED_METHODS.join(", "))];
		__sendError(405, "Method Not Allowed", "405 Method Not Allowed", hdrs);
	}

	/**
	 * Enforces whichever deadline the connection's phase gave
	 * `__receiveDeadline`, and `requestIdleTimeout` while a request is
	 * arriving: mid-request expiry answers `408 Request Timeout`, idle
	 * expiry just closes.
	 *
	 * Called from the owning server's sweep rather than from a data event,
	 * because the clients this exists for are precisely the ones that stop
	 * sending: a data-driven check never fires on a connection that has
	 * gone quiet holding a slot. Receipt of the full request clears the
	 * deadline, so a request the server is still busy answering is never
	 * timed out here.
	 */
	@:noCompletion private function __checkReceiveDeadline(now:Float):Void {
		// A body read as it arrives keeps these deadlines, with a response
		// going out beside it too, except while its reader has stopped it:
		// that wait is the application's, not its client's.
		if (__bodyReader != null && __awaitingBody) {
			if (!__bodyHolding) {
				var limit:Float = __config.requestIdleTimeout;
				if ((limit > 0 && now - __heardAt >= limit) || (__receiveDeadline > 0 && now >= __receiveDeadline)) {
					__failBody(408, "Request Timeout");
				}
			}
			return;
		}

		// A streamed body must not reach the 408 below: that path writes a
		// whole response, and the status line for this one left with the
		// head, so a second one would land inside the body as though it were
		// file content. Its deadline is the stall check, which the sweep
		// calls through the writer (sweepWith) whatever the timeouts are,
		// so it is checked even with both timeouts off.
		//
		// A response the application is writing as it goes has no deadline
		// here: how long it takes is the producer's, and a client that stops
		// reading is caught by the stall deadline on what it has not taken
		// (__holdOutput), or by write() at the output cap.
		if (__openStream != null || __streaming || __closeWhenSent) {
			return;
		}

		// Nor is a connection idle while what it sent is still going out: its
		// allowance counts from when that has gone (__checkHeldOutput), so a
		// response larger than the system takes at once, to a client slower
		// to read it than keepAliveTimeout, is not cut off as though the
		// connection sat idle.
		if (__idle && __heldWatch) {
			return;
		}

		// Waiting for room for its body: silent because the server stopped
		// reading, so not idle, and late because of the server, so not a 408.
		if (__bodyStarved) {
			if (__receiveDeadline > 0 && now >= __receiveDeadline) {
				__receiveDeadline = 0;
				__refuseForRoom();
			}
			return;
		}

		// Silent for too long, on a request still arriving.
		var quiet:Float = __config.requestIdleTimeout;
		var silent:Bool = quiet > 0 && !__idle && !__requestConsumed && now - __heardAt >= quiet;

		if (!silent && (__receiveDeadline <= 0 || now < __receiveDeadline)) {
			return;
		}

		__receiveDeadline = 0;

		if (__idle) {
			// An idle keep-alive connection reaching its deadline is the
			// normal end of its life, not a client fault: close without
			// a 408.
			if (__origin.connected) {
				__origin.close();
			}
			return;
		}

		__sendErrorResponse(408, "Request Timeout");
	}

	/**
	 * What the connection's buffer may hold before it is refused outright:
	 * one request's header block and body at their limits. The body and the
	 * headers are each held to their own limit as they are read; this is the
	 * backstop for bytes arriving faster than they can be.
	 *
	 * Held at `Int` max rather than wrapped past it: a body limit raised
	 * that far would make the sum negative, which HashLink compares with the
	 * buffer's UInt length as a signed number, refusing every request.
	 */
	@:noCompletion private inline function __bufferLimit():Int {
		var body:Int = __config.maxRequestBodySize;
		if (body < 0) {
			body = 0;
		}
		return body > 0x7FFFFFFF - MAX_HEADER_BYTES ? 0x7FFFFFFF : body + MAX_HEADER_BYTES;
	}

	/**
		Gives up the requests pipelined behind the one being answered, which
		have outgrown what the connection holds (`__bufferLimit`): they are
		dropped, with everything that arrives after them, and the connection
		closes once the answer has gone, saying `Connection: close` if its
		head has not gone yet. They go unanswered, which a client that
		pipelines sends again on a new connection (RFC 9112 9.3.2); one that
		did not answer would be held to a request it could not be told about.
	**/
	@:noCompletion private function __dropSurplus():Void {
		Logger.info('Requests pipelined behind ${__requestPath} outgrew ${__bufferLimit()} bytes; closing once it is answered.');
		__surplusDropped = true;
		__closeAfterResponse = true;
		__incomingBuffer.clear();
	}

	@:noCompletion private function __parseRequest():Void {
		if (!__hasCompleteHeaderBlock(__incomingBuffer)) {
			// No header block has ended in what is waiting, so all of it is
			// one request's headers. They get a limit of their own, rather than
			// a share of the body's.
			if (__incomingBuffer.length - __incomingBuffer.position > MAX_HEADER_BYTES) {
				__sendErrorResponse(431, "Request Header Fields Too Large");
			}
			return;
		}

		var headerStart:Int = __incomingBuffer.position;
		var lineRead:Int = __readRequestLine(__incomingBuffer);
		if (lineRead < 0) {
			return;
		}
		__headers.clear();

		if (lineRead == 0) {
			__sendErrorResponse(400, "Bad Request");
			return;
		}

		var rawTarget:String = __lineValue;
		__lineValue = null;
		__requestTarget = rawTarget;

		if (!HttpSyntax.validateHttpVersion(__httpVersion)) {
			__sendErrorResponse(505, "HTTP Version Not Supported");
			return;
		}

		if (__hasAbsoluteScheme(rawTarget)) {
			try {
				var absoluteUrl = new URL(rawTarget);
				rawTarget = absoluteUrl.path + (absoluteUrl.query.length > 0 ? "?" + absoluteUrl.query : "");
			} catch (_:Dynamic) {
				__sendErrorResponse(400, "Bad Request");
				return;
			}
		}

		var qPos:Int = rawTarget.indexOf("?");
		if (qPos >= 0) {
			__queryString = rawTarget.substr(qPos + 1);
		} else {
			__queryString = "";
		}

		var pathOnly:String = (qPos >= 0) ? rawTarget.substr(0, qPos) : rawTarget;
		var h:Int = pathOnly.indexOf("#");
		if (h >= 0)
			pathOnly = pathOnly.substr(0, h);

		// Settled here, once, before any middleware runs, and nothing touches
		// the filesystem until the chain has let the request through.
		var settled:Null<String> = __settlePath(pathOnly);
		if (settled == null) {
			__sendErrorResponse(400, "Bad Request");
			return;
		}
		__requestPath = settled;
		__filePath = null;

		// Repeats of one name, collected and joined once the block has ended.
		// Appending each to the whole value so far is quadratic in the
		// repeats: the sixty-four kilobytes a block may take hold some
		// thirteen thousand "a:b" lines, each copying everything before it.
		var repeats:Null<Map<String, Array<String>>> = null;

		while (true) {
			var key:Null<String> = __readFieldLine(__incomingBuffer);
			if (key == null) {
				return;
			}
			if (key == FIELD_MALFORMED) {
				__sendErrorResponse(400, "Bad Request");
				return;
			}
			if (key == FIELD_BLOCK_END) {
				break;
			}
			var value:String = __lineValue;
			__lineValue = null;

			var first:Null<String> = __headers.get(key);
			if (first == null) {
				__headers.set(key, value);
				continue;
			}
			if (repeats == null) {
				repeats = new Map();
			}
			var values:Null<Array<String>> = repeats.get(key);
			if (values == null) {
				values = [first];
				repeats.set(key, values);
			}
			values.push(value);
		}

		if (repeats != null) {
			for (key => values in repeats) {
				__headers.set(key, values.join(key == "cookie" ? "; " : ", "));
			}
		}

		// A block that did end is held to the same limit as one still arriving.
		if (__incomingBuffer.position - headerStart > MAX_HEADER_BYTES) {
			__sendErrorResponse(431, "Request Header Fields Too Large");
			return;
		}

		if (__httpVersion == "HTTP/1.1" && !__headers.exists("host")) {
			__sendErrorResponse(400, "Bad Request");
			return;
		}

		// Once the headers are read, so the key can come from them, and before
		// any of the body is: a refused request closes, and what is left of it
		// goes with the connection.
		if (__refusedByLimiter()) {
			return;
		}

		if (__config.onRequestHead == null) {
			__requestContentEncodings = __parseContentEncodingHeader();
			if (__requestContentEncodings == null || !__readFraming()) {
				return;
			}
		} else {
			// Framing first: a request whose framing is refused is not one the
			// application is asked about, and whatever it is told comes from a
			// head this server can read. Its codings after, since a body read
			// as it arrives is not decoded here, and takes any.
			if (!__readFraming() || !__admitHead(!__bodyIsChunked && __expectBody == 0 && !__lengthPastInt)) {
				return;
			}
			__requestContentEncodings = __bodyReader != null ? NO_CODINGS : __parseContentEncodingHeader();
			if (__requestContentEncodings == null) {
				return;
			}
		}

		if (__beginRequestBodyRead(__dispatchHook)) {
			return;
		}

		__dispatchParsedRequest();
	}

	/**
	 * Asks `HTTPServerConfig.onRequestHead` about a request whose head has
	 * arrived.
	 *
	 * @param bodiless No body follows, so a refusal leaves nothing unread and
	 *        the connection can stay.
	 * @return Whether the request may go on; false once it has been answered.
	 */
	@:noCompletion private function __admitHead(bodiless:Bool):Bool {
		if (bodiless) {
			__requestConsumed = true;
		}

		var proceed:Bool = false;
		__askingHead = true;
		try {
			proceed = __config.onRequestHead(this);
		} catch (error:Dynamic) {
			__askingHead = false;
			Logger.error("HTTPServerConfig.onRequestHead threw: " + Std.string(error), ["method" => __method, "path" => __requestPath]);
			if (!__responded) {
				__sendErrorResponse(500, "Internal Server Error");
			}
			return false;
		}
		__askingHead = false;

		if (__responded || !__writer.connected) {
			return false;
		}
		if (!proceed) {
			__sendForbidden();
			return false;
		}
		return true;
	}

	/**
	 * Runs middleware, then the server's own handling, for a request whose
	 * method, path, query, headers and body are already populated.
	 *
	 * Extracted from the HTTP/1.1 parser so the HTTP/2 path can reach it too.
	 * Everything from here down is protocol-agnostic; everything above it is
	 * how the request was framed.
	 */
	@:noCompletion private function __dispatchParsedRequest():Void {
		// The request is fully here; whatever time the response takes
		// is the server's own and must not be billed to the client.
		__receiveDeadline = 0;
		// The one place consumption is recorded, because reaching here
		// is the one guarantee the request's framing (headers and
		// body both) has been read out of the buffer. Every response
		// sent earlier (parse errors, the 429 sent before the body is
		// read, a body cut short) must close, or the leftover bytes would
		// be parsed as the next request.
		__requestConsumed = true;

		__dispatchRequest();
	}

	/**
	 * The chain, then the server's own handling. A request whose body is read
	 * as it arrives comes here at its head, its deadlines still running and
	 * its framing not yet all read, and what it answers meanwhile closes the
	 * connection after it (`__decideKeepAlive`).
	 */
	@:noCompletion private function __dispatchRequest():Void {
		var timing:Null<crossbyte.profiler.Profiler> = crossbyte.profiler.Profiler.__here();
		if (timing == null) {
			__routeRequest();
			return;
		}

		// Read now: answering it can begin the connection's next request.
		var method:String = __method;
		var path:String = __requestPath;
		var mark:Int = timing.__enter(crossbyte.profiler.Profiler.COUNT_HTTP);
		__routeRequest();
		if (timing.__left(mark)) {
			// By the path's first part, which says what kind of request it is;
			// the rest can name whose.
			var cut:Int = path.indexOf("/", 1);
			timing.__record("HTTP " + method + " " + (cut < 0 ? path : path.substr(0, cut)));
		}
	}

	@:noCompletion private function __routeRequest():Void {
		// Files and rewrites are resolved only once the chain lets the request
		// through, so a request a route answers pays for no filesystem
		// lookups on the runtime's own thread.
		if (__config.middleware != null && __config.middleware.length > 0) {
			var serve:Void->Void = __serveUnroutedCall;
			if (serve == null) {
				serve = __serveUnroutedCall = __serveUnrouted;
			}
			__runMiddleware(0, serve);
			return;
		}

		__serveUnrouted();
	}

	/**
	 * The request path as middleware and the static resolver both read it
	 * (percent-decoded, then settled by `HttpSyntax.normalizePath`), or null
	 * when it is malformed or climbs above the root.
	 */
	@:noCompletion private static function __settlePath(raw:String):Null<String> {
		var decoded:String;
		try {
			decoded = __percentDecodePath(raw);
		} catch (_:Dynamic) {
			return null;
		}

		return HttpSyntax.normalizePath(decoded);
	}

	/**
	 * Serves a request the HTTP/2 layer already decoded.
	 *
	 * The HTTP/1.1 entry point is `__parseRequest`, which reaches the same
	 * dispatch after turning bytes into these same fields. This one starts
	 * where that finishes.
	 */
	@:noCompletion private function __serveDecodedRequest(method:String, requestPath:String, queryString:String, headers:Map<String, String>,
			body:ByteArray, tooLarge:Bool = false, headersTooLarge:Bool = false, timedOut:Bool = false, startedAt:Float = 0):Void {
		// A header section past the limit, answered as the HTTP/1.1 parser
		// answers one: before anything reads the headers, since they are not
		// all here.
		if (headersTooLarge) {
			__takeDecodedRequest(method, queryString, headers, startedAt);
			__sendErrorResponse(431, "Request Header Fields Too Large");
			return;
		}

		// Nothing is left to arrive, so nothing is invited: no 100 Continue.
		if (!__admitDecodedRequest(method, requestPath, queryString, headers, startedAt, false)) {
			return;
		}

		if (__bodyReader != null) {
			__beginBodyStream(false);
			return;
		}

		__continueDecodedRequest(body, tooLarge, timedOut);
	}

	/**
	 * Weighs a request the HTTP/2 layer has decoded the headers of, as the
	 * HTTP/1.1 parser weighs one at the end of its header block: the path
	 * settled (`400`), the rate limiter asked (`429`), the content codings
	 * read (`415`), and, with a body still to come, its declared length held
	 * to the limit (`413`) and an `Expect` answered: `onExpectContinue`
	 * asked, and `100 Continue` sent if it lets the body come.
	 *
	 * Called when the header section arrives, for a request with a body to
	 * follow, and then `__continueDecodedRequest` when it has, so any of
	 * this can refuse a request before its body is sent.
	 *
	 * @param lengthPastInt The `content-length` was more than an `Int` holds,
	 *        which no `declaredLength` can say.
	 * @return Whether the request may go on; false once it has been answered.
	 */
	@:noCompletion private function __admitDecodedRequest(method:String, requestPath:String, queryString:String, headers:Map<String, String>,
			startedAt:Float, bodyToCome:Bool, declaredLength:Int = -1, lengthPastInt:Bool = false):Bool {
		__takeDecodedRequest(method, queryString, headers, startedAt);
		__admitted = true;

		// The same settling the HTTP/1.1 parser applies, and for the same
		// reasons: it is what keeps a request target inside the document
		// root, and what makes the path a guard sees the path served. Without
		// it the traversal check would live on one protocol's path only.
		var settled:Null<String> = __settlePath(requestPath);
		if (settled == null) {
			__sendErrorResponse(400, "Bad Request");
			return false;
		}
		__requestPath = settled;
		__filePath = null;

		// What the HTTP/1.1 parser applies as it reads a request, applied here
		// to one that arrived as frames, so the rate limiter, the application's
		// say on the head and the content codings hold for both versions alike.
		if (__refusedByLimiter()) {
			return false;
		}

		if (__config.onRequestHead != null && !__admitHead(!bodyToCome)) {
			return false;
		}

		__requestContentEncodings = __bodyReader != null ? NO_CODINGS : __parseContentEncodingHeader();
		if (__requestContentEncodings == null) {
			return false;
		}

		// Too big is said before a byte of it is sent, as over HTTP/1.1. The
		// frame layer read the field already, so it arrives a number.
		if (bodyToCome && (lengthPastInt || declaredLength > __config.maxRequestBodySize)) {
			__sendErrorResponse(413, "Payload Too Large");
			return false;
		}

		return __admitExpectation(bodyToCome);
	}

	/** The rest of a request `__admitDecodedRequest` let through: its body, decoded, then dispatch. */
	@:noCompletion private function __continueDecodedRequest(body:Null<ByteArray>, tooLarge:Bool, timedOut:Bool, waitedForRoom:Bool = false):Void {
		// A body read as it arrived is all here, or given up: the request
		// went to the chain at its head. The frame layer stops the rest of one
		// given up itself.
		if (__bodyReader != null) {
			if (timedOut && waitedForRoom) {
				// Late while the connection waited for room for bodies: the
				// server's wait, not its client's (maxRequestBodyMemory).
				__failBody(503, "Service Unavailable", false, false, [new URLRequestHeader("Retry-After", "1")]);
			} else if (timedOut) {
				__failBody(408, "Request Timeout", false);
			} else if (tooLarge) {
				__failBody(413, "Payload Too Large", false);
			} else {
				__bodyArrived();
				__pumpBody();
			}
			return;
		}

		// Null for none: requestBody makes an empty one if it is asked for.
		__requestBody = body;

		// The body did not arrive within requestTimeout of the headers. The
		// HTTP/1.1 answer, on this stream alone.
		if (timedOut) {
			__sendErrorResponse(408, "Request Timeout");
			return;
		}

		if (tooLarge) {
			__sendErrorResponse(413, "Payload Too Large");
			return;
		}

		if (!__decodeRequestBody()) {
			return;
		}

		__dispatchParsedRequest();
	}

	@:noCompletion private function __takeDecodedRequest(method:String, queryString:String, headers:Map<String, String>, startedAt:Float):Void {
		__method = __uppercaseMethod(method);
		__queryString = queryString;
		__headers = headers;
		// Neither carries a version token; the value only reaches logging and
		// the HTTP/1.1 keep-alive rules, neither of which applies here.
		__httpVersion = __decodedVersion;
		if (startedAt > 0) {
			__requestStartedAt = startedAt;
		}
	}

	/**
	 * `method` in capitals, as `method` promises and the HTTP/1.1 parser
	 * reads one, and the same string when it already is, as nearly every one
	 * is, so a method is answered alike over HTTP/2 and HTTP/1.1.
	 */
	@:noCompletion private static function __uppercaseMethod(method:String):String {
		for (i in 0...method.length) {
			var code:Int = StringTools.fastCodeAt(method, i);
			if (code >= "a".code && code <= "z".code) {
				return method.toUpperCase();
			}
		}
		return method;
	}

	/**
	 * Answers an `Expect` the request carries: `417` for anything but
	 * `100-continue`, then `HTTPServerConfig.onExpectContinue`, then, when the
	 * body may come and is still to come, `100 Continue`.
	 *
	 * @return Whether the request may go on; false once it has been answered.
	 */
	@:noCompletion private function __admitExpectation(bodyToCome:Bool):Bool {
		var expect:Null<String> = __headers.get("expect");
		if (expect == null) {
			return true;
		}

		if (StringTools.trim(expect.toLowerCase()) != "100-continue") {
			__sendErrorResponse(417, "Expectation Failed");
			return false;
		}

		// Asked before the client is told to send: the point of the
		// expectation is that a request refused on its headers (no
		// credentials, say) never has its body sent at all.
		if (__config.onExpectContinue != null) {
			var proceed:Bool = false;
			try {
				proceed = __config.onExpectContinue(this);
			} catch (error:Dynamic) {
				Logger.error("HTTPServerConfig.onExpectContinue threw: " + Std.string(error), ["method" => __method, "path" => __requestPath]);
			}

			if (!proceed) {
				if (!__responded) {
					__sendErrorResponse(417, "Expectation Failed");
				}
				return false;
			}
		}

		if (__responded || !__writer.connected) {
			return false;
		}

		// Held back, with no room for the body it would invite, until there is.
		if (bodyToCome && __roomForContinue()) {
			__writer.writeContinue();
			__writer.flush();
		}
		return true;
	}

	// Which middleware of the chain may call next() now; see __runMiddleware.
	@:noCompletion private var __middlewareAt:Int = -1;
	// __serveUnrouted as a function, made once.
	@:noCompletion private var __serveUnroutedCall:Null<Void->Void> = null;

	@:noCompletion private function __runMiddleware(index:Int, onComplete:Void->Void):Void {
		if (index >= __config.middleware.length) {
			// Behind the catch a middleware is called behind. Reached from the
			// last next(), which a middleware may call from a later tick (a
			// timer, a lookup come back), when no catch up the stack is this
			// request's: what serving it threw would go to the runtime's timer
			// and the request would never be answered.
			try {
				onComplete();
			} catch (error:Dynamic) {
				__dispatchMiddlewareError(error, haxe.CallStack.exceptionStack());
			}
			return;
		}

		// The slot this continuation belongs to. A middleware that breaks
		// the respond-xor-next contract and still calls next() after its
		// response finished the slot finds the generation moved on and is
		// ignored, including the asynchronous case, where the __responded
		// guard alone cannot help because a later slot has already opened.
		// And a next() called again finds the chain moved past its
		// middleware: the handler keeps where the chain is, so the
		// continuation carries no flag of its own to set.
		var slot:Int = __requestGeneration;
		__middlewareAt = index;
		var next = function(?error:Any):Void {
			if (slot != __requestGeneration || __middlewareAt != index) {
				return;
			}
			__middlewareAt = index + 1;

			if (error == null) {
				__runMiddleware(index + 1, onComplete);
			} else {
				__dispatchMiddlewareError(error);
			}
		}

		try {
			__config.middleware[index](this, next);
		} catch (error:Dynamic) {
			__dispatchMiddlewareError(error, haxe.CallStack.exceptionStack());
		}
	}

	/**
	 * Answers a request whose middleware or route failed: through
	 * `HTTPServerConfig.onError` if it answers, and otherwise with the status
	 * an `Int` error names, or `500`.
	 *
	 * An error that is not an `Int` is logged first, at ERROR, with the method,
	 * the path and the stack, so the log says why a route answered `500`. The
	 * client still hears only the status: the error's text is the operator's,
	 * not the caller's.
	 */
	@:noCompletion private function __dispatchMiddlewareError(error:Any, ?stack:Array<haxe.CallStack.StackItem>):Void {
		var status:Int = 500;
		if (Std.isOfType(error, Int)) {
			status = cast error;
		} else {
			var fields:Map<String, String> = ["method" => __method, "path" => __requestPath];
			if (stack != null && stack.length > 0) {
				// One line, so a text log keeps one record per line.
				fields.set("stack", StringTools.trim(haxe.CallStack.toString(stack)).split("\n").join(" | "));
			}
			Logger.error("Request failed: " + Std.string(error), fields);
		}

		if (__config.onError != null && !__responded) {
			try {
				__config.onError(this, error);
			} catch (hookError:Dynamic) {
				Logger.error("HTTPServerConfig.onError threw: " + Std.string(hookError), ["method" => __method, "path" => __requestPath]);
			}

			if (__responded) {
				return;
			}
		}

		__sendErrorResponse(status, __statusMessage(status));
	}

	/**
	 * What the server does with a request no middleware answered: a CORS
	 * preflight, or a file, directory index, rewrite or PHP script under
	 * `rootDirectory`.
	 *
	 * The only place a request reaches the filesystem, and it runs only once
	 * every middleware has passed the request on.
	 */
	@:noCompletion private function __serveUnrouted():Void {
		// Its body has a reader, so the application has it, and answers when
		// it is ready: from onEnd, or once an upstream has. Answered here it
		// would be turned away at its head.
		if (__bodyTaken) {
			return;
		}

		switch (__method) {
			case "GET" | "HEAD" | "POST":
			case "OPTIONS":
				if (__config.corsEnabled) {
					__handleOptionsRequest();
				} else {
					__sendMethodNotAllowed();
				}
				return;
			case _:
				__sendMethodNotAllowed();
				return;
		}

		if (__config.rootDirectory == null) {
			__sendNotFound();
			return;
		}

		__seen.path = null;
		var decision:Decision = RewriteEngine.decide(__config, __requestPath, __queryString, __method, __headers, __seen);

		// A path the configuration keeps back is answered as one that is not
		// there. Asked of the path a file would be served under, so a rewrite
		// onto a dotfile is refused as well as a request naming one. Spelling
		// is checked for a file the resolver found, not for a PHP rewrite's
		// script, which the configuration names rather than the request.
		var served:Null<String> = decision != null ? HttpSyntax.normalizePath(decision.finalPath) : __requestPath;
		if (served == null || !__servesStaticPath(served, decision != null && decision.isStatic)) {
			__sendNotFound();
			return;
		}

		__filePath = __nativePathFor(__requestPath);
		var target:Null<String> = (decision != null && served != __requestPath) ? __nativePathFor(served) : __filePath;
		if (__filePath == null || target == null) {
			__sendNotFound();
			return;
		}

		if (decision != null) {
			// The rule's query, merged with the request's under QSA, whichever
			// way the rule went: it reached a script only through the PHP
			// flag, so a rule naming /index.php?route=$1 without it ran the
			// script with the request's query and lost the route.
			__queryString = decision.query;
			if (decision.toPHP) {
				__servePhp(target, __method == "HEAD", __method == "POST" ? requestBody : null, served);
			} else if (__method == "POST") {
				// Where the rules sent it, so a POST to a rewritten path goes
				// where its GET does.
				__handlePost(target);
			} else if (decision.isStatic) {
				__serveFile(target, __method == "HEAD", decision.facts);
			} else {
				__sendMethodNotAllowed();
			}
			return;
		}

		if (__method == "POST") {
			__handlePost(__filePath);
		} else {
			// What the resolver found at this path, when it looked: nothing,
			// usually, which is answered without asking again.
			__serveFile(__filePath, __method == "HEAD", __seen.path == __requestPath ? __seen.facts : null);
		}
	}

	@:noCompletion private inline function __sendNotFound():Void {
		__sendError(404, "Not Found", "404 Not Found");
	}

	/**
	 * Answers a CORS preflight.
	 *
	 * Only the preflight-specific headers are built here. Everything a
	 * response has in common with every other response (date, server,
	 * nosniff, the connection decision, the configured custom headers, the
	 * origin and credentials headers, the log line and the status event)
	 * comes from the shared builder, which is the point of routing through it:
	 * `__responded` suppression, the check that the socket is still
	 * connected, the log line, the custom headers, and keep-alive.
	 *
	 * `Vary` is contributed twice: `Origin` by the builder, the two
	 * request-header tokens here. Repeated field-lines combine into a single
	 * line.
	 */
	@:noCompletion private function __handleOptionsRequest():Void {
		var headers:Array<URLRequestHeader> = [];

		// The configured lists, whatever the preflight asked for. This echoed
		// Access-Control-Request-Method and -Headers back, approving any method
		// and any header a page cared to name, so the lists meant nothing. The
		// browser compares its request against these and refuses what is not
		// on them, which is the whole of what a preflight is for.
		headers.push(new URLRequestHeader("Access-Control-Allow-Methods", __config.corsAllowedMethods.join(", ")));
		headers.push(new URLRequestHeader("Access-Control-Allow-Headers", __config.corsAllowedHeaders.join(", ")));

		if (__config.corsMaxAge > 0) {
			headers.push(new URLRequestHeader("Access-Control-Max-Age", Std.string(__config.corsMaxAge)));
		}

		headers.push(new URLRequestHeader("Vary", "Access-Control-Request-Method, Access-Control-Request-Headers"));
		headers.push(new URLRequestHeader("Allow", ALLOWED_METHODS.join(", ")));

		__dispatchResponse(204, "No Content", headers, "text/plain", "");
	}


	/**
	 * Whether `HTTPServerConfig.blacklist` or `whitelist` keeps back the file
	 * at `nativePath`. Asked of the file each route ends at (one served, one
	 * posted to, a script a rewrite sends to PHP), so a POST to a blacklisted
	 * script, or a PHP rewrite onto one, does not run it.
	 */
	@:noCompletion private function __keptBack(nativePath:String):Bool {
		var blacklist:Array<String> = __config.blacklist;
		var whitelist:Array<String> = __config.whitelist;
		return (blacklist != null && blacklist.length > 0 && blacklist.indexOf(nativePath) != -1)
			|| (whitelist != null && whitelist.length > 0 && whitelist.indexOf(nativePath) == -1);
	}

	@:noCompletion private inline function __sendForbidden():Void {
		__sendError(403, "Forbidden", "403 Forbidden");
	}

	/**
	 * Whether `file`, made from `path`, names something other than `path`.
	 *
	 * On Windows a `File` reads `%NAME%` in its path from the environment,
	 * and every check a request's path has been through (its dotfiles, its
	 * root) was made on the path as written. So `/%25X%25` would be checked
	 * as `/%X%` and served as whatever `X` held: a dotfile's name, or `..`
	 * steps out of the root. A path the `File` rewrote is not the path that
	 * was checked, and is answered as one that is not there.
	 */
	@:noCompletion private static inline function __rewrittenByFile(file:File, path:String):Bool {
		return file.nativePath != path;
	}

	/**
		@param facts What is at `filePath`, found already (`FileFacts`), or
		       null to ask here. Asked once, rather than by the resolver and
		       then again by `File` for each of exists, the type, the size
		       and the modification date.
	**/
	@:noCompletion private function __serveFile(filePath:String, headOnly:Bool = false, ?facts:FileFacts):Void {
		var file:File = new File(filePath);
		if (__rewrittenByFile(file, filePath)) {
			__sendNotFound();
			return;
		}

		if (__keptBack(file.nativePath)) {
			__sendForbidden();
			return;
		}

		// Null where only `File` can say (the targets without one call for
		// it, or a file too large to describe), and asked of `File` below.
		var known:Null<FileFacts> = null;
		if (FileFacts.FAST) {
			known = facts != null ? facts : FileFacts.of(file.nativePath);
			if (!known.known) {
				known = null;
			}
		}

		if (known != null ? !known.exists : !file.exists) {
			// Keeps the connection: a routine 404 (a page fetching a
			// missing favicon) must not cost the client a new handshake.
			__sendNotFound();
			return;
		}

		if (known != null ? known.directory : file.isDirectory) {
			var indexFile:String = __findIndexFile(file);
			if (indexFile != null) {
				__serveFile(indexFile, headOnly);
			} else {
				__sendNotFound();
			}
			return;
		} else {
			// Tested with `__isPhp` alone rather than with the bridge, because
			// the answer to "would this have been executed" and the answer to
			// "may this be sent as bytes" have to come from the same question.
			// Asked apart, a source file would be executed when a bridge
			// existed and fall through to the static path when one did not, so
			// a server with PHP off (the default) would answer GET /config.php
			// with the file, credentials and all.
			//
			// 404 rather than 403: this server cannot serve the file in any
			// form, and saying so without confirming it is there keeps the
			// reply identical to one for a path that does not exist. The
			// operator is told through the log instead, which is the half of
			// the story an anonymous client should not get.
			if (__isPhp(file.nativePath)) {
				if (__php == null) {
					Logger.warn("Refusing to serve PHP source with no bridge configured; set phpEnabled to execute it, or move it out of the web root.",
						["path" => __requestPath]);
					__sendNotFound();
					return;
				}

				__servePhp(file.nativePath, headOnly);
				return;
			}
		}

		// Past 2 GB `File.size`, an Int, cannot state the length, and throws
		// an IOError rather than answer with a wrong one (`stat`'s own Int
		// size wraps on some targets and reads as 0 on Windows native). The
		// throw is this refusal.
		var total:Int;
		if (known != null) {
			if (known.size > 2147483647.0) {
				// As File.size refuses one.
				Logger.error('Refusing to serve ${file.nativePath}: it is larger than 2 GB, which File.size, an Int, cannot state.');
				__sendErrorResponse(500, "Internal Server Error");
				return;
			}
			total = Std.int(known.size);
		} else {
			try {
				total = file.size;
			} catch (error:crossbyte.errors.IOError) {
				// Its message says which: too large, or not readable at all.
				Logger.error('Refusing to serve ${file.nativePath}: ${error.message}');
				__sendErrorResponse(500, "Internal Server Error");
				return;
			}
		}

		if (total < 0) {
			Logger.error('Refusing to serve ${file.nativePath}: it is larger than an Int can express, so its size cannot be stated.');
			__sendErrorResponse(500, "Internal Server Error");
			return;
		}

		var lastModifiedTime:Float = known != null ? known.modified : file.modificationDate.getTime();
		var lastModHeader:URLRequestHeader = new URLRequestHeader("Last-Modified", __toHttpDate(lastModifiedTime));
		var mimeType:String = __getMimeType(file.nativePath);

		var ims:String = __headers.exists("if-modified-since") ? __headers.get("if-modified-since") : null;
		if (ims != null) {
			try {
				var since:Null<Float> = __parseHttpDate(ims);
				// Math.ffloor, not Math.floor: floor returns an Int, and seconds
				// since 1970 leave an Int in January 2038. On hxcpp the cast
				// wraps, so a validator dated after that would compare as long
				// ago and every such revalidation would be answered with the
				// whole file.
				if (since != null && Math.ffloor(lastModifiedTime / 1000) <= Math.ffloor(since / 1000)) {
					var h:Array<URLRequestHeader> = [new URLRequestHeader("Accept-Ranges", "bytes"), lastModHeader];
					__dispatchResponse(304, "Not Modified", h, "text/plain", "", true);
					return;
				}
			} catch (_:Dynamic) {}
		}

		var baseHeaders:Array<URLRequestHeader> = [new URLRequestHeader("Accept-Ranges", "bytes"), lastModHeader];
		var rangeHdr:String = __headers.exists("range") ? __headers.get("range") : null;

		if (rangeHdr != null) {
			var r:Null<ByteRange> = __parseRange(rangeHdr, total);
			if (r == null) {
				var h:Array<URLRequestHeader> = baseHeaders.concat([new URLRequestHeader("Content-Range", 'bytes */${total}')]);
				__dispatchResponse(416, "Range Not Satisfiable", h, "text/plain", "Requested Range Not Satisfiable", headOnly);
			} else {
				var start:Int = r.start;
				var end:Int = r.end;
				var len:Int = end - start + 1;

				var h = baseHeaders.concat([new URLRequestHeader("Content-Range", 'bytes ${start}-${end}/${total}')]);
				if (headOnly) {
					// A ranged HEAD answers with the range's length and no
					// body, so loading the file to cut a slice that is then
					// discarded is pure cost, for the same reason the 200 path
					// short-circuits HEAD.
					__dispatchResponseBytes(206, "Partial Content", h, mimeType, null, true, len);
				} else if (__canStreamFile(206, h, total)) {
					// The stream owns the close; falling through to the
					// shared tail below would sever the transfer before its
					// first slice reached the peer.
					__streamFileResponse(206, "Partial Content", h, mimeType, file, start, len);
					return;
				} else {
					file.load();
					var slice = new ByteArray();
					slice.writeBytes(file.data, start, len);
					__dispatchResponseBytes(206, "Partial Content", h, mimeType, slice, false);
				}
			}
		} else {
			// Encoded ahead of time where that is possible: a precompressed
			// sibling, or a body kept from an earlier request.
			if (__serveEncodedFile(file, mimeType, baseHeaders, total, lastModifiedTime, headOnly)) {
				return;
			}

			// A file that streams goes out as it is on disk, and a HEAD for
			// it says so rather than naming a coding the GET would not use.
			var streams:Bool = __canStreamFile(200, baseHeaders, total);
			if (headOnly) {
				__dispatchResponseBytes(200, "OK", baseHeaders, mimeType, null, true, total, false, !streams);
			} else {
				if (streams) {
					// The stream owns the close (see the range path above).
					__streamFileResponse(200, "OK", baseHeaders, mimeType, file, 0, total);
					return;
				}

				__dispatchResponseBytes(200, "OK", baseHeaders, mimeType, __keptFile(file, total, lastModifiedTime), false);
			}
		}
	}

	/**
		Answers a whole-file request with a body encoded before the request
		came, and says whether it did: the file's precompressed sibling, or a
		body `HTTPServerConfig.compression` kept from an earlier request,
		encoding and keeping one now if the file is small enough to hold.

		Compressing a static file again on every request, on the runtime's
		thread, would serve a 150 KB script 64 times a second as Brotli,
		natively, against 863 as it is.
	**/
	@:noCompletion private function __serveEncodedFile(file:File, mimeType:String, baseHeaders:Array<URLRequestHeader>, total:Int, modified:Float,
			headOnly:Bool):Bool {
		var policy:Null<HTTPCompression> = __config.compression;
		if (policy == null || !__mayCompress(200, baseHeaders, mimeType, total, false)) {
			return false;
		}

		if (policy.precompressed && __servePrecompressed(file, mimeType, baseHeaders, modified, headOnly)) {
			return true;
		}

		// A refusal of every coding is the ordinary path's to answer, 406.
		// Kept once encoded, so Brotli first.
		var decision:EncodingChoice = __resolveResponseEncoding(200, baseHeaders, false, true);
		if (decision.encoding == null) {
			return false;
		}
		var coding:Null<String> = __encodingToHeaderValue(decision.encoding);
		if (coding == null) {
			return false;
		}
		var headers:Array<URLRequestHeader> = baseHeaders.concat([
			new URLRequestHeader("Content-Encoding", coding),
			new URLRequestHeader("Vary", "Accept-Encoding")
		]);

		// A file past the streaming threshold is sent as it is on disk.
		if (total > STREAM_THRESHOLD) {
			return false;
		}

		var kept:Null<haxe.io.Bytes> = policy.cached(file.nativePath, decision.encoding, total, modified);
		if (kept == null) {
			if (headOnly) {
				// Nothing is encoded for a HEAD; the ordinary path answers it
				// with the coding named and the length left out.
				return false;
			}
			file.load();
			var encoded:Null<ByteArray> = __encodeBody(file.data, decision.encoding);
			if (encoded == null) {
				return false;
			}
			var bytes:haxe.io.Bytes = haxe.io.Bytes.alloc(encoded.length);
			bytes.blit(0, encoded, 0, encoded.length);
			policy.keep(file.nativePath, decision.encoding, total, modified, bytes);
			kept = bytes;
		}

		if (headOnly) {
			__dispatchResponseBytes(200, "OK", headers, mimeType, null, true, kept.length, false, false);
		} else {
			__dispatchResponseBytes(200, "OK", headers, mimeType, ByteArray.fromBytes(kept), false, null, false, false);
		}
		return true;
	}

	/**
		Answers a whole-file request with `file`'s precompressed sibling, and
		says whether it did: the `.br` or `.gz` beside it in the coding the
		client prefers of those it takes and that have one there. Brotli wins
		a tie, being the smaller, and is taken only when named, as everywhere
		here.
	**/
	@:noCompletion private function __servePrecompressed(file:File, mimeType:String, baseHeaders:Array<URLRequestHeader>, modified:Float,
			headOnly:Bool):Bool {
		var accepted:Null<AcceptedCodings> = __acceptedCodings();
		if (accepted == null) {
			return false;
		}

		var brotli:Float = accepted.br;
		var gzip:Float = accepted.gzip >= 0 ? accepted.gzip : accepted.any;

		var brotliFirst:Bool = brotli >= gzip;
		for (pass in 0...2) {
			var useBrotli:Bool = (pass == 0) == brotliFirst;
			if ((useBrotli ? brotli : gzip) <= 0) {
				continue;
			}

			var algorithm:CompressionAlgorithm = useBrotli ? CompressionAlgorithm.BROTLI : CompressionAlgorithm.GZIP;
			var sibling:Null<File> = __precompressedSibling(file, algorithm, modified);
			if (sibling == null) {
				continue;
			}
			var size:Int = __siblingSize;
			if (size < 0) {
				try {
					size = sibling.size;
				} catch (_:Dynamic) {}
			}
			if (size < 0) {
				continue;
			}

			var headers:Array<URLRequestHeader> = baseHeaders.concat([
				new URLRequestHeader("Content-Encoding", useBrotli ? HTTPContentCoding.BR : HTTPContentCoding.GZIP),
				new URLRequestHeader("Vary", "Accept-Encoding")
			]);
			if (headOnly) {
				__dispatchResponseBytes(200, "OK", headers, mimeType, null, true, size, false, false);
			} else if (size > STREAM_THRESHOLD) {
				__streamFileResponse(200, "OK", headers, mimeType, sibling, 0, size);
			} else {
				sibling.load();
				__dispatchResponseBytes(200, "OK", headers, mimeType, sibling.data, false, null, false, false);
			}
			return true;
		}
		return false;
	}

	/**
		The `.br` or `.gz` beside `file` for `algorithm`, when there is one the
		server may send and it is not older than the file; null otherwise. The
		blacklist and whitelist hold for it as for any file.
	**/
	// The size __precompressedSibling found, or -1 to ask the File.
	@:noCompletion private var __siblingSize:Int = -1;

	@:noCompletion private function __precompressedSibling(file:File, algorithm:CompressionAlgorithm, modified:Float):Null<File> {
		var suffix:Null<String> = switch (algorithm) {
			case CompressionAlgorithm.BROTLI: ".br";
			case CompressionAlgorithm.GZIP: ".gz";
			default: null;
		}
		if (suffix == null) {
			return null;
		}

		var path:String = file.nativePath + suffix;
		if (__keptBack(path)) {
			return null;
		}

		// One call, its size with it (see FileFacts). A sibling too large to
		// describe in one is as good as none.
		__siblingSize = -1;
		if (FileFacts.FAST) {
			var facts:FileFacts = FileFacts.of(path, false);
			if (!facts.servable || facts.modified < modified || facts.size > 2147483647.0) {
				return null;
			}
			__siblingSize = Std.int(facts.size);
			return new File(path);
		}

		try {
			// Most files have no sibling, and asking first costs one call where
			// making a File to ask cost two: so looking for both codings costs
			// what looking for one did.
			if (!sys.FileSystem.exists(path) || sys.FileSystem.isDirectory(path)) {
				return null;
			}
			var sibling:File = new File(path);
			if (sibling.modificationDate.getTime() < modified) {
				return null;
			}
			return sibling;
		} catch (_:Dynamic) {
			return null;
		}
	}

	/**
	 * Whether a file response can bypass whole-file buffering.
	 *
	 * Size decides first, and it decides against compression: a body big
	 * enough to stream is exactly one whose whole-buffer `compress()` would
	 * cost the memory this path exists to bound, so a large file is served
	 * identity even to a client that offered gzip. Trading a compressed
	 * body for a bounded one is the deliberate choice: the alternative is
	 * that any gzip-capable client, which is every browser, defeats
	 * streaming entirely. Only an outright refusal of identity keeps the
	 * buffered path, because that path owns the 406.
	 *
	 * The gate is the file's size, not the response's: a small range of a
	 * large file still streams, since the buffered alternative loads the
	 * whole file just to cut the slice.
	 */
	@:noCompletion private function __canStreamFile(statusCode:Int, headers:Array<URLRequestHeader>, fileSize:Int):Bool {
		if (fileSize <= STREAM_THRESHOLD) {
			return false;
		}

		return !__resolveResponseEncoding(statusCode, headers).reject;
	}

	/**
	 * Sends a file response without holding the whole body in memory.
	 *
	 * The buffered path loads the file and then copies it again into the
	 * socket's output buffer, so a download costs twice its size in
	 * resident memory for as long as the peer takes to drain it, and a
	 * configured `maxOutputBufferSize` kills such a transfer for exceeding
	 * a limit the server itself filled in one call. Here only the head is
	 * written up front; the body follows in bounded bursts driven by the
	 * socket's own drain, so peak memory per transfer is the watermark, not
	 * the file.
	 *
	 * The head goes through `__dispatchResponseBytes` with a null body and
	 * an explicit `contentLength` rather than through an extracted
	 * header-assembly helper: the header set stays identical to the
	 * buffered path's by construction.
	 *
	 * Known limitation: a client that half-closes its write side after
	 * sending the request (legal, and what some download tools do) is
	 * indistinguishable from one that hung up, because the socket read loop
	 * reports EOF as a close either way. Such a transfer is abandoned
	 * partway. Fixing it needs a half-close signal on `Socket`, not a
	 * change here.
	 */
	@:noCompletion private function __streamFileResponse(statusCode:Int, statusMessage:String, headers:Array<URLRequestHeader>, contentType:String, file:File,
			fileOffset:Int, length:Int):Void {
		var stream:FileStream = new FileStream();
		try {
			// Synchronous open: openAsync preloads the entire file, which is
			// the exact cost this path exists to avoid.
			stream.open(file, FileMode.READ);
			// Seek once, here. Reads advance the position themselves, so a
			// seek per slice would only re-derive what the stream already
			// knows.
			stream.position = fileOffset;
		} catch (error:Dynamic) {
			Logger.error('Failed to open ${file.nativePath} for streaming: ' + error);
			try {
				stream.close();
			} catch (_:Dynamic) {}
			// Nothing is on the wire yet, so a clean 500 is still possible.
			__sendErrorResponse(500, "Internal Server Error");
			return;
		}

		// Held across the head dispatch so both __decideKeepAlive and
		// __finishResponse can see that a body is still to come. Cleared on
		// every path out, so a failed head cannot poison a later decision.
		__streamPending = true;

		try {
			__dispatchResponseBytes(statusCode, statusMessage, headers, contentType, null, true, length);
		} catch (error:Dynamic) {
			__streamPending = false;
			// The head write failed before the pump took ownership; release
			// the file handle before the error takes its usual route, or it
			// leaks until the collector notices.
			try {
				stream.close();
			} catch (_:Dynamic) {}
			throw error;
		}

		__streamPending = false;

		if (!__origin.connected) {
			try {
				stream.close();
			} catch (_:Dynamic) {}
			return;
		}

		__streamSource = stream;
		__streamSlice = new ByteArray();
		__beginStreamedBody(length);
	}

	/** Whether a response body is being fed out by the pump. */
	@:noCompletion private var __streaming(get, never):Bool;

	@:noCompletion private inline function get___streaming():Bool {
		return __streamSource != null || __streamBytes != null;
	}

	/**
	 * Starts the pump on a body the head has promised `length` bytes of, from
	 * whichever source was set: a file, or bytes already in memory.
	 */
	@:noCompletion private function __beginStreamedBody(length:Int):Void {
		__streamRemaining = length;
		__streamPeakBuffered = 0;
		__streamLastBuffered = 0;
		__streamStallDeadline = haxe.Timer.stamp() + STREAM_STALL_SECONDS;

		// The peer can vanish mid-transfer; without these the pump would
		// keep reading a file for a connection that no longer exists.
		__origin.addEventListener(Event.CLOSE, __onStreamSocketGone);
		__origin.addEventListener(IOErrorEvent.IO_ERROR, __onStreamSocketGone);

		// Resume on the socket's own drain rather than on a tick of our
		// own. Every write queues the socket on the registry's writable
		// queue, which the runtime drains each pass, so this fires whether
		// the flush completed or blocked: the cadence follows the peer
		// instead of the clock, and costs nothing on connections that are
		// not mid-transfer.
		__writer.onDrain = __pumpStream;

		// The stall deadline, from the server's sweep, which runs for it
		// whatever the timeouts are, and the client giving up on it without
		// closing the connection: an HTTP/2 reset of its stream, which drops
		// the drain this pump waits on, so nothing else would ever stop it.
		// It takes the writer's place with the sweep, and with it the watch
		// on what was sent before (__holdOutput), which it covers.
		__heldWatch = false;
		__writer.sweepWith(__checkStreamStall);
		__watchClient();

		// First burst goes out now rather than a drain later.
		__pumpStream();
	}

	/**
	 * Gives up on a response whose head has gone out, when the body cannot be
	 * finished: the writer's `abort`, which under HTTP/1.1 closes the
	 * connection (the only way left to say the body is short) and under
	 * HTTP/2 resets the stream and leaves the connection's other streams be,
	 * so one file that shrinks mid-transfer does not take down every request
	 * on the connection.
	 *
	 * Whoever listens hears `Event.CLOSE` either way: under HTTP/1.1 the
	 * socket closing says so, and under HTTP/2 this does, so a producer
	 * stopped at the output cap is told rather than writing on for good.
	 */
	@:noCompletion private function __abandonResponse():Void {
		__writer.abort();
		if (!__clientLeft) {
			__clientGone();
		}
	}

	@:noCompletion private function __onStreamSocketGone(_:Event):Void {
		// Peer closed or errored mid-transfer: stop reading, release the
		// file, and never write again: the response is unfinishable.
		__stopStream();
		if (__origin.connected) {
			__origin.close();
		}
	}

	/**
	 * Feeds the streamed body one bounded burst at a time.
	 *
	 * Feeding pauses at the watermark so a slow peer bounds this
	 * connection's memory instead of growing it, and the burst budget
	 * bounds how long one invocation can hold the runtime when the peer is
	 * fast enough to swallow everything offered. The connection closes only
	 * when every slice is written and the socket buffer is empty: closing
	 * with bytes still queued silently discards them, which is the
	 * truncation hazard the buffered path's write-all-then-close lives with
	 * and this path exists not to repeat.
	 */
	@:noCompletion private function __pumpStream():Void {
		if (!__streaming) {
			return;
		}

		var watermark:Int = STREAM_WATERMARK;
		var limit:Int = __writer.maxBufferedBytes;
		if (limit > 0 && limit < watermark) {
			// The overflow policy exists for writers that outrun the peer
			// without bound; this pump is the bounded case, so it must stay
			// under the socket's own limit or the policy would kill a
			// healthy transfer mid-body.
			watermark = limit;
		}

		var entryBuffered:Int = __writer.bufferedBytes;
		if (entryBuffered < __streamLastBuffered) {
			// The peer consumed something since the last visit: real
			// progress, even if this burst turns out to write nothing.
			__streamStallDeadline = haxe.Timer.stamp() + STREAM_STALL_SECONDS;
		}

		var budget:Int = STREAM_BURST;
		var wrote:Bool = false;

		try {
			while (__streamRemaining > 0 && budget > 0) {
				var buffered:Int = __writer.bufferedBytes;
				if (buffered >= watermark) {
					break;
				}

				var take:Int = STREAM_SLICE;
				if (take > __streamRemaining) {
					take = __streamRemaining;
				}
				if (take > budget) {
					take = budget;
				}
				if (limit > 0 && take > limit - buffered) {
					// Cap the slice to the remaining headroom so not even
					// the final write can overshoot the enforced limit;
					// buffered < watermark <= limit here, so at least one
					// byte always fits and the pump cannot stall.
					take = limit - buffered;
				}

				if (__streamBytes != null) {
					// Straight from the body's own bytes: no slice, no copy.
					__writer.writeBody(__streamBytes, __streamOffset, take);
					__streamOffset += take;
				} else {
					var before:Int = __streamSource.position;
					__streamSource.readBytes(__streamSlice, 0, take);
					var read:Int = __streamSource.position - before;
					if (read < take) {
						// The file shrank under a Content-Length already sent.
						// FileStream discards short-read counts and leaves the
						// destination's tail as it found it, so continuing here
						// would put fabricated bytes on the wire as though they
						// were file content. A truncated body the client can
						// detect against the promised length beats a complete
						// one that is quietly wrong.
						Logger.error('Streamed file ${__requestPath} ended early; closing rather than sending fabricated bytes.');
						__stopStream();
						__abandonResponse();
						return;
					}

					__writer.writeBody(__streamSlice, 0, take);
				}
				__streamRemaining -= take;
				budget -= take;
				wrote = true;

				var pending:Int = __writer.bufferedBytes;
				if (pending > __streamPeakBuffered) {
					__streamPeakBuffered = pending;
				}
			}

			if (wrote) {
				// One flush per burst. Every writeBytes has already queued
				// the socket, so flushing per slice would only repeat the
				// same syscall against the same buffer.
				__origin.flush();
				__streamStallDeadline = haxe.Timer.stamp() + STREAM_STALL_SECONDS;
			}
		} catch (error:Dynamic) {
			// Mid-body there is no in-band way to signal failure: the status
			// and Content-Length are already on the wire, so the best
			// available outcome is a short body the client can detect
			// against the length it was promised.
			Logger.error("Streamed file response failed mid-body: " + error);
			__stopStream();
			__abandonResponse();
			return;
		}

		__streamLastBuffered = __writer.bufferedBytes;

		if (__streamRemaining == 0 && __streamLastBuffered == 0) {
			// Every byte has left this process, so the response the head
			// promised is complete and the connection can be settled on the
			// decision that head recorded (kept for the next request, or
			// closed). Deferring to here is the whole reason a streamed
			// response can be kept alive at all: the body is well framed by
			// the Content-Length that went out with the head, so the only
			// thing that ever made it unsafe was settling too early.
			__stopStream();

			// The body is complete, so the response is too. HTTP/1.1 framed it
			// with the Content-Length that went out in the head and has
			// nothing left to say; HTTP/2 has to close the stream, or the
			// client sits waiting on a request it believes is still running.
			__writer.endResponse();

			__settleConnection();
		}
	}

	/**
	 * Closes a transfer that has stopped making progress.
	 *
	 * A peer that stops reading without closing would otherwise hold the
	 * file handle, the connection and its buffered bytes indefinitely: the
	 * pump is drain-driven, and a peer that never drains produces no
	 * drains. Closing is the whole response: no status can be sent,
	 * because the status line left with the head.
	 */
	@:noCompletion private function __checkStreamStall(now:Float):Void {
		if (__streamStallDeadline <= 0 || now < __streamStallDeadline) {
			return;
		}

		Logger.error('Streamed response to ${__requestPath} stalled; closing.');
		__stopStream();
		__abandonResponse();
	}

	/**
	 * Releases everything a streamed response holds. Idempotent because one
	 * transfer can reach it twice (from the pump that finishes or aborts
	 * it, and again through the socket's CLOSE dispatch), and the second
	 * pass must not touch a stream that is already gone.
	 */
	@:noCompletion private function __stopStream():Void {
		if (!__streaming) {
			return;
		}

		var stream:Null<FileStream> = __streamSource;
		__streamSource = null;
		__streamBytes = null;
		__streamOffset = 0;
		__streamSlice = null;
		__streamRemaining = 0;
		__streamStallDeadline = 0;

		// Cleared before the socket is touched: a drain dispatched during
		// teardown would otherwise re-enter the pump with a half-released
		// transfer.
		__writer.onDrain = null;
		__writer.sweepWith(null);
		__origin.removeEventListener(Event.CLOSE, __onStreamSocketGone);
		__origin.removeEventListener(IOErrorEvent.IO_ERROR, __onStreamSocketGone);

		if (stream != null) {
			try {
				stream.close();
			} catch (_:Dynamic) {}
		}
	}

	/**
	 * @param open The head of a response whose body follows through `write`
	 *        with no length yet known: see `beginResponse`.
	 * @param callersData `data` is the caller's, who may change it after
	 *        this returns (`respondBytes`): the writer copies it, and a body
	 *        past the output cap is streamed from a copy. Every other body
	 *        here is made for the response, or kept and never changed.
	 */
	@:noCompletion private function __dispatchResponseBytes(statusCode:Int, statusMessage:String, headers:Array<URLRequestHeader>, contentType:String,
			data:ByteArray, headOnly:Bool = false, ?contentLength:Int, open:Bool = false, mayEncode:Bool = true, callersData:Bool = false):Void {
		// A response for this request slot has already been written (a
		// middleware that called respond() and then next() anyway), or begun
		// and cut short by a write that threw; a second one would corrupt
		// the stream. Suppressed before the log and the status event so it
		// neither logs, counts, nor touches the socket.
		if (__responded || __headOut) {
			return;
		}

		if (!__writer.connected) {
			return;
		}

		// Assembled as fields rather than concatenated into a status line and
		// header block. Everything above this point decides a response; how it
		// reaches the wire belongs to the writer, and that split is what lets
		// the same response go out as HTTP/1.1 or as HTTP/2.
		//
		// Handed to an HTTPStatusEvent's listener, the fields are made anew
		// and are the listener's to keep. With no listener nothing outside
		// sees them (the writer reads them and is done), so the array and the
		// four fields every response carries are this connection's, kept from
		// one response to the next rather than made for each, 248 bytes
		// natively.
		var handedOut:Bool = hasEventListener(HTTPStatusEvent.HTTP_RESPONSE_STATUS);
		var fields:Array<URLRequestHeader>;
		if (handedOut) {
			fields = [];
			fields.push(new URLRequestHeader("Date", __formatHttpDate()));
			if (contentType != null) {
				fields.push(new URLRequestHeader("Content-Type", contentType));
			}
			fields.push(new URLRequestHeader("X-Content-Type-Options", "nosniff"));
			fields.push(new URLRequestHeader("Server", "CrossByte"));
		} else {
			fields = __keptFieldsFor(contentType);
		}

		__responseKeepAlive = __decideKeepAlive(statusCode);

		if (headers != null) {
			for (h in headers) {
				// The connection's own header is the server's to write, once:
				// a caller's `Connection: close` closes it after this
				// response, as in Go's and Node's servers, rather than going
				// out beside a `keep-alive` that says otherwise.
				if (h != null && h.name != null && HttpSyntax.equalsIgnoreCase(h.name, "Connection")) {
					if (h.value != null && !__writer.ownsConnection && __hasToken(h.value, "close")) {
						__responseKeepAlive = false;
					}
					continue;
				}
				// Framing is the server's too, as for a body written as it goes:
				// a length beside the one it writes is two answers to where
				// this response ends. A HEAD has no body to say it, so its
				// caller may, as what its GET would send.
				if (h != null && h.name != null && HttpSyntax.equalsIgnoreCase(h.name, "Content-Length")) {
					if (headOnly && contentLength == null && (data == null || data.length == 0)) {
						var stated:Int = IntParse.decimal(StringTools.trim(h.value));
						if (stated >= 0) {
							contentLength = stated;
						}
					}
					continue;
				}
				if (h != null && h.name != null && HttpSyntax.equalsIgnoreCase(h.name, "Transfer-Encoding")) {
					continue;
				}
				if (h == null || h.name == null || !__replacesOwnField(fields, h)) {
					fields.push(h);
				}
			}
		}

		var responseData:ByteArray = data;
		// What a GET would send, which a HEAD is answered as: its body is not
		// here, but its length is, and the two must be negotiated alike, or a
		// HEAD would report the identity length while the GET beside it went
		// out as br. Not a head whose body the pump streams after it, which
		// goes as it is on disk.
		var plainLength:Int = contentLength != null ? contentLength : (responseData != null ? responseData.length : 0);
		var lengthUnknown:Bool = false;
		if (mayEncode && !__streamPending && __mayCompress(statusCode, headers, contentType, plainLength, open)) {
			// Whichever coding this client gets, the answer depends on what it
			// asked for, and a cache keyed on the URL alone replayed a br body
			// to clients that had not asked for one.
			fields.push(new URLRequestHeader("Vary", "Accept-Encoding"));

			var responseEncoding = __resolveResponseEncoding(statusCode, headers);
			if (responseEncoding.reject) {
				__sendErrorResponse(406, "Not Acceptable");
				return;
			}
			if (responseEncoding.encoding != null) {
				if (headOnly) {
					// The encoded length is known only by encoding, which a HEAD
					// does not; RFC 9110 9.3.2 lets it leave out a field only
					// generating the content would settle.
					lengthUnknown = true;
				} else {
					var encoded:Null<ByteArray> = __encodeBody(data, responseEncoding.encoding);
					if (encoded == null) {
						__sendErrorResponse(500, "Internal Server Error");
						return;
					}
					responseData = encoded;
				}

				var headerValue = __encodingToHeaderValue(responseEncoding.encoding);
				if (headerValue != null) {
					fields.push(new URLRequestHeader("Content-Encoding", headerValue));
				}
				__weakenETags(fields);
			}
		}

		if (__config.corsEnabled) {
			var allowOrigin = __computeAllowOrigin();
			if (allowOrigin != null) {
				fields.push(new URLRequestHeader("Access-Control-Allow-Origin", allowOrigin));
			}
			// Only beside an origin that was named: beside a refused one it
			// would grant nothing, but say otherwise.
			if (__config.corsAllowCredentials && allowOrigin != null && allowOrigin != "*") {
				fields.push(new URLRequestHeader("Access-Control-Allow-Credentials", "true"));
			}
			fields.push(new URLRequestHeader("Vary", "Origin"));
			fields.push(new URLRequestHeader("Access-Control-Expose-Headers", "Content-Length, Content-Range, Accept-Ranges, Last-Modified"));
		}

		for (header in __config.customHeaders) {
			fields.push(header);
		}
		if (__config.__altSvc != null && __httpVersion != "HTTP/3") {
			// Unless the application says it itself.
			var said:Bool = false;
			for (field in fields) {
				if (field != null && field.name != null && HttpSyntax.equalsIgnoreCase(field.name, "Alt-Svc")) {
					said = true;
					break;
				}
			}
			if (!said) {
				fields.push(new URLRequestHeader("Alt-Svc", __config.__altSvc));
			}
		}

		var length:Null<Int> = null;
		if (!__statusOmitsBody(statusCode) && !open && !lengthUnknown) {
			// The encoded body's own length when there is one: a length given
			// for the plain body would promise bytes the coding took away.
			length = (contentLength != null && responseData == data) ? contentLength : (responseData != null ? responseData.length : 0);
		}

		// An open body is framed as it goes: chunked under HTTP/1.1, a stream
		// held open under HTTP/2. An HTTP/1.0 client knows neither, so its
		// body ends when the connection does.
		var openBody:Bool = open && !headOnly;
		var chunked:Bool = openBody && (__writer.ownsConnection || __httpVersion == "HTTP/1.1");
		if (openBody && !chunked) {
			__responseKeepAlive = false;
		}

		// Logged and dispatched only once the response is certain to reach
		// the wire: a nested rebuild (a 406 negotiation failure, a
		// compression failure) replaces this response entirely, and an
		// event fired earlier would count and time a response that was
		// never sent, twice for one request under per-response metrics.
		// Guarded here too, inline, so a server running above INFO pays
		// neither the call nor the address lookup.
		if (ACCESS_LOG.isEnabled(LogLevel.INFO)) {
			crossbyte._internal.http.AccessLog.write(__method, __requestPath, statusCode, __origin.remoteAddress);
		}
		// What was answered, as HTTPStatusEvent says: the URL asked for and the
		// fields the response carries (for a static file, Content-Type, Date
		// and Server among them). The client's address is remoteAddress. Both
		// cost nothing for a request with no query.
		//
		// The server's own hook first, as its listener was first; the event
		// only for someone listening.
		if (__onResponded != null) {
			__onResponded(this, statusCode);
		}
		if (hasEventListener(HTTPStatusEvent.HTTP_RESPONSE_STATUS)) {
			var statusEvent:HTTPStatusEvent = new HTTPStatusEvent(HTTPStatusEvent.HTTP_RESPONSE_STATUS, statusCode, false);
			statusEvent.responseUrl = (__queryString == null || __queryString == "") ? __requestPath : __requestPath + "?" + __queryString;
			// A listener added since the fields were begun (by the hook above,
			// say) is given new ones too: the kept ones are this connection's.
			statusEvent.responseHeaders = handedOut ? fields : [for (field in fields) __handOutField(field)];
			dispatchEvent(statusEvent);
		}

		// A body the output buffer cannot hold goes out as a file does, in
		// bounded bursts on the socket's drain. Written whole, whatever the
		// peer had not taken by the first flush would stay buffered, past the
		// cap the socket would close, and the response would be cut short
		// after a 200 with its full Content-Length, logged as a success.
		//
		// Not under HTTP/2, whose connection holds a stream's body until its
		// windows and the socket take it, a socket's worth at a time, and
		// counts it against the connection's cap; pumped from here it would
		// be held all the same, by this handler, where nothing counts it.
		var bodyLength:Int = (!headOnly && responseData != null) ? responseData.length : 0;
		var cap:Int = __writer.maxBufferedBytes;
		var fromMemory:Bool = bodyLength > 0 && cap > 0 && !__writer.ownsConnection && HttpSyntax.passes(__writer.bufferedBytes, bodyLength, cap);
		if (fromMemory || openBody) {
			__streamPending = true;
		}

		__headOut = true;
		// This connection's, filled anew: the writer is done with it when
		// writeHead returns.
		var head:Null<HTTPResponseHead> = __head;
		if (head == null) {
			head = __head = {
				statusCode: statusCode,
				statusMessage: statusMessage,
				headers: fields,
				contentLength: length,
				keepAlive: __responseKeepAlive,
				chunked: chunked
			};
		} else {
			head.statusCode = statusCode;
			head.statusMessage = statusMessage;
			head.headers = fields;
			head.contentLength = length;
			head.keepAlive = __responseKeepAlive;
			head.chunked = chunked;
		}
		__writer.writeHead(head);
		head.headers = null;
		head.statusMessage = null;
		if (!handedOut) {
			// Written: the caller's fields in it are let go of until the next.
			fields.resize(0);
		}

		if (openBody) {
			// The body is the caller's to write, and endResponse settles the
			// connection once it is done. The head waits for the end of the
			// read it was written in, with the writes that follow it.
			if (__reading) {
				__streamFlushHeld = true;
			} else {
				__writer.flush();
			}
			__finishResponse();
			__streamPending = false;
			return;
		}

		if (fromMemory) {
			__writer.flush();
			__finishResponse();
			__streamPending = false;
			if (!__origin.connected) {
				return;
			}
			// The caller's bytes are the caller's again once respondBytes
			// returns, and these go out over drains to come: streamed from a
			// copy of them, made only here, rather than from the caller's own
			// ByteArray, whose bytes may by then be a body reused for the next
			// response, or a payload valid only during the listener call that
			// answered with it.
			__streamBytes = (callersData && responseData == data) ? ByteArray.fromBytes((responseData : haxe.io.Bytes).sub(0, bodyLength)) : responseData;
			__streamOffset = 0;
			__beginStreamedBody(bodyLength);
			return;
		}

		if (bodyLength > 0) {
			if (callersData && responseData == data) {
				__writer.writeBody(responseData, 0, bodyLength);
			} else {
				__writer.writeBodyTaken(responseData, 0, bodyLength);
			}
		}

		__writer.flush();

		// Only when the body is complete. A streaming response has just had
		// its head written and ends when the pump drains.
		if (!__streamPending) {
			__writer.endResponse();
		}

		__finishResponse();
	}


	/**
		Puts a caller's field in the place of the server's own of that name,
		or takes that out when the caller's is empty, and says whether it dealt
		with the field. Each of these is said once: a proxy passing on another
		server's `Date` and `Server` went out with two of each. Any other
		field is the caller's to repeat, as `Set-Cookie` is, so the names decide
		this and not where a field lies.
	**/
	@:noCompletion private static function __replacesOwnField(fields:Array<URLRequestHeader>, field:URLRequestHeader):Bool {
		var name:String = field.name;
		if (!HttpSyntax.equalsIgnoreCase(name, "Date") && !HttpSyntax.equalsIgnoreCase(name, "Server") && !HttpSyntax.equalsIgnoreCase(name, "Content-Type")
			&& !HttpSyntax.equalsIgnoreCase(name, "X-Content-Type-Options")) {
			return false;
		}

		var empty:Bool = field.value == null || field.value.length == 0;
		for (i in 0...fields.length) {
			var present:Null<URLRequestHeader> = fields[i];
			if (present != null && present.name != null && HttpSyntax.equalsIgnoreCase(present.name, name)) {
				if (empty) {
					fields.splice(i, 1);
				} else {
					fields[i] = field;
				}
				return true;
			}
		}
		// Not there, and an empty one takes nothing out.
		return empty;
	}

	/**
		`file`'s bytes, `total` of them, last modified at `modified`: from
		`HTTPServerConfig.fileCacheSize`'s kept files while the file is as it
		was, and read and kept otherwise. Not kept: a file modified in the last
		two seconds (see `fileCacheSize`) or larger than streaming starts at.

		A kept body is shared, read by every response it answers and changed
		by none; each gets a ByteArray of its own over it.
	**/
	@:noCompletion private function __keptFile(file:File, total:Int, modified:Float):ByteArray {
		var kept:crossbyte._internal.http.KeptBodies = @:privateAccess __config.__keptFiles;
		var now:Float = Sys.time(); // time of day: a file's modification time is one
		var settled:Bool = kept.budget > 0 && total <= STREAM_THRESHOLD && modified < (now - 2) * 1000;
		if (settled) {
			var body:Null<haxe.io.Bytes> = kept.get(0, file.nativePath, total, modified);
			if (body != null) {
				return ByteArrayData.fromBytes(body);
			}
		}
		file.load();
		if (settled && file.data.length == total) {
			kept.put(0, file.nativePath, total, modified, file.data);
		}
		return file.data;
	}

	@:noCompletion private function __findIndexFile(directory:File):Null<String> {
		for (index in __config.directoryIndex) {
			// Same rule as RewriteEngine.dirIndex, and it has to be the same
			// rule: two selectors that disagree resolve one directory two
			// ways depending on which one reached it first.
			if (__php == null && __isPhp(index)) {
				continue;
			}

			var indexPath:File = directory.resolvePath(index);
			if (indexPath.exists) {
				return indexPath.nativePath;
			}
		}
		return null;
	}

	/**
	 * Sends a response and ends the request.
	 *
	 * Intended for middleware that answers a request itself (a health
	 * check, a metrics endpoint, an authentication failure, a small API
	 * route) rather than letting it fall through to static-file routing.
	 *
	 * A middleware that calls this must **not** also call `next()`: the
	 * request is already complete, and continuing the chain would attempt
	 * a second response on the same connection.
	 *
	 * @param statusCode HTTP status to send.
	 * @param contentType Value for the `Content-Type` header, or `null` for
	 *        none, as a proxy passes on an answer that had none.
	 * @param body Response body, sent as UTF-8. Suppressed for `HEAD`.
	 * @param headers Optional additional response headers. One named `Date`,
	 *        `Server`, `X-Content-Type-Options` or `Content-Type` stands in
	 *        place of the server's own, and with an empty value takes it out.
	 *        `Content-Length` and `Transfer-Encoding` are the server's to
	 *        write, and left out, except that a `HEAD` answered with no body
	 *        may name its `Content-Length`: what the `GET` would say.
	 * @param statusMessage Reason phrase; defaults to the standard text
	 *        for `statusCode`.
	 *
	 * A request may be answered from any thread: one a middleware handed to a
	 * worker pool is answered by the worker, without a round trip of its own.
	 * Called from a thread other than the runtime serving the connection,
	 * this hands the response to that runtime and returns at once, the
	 * response going out as that runtime's next pass ends; from the runtime's
	 * own thread it goes out as before. The same holds for `respondBytes`,
	 * `beginResponse` and the stream it returns, and `abort`. Such a call is
	 * for the request being served when it is made: one that reaches the
	 * runtime after that request was answered (or its client left) does
	 * nothing, rather than going out ahead of the connection's next request.
	 * A handler serves its connection's requests one after another, so a
	 * call made once its request has been answered is for the next, as on
	 * the runtime's own thread. Listeners
	 * (`Event.CLOSE`) are added on the runtime's own thread, as with any
	 * `EventDispatcher` here.
	 */
	public function respond(statusCode:Int, contentType:String, body:String, ?headers:Array<URLRequestHeader>, ?statusMessage:String):Void {
		var runtime:Null<crossbyte.core.CrossByte> = __otherThreadsRuntime();
		if (runtime != null) {
			var fields:Null<Array<URLRequestHeader>> = headers == null ? null : headers.copy();
			__hand(runtime, () -> respond(statusCode, contentType, body, fields, statusMessage));
			return;
		}
		var reason:String = (statusMessage == null) ? __statusMessage(statusCode) : statusMessage;
		__dispatchResponse(statusCode, reason, headers, contentType, body, __method == "HEAD");
	}

	/**
	 * `respond`, with a body of bytes: an image, an archive, anything that
	 * is not text, sent as given, where `respond` sends a String, as UTF-8.
	 *
	 * `body` is the caller's again once this returns, to change or reuse:
	 * what is sent is its bytes as they were at the call, including a body
	 * past `maxOutputBufferSize`, which goes out over later drains. From
	 * another thread too, which copies them.
	 */
	public function respondBytes(statusCode:Int, contentType:String, body:ByteArray, ?headers:Array<URLRequestHeader>, ?statusMessage:String):Void {
		var runtime:Null<crossbyte.core.CrossByte> = __otherThreadsRuntime();
		if (runtime != null) {
			var fields:Null<Array<URLRequestHeader>> = headers == null ? null : headers.copy();
			var copy:Null<ByteArray> = body == null ? null : ByteArray.fromBytes((body : haxe.io.Bytes).sub(0, body.length));
			__hand(runtime, () -> respondBytes(statusCode, contentType, copy, fields, statusMessage));
			return;
		}
		var reason:String = (statusMessage == null) ? __statusMessage(statusCode) : statusMessage;
		__dispatchResponseBytes(statusCode, reason, headers, contentType, body != null ? body : new ByteArray(), __method == "HEAD", null, false, true, true);
	}

	/**
	 * Gives up on this request's response: under HTTP/1.1 the connection is
	 * closed, the only way left to tell the client a response is cut short,
	 * and under HTTP/2 the request's stream is reset and the connection's
	 * other streams go on. For a producer that fails partway through a body,
	 * or a handler that cannot answer at all. Listeners hear `Event.CLOSE`.
	 * A request answered in full already is left alone. From any thread, as
	 * `respond` is.
	 */
	public function abort():Void {
		var runtime:Null<crossbyte.core.CrossByte> = __otherThreadsRuntime();
		if (runtime != null) {
			__hand(runtime, abort);
			return;
		}
		if (__responded && __openStream == null && !__streamPending) {
			return;
		}
		__detachOpenStream();
		__abandonResponse();
	}

	/**
	 * Reads this request's body as it arrives, rather than holding it whole in
	 * `requestBody`. For a body too large to hold (an upload written out as
	 * it comes), and for a proxy, which can pass a body on at the speed its
	 * upstream takes it: see `HTTPBodyReader`.
	 *
	 * Chosen at the head, from `HTTPServerConfig.onRequestHead`, and throws an
	 * `IllegalOperationError` from anywhere else unless it was: by then the body
	 * has been read. Called again, it answers the same reader, which is how a
	 * middleware gets it.
	 *
	 * A request so chosen goes to the middleware at once, with its body still
	 * to come, and `requestBody` stays empty. Its answer may go out at any
	 * time, and a response may be written as the body arrives. One begun
	 * before the body has all been read says `Connection: close`, and the
	 * connection closes after it, what was left of the body unread; under
	 * HTTP/2 the client is asked to stop sending it.
	 *
	 * With a callback set on its reader the request is the application's to
	 * answer, from the head, a middleware or the reader, and passing the end of
	 * the chain does nothing: no static file or PHP script answers it. With
	 * none set by then, nobody has taken the body, so the server answers as
	 * it would any request, and gives the body up. To decide later, set
	 * `onEnd` or `onAbort` now and `onData` then: the body waits for `onData`.
	 *
	 * Under HTTP/2 such a request is not among those that wait while the
	 * connection holds `maxOutputBufferSize` for its client: it has gone to
	 * the application at its headers, ahead of them.
	 *
	 * @throws crossbyte.errors.IllegalOperationError Called too late to choose.
	 */
	public function streamRequestBody():HTTPBodyReader {
		if (__bodyReader == null) {
			if (!__askingHead) {
				throw new crossbyte.errors.IllegalOperationError("streamRequestBody chooses how a body is read before it arrives, so it is called from HTTPServerConfig.onRequestHead.");
			}
			var runtime:Null<crossbyte.core.CrossByte> = #if nodejs @:privateAccess __origin.__nodeRuntime #else @:privateAccess __origin.__cbInstance #end;
			__bodyReader = @:privateAccess new HTTPBodyReader(this, runtime != null ? runtime : crossbyte.core.CrossByte.current());
		}
		return __bodyReader;
	}

	/**
	 * Starts a body read as it arrives, its framing read and its expectation
	 * answered: the request goes to the chain now, and what has arrived goes
	 * to its reader once the chain has had its chance to set `onData`.
	 *
	 * @param bodyToCome False for a request that has none, which ends once
	 *        the chain has run.
	 */
	@:noCompletion private function __beginBodyStream(bodyToCome:Bool):Void {
		__bodyBegun = true;
		__watchClient();
		if (!bodyToCome) {
			__dispatchParsedRequest();
			__bodyStarted = true;
			__pumpBody();
			return;
		}

		__awaitingBody = true;
		// Under HTTP/2 it begins held: see H2ServerConnection.streamRequestBody.
		__bodyHolding = __writer.ownsConnection;
		__bodyHeldAt = haxe.Timer.stamp();
		__dispatchRequest();
		__bodyStarted = true;
		__pumpBody();
	}

	/** Every byte of a body read as it arrives has been read, so the request's framing is done with, and its deadlines. */
	@:noCompletion private function __bodyArrived():Void {
		__awaitingBody = false;
		__requestConsumed = true;
		__receiveDeadline = 0;
	}

	/** `HTTPBodyReader.onData` was set: what waited for it goes in a later turn, the setter having returned. */
	@:noCompletion private function __bodyReaderSet(reader:HTTPBodyReader):Void {
		if (!__bodyStarted) {
			// From the head or the chain: delivered once the chain has run.
			return;
		}
		var runtime:Null<crossbyte.core.CrossByte> = #if nodejs @:privateAccess __origin.__nodeRuntime #else @:privateAccess __origin.__cbInstance #end;
		if (runtime == null || !__hand(runtime, __pumpBody)) {
			__pumpBody();
		}
	}

	/** `HTTPBodyReader.pause`. */
	@:noCompletion private function __pauseBody(reader:HTTPBodyReader):Void {
		var runtime:Null<crossbyte.core.CrossByte> = __otherThreadsRuntime();
		if (runtime != null) {
			__hand(runtime, () -> __pauseBody(reader));
			return;
		}
		if (reader != __bodyReader) {
			return;
		}
		__bodyPaused = true;
		if (!__bodyPumping) {
			__holdBodyAsAsked();
		}
	}

	/** `HTTPBodyReader.resume`. */
	@:noCompletion private function __resumeBody(reader:HTTPBodyReader):Void {
		var runtime:Null<crossbyte.core.CrossByte> = __otherThreadsRuntime();
		if (runtime != null) {
			__hand(runtime, () -> __resumeBody(reader));
			return;
		}
		if (reader != __bodyReader) {
			return;
		}
		__bodyPaused = false;
		__pumpBody();
	}

	/**
	 * Stops reading while a body's reader has stopped it or has no `onData`
	 * yet, and goes on once it has neither. Its deadlines stop with it, so a
	 * client is not billed for the wait.
	 */
	@:noCompletion private function __holdBodyAsAsked():Void {
		var reader:Null<HTTPBodyReader> = __bodyReader;
		var hold:Bool = reader != null && __awaitingBody && (__bodyPaused || reader.onData == null);
		if (hold == __bodyHolding) {
			return;
		}
		__bodyHolding = hold;
		var now:Float = haxe.Timer.stamp();
		if (hold) {
			__bodyHeldAt = now;
			// What waits in the connection's buffer for it is held by the
			// server until it goes on, and counted with the bodies held whole.
			// Under HTTP/2 the frame layer counts it.
			if (!__writer.ownsConnection && __incomingBuffer != null) {
				var waiting:Int = __incomingBuffer.length - __incomingBuffer.position;
				if (waiting > 0) {
					__pausedCharge = waiting;
					__bodyMemory().charge(waiting);
				}
			}
		} else {
			if (__pausedCharge > 0) {
				__bodyMemory().release(__pausedCharge);
				__pausedCharge = 0;
			}
			if (__receiveDeadline > 0) {
				__receiveDeadline += now - __bodyHeldAt;
			}
			__heardAt = now;
		}
		__writer.holdRequestBody(hold);
	}

	/**
	 * Gives a body's reader what has arrived, for as long as it takes it,
	 * and ends it once it has all gone. Under HTTP/2 the pieces come from the
	 * frame layer instead (`__takeBodyData`), which this lets go on.
	 */
	@:noCompletion private function __pumpBody():Void {
		if (__bodyReader == null || __bodyPumping || !__bodyStarted) {
			return;
		}
		if (__writer.ownsConnection) {
			__pumpReader(__bodyReader);
			return;
		}

		// Driven as a parse is. An answer given from a reader's callback lets
		// in the request pipelined behind it, which is parsed once this has
		// unwound, by __processBuffer's loop, and not from inside that callback,
		// where its body could not be pumped and its parse would stack on this
		// one's: see __processBuffer.
		var parsing:Bool = __processing;
		__processing = true;
		try {
			__pumpReader(__bodyReader);
		} catch (error:Dynamic) {
			__processing = parsing;
			throw error;
		}
		__processing = parsing;
		if (!parsing && __reprocess) {
			__processBuffer();
		}
	}

	/** What `__pumpBody` does for `reader`, the one reading now. */
	@:noCompletion private function __pumpReader(reader:HTTPBodyReader):Void {
		if (!__writer.ownsConnection) {
			__bodyPumping = true;
			try {
				while (__bodyReader == reader && __awaitingBody && !__bodyPaused && reader.onData != null
					&& (__bodyIsChunked ? __pumpChunked(reader) : __pumpLength(reader))) {}
			} catch (error:Dynamic) {
				__bodyPumping = false;
				throw error;
			}
			__bodyPumping = false;
			if (__bodyReader != reader) {
				return;
			}
			__compactIncoming();
		}

		__holdBodyAsAsked();

		if (__bodyReader == reader && !__awaitingBody && !__bodyPaused) {
			__bodyReader = null;
			try {
				@:privateAccess reader.__finish(true, true);
			} catch (error:Dynamic) {
				// As a route that failed: this is where it answers from.
				__dispatchMiddlewareError(error, haxe.CallStack.exceptionStack());
			}
		}
	}

	/** The next piece of a body of known length, if any has arrived, and whether there was one. */
	@:noCompletion private function __pumpLength(reader:HTTPBodyReader):Bool {
		var buffer:ByteArray = __incomingBuffer;
		var from:Int = buffer.position;
		var take:Int = buffer.length - from;
		var left:Int = __expectBody - __bodyRead;
		if (take > left) {
			take = left;
		}
		if (take <= 0) {
			return false;
		}
		buffer.position = from + take;
		__bodyRead += take;
		if (take == left) {
			__bodyArrived();
		}
		__deliverBody(reader, buffer, from, take);
		return true;
	}

	/**
	 * The next step of a chunked body, whether it took one. As
	 * `__readChunkedBodyFromBuffer` reads one, but a chunk's data goes on as it
	 * arrives rather than once it is all here: a chunk may be 256 MB, which
	 * nothing here means to hold.
	 */
	@:noCompletion private function __pumpChunked(reader:HTTPBodyReader):Bool {
		var buffer:ByteArray = __incomingBuffer;
		var waiting:Int = buffer.length - buffer.position;
		switch (__chunkBytesRemaining) {
			case -1:
				var sizeLine:Null<String> = __readLine(buffer);
				if (sizeLine == null) {
					return __lineStillComing(waiting);
				}
				var semi:Int = sizeLine.indexOf(";");
				if (semi >= 0) {
					sizeLine = sizeLine.substr(0, semi);
				}
				var parsed:Int = IntParse.hex(StringTools.trim(sizeLine), MAX_CHUNK_SIZE);
				if (parsed < 0) {
					__failBody(400, "Bad Request");
					return false;
				}
				if (HttpSyntax.passes(__bodyRead, parsed, __config.maxRequestBodySize)) {
					__failBody(413, "Payload Too Large");
					return false;
				}
				__chunkBytesRemaining = parsed == 0 ? CHUNK_TRAILERS : parsed;
				return true;

			case CHUNK_TAIL:
				if (waiting < 2) {
					return false;
				}
				var cr:Int = buffer.readByte();
				var lf:Int = buffer.readByte();
				if (cr != 13 || lf != 10) {
					__failBody(400, "Bad Request");
					return false;
				}
				__chunkBytesRemaining = -1;
				return true;

			case CHUNK_TRAILERS:
				var from:Int = buffer.position;
				var trailer:Null<String> = __readLine(buffer);
				if (trailer == null) {
					return __lineStillComing(waiting);
				}
				__trailerBytes += buffer.position - from;
				if (__trailerBytes > MAX_HEADER_BYTES) {
					__failBody(431, "Request Header Fields Too Large");
					return false;
				}
				if (StringTools.trim(trailer).length == 0) {
					__bodyArrived();
				}
				return true;

			default:
				if (waiting <= 0) {
					return false;
				}
				var from:Int = buffer.position;
				var take:Int = waiting < __chunkBytesRemaining ? waiting : __chunkBytesRemaining;
				buffer.position = from + take;
				__bodyRead += take;
				__chunkBytesRemaining -= take;
				if (__chunkBytesRemaining == 0) {
					__chunkBytesRemaining = CHUNK_TAIL;
				}
				__deliverBody(reader, buffer, from, take);
				return true;
		}
	}

	/** A chunk-size or trailer line with no end yet, of `waiting` bytes: held to a header block's limit, and refused past it. */
	@:noCompletion private function __lineStillComing(waiting:Int):Bool {
		if (waiting > MAX_HEADER_BYTES) {
			__failBody(413, "Payload Too Large");
		}
		return false;
	}

	/** One piece to a body's reader, which may answer, stop it, or throw. */
	@:noCompletion private function __deliverBody(reader:HTTPBodyReader, data:ByteArray, offset:Int, length:Int):Void {
		var more:Bool = true;
		__bodyInCallback = true;
		try {
			more = reader.onData(data, offset, length);
		} catch (error:Dynamic) {
			__bodyInCallback = false;
			Logger.error("HTTPBodyReader.onData threw: " + Std.string(error), ["method" => __method, "path" => __requestPath]);
			__failBody(500, "Internal Server Error", true, true);
			__tellReader(reader);
			return;
		}
		__bodyInCallback = false;

		if (__bodyReader == reader) {
			if (!more) {
				__bodyPaused = true;
			}
			return;
		}
		// Stopped from inside the call, by the answer it gave, say: told now it
		// has returned, before anything of the next request.
		__tellReader(reader);
	}

	/** Tells a reader cut loose how its body came out, and keeps what it throws from whatever cut it loose. */
	@:noCompletion private function __tellReader(reader:HTTPBodyReader):Void {
		try {
			@:privateAccess reader.__tell();
		} catch (error:Dynamic) {
			Logger.error("An HTTPBodyReader callback threw: " + Std.string(error), ["method" => __method, "path" => __requestPath]);
		}
	}

	/** Under HTTP/2, the next piece of a body read as it arrives, and whether to go on: see `H2ServerConnection.onRequestBody`. */
	@:noCompletion private function __takeBodyData(data:haxe.io.Bytes, offset:Int, length:Int):Bool {
		var reader:Null<HTTPBodyReader> = __bodyReader;
		if (reader == null) {
			return true;
		}
		__bodyRead += length;
		__bodyPumping = true;
		__deliverBody(reader, ByteArray.fromBytes(data), offset, length);
		__bodyPumping = false;
		if (__bodyReader != reader) {
			return true;
		}
		// Held by the answer, which says so to the frame layer, so its own
		// record of it is only brought into line.
		if (__bodyPaused) {
			__bodyHolding = true;
			__bodyHeldAt = haxe.Timer.stamp();
			return false;
		}
		return true;
	}

	/**
	 * Takes what a body's reader has had off the connection's buffer, which
	 * otherwise grows by everything that arrives. What is left is the start
	 * of a line, or of the request after this one, and small.
	 */
	@:noCompletion private function __compactIncoming():Void {
		var left:Int = __incomingBuffer.length - __incomingBuffer.position;
		if (left <= 0) {
			__incomingBuffer.clear();
		} else if (__incomingBuffer.position > 0 && __awaitingBody) {
			var carried:ByteArray = new ByteArray();
			carried.writeBytes(__incomingBuffer, __incomingBuffer.position, left);
			carried.position = 0;
			__incomingBuffer = carried;
		}
	}

	/**
	 * Cuts a body's reader loose, telling it how the body came out: its
	 * response ended, or its client left, or it was given up.
	 *
	 * @param tellClient A client still there is told to stop sending what
	 *        is left of it. Not one that has gone, or a stream the frame layer
	 *        is ending itself.
	 * @param failed It failed in its reader's hands, whatever had arrived.
	 */
	@:noCompletion private function __stopBodyReader(tellClient:Bool, failed:Bool = false):Void {
		var reader:Null<HTTPBodyReader> = __bodyReader;
		if (reader == null) {
			return;
		}
		__bodyReader = null;
		// Not begun, it was refused at its head: nothing of it was read.
		var whole:Bool = !failed && __bodyBegun && !__awaitingBody;
		__bodyCutShort = !whole && !__requestConsumed;
		__awaitingBody = false;
		if (__bodyHolding) {
			__bodyHolding = false;
			// Under HTTP/2 nothing is left to read it, so nothing is let go on.
			if (!__writer.ownsConnection) {
				__writer.holdRequestBody(false);
			}
		}
		// A request refused at its head has its stream stopped by what
		// refused it.
		if (!whole && tellClient && __bodyBegun) {
			__writer.stopRequestBody();
		}
		@:privateAccess reader.__finish(whole, false);
		// Called from wherever the body ended, the socket's close or a sweep,
		// where nothing is this reader's to fail. Inside onData it waits for
		// the call to return: see __deliverBody.
		if (!__bodyInCallback) {
			__tellReader(reader);
		}
	}

	/**
	 * Gives up on a body read as it arrives, for a reason of the server's:
	 * its reader is told, and the request is answered `status`, unless that
	 * answered it, or a response had begun, which ends here too, since no
	 * status can follow its head.
	 *
	 * @param failed It failed in its reader's hands, as `__stopBodyReader` says.
	 */
	@:noCompletion private function __failBody(status:Int, message:String, tellClient:Bool = true, failed:Bool = false, ?headers:Array<URLRequestHeader>):Void {
		// Asked before its reader is told, who may answer: one that does has
		// answered in full, and not begun something to cut short here.
		var begun:Bool = __headOut;
		var whole:Bool = !failed && !__awaitingBody;
		__stopBodyReader(false, failed);
		if (begun) {
			__detachOpenStream();
			__abandonResponse();
		} else if (!__responded) {
			__sendError(status, message, message, headers);
		}
		// After the answer: under HTTP/2 a stream told to stop with nothing
		// answered is reset as an error, and the answer never goes.
		if (tellClient && !whole) {
			__writer.stopRequestBody();
		}
	}

	/**
	 * Every request header, by lower-case name, in a map of the caller's own:
	 * a header sent more than once is there once, its values joined with
	 * `", "`, as `getHeader` answers it. Taken while the request is being
	 * served, as the other request fields are.
	 */
	public function getAllHeaders():StringMap<String> {
		var all:StringMap<String> = new StringMap();
		if (__headers != null) {
			for (name => value in __headers) {
				all.set(name, value);
			}
		}
		return all;
	}

	/**
	 * The version of HTTP the request came in: `"HTTP/1.0"`, `"HTTP/1.1"`,
	 * `"HTTP/2"` or `"HTTP/3"`. `null` before a request has arrived.
	 */
	public var httpVersion(get, never):Null<String>;

	@:noCompletion private function get_httpVersion():Null<String> {
		return __httpVersion;
	}

	/**
		The runtime serving this request's connection when the caller is on
		another thread, which a call is handed to; null on that runtime's own
		thread, and where there is only one (Node).
	**/
	@:noCompletion private function __otherThreadsRuntime():Null<crossbyte.core.CrossByte> {
		#if (target.threaded && !js)
		var runtime:Null<crossbyte.core.CrossByte> = @:privateAccess __origin.__cbInstance;
		return (runtime != null && !__onThreadOf(runtime)) ? runtime : null;
		#else
		return null;
		#end
	}

	/**
		Whether the caller is on `runtime`'s thread. Asked on every answer, so
		by the runtime the thread is running, which costs a thread-local
		read, rather than by the thread itself, which on hxcpp takes a lock
		every thread shares; only a thread running no runtime (a worker, or a
		host's thread between advances) is asked the long way.
	**/
	@:noCompletion private static function __onThreadOf(runtime:crossbyte.core.CrossByte):Bool {
		#if (target.threaded && !js)
		var here:Null<crossbyte.core.CrossByte> = @:privateAccess crossbyte.core.CrossByte.__threadLocalStorage.value;
		if (here != null) {
			return here == runtime;
		}
		return runtime.__isOwnThread();
		#else
		return true;
		#end
	}

	/**
		Runs `call` on `runtime` for the request being served now, and not for
		a later one on the same connection: a call that arrives once this
		request has been answered, or its connection reset for the next one,
		is dropped. What it sends goes out as the pass ends, with whatever
		else this thread handed over meanwhile.
	**/
	@:noCompletion private function __hand(runtime:crossbyte.core.CrossByte, call:Void->Void):Bool {
		var slot:Int = __requestGeneration;
		return runtime.post(() -> {
			if (slot == __requestGeneration) {
				__runHanded(call);
			}
		});
	}

	/**
		On the runtime: `call`, handed over from another thread. What it
		writes is held, as what a read is answered with is, and sent once as
		the pass ends, so a head, a body and its end handed over together go
		out in one write rather than one each.
	**/
	@:noCompletion private function __runHanded(call:Void->Void):Void {
		var outer:Bool = __reading;
		__reading = true;
		try {
			call();
		} catch (error:Dynamic) {
			__reading = outer;
			__flushAsPassEnds();
			throw error;
		}
		__reading = outer;
		__flushAsPassEnds();
	}

	/** Sends what a handed-over call held, as the runtime's pass ends. **/
	@:noCompletion private function __flushAsPassEnds():Void {
		if (!__streamFlushHeld || __reading || __passFlushQueued) {
			return;
		}
		var runtime:Null<crossbyte.core.CrossByte> = #if (target.threaded && !js) @:privateAccess __origin.__cbInstance #else null #end;
		if (runtime == null) {
			__flushHeldStream();
			return;
		}
		if (__passFlush == null) {
			__passFlush = new HandedFlush(this);
		}
		__passFlushQueued = true;
		runtime.__queuePassFlush(__passFlush);
	}

	// Asked to flush as the pass ends; see __flushAsPassEnds.
	@:noCompletion private var __passFlush:Null<HandedFlush> = null;
	@:noCompletion private var __passFlushQueued:Bool = false;

	/**
	 * Whether the client can still be written to: false once it has gone,
	 * or, over HTTP/2, once this request's stream has been reset (by the
	 * client, or by the server for something the client sent on it). A route
	 * holding a request open (a long poll) can read it, or listen for
	 * `Event.CLOSE` instead, which a listener added after the client went
	 * still hears, in a later turn.
	 */
	public var connected(get, never):Bool;

	@:noCompletion private function get_connected():Bool {
		return !__clientLeft && __writer.connected;
	}

	/**
	 * Starts a response whose body is written as it is produced (server-sent
	 * events, a download generated on the fly) rather than handed over
	 * whole. The status and headers go out now, and the returned stream
	 * carries the body: `write` it, then `end` it. Until then nothing else
	 * can answer the request.
	 *
	 * No `Content-Length` is sent. Under HTTP/1.1 the body is chunked (ended
	 * by closing the connection for an HTTP/1.0 client), and under
	 * HTTP/2 it is DATA on a stream held open. It is compressed as it goes
	 * where the compression policy covers its type and the client takes gzip
	 * or deflate, each write flushed so the client can inflate it at once;
	 * br and lz4 cannot be streamed here, and are not used. For a
	 * `HEAD`, or a status that carries no body, the head is the response and
	 * the stream drops what it is given.
	 *
	 * Listen here for `Event.CLOSE` to hear that the client went away (the
	 * connection closed, or under HTTP/2 the stream was reset, by the client
	 * or by the server) and stop producing; each listener hears it once,
	 * one added after the client had already gone included, in a later turn,
	 * and the stream refuses writes from then on. A client that takes none of
	 * what was written for 30 seconds is given up on as for any response
	 * (see `HTTPServerConfig.requestTimeout`), and that is heard the same way.
	 * A request already answered, or whose client has gone, gets a stream
	 * that refuses writes from the start.
	 *
	 * From another thread (see `respond`) the stream is returned at once and
	 * the head goes out on the connection's runtime, ahead of what is
	 * written meanwhile; the stream is `connected` from the start, until it
	 * turns out the request was answered already or the client has gone.
	 */
	public function beginResponse(statusCode:Int, contentType:String, ?headers:Array<URLRequestHeader>, ?statusMessage:String):HTTPResponseStream {
		var runtime:Null<crossbyte.core.CrossByte> = __otherThreadsRuntime();
		if (runtime != null) {
			var stream:HTTPResponseStream = @:privateAccess new HTTPResponseStream(null, false);
			@:privateAccess stream.__owner = runtime;
			@:privateAccess stream.__pending = true;
			var fields:Null<Array<URLRequestHeader>> = headers == null ? null : headers.copy();
			var slot:Int = __requestGeneration;
			var posted:Bool = runtime.post(() -> {
				if (slot == __requestGeneration) {
					__runHanded(() -> __beginResponse(statusCode, contentType, fields, statusMessage, stream));
				} else {
					__streamFor(stream, null, false);
				}
			});
			if (!posted) {
				__streamFor(stream, null, false);
			}
			return stream;
		}
		return __beginResponse(statusCode, contentType, headers, statusMessage, null);
	}

	/**
		`stream`, or a new one when null, set to write through `handler` (null
		for one that reaches no client) or to drop what it is given.
	**/
	@:noCompletion private function __streamFor(stream:Null<HTTPResponseStream>, handler:Null<HTTPRequestHandler>, discards:Bool):HTTPResponseStream {
		if (stream == null) {
			stream = @:privateAccess new HTTPResponseStream(handler, discards);
		}
		@:privateAccess {
			stream.__handler = handler;
			stream.__discards = discards;
			stream.__owner = handler != null ? #if (target.threaded && !js) __origin.__cbInstance #else null #end : null;
			stream.__pending = false;
		}
		return stream;
	}

	@:noCompletion private function __beginResponse(statusCode:Int, contentType:String, headers:Null<Array<URLRequestHeader>>, statusMessage:Null<String>,
			into:Null<HTTPResponseStream>):HTTPResponseStream {
		if (__responded || __openStream != null) {
			// One response to a request, as respond() allows.
			return __streamFor(into, null, false);
		}

		var reason:String = (statusMessage == null) ? __statusMessage(statusCode) : statusMessage;
		// Framing is the server's: a caller's length would contradict the
		// chunks, and its Transfer-Encoding would repeat them.
		var fields:Array<URLRequestHeader> = [];
		if (headers != null) {
			for (header in headers) {
				var name:String = header.name == null ? "" : header.name.toLowerCase();
				if (name != "content-length" && name != "transfer-encoding") {
					fields.push(header);
				}
			}
		}

		var bodiless:Bool = __method == "HEAD" || __statusOmitsBody(statusCode);

		// Compressed as it goes, for a client that takes gzip or deflate: the
		// codings that can be flushed a chunk at a time here. br and lz4 are
		// not, so a client asking only for those gets the body as it is.
		var encoder:Null<crossbyte._internal.deflatex.StreamEncoder> = null;
		if (__mayStreamCompress(statusCode, fields, contentType)) {
			fields.push(new URLRequestHeader("Vary", "Accept-Encoding"));
			var decision = __resolveResponseEncoding(statusCode, fields, true);
			if (decision.encoding != null) {
				fields.push(new URLRequestHeader("Content-Encoding", __encodingToHeaderValue(decision.encoding)));
				__weakenETags(fields);
				if (!bodiless) {
					encoder = new crossbyte._internal.deflatex.StreamEncoder(decision.encoding == CompressionAlgorithm.GZIP);
				}
			}
		}

		__dispatchResponseBytes(statusCode, reason, fields, contentType, null, bodiless, null, true);
		if (!__responded) {
			// Never went out: the client had already gone.
			return __streamFor(into, null, false);
		}
		if (bodiless) {
			// Complete already, and the connection settled with it; the
			// stream only has to swallow what the producer sends.
			return __streamFor(into, null, true);
		}

		var stream:HTTPResponseStream = __streamFor(into, this, false);
		__openStream = stream;
		__openEncoder = encoder;
		__watchClient();
		__writer.onDrain = __onOpenStreamDrain;
		return stream;
	}

	/** `HTTPResponseStream.write`, for the stream this handler has open. */
	@:noCompletion private function __writeOpenStream(stream:HTTPResponseStream, data:ByteArray, offset:Int, length:Int):Bool {
		if (stream != __openStream) {
			return false;
		}
		if (!__writer.connected) {
			__clientGone();
			return false;
		}

		var encoder:Null<crossbyte._internal.deflatex.StreamEncoder> = __openEncoder;
		if (encoder != null) {
			// Compressed and flushed, so the client can inflate it now.
			data = ByteArray.fromBytes(encoder.write(data, offset, length));
			offset = 0;
			length = data.length;
		}

		var cap:Int = __writer.maxBufferedBytes;
		if (cap > 0 && HttpSyntax.passes(__writer.bufferedBytes, length, cap)) {
			Logger.error('A streamed response to ${__requestPath} outran its client: ' + (__writer.bufferedBytes + 0.0 + length)
				+ ' bytes would be waiting, past maxOutputBufferSize ($cap). Ending it.');
			__detachOpenStream();
			__abandonResponse();
			return false;
		}

		__writer.writeBody(data, offset, length);

		// Written while a read is handled (a route streaming its answer), it
		// waits for the end of that read and goes with the rest, until 64 KB
		// are waiting, rather than a system call per write: a 64 KB body in
		// eight writes is served at a third the rate of the same body in one.
		// Written at any other time it goes at once, as a producer feeding
		// the stream later expects.
		if (__reading && __writer.bufferedBytes < STREAM_FLUSH_BATCH) {
			__streamFlushHeld = true;
		} else {
			__streamFlushHeld = false;
			__writer.flush();
			if (!__heldWatch && !__writer.ownsConnection && __writer.bufferedBytes > 0) {
				__holdOutput();
			}
		}

		if (__writer.bufferedBytes >= __openStreamWatermark()) {
			@:privateAccess stream.__blocked = true;
			return false;
		}
		return true;
	}

	/** `HTTPResponseStream.end`, for the stream this handler has open. */
	@:noCompletion private function __endOpenStream(stream:HTTPResponseStream):Void {
		if (stream != __openStream) {
			return;
		}
		var encoder:Null<crossbyte._internal.deflatex.StreamEncoder> = __openEncoder;
		__detachOpenStream();

		if (encoder != null && __writer.connected) {
			// The last block and the trailer.
			var tail:ByteArray = ByteArray.fromBytes(encoder.finish());
			__writer.writeBody(tail, 0, tail.length);
		}

		if (__writer.connected) {
			__writer.endResponse();
			// With whatever the stream's writes left waiting, before the
			// connection settles: it may close.
			__streamFlushHeld = false;
			__writer.flush();
		}
		__settleConnection();
	}

	@:noCompletion private function __detachOpenStream():Void {
		var stream:Null<HTTPResponseStream> = __openStream;
		__openStream = null;
		__openEncoder = null;
		__writer.onDrain = null;
		if (stream != null) {
			@:privateAccess stream.__handler = null;
		}
	}

	/**
	 * What an open stream may have queued before `write` asks its producer to
	 * wait: the file pump's watermark, kept under the output cap.
	 */
	@:noCompletion private function __openStreamWatermark():Int {
		var cap:Int = __writer.maxBufferedBytes;
		return (cap > 0 && cap < STREAM_WATERMARK) ? cap : STREAM_WATERMARK;
	}

	@:noCompletion private function __onOpenStreamDrain():Void {
		var stream:Null<HTTPResponseStream> = __openStream;
		// Counting what writes from another thread have handed over and not
		// yet sent, so the producer is not told of room they will take.
		if (stream == null || !@:privateAccess stream.__drainOwed(__writer.bufferedBytes)) {
			return;
		}
		var callback:Null<Void->Void> = stream.onDrain;
		if (callback != null) {
			callback();
		}
	}

	/**
	 * Watches the connection for Event.CLOSE only once something listens for
	 * it here, so a handler nobody asks costs no listener on its socket.
	 *
	 * A listener added once the client has gone (`connected` false) is told
	 * too, once, in a later turn rather than before it is added, so a
	 * route that looked something up before listening, or a producer that
	 * stops on CLOSE, does not run on for a client that has left. Every way
	 * of adding one comes here: `addEventListener`, `on` and `once`.
	 */
	@:noCompletion override private function listenerAdded(type:String, listener:emitter.Subscription):Void {
		if (type == Event.CLOSE) {
			if (connected) {
				__watchClient();
			} else {
				__tellLate(listener);
			}
		}
	}

	/**
	 * Tells `listener`, added after its client had gone, in a later turn: by
	 * the CLOSE that was never dispatched, when nobody had been told, and to
	 * it alone when the others heard it already, so each listener hears it
	 * once. Not if it has been removed by then.
	 */
	@:noCompletion private function __tellLate(listener:emitter.Subscription):Void {
		var dispatched:Bool = __clientLeft;
		var tell = function():Void {
			if (!dispatched) {
				// Unless something told everyone meanwhile, this one included.
				if (!__clientLeft) {
					__clientGone();
				}
				return;
			}
			if (listener.active) {
				if (listener.once) {
					// Taken out as it is called, as a dispatch takes one out.
					listener.cancel();
				}
				var event:Event = new Event(Event.CLOSE);
				@:privateAccess event.__targetAt(this);
				var call:Event->Void = cast listener.listener;
				call(event);
			}
		};

		var runtime:Null<crossbyte.core.CrossByte> = #if nodejs @:privateAccess __origin.__nodeRuntime #else @:privateAccess __origin.__cbInstance #end;
		if (runtime == null) {
			runtime = crossbyte.core.CrossByte.current();
		}
		if (runtime == null || !runtime.post(tell)) {
			// No turn will come: now is the only time it can be told.
			tell();
		}
	}

	@:noCompletion private function __watchClient():Void {
		// Not once CLOSE has gone out: there is nothing left to hear, and the
		// connection closing later would tell every listener again.
		if (__watchingClient || __clientLeft) {
			return;
		}
		__watchingClient = true;
		__origin.addEventListener(Event.CLOSE, __onClientClosed);
		__writer.onAbandoned = __clientGone;
	}

	@:noCompletion private function __unwatchClient():Void {
		if (!__watchingClient) {
			return;
		}
		__watchingClient = false;
		__origin.removeEventListener(Event.CLOSE, __onClientClosed);
		__writer.onAbandoned = null;
	}

	@:noCompletion private function __onClientClosed(_:Event):Void {
		__clientGone();
	}

	/**
	 * The client went away before its response was done: an open stream is
	 * cut loose, and whoever listens hears `Event.CLOSE`, once.
	 */
	@:noCompletion private function __clientGone():Void {
		if (__clientLeft) {
			return;
		}
		__clientLeft = true;
		__unwatchClient();
		__detachOpenStream();
		// A file going out to it, too: the pump would wait on a drain that is
		// not coming, with the file open.
		__stopStream();
		__stopBodyReader(false);
		dispatchEvent(new Event(Event.CLOSE));
	}

	@:noCompletion private function __dispatchResponse(statusCode:Int, statusMessage:String, headers:Array<URLRequestHeader>, contentType:String,
			content:String, headOnly:Bool = false):Void {
		// One copy of the header-assembly rules, __dispatchResponseBytes's,
		// for a String body too. The encoded text is the body, rather than
		// copied into a new ByteArray.
		var hasText:Bool = content != null && content.length > 0;
		if (!headOnly && hasText) {
			// The writer copies the body in as it is written (under HTTP/2,
			// only what flow control holds back), so the text is encoded into
			// a buffer the thread keeps (see TextBody) rather than into bytes
			// of its own and a ByteArray around them, and passed as the
			// caller's: a body too large to write at once is copied before it
			// is streamed.
			var text:ByteArray = TextBody.take();
			text.writeUtfBytes(content);
			try {
				__dispatchResponseBytes(statusCode, statusMessage, headers, contentType, text, false, null, false, true, true);
			} catch (error:Dynamic) {
				TextBody.give(text);
				throw error;
			}
			TextBody.give(text);
			return;
		}
		// A HEAD, or no text: no body. A HEAD says what the GET would: its
		// length, not the empty body it sends.
		var bodyBytes:ByteArray = new ByteArray();
		var headLength:Null<Int> = (headOnly && hasText) ? crossbyte._internal.Utf8.bytesOf(content).length : null;
		__dispatchResponseBytes(statusCode, statusMessage, headers, contentType, bodyBytes, headOnly, headLength);
	}


	/**
	 * Whether the request's `Connection` header carries the given token.
	 *
	 * Token equality after splitting, never substring search: `close`
	 * must not match a value of `not-close`, while `keep-alive, Upgrade`
	 * must still match `keep-alive`. Duplicate Connection headers arrive
	 * comma-folded by the header parser, so one split sees them all.
	 */
	@:noCompletion private function __hasConnectionToken(token:String):Bool {
		var header:String = __headers.exists("connection") ? __headers.get("connection") : null;
		return header != null && __hasToken(header, token);
	}

	/** Whether the comma-separated `value` carries `token`, as a whole token, in any case. **/
	@:noCompletion private static function __hasToken(value:String, token:String):Bool {
		for (raw in value.split(",")) {
			if (StringTools.trim(raw).toLowerCase() == token) {
				return true;
			}
		}
		return false;
	}

	/**
	 * Whether the response about to be written may leave the connection
	 * open. Decided once, at header-write time, and stored in
	 * `__responseKeepAlive` for `__finishResponse` to act on, so the
	 * Connection header and the socket action can never disagree.
	 */
	@:noCompletion private function __decideKeepAlive(statusCode:Int):Bool {
		if (__writer.ownsConnection) {
			// Not this response's decision. Under HTTP/2 the connection
			// carries other streams and is ended by the frame layer, and the
			// checks below all reason from an HTTP/1.x version token this
			// request does not have, so they would answer "close" for every
			// HTTP/2 response and take the connection down after each one.
			return true;
		}

		if (!__config.keepAlive) {
			return false;
		}

		if (__closeAfterResponse) {
			return false;
		}

		// Nothing sent before the request was fully consumed may keep the
		// connection: unread request bytes are still in the buffer and
		// would be parsed as the next request. This one bit subsumes every
		// early-error close (400s, 505, the containment 403, 415, 417,
		// 501, 408, the pre-request-line 429) without listing them.
		if (!__requestConsumed) {
			return false;
		}

		// __requestsServed counts previous responses at decision time (the
		// increment lands in __finishResponse), so a limit of N sends
		// exactly N responses, the Nth carrying the close.
		if (__config.keepAliveMaxRequests > 0 && (__requestsServed + 1) >= __config.keepAliveMaxRequests) {
			return false;
		}

		var clientAllows:Bool = (__httpVersion == "HTTP/1.1" && !__hasConnectionToken(Connection.CLOSE))
			|| (__httpVersion == "HTTP/1.0" && __hasConnectionToken(Connection.KEEP_ALIVE));
		if (!clientAllows) {
			return false;
		}

		// Statuses after which handler or connection state is suspect.
		// 404/405/304/406/415/417/429 are deliberately absent: reached
		// after consumption they are well-framed, routine answers (the
		// browser fetching a missing favicon must not pay a handshake for
		// it), and reached before consumption, the bit above closes.
		// The streaming follow-up must add "response length known" here.
		if (statusCode == 400 || statusCode == 408 || statusCode == 413 || statusCode >= 500) {
			return false;
		}

		return true;
	}

	/**
	 * The single tail every buffered response runs through after its
	 * flush: act on the keep/close decision, preserve pipelined surplus,
	 * and arm the deadline for whichever phase comes next.
	 *
	 * Funneling every builder through here is also what fixes the
	 * middleware that calls respond() without next(): the old builders
	 * zeroed the deadline and left the socket open with nothing armed to
	 * ever reclaim it, because only the routing paths carried a close.
	 */
	@:noCompletion private function __finishResponse():Void {
		__requestsServed++;
		__responded = true;

		if (__streamPending) {
			// The head is on the wire but the body has not been pumped yet.
			// The transfer owns the connection from here and settles it when
			// the last byte leaves: settling now would either cut the body
			// before its first byte or, on a kept-alive connection, invite
			// the next request's response into the middle of it. The keep or
			// close decision has already been made and written into the
			// header above; the pump acts on it through __settleConnection.
			return;
		}

		__settleConnection();
	}

	/**
	 * Ends the connection, or readies it for the request after this one.
	 *
	 * Split out of `__finishResponse` because a streamed response reaches
	 * this point long after its head was written (the head decides, the
	 * pump settles), while every buffered response reaches it immediately.
	 */
	@:noCompletion private function __settleConnection():Void {
		// The response is done, so a close from here on (this one's own, or
		// a later request's) is not this response's client going away.
		__unwatchClient();

		// Nor is anyone left for what remains of its body, if any does.
		__stopBodyReader(true);

		// Closed too once pipelined requests were given up (__dropSurplus): a
		// streamed answer's head may already have said the connection stays.
		if ((!__responseKeepAlive || __surplusDropped) && !__writer.ownsConnection) {
			// Surplus pipelined bytes are discarded with the close, and
			// clients send them again on a fresh connection. close()
			// dispatches Event.CLOSE even when locally initiated, so the
			// server's cleanupSocket accounting fires as for any close.
			if (__origin.connected) {
				// The client may still be sending: see __closeOrLinger.
				__lingerWanted = __surplusDropped || __bodyCutShort
					|| (!__requestConsumed && __incomingBuffer != null && __incomingBuffer.length > 0);
				// Once what the response sent has gone: closed now, the rest
				// of it (whatever the system had not taken yet) would be
				// thrown away, and a response larger than that, with
				// Connection: close, cut off at the client's end. The stall
				// deadline bounds the wait.
				if (__writer.bufferedBytes > 0) {
					__closeWhenSent = true;
					if (__holdOutput()) {
						return;
					}
					__origin.close();
					return;
				}
				__closeOrLinger();
			}
			return;
		}

		// The header loop and the body readers leave position exactly one
		// byte past the request's framing, so everything beyond it is the
		// next pipelined request and must survive the reset: clearing it
		// here would leave the client waiting for an answer.
		// None under HTTP/2, whose handler reads no socket of its own.
		var surplus:Int = __incomingBuffer == null ? 0 : __incomingBuffer.length - __incomingBuffer.position;
		if (surplus > 0) {
			// Allocate-and-swap rather than compacting in place: a
			// ByteArray blit from a buffer into itself has no defined
			// overlap semantics across targets.
			var carried:ByteArray = new ByteArray();
			carried.writeBytes(__incomingBuffer, __incomingBuffer.position, surplus);
			carried.position = 0;
			__incomingBuffer = carried;
		} else if (__incomingBuffer != null) {
			__incomingBuffer.clear();
		}

		__resetForNextRequest(surplus > 0);

		// What the client has not taken of it is held to the stall deadline,
		// and keeps the connection from counting as idle until it has gone.
		if (!__heldWatch && !__writer.ownsConnection && __writer.bufferedBytes > 0) {
			__holdOutput();
		}

		if (surplus > 0) {
			// Pipelined surplus never passes through __onData, so the
			// request stamp and the re-parse both happen here. Under an
			// active driver loop this schedules one more iteration after
			// the current dispatch stack unwinds.
			__requestStartedAt = haxe.Timer.stamp();
			__processBuffer();
		}

		// An HTTP/2 stream's handler is done with its stream here, as an
		// HTTP/1.1 one is with its request.
		if (__onSettled != null) {
			__onSettled(this);
		}
	}

	/**
		Whether this handler, its response settled, holds nothing of it: no
		body still being streamed or pumped, no client being watched, and its
		client not gone. What the HTTP/2 connection checks before keeping it
		for another stream.
	**/
	@:noCompletion private function __recyclable():Bool {
		return !__kept && __openStream == null && !__streamPending && __streamSource == null && __streamBytes == null && !__watchingClient
			&& !__clientLeft && !__heldWatch && __bodyReader == null;
	}

	/**
		Readies a handler kept by its HTTP/2 connection to answer a new
		stream: what `__resetForNextRequest` leaves for the HTTP/1.1 driver
		loop to clear is cleared here, as a new handler has it.
	**/
	@:noCompletion private function __reopenForStream():Void {
		__kept = false;
		__responded = false;
		__idle = false;
		__receiveDeadline = 0;
		__requestStartedAt = 0;
		__middlewareAt = -1;
	}

	/**
	 * What the client has taken of what was written to `socket`, since it
	 * opened: on every target, what the system has accepted (on Node, what
	 * Node has handed on, less what still waits in its queue). Only compared
	 * for a change, as a stall check's progress.
	 */
	@:noCompletion private static inline function __outputTaken(socket:Socket):Float {
		return @:privateAccess (socket.__sentTotal() + socket.__unsentOwn()) - socket.outputBufferLength;
	}

	/**
	 * Holds what this connection has sent and its client not yet taken to
	 * the stall deadline, from the server's sweep, whatever the timeouts
	 * are: a response its client takes none of for `STREAM_STALL_SECONDS`
	 * is given up and the connection closed, so a response written whole
	 * and held (a body under the output cap, to a client that stopped
	 * reading) does not wait in the socket's buffer with no deadline but the
	 * idle one, and with `keepAliveTimeout` at `0`, for good. A body pumped
	 * out has a deadline of its own (`__checkStreamStall`), which takes this
	 * one's place while it runs.
	 *
	 * @return Whether a sweep holds it: false with no server behind the
	 *         writer.
	 */
	@:noCompletion private function __holdOutput():Bool {
		if (__heldWatch) {
			return true;
		}
		// Under HTTP/2 the socket is every stream's, and the connection holds
		// what its client has not taken (H2ConnectionHandler.__hold).
		if (__streaming || __writer.ownsConnection) {
			return false;
		}
		__heldMark = __outputTaken(__origin);
		__heldDeadline = haxe.Timer.stamp() + STREAM_STALL_SECONDS;
		__heldWatch = __writer.sweepWith(__checkHeldOutput);
		return __heldWatch;
	}

	/**
	 * Closes the connection, its response sent; or, when its client may
	 * still be sending (the request was answered before it was read whole,
	 * a `413` to an upload say, or requests pipelined behind it were given
	 * up), lingers first: what keeps arriving is read and dropped until the
	 * client closes, or `LINGER_SECONDS` pass. Closed over bytes still
	 * arriving, the connection is reset, and a reset throws away what the
	 * client has not read yet: the response with it. As Go's `net/http` and
	 * nginx's lingering close, a plain connection's own side is ended first
	 * (FIN), so a client reading to the end sees it; a TLS one, which would
	 * end without TLS's own close, is left for its client to close, as the
	 * response's `Connection: close` asks.
	 */
	@:noCompletion private function __closeOrLinger():Void {
		if (!__origin.connected) {
			return;
		}
		if (!__lingerWanted || __lingerUntil > 0 || __writer.ownsConnection) {
			__origin.close();
			return;
		}
		// What arrives from now on is dropped as it is read (__onData).
		__closeWhenSent = true;
		__lingerUntil = haxe.Timer.stamp() + LINGER_SECONDS;
		if (!__writer.sweepWith(__checkLinger)) {
			__origin.close();
			return;
		}
		if (!__origin.secure) {
			// Closes the socket itself when the peer has gone already.
			__origin.shutdown(false, true);
		}
	}

	/** The sweep's visit while a connection lingers (`__closeOrLinger`). **/
	@:noCompletion private function __checkLinger(now:Float):Void {
		if (!__origin.connected) {
			__writer.sweepWith(null);
			return;
		}
		if (now >= __lingerUntil) {
			__writer.sweepWith(null);
			__origin.close();
		}
	}

	@:noCompletion private function __releaseHeldOutput():Void {
		if (__heldWatch) {
			__heldWatch = false;
			__writer.sweepWith(null);
		}
	}

	/**
	 * The sweep's visit while bytes wait on the client, at `now`
	 * (`haxe.Timer.stamp()`). Once they have gone, an idle connection's
	 * allowance starts, and one waiting to close (its response said so, or
	 * the server is draining) closes. While they have not, any the
	 * client takes moves the deadline on; at it, the connection is closed.
	 */
	@:noCompletion private function __checkHeldOutput(now:Float):Void {
		if (!__origin.connected) {
			__releaseHeldOutput();
			return;
		}

		if (__writer.bufferedBytes <= 0) {
			__releaseHeldOutput();
			if (__closeWhenSent || (__idle && __closeAfterResponse)) {
				__closeOrLinger();
				return;
			}
			if (__idle) {
				__receiveDeadline = (__config.keepAlive && __config.keepAliveTimeout > 0) ? now + __config.keepAliveTimeout : 0;
			}
			return;
		}

		var taken:Float = __outputTaken(__origin);
		if (taken != __heldMark) {
			__heldMark = taken;
			__heldDeadline = now + STREAM_STALL_SECONDS;
			return;
		}
		if (now < __heldDeadline) {
			return;
		}

		Logger.info('Response to ${__requestPath} not taken for ${STREAM_STALL_SECONDS}s; closing.');
		__releaseHeldOutput();
		__origin.close();
	}

	/**
	 * Clears every field that describes one request so the next request
	 * on the same connection starts from nothing. The enumeration is the
	 * point: any request-scoped field missing here leaks request N's
	 * state into request N+1, which is exactly the class of bug
	 * keep-alive introduces.
	 *
	 * Deliberately untouched: `__responded` (its clear point is the
	 * driver loop's iteration boundary; clearing it here would unguard
	 * the synchronous respond-then-next() window), `__requestsServed` and
	 * `__closeAfterResponse` (connection-scoped), `__incomingBuffer` (the
	 * funnel already preserved or cleared it), `__requestStartedAt`
	 * (stamped where each request actually starts).
	 */
	@:noCompletion private function __resetForNextRequest(nextRequestPending:Bool):Void {
		__requestGeneration++;
		if (__headers != null) {
			__headers.clear();
		}
		__method = null;
		__filePath = null;
		__httpVersion = null;
		__queryString = "";
		__requestPath = "/";
		__requestTarget = null;
		__requestContentEncodings = null;
		__admitted = false;
		__awaitingBody = false;
		__expectBody = 0;
		__bodyBuf = null;
		__bodyComplete = null;
		__bodyIsChunked = false;
		__chunkBytesRemaining = -1;
		__lengthPastInt = false;
		__bodyReader = null;
		__bodyRead = 0;
		__bodyPaused = false;
		__bodyHolding = false;
		__bodyBegun = false;
		__bodyStarted = false;
		__bodyTaken = false;
		__bodyCutShort = false;
		__trailerBytes = 0;
		// Answered: what its body held goes to the bodies waiting for room.
		__releaseBodyMemory();
		// Let go of rather than clear()ed: the old body must become
		// collectable now, not stay referenced through a five-second idle
		// window per megabyte a client happened to POST. The next one is made
		// when a body arrives, or when requestBody is asked for.
		__requestBody = null;
		__requestConsumed = false;
		__headOut = false;
		// Unconditionally, same invariant as everywhere else: scan
		// offsets die with the buffer they pointed into.
		__resetHeaderScan();

		if (nextRequestPending) {
			// A pipelined request already sits in the buffer: straight
			// back to receiving, request clock armed immediately.
			__idle = false;
			__heardAt = haxe.Timer.stamp();
			__receiveDeadline = __config.requestTimeout > 0 ? __heardAt + __config.requestTimeout : 0;
		} else {
			// Between requests. The same deadline field now bounds idle
			// time; zero when idle reaping is disabled.
			__idle = true;
			__receiveDeadline = (__config.keepAlive && __config.keepAliveTimeout > 0) ? haxe.Timer.stamp() + __config.keepAliveTimeout : 0;
		}
	}

	/**
	 * Between requests, with nothing of the last response still waiting on
	 * the client. What `HTTPServer.drain` closes at once; one whose response
	 * is still going out closes when it has gone (`__checkHeldOutput`).
	 */
	@:noCompletion private inline function __isIdle():Bool {
		return __idle && !__heldWatch;
	}

	@:noCompletion private function __sendErrorResponse(statusCode:Int, message:String):Void {
		__sendError(statusCode, message, message);
	}

	/**
	 * Answers with an error the server writes itself: `text` as plain text,
	 * or no body at all for a HEAD, whose answer says only what its GET's
	 * would.
	 *
	 * A HEAD gets no text, since a client reads text after a HEAD's head as
	 * the start of the next response on the connection, and HTTP/2 makes it
	 * a malformed response.
	 */
	@:noCompletion private function __sendError(statusCode:Int, statusMessage:String, text:String, ?headers:Array<URLRequestHeader>):Void {
		if (__headOut && !__responded) {
			// A head is out and the write after it threw: no status can follow
			// it, and this one would go into the body it began. The response
			// is given up instead (the connection closed under HTTP/1.1, the
			// stream reset under HTTP/2), which the client can tell from the
			// length the head promised.
			__abandonResponse();
			return;
		}

		var page:Null<ErrorPage> = __config.errorDocument != null ? __errorPage() : null;
		if (page != null) {
			// HTTPServerConfig.errorDocument, as read once. Never compressed:
			// an error's body is not. Shared, so only read from here.
			__dispatchResponseBytes(statusCode, statusMessage, headers, page.type, ByteArray.fromBytes(page.body), __method == "HEAD");
			return;
		}
		__dispatchResponse(statusCode, statusMessage, headers, "text/plain", text, __method == "HEAD");
	}

	/**
	 * `HTTPServerConfig.errorDocument` as read, the first time it is wanted,
	 * and kept on the configuration for every connection after; null when it
	 * cannot be read, which is logged once.
	 *
	 * Two runtimes sharing a configuration may both read it the first time;
	 * each keeps the same bytes, so the race costs a read, not a wrong page.
	 */
	@:noCompletion private function __errorPage():Null<ErrorPage> {
		var document:Null<File> = __config.errorDocument;
		var kept:Null<ErrorPage> = @:privateAccess __config.__errorPage;
		if (kept == null || kept.document != document) {
			var body:Null<haxe.io.Bytes> = null;
			try {
				body = sys.io.File.getBytes(document.nativePath);
			} catch (error:Dynamic) {
				Logger.error('HTTPServerConfig.errorDocument could not be read, so errors are answered as text: ' + Std.string(error),
					["path" => document.nativePath]);
			}
			kept = {document: document, body: body, type: __getMimeType(document.nativePath)};
			@:privateAccess __config.__errorPage = kept;
		}
		return kept.body != null ? kept : null;
	}

	/**
	 * Asks the rate limiter about this request, and answers `429` when it
	 * says no, with a `Retry-After` giving the seconds until the key could
	 * try again, so a polite client knows how long to wait.
	 */
	@:noCompletion private function __refusedByLimiter():Bool {
		var limiter:RateLimiter = __config.rateLimiter;
		if (limiter == null) {
			return false;
		}

		var key:Null<String> = __config.rateLimitKey != null ? __config.rateLimitKey(this) : RateLimiter.addressKey(remoteAddress);
		if (key == null || !limiter.isRateLimited(key)) {
			return false;
		}

		// Whole seconds, rounded up, and at least one: a client told 0 comes
		// straight back. A day at most, which also covers a cost the bucket
		// could never hold.
		var wait:Float = limiter.secondsUntil(key);
		var seconds:Int = wait < 86400 ? Math.ceil(wait) : 86400;
		if (seconds < 1) {
			seconds = 1;
		}

		__sendError(429, "Too Many Requests", "Too Many Requests", [new URLRequestHeader("Retry-After", Std.string(seconds))]);
		return true;
	}

	@:noCompletion private function __parseContentEncodingHeader():Array<CompressionAlgorithm> {
		var header:String = __headers.get("content-encoding");
		if (header == null) {
			return NO_CODINGS;
		}

		var encodings:Array<CompressionAlgorithm> = [];
		for (raw in header.split(",")) {
			var token:String = StringTools.trim(raw);
			if (token == "") {
				continue;
			}

			var qIndex:Int = token.indexOf(";");
			if (qIndex >= 0) {
				token = StringTools.trim(token.substr(0, qIndex));
			}

			var coding = HTTPContentCoding.fromString(token);
			switch (coding) {
				case HTTPContentCoding.IDENTITY:
					continue;
				case null:
					__sendErrorResponse(415, "Unsupported Content-Encoding: " + token.toLowerCase());
					return null;
				default:
					var algorithm = coding.toCompressionAlgorithm();
					if (algorithm == null) {
						__sendErrorResponse(415, "Unsupported Content-Encoding: " + token.toLowerCase());
						return null;
					}
					encodings.push(algorithm);
			}
		}

		// They multiply, each pass expanding what the last produced, and no
		// client stacks more than a proxy might add to one. The URLLoader
		// client allows the same two on a response.
		if (encodings.length > MAX_REQUEST_CODINGS) {
			__sendErrorResponse(415, "Too many content codings");
			return null;
		}

		return encodings;
	}

	/**
		Whether a response is one `HTTPServerConfig.compression` compresses
		for a client that asks: compression on, a status that is not an error
		and has a body to speak of, a body of at least `minimumSize` (`length`,
		what a GET would send), and a `contentType` the policy lists. Not a
		range, nor a body encoded already, nor one written as it goes.

		So a `429` or a `404` does not cost the setup of a Brotli encoder,
		which would make each refusal of a flood take 18.8 ms on Node rather
		than 0.57.
	**/
	/**
		Whether a streamed body may be compressed: as `__mayCompress` judges a
		whole one, less the size, which a stream does not know.
	**/
	@:noCompletion private function __mayStreamCompress(statusCode:Int, headers:Array<URLRequestHeader>, contentType:Null<String>):Bool {
		var policy:Null<HTTPCompression> = __config.compression;
		if (policy == null || !policy.enabled) {
			return false;
		}
		if (statusCode < 200 || statusCode >= 400 || statusCode == 204 || statusCode == 206 || statusCode == 304) {
			return false;
		}
		if (__hasResponseHeader(headers, "Content-Range") || __hasResponseHeader(headers, "Content-Encoding") || __forbidsTransform(headers)) {
			return false;
		}
		return policy.compresses(contentType);
	}

	@:noCompletion private function __mayCompress(statusCode:Int, headers:Array<URLRequestHeader>, contentType:Null<String>, length:Int, open:Bool):Bool {
		var policy:Null<HTTPCompression> = __config.compression;
		if (policy == null || !policy.enabled || open) {
			return false;
		}
		if (statusCode < 200 || statusCode >= 400 || statusCode == 204 || statusCode == 206 || statusCode == 304) {
			return false;
		}
		if (length <= 0 || length < policy.minimumSize) {
			return false;
		}
		if (__hasResponseHeader(headers, "Content-Range") || __hasResponseHeader(headers, "Content-Encoding") || __forbidsTransform(headers)) {
			return false;
		}
		return policy.compresses(contentType);
	}

	/**
		`data` in `algorithm`, or null when the encoder failed. Brotli at the
		policy's `level`; the other codings have one setting here.
	**/
	@:noCompletion private function __encodeBody(data:ByteArray, algorithm:CompressionAlgorithm):Null<ByteArray> {
		try {
			if (algorithm == CompressionAlgorithm.BROTLI) {
				var level:Int = __config.compression != null ? __config.compression.level : 4;
				var plain:haxe.io.Bytes = haxe.io.Bytes.alloc(data.length);
				plain.blit(0, data, 0, data.length);
				return ByteArray.fromBytes(crossbyte._internal.brotli.Brotli.compress(plain, level < 0 ? 0 : (level > 11 ? 11 : level)));
			}
			var encoded:ByteArray = new ByteArray();
			encoded.writeBytes(data, 0, data.length);
			encoded.compress(algorithm);
			return encoded;
		} catch (_:Dynamic) {
			return null;
		}
	}

	// The response fields this connection keeps; see __dispatchResponseBytes.
	@:noCompletion private var __keptFields:Null<Array<URLRequestHeader>> = null;
	@:noCompletion private var __head:Null<HTTPResponseHead> = null;
	@:noCompletion private var __keptDate:Null<URLRequestHeader> = null;
	@:noCompletion private var __keptType:Null<URLRequestHeader> = null;
	// The same for every response, and read only: shared.
	@:noCompletion private static final __NOSNIFF_FIELD:URLRequestHeader = new URLRequestHeader("X-Content-Type-Options", "nosniff");
	@:noCompletion private static final __SERVER_FIELD:URLRequestHeader = new URLRequestHeader("Server", "CrossByte");

	/**
		This connection's kept response fields, emptied and begun as every
		response's are: Date, Content-Type, X-Content-Type-Options, Server.
		Only for a response whose fields nobody outside will see.
	**/
	@:noCompletion private function __keptFieldsFor(contentType:String):Array<URLRequestHeader> {
		var fields:Null<Array<URLRequestHeader>> = __keptFields;
		if (fields == null) {
			fields = __keptFields = [];
			__keptDate = new URLRequestHeader("Date", "");
			__keptType = new URLRequestHeader("Content-Type", "");
		}
		__keptDate.value = __formatHttpDate();
		__keptType.value = contentType;
		fields.resize(0);
		fields.push(__keptDate);
		if (contentType != null) {
			fields.push(__keptType);
		}
		fields.push(__NOSNIFF_FIELD);
		fields.push(__SERVER_FIELD);
		return fields;
	}

	/** `field` as a listener may be given it: a copy of one this connection keeps. **/
	@:noCompletion private function __handOutField(field:URLRequestHeader):URLRequestHeader {
		return (field == __keptDate || field == __keptType || field == __NOSNIFF_FIELD || field == __SERVER_FIELD) ? new URLRequestHeader(field.name,
			field.value) : field;
	}

	/**
		The `ETag` fields in `fields` made weak, for an encoded variant.

		A strong validator names one exact sequence of bytes, so the same tag
		on the identity, gzip, br and deflate bodies of one route would let a
		cache or a range request take one variant's bytes for another's. Weak,
		as nginx sends it, a revalidation still matches by RFC 9110's weak
		comparison (which `If-None-Match` uses), where a suffixed tag would
		not.
	**/
	@:noCompletion private static function __weakenETags(fields:Array<URLRequestHeader>):Void {
		for (i in 0...fields.length) {
			var field:URLRequestHeader = fields[i];
			if (field == null || field.name == null || !HttpSyntax.equalsIgnoreCase(field.name, "ETag") || field.value == null) {
				continue;
			}
			var value:String = StringTools.trim(field.value);
			if (!StringTools.startsWith(value, "W/")) {
				// Replaced rather than changed: the field may be the caller's.
				fields[i] = new URLRequestHeader(field.name, "W/" + value);
			}
		}
	}

	/**
		@param kept Whether the encoded body is kept and served again, as a
		       static file's is. A body encoded for one response is put to
		       gzip before Brotli when the client takes both equally (every
		       browser lists them so) unless Brotli is native: Brotli in
		       Haxe takes 1.3 ms for 64 KB of JSON where gzip from native
		       zlib takes 0.2, which would hold a server answering browsers
		       to about 800 compressed responses a second. A kept body is
		       encoded once, so it goes as Brotli, the smallest.
	**/
	@:noCompletion private function __resolveResponseEncoding(statusCode:Int, headers:Array<URLRequestHeader>, streamable:Bool = false,
			kept:Bool = false):EncodingChoice {
		// A body that is already encoded (a PHP script's under
		// zlib.output_compression, a route's own gzip) is not encoded again.
		if (statusCode == 206 || __hasResponseHeader(headers, "Content-Range") || __hasResponseHeader(headers, "Content-Encoding")) {
			return EncodingChoice.NONE;
		}

		// A 406 is itself the negotiation failure and always ships
		// identity. Negotiating its body against the same Accept-Encoding
		// that just failed would reject again and recurse
		// builder -> 406 -> builder without bound: one request header
		// ("Accept-Encoding: identity;q=0") would overflow the stack.
		if (statusCode == 406) {
			return EncodingChoice.NONE;
		}

		var accepted:Null<AcceptedCodings> = __acceptedCodings();
		if (accepted == null) {
			return EncodingChoice.NONE;
		}

		// For a streamed body, only the codings that can be flushed a chunk at
		// a time. Otherwise first among equals wins: see `kept`. The lists are
		// made once, rather than for every response.
		var supported:Array<CodingOption> = streamable ? CodingOption.STREAMED : (kept || crossbyte._internal.brotli.Brotli.isNativeAvailable()) ? CodingOption.BROTLI_FIRST : CodingOption.GZIP_FIRST;

		var best:Null<CodingOption> = null;
		var bestQ:Float = -1;
		for (option in supported) {
			var explicit:Float = accepted.of(option.algorithm);
			// Brotli only when named, never through "*".
			if (option.algorithm == CompressionAlgorithm.BROTLI && explicit < 0) {
				continue;
			}

			var q:Float = explicit >= 0 ? explicit : accepted.any;
			if (q > 0 && q > bestQ) {
				bestQ = q;
				best = option;
			}
		}

		if (best != null) {
			return best.choice;
		}

		// "identity;q=0" and nothing else this server writes.
		if (accepted.identityRefused) {
			return EncodingChoice.REJECT;
		}

		return EncodingChoice.NONE;
	}

	/**
		The request's `Accept-Encoding` as read, or null when it has none (or
		an empty one). Read once for the value a connection last sent and kept
		with it: a client sends the same one on every request, so it is not
		parsed again for every response that might be compressed, or for a
		static file's precompressed sibling.
	**/
	@:noCompletion private function __acceptedCodings():Null<AcceptedCodings> {
		var header:Null<String> = getHeader("accept-encoding");
		if (header == null) {
			return null;
		}
		if (header != __acceptedFrom) {
			__accepted = AcceptedCodings.read(header);
			__acceptedFrom = header;
		}
		return __accepted;
	}

	@:noCompletion private function __encodingToHeaderValue(algorithm:CompressionAlgorithm):Null<String> {
		return switch (algorithm) {
			case CompressionAlgorithm.BROTLI: HTTPContentCoding.BR;
			// zlib is what `deflate` names; raw DEFLATE has no HTTP name, so a
			// body in it is never labelled as one.
			case CompressionAlgorithm.ZLIB: HTTPContentCoding.DEFLATE;
			case CompressionAlgorithm.GZIP: HTTPContentCoding.GZIP;
			case CompressionAlgorithm.LZ4: HTTPContentCoding.LZ4;
			default: null;
		}
	}

	/**
		Whether the response says `Cache-Control: no-transform`, which leaves
		its body as the caller gave it: not compressed here, as Express's
		`compression` leaves such a response. How an application that encodes
		its own bodies, or must not have one encoded, says so for one response.
	**/
	@:noCompletion private function __forbidsTransform(headers:Array<URLRequestHeader>):Bool {
		if (headers == null) {
			return false;
		}
		for (header in headers) {
			if (header != null && header.name != null && header.value != null && HttpSyntax.equalsIgnoreCase(header.name, "Cache-Control")
				&& __hasToken(header.value, "no-transform")) {
				return true;
			}
		}
		return false;
	}

	@:noCompletion private function __hasResponseHeader(headers:Array<URLRequestHeader>, name:String):Bool {
		if (headers == null) {
			return false;
		}

		// Compared without regard to case, rather than lowercasing every
		// field's name, five times a compressible response.
		for (header in headers) {
			if (header != null && header.name != null && HttpSyntax.equalsIgnoreCase(header.name, name)) {
				return true;
			}
		}

		return false;
	}

	// The target __readRequestLine read, or the value __readFieldLine read,
	// until __parseRequest takes it. One field for both: an HTTP/2 stream
	// makes a handler of its own, and pays for each.
	@:noCompletion private var __lineValue:Null<String> = null;

	// What __readFieldLine answers in place of a name: the line that ends the
	// block, and a line to answer 400. Neither can be a name, which holds
	// neither a colon nor a line feed.
	@:noCompletion private static inline var FIELD_BLOCK_END:String = "\n";
	@:noCompletion private static inline var FIELD_MALFORMED:String = ":";

	/**
		A header line, read where its bytes lie: its name lower-cased, which it
		answers, and its value into `__lineValue`, both trimmed as
		`StringTools.trim` trims. A name every client sends ("host",
		"user-agent", "accept"...) is the same string each time, and no string
		is made of the line. Null when no whole line is there,
		`FIELD_BLOCK_END` for the empty line that ends the block,
		`FIELD_MALFORMED` for a line the server must answer 400 (below).
	**/
	@:noCompletion private function __readFieldLine(buffer:ByteArray):Null<String> {
		var data:ByteArrayData = buffer;
		var from:Int = data.position;
		var end:Int = data.length;
		var eol:Int = from;
		while (eol < end && data.get(eol) != 10) {
			eol++;
		}
		if (eol >= end) {
			return null;
		}
		data.position = eol + 1;

		// Read before trimming, because trimming is what hid it. A line
		// opening with SP or HTAB is an obs-fold: a continuation of the
		// header above it rather than a header of its own. RFC 9112 5.2
		// requires a server to reject the message or replace the fold with
		// spaces, and reading it as a fresh header is how a framing header
		// written on a folded line takes effect here and nowhere upstream.
		var lead:Int = data.get(from);
		if (lead == 32 || lead == 9) {
			return FIELD_MALFORMED;
		}

		var lineEnd:Int = eol + 1;
		while (lineEnd > from && __isTrimmed(data.get(lineEnd - 1))) {
			lineEnd--;
		}
		var lineStart:Int = from;
		while (lineStart < lineEnd && __isTrimmed(data.get(lineStart))) {
			lineStart++;
		}
		if (lineStart == lineEnd) {
			return FIELD_BLOCK_END;
		}

		var sep:Int = lineStart;
		while (sep < lineEnd && data.get(sep) != 58) {
			sep++;
		}
		if (sep <= lineStart || sep >= lineEnd) {
			// No field name at all. Skipping the line left this server and
			// anything in front of it disagreeing about what the message
			// contained, which is the same desync by a quieter route.
			return FIELD_MALFORMED;
		}

		// RFC 9112 5.1: no whitespace sits between a field name and its
		// colon, and a server MUST answer 400 rather than trim it away.
		// Accepting `Content-Length : 5` where a proxy rejects it is the
		// same disagreement that obs-fold produces.
		if (__isTrimmed(data.get(sep - 1))) {
			return FIELD_MALFORMED;
		}

		var name:Null<String> = __knownFieldName(data, lineStart, sep);
		if (name == null) {
			name = HttpSyntax.lowerAscii(__lineText(data, lineStart, sep));
		}
		var valueStart:Int = sep + 1;
		while (valueStart < lineEnd && __isTrimmed(data.get(valueStart))) {
			valueStart++;
		}
		__lineValue = __lineText(data, valueStart, lineEnd);
		return name;
	}

	/** The name, in any case, when it is one of those clients send most, as the one lower-case string of it; null for any other. **/
	@:noCompletion private static function __knownFieldName(data:ByteArrayData, from:Int, to:Int):Null<String> {
		var length:Int = to - from;
		for (name in __KNOWN_FIELDS) {
			if (name.length != length) {
				continue;
			}
			var same:Bool = true;
			for (i in 0...length) {
				var code:Int = data.get(from + i);
				// Upper-case ASCII letters read as lower-case.
				if (code >= 65 && code <= 90) {
					code += 32;
				}
				if (code != StringTools.fastCodeAt(name, i)) {
					same = false;
					break;
				}
			}
			if (same) {
				return name;
			}
		}
		return null;
	}

	@:noCompletion private static final __KNOWN_FIELDS:Array<String> = [
		"host", "user-agent", "accept", "accept-encoding", "accept-language", "connection", "content-length", "content-type", "cookie",
		"authorization", "cache-control", "origin", "referer", "upgrade", "expect", "transfer-encoding", "if-none-match",
		"if-modified-since", "range", "sec-websocket-key", "sec-websocket-version", "sec-websocket-extensions", "sec-websocket-protocol",
		"x-forwarded-for", "pragma", "te"
	];

	/**
		The request line, read where its bytes lie, as `__readLine` then
		`StringTools.trim` and `split(" ")` would read it: the method
		upper-cased into `__method`, the target into `__lineValue`, the
		version into `__httpVersion`, and anything past a third space left
		out. No string is made of the line, nor of a method or a version every
		request names ("GET", "HTTP/1.1"), which are the same strings each
		time. -1 when no whole line is waiting, 0 for a line of fewer than
		three parts, 1 once read.
	**/
	@:noCompletion private function __readRequestLine(buffer:ByteArray):Int {
		var data:ByteArrayData = buffer;
		var from:Int = data.position;
		var end:Int = data.length;
		var eol:Int = from;
		while (eol < end && data.get(eol) != 10) {
			eol++;
		}
		if (eol >= end) {
			return -1;
		}
		data.position = eol + 1;

		var a:Int = from;
		var b:Int = eol + 1;
		while (a < b && __isTrimmed(data.get(a))) {
			a++;
		}
		while (b > a && __isTrimmed(data.get(b - 1))) {
			b--;
		}
		var first:Int = __spaceIn(data, a, b);
		var second:Int = first < 0 ? -1 : __spaceIn(data, first + 1, b);
		if (second < 0) {
			return 0;
		}
		var third:Int = __spaceIn(data, second + 1, b);
		var versionEnd:Int = third < 0 ? b : third;

		__method = __knownMethod(data, a, first);
		if (__method == null) {
			__method = __lineText(data, a, first).toUpperCase();
		}
		__lineValue = __lineText(data, first + 1, second);
		__httpVersion = __matches(data, second + 1, versionEnd, "HTTP/1.1") ? "HTTP/1.1" : (__matches(data, second + 1, versionEnd,
			"HTTP/1.0") ? "HTTP/1.0" : __lineText(data, second + 1, versionEnd));
		return 1;
	}

	/** What `StringTools.trim` takes off a line's ends: tab to carriage return, and space. **/
	@:noCompletion private static inline function __isTrimmed(code:Int):Bool {
		return (code > 8 && code < 14) || code == 32;
	}

	@:noCompletion private static function __spaceIn(data:ByteArrayData, from:Int, to:Int):Int {
		for (i in from...to) {
			if (data.get(i) == 32) {
				return i;
			}
		}
		return -1;
	}

	/** Whether the bytes from `from` to `to` are `text`, which is ASCII. **/
	@:noCompletion private static function __matches(data:ByteArrayData, from:Int, to:Int, text:String):Bool {
		if (to - from != text.length) {
			return false;
		}
		for (i in 0...text.length) {
			if (data.get(from + i) != StringTools.fastCodeAt(text, i)) {
				return false;
			}
		}
		return true;
	}

	/** The method a request names when it is one of those every server sees, as the one string of it; null for any other. **/
	@:noCompletion private static function __knownMethod(data:ByteArrayData, from:Int, to:Int):Null<String> {
		for (method in __KNOWN_METHODS) {
			if (__matches(data, from, to, method)) {
				return method;
			}
		}
		return null;
	}

	@:noCompletion private static final __KNOWN_METHODS:Array<String> = ["GET", "POST", "HEAD", "PUT", "DELETE", "OPTIONS", "PATCH"];

	/** The bytes from `from` to `to` as `__readLine` reads them: ASCII as itself, and any other byte as the code point of its value. **/
	@:noCompletion private static function __lineText(data:ByteArrayData, from:Int, to:Int):String {
		for (i in from...to) {
			if (data.get(i) >= 0x80) {
				var text:StringBuf = new StringBuf();
				for (k in from...to) {
					text.addChar(data.get(k));
				}
				return text.toString();
			}
		}
		return crossbyte._internal.Utf8.stringOf(data, from, to - from);
	}

	@:noCompletion private function __readLine(buffer:ByteArray):Null<String> {
		// Read where the bytes lie, and the line cut out whole, rather than a
		// byte at a time through `readUnsignedByte` into a StringBuf: two
		// virtual calls and an append per byte, which with the scan for the
		// end of the block would be a quarter of what an HTTP/1.1 request
		// costs natively.
		var data:ByteArrayData = buffer;
		var from:Int = data.position;
		var end:Int = data.length;
		var ascii:Bool = true;
		var i:Int = from;
		while (i < end) {
			var code:Int = data.get(i);
			if (code == 10) {
				data.position = i + 1;
				if (ascii) {
					return crossbyte._internal.Utf8.stringOf(data, from, i + 1 - from);
				}
				// A byte past 0x7F: each byte becomes one code point, no UTF-8
				// decoding, so a header value carrying such bytes reads back
				// exactly as it arrived. Unsigned: `readByte`'s sign extension
				// gave `addChar` a negative code point, and Node threw a
				// RangeError out of request parsing for an accented Referer.
				var line:StringBuf = new StringBuf();
				for (k in from...i + 1) {
					line.addChar(data.get(k));
				}
				return line.toString();
			}
			if (code >= 0x80) {
				ascii = false;
			}
			i++;
		}
		return null;
	}

	/**
	 * Whether the buffer now holds a complete header block.
	 *
	 * The scan resumes where the previous call stopped, carrying its last
	 * three bytes across data events, so header receipt is not quadratic in
	 * the number of arrivals: the shape a slow client produces, whether an
	 * honest one on a bad link or a deliberate one feeding a byte at a
	 * time. Restarting from byte zero costs 7.6x on a 2 KB block arriving in
	 * 64-byte chunks.
	 */
	@:noCompletion private function __hasCompleteHeaderBlock(buffer:ByteArray):Bool {
		// The bytes read where they lie: see __readLine.
		var data:ByteArrayData = buffer;
		var a:Int = __scanA;
		var b:Int = __scanB;
		var c:Int = __scanC;
		var at:Int = __scanned;
		var end:Int = data.length;

		while (at < end) {
			var d:Int = data.get(at);
			at++;

			if ((a == 13 && b == 10 && c == 13 && d == 10) || (c == 10 && d == 10)) {
				__resetHeaderScan();
				return true;
			}

			a = b;
			b = c;
			c = d;
		}

		__scanA = a;
		__scanB = b;
		__scanC = c;
		__scanned = end;
		return false;
	}

	/**
	 * Forgets scan progress. Belongs wherever `__incomingBuffer` restarts
	 * from empty: offsets held across data events point into bytes that no
	 * longer exist once the buffer is cleared.
	 */
	@:noCompletion private inline function __resetHeaderScan():Void {
		__scanA = -1;
		__scanB = -1;
		__scanC = -1;
		__scanned = 0;
	}

	@:noCompletion private static function __getMimeType(filePath:String):String {
		var dot:Int = filePath.lastIndexOf(".");
		final ext = HttpSyntax.lowerAscii(dot < 0 ? filePath : filePath.substr(dot + 1));
		var mimeType:String = switch (ext) {
			case "html", "htm": "text/html; charset=utf-8";
			case "css": "text/css; charset=utf-8";
			case "js", "mjs": "application/javascript; charset=utf-8";
			case "txt": "text/plain; charset=utf-8";
			case "json", "map": "application/json; charset=utf-8";
			case "csv": "text/csv; charset=utf-8";
			case "xml": "application/xml; charset=utf-8";
			case "webmanifest", "manifest": "application/manifest+json";
			case "svg": "image/svg+xml";

			case "png": "image/png";
			case "jpg", "jpeg": "image/jpeg";
			case "gif": "image/gif";
			case "webp": "image/webp";
			case "ico": "image/x-icon";

			case "woff2": "font/woff2";
			case "woff": "font/woff";
			case "ttf": "font/ttf";
			case "otf": "font/otf";

			case "wasm": "application/wasm";
			case "mp3": "audio/mpeg";
			case "wav": "audio/wav";
			case "ogg", "oga", "opus": "audio/ogg";
			case "m4a": "audio/mp4";
			case "aac": "audio/aac";
			case "flac": "audio/flac";
			case "mp4", "m4v": "video/mp4";
			case "webm": "video/webm";
			case "ogv": "video/ogg";
			case "pdf": "application/pdf";

			default: "application/octet-stream";
		}
		return mimeType;
	}

	/**
	 * Decodes `%XX` escapes in a request path, and nothing else.
	 *
	 * `StringTools.urlDecode` is form decoding: it also reads `+` as a
	 * space, a rule RFC 3986 confines to query strings. In a path `+` is an
	 * ordinary literal, so `GET /a+b.html` must look up `a+b.html`. Escapes
	 * are decoded as bytes and each maximal run is read back as UTF-8, so
	 * `%C3%A9` arrives as one character, not two. A truncated or non-hex
	 * escape throws; the caller answers it with `400 Bad Request`.
	 *
	 * A decoded NUL throws as well, and that one is load-bearing rather
	 * than tidy. Every filesystem call underneath `File` reaches a C API
	 * through the string's `char*`, which ends at the first NUL, while the
	 * blacklist and whitelist compare whole Haxe strings that do not. So
	 * `/secret.txt%00.html` would be checked as one name and opened as
	 * another: a blacklist matching `secret.txt` finds no match, then
	 * `exists()` and `load()` truncate and serve it. No legitimate path
	 * carries a NUL, so it is refused here rather than defended against
	 * at every use.
	 */
	@:noCompletion private static function __percentDecodePath(path:String):String {
		if (path.indexOf("%") < 0) {
			return path;
		}

		var out:StringBuf = new StringBuf();
		var i:Int = 0;
		var n:Int = path.length;
		while (i < n) {
			var c:Int = StringTools.fastCodeAt(path, i);
			if (c != "%".code) {
				out.addChar(c);
				i++;
				continue;
			}

			var bytes:BytesBuffer = new BytesBuffer();
			while (i < n && StringTools.fastCodeAt(path, i) == "%".code) {
				if (i + 2 >= n) {
					throw "truncated percent escape";
				}
				var hi:Int = __hexDigit(StringTools.fastCodeAt(path, i + 1));
				var lo:Int = __hexDigit(StringTools.fastCodeAt(path, i + 2));
				if (hi < 0 || lo < 0) {
					throw "invalid percent escape";
				}
				var b:Int = (hi << 4) | lo;
				if (b == 0) {
					throw "NUL byte in path";
				}
				bytes.addByte(b);
				i += 3;
			}
			out.add(bytes.getBytes().toString());
		}

		return out.toString();
	}

	@:noCompletion private static function __hexDigit(c:Int):Int {
		if (c >= "0".code && c <= "9".code) {
			return c - "0".code;
		}
		if (c >= "a".code && c <= "f".code) {
			return c - "a".code + 10;
		}
		if (c >= "A".code && c <= "F".code) {
			return c - "A".code + 10;
		}
		return -1;
	}

	/**
	 * The filesystem path of a settled web path under the document root, or
	 * null when it would not be inside it.
	 *
	 * String work only. Resolving through `File` stats what it names on
	 * construction, and every lookup after this repeats that anyway.
	 * `HttpSyntax.normalizePath` already keeps a settled path inside the
	 * root; the containment check is a second lock on the same door.
	 */
	@:noCompletion private function __nativePathFor(webPath:String):Null<String> {
		var root:String = __config.rootDirectory.nativePath;
		var separator:String = __pathSeparator();
		var relative:String = webPath.length > 1 ? webPath.substr(1) : "";
		if (separator != "/" && relative.indexOf("/") >= 0) {
			relative = relative.split("/").join(separator);
		}

		var full:String = (StringTools.endsWith(root, "/") || StringTools.endsWith(root, "\\")) ? root + relative : root + separator + relative;
		return __isWithinRoot(root, full) ? full : null;
	}

	// The root's normal form, kept with the root it was made from: one object,
	// so a thread reading it sees a pair that belongs together, made once
	// rather than twice a request.
	@:noCompletion private static var __containedRoot:Null<ContainedRoot> = null;

	@:noCompletion private static function __isWithinRoot(rootPath:String, fullPath:String):Bool {
		var kept:Null<ContainedRoot> = __containedRoot;
		if (kept == null || kept.root != rootPath) {
			kept = new ContainedRoot(rootPath, __normalizeContainmentPath(rootPath));
			__containedRoot = kept;
		}
		var rootNorm:String = kept.normalized;
		var fullNorm:String = __normalizeContainmentPath(fullPath);
		if (fullNorm == rootNorm) {
			return true;
		}

		var rootWithBoundary:String = rootNorm;
		if (!StringTools.endsWith(rootWithBoundary, __pathSeparator())) {
			rootWithBoundary += __pathSeparator();
		}
		return StringTools.startsWith(fullNorm, rootWithBoundary);
	}

	@:noCompletion private static function __normalizeContainmentPath(path:String):String {
		var normalized:String = Path.normalize(path);

		// Runtime, because this decides whether a request escapes the document
		// root and `#if windows` says which target the compiler was aimed at
		// rather than which machine is serving: eval, Node and the JVM all run
		// on Windows without it, and without the case fold `C:\WWW\index.html`
		// would be judged not to be inside `C:\www`.
		if (crossbyte.sys.System.isWindows) {
			normalized = normalized.split("/").join("\\").toLowerCase();
		} else {
			normalized = normalized.split("\\").join("/");
		}

		return __trimTrailingSeparators(normalized);
	}

	@:noCompletion private static function __trimTrailingSeparators(path:String):String {
		while (path.length > 1 && __isTrailingSeparatorSafeToTrim(path)) {
			path = path.substr(0, path.length - 1);
		}
		return path;
	}

	@:noCompletion private static inline function __isTrailingSeparatorSafeToTrim(path:String):Bool {
		var last:String = path.charAt(path.length - 1);
		if (last != "/" && last != "\\") {
			return false;
		}
		// "C:\" is a root, not a path with a trailing separator to trim.
		if (crossbyte.sys.System.isWindows && path.length == 3 && path.charAt(1) == ":") {
			return false;
		}
		return true;
	}

	@:noCompletion private static inline function __pathSeparator():String {
		return crossbyte.sys.System.isWindows ? "\\" : "/";
	}

	@:noCompletion private static final HTTP_DATE_DAYS:Array<String> = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
	@:noCompletion private static final HTTP_DATE_MONTHS:Array<String> = [
		"Jan", "Feb", "Mar", "Apr", "May", "Jun",
		"Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
	];

	/**
	 * The `Date` header only carries whole seconds, so within one second
	 * every response is asking for the same string. The tables live in
	 * statics rather than in an `inline` function, which would re-create
	 * both array literals at every call site, on every response.
	 *
	 * Two runtime threads may race this cache. The string is written
	 * before the stamp, so a reader that sees the new stamp finds the
	 * matching string in place; the worst a race costs is one redundant
	 * format, never a wrong date.
	 */
	@:noCompletion private static var __httpDateCached:String = null;
	@:noCompletion private static var __httpDateSecond:Float = -1;

	@:noCompletion private static function __formatHttpDate():String {
		var second:Float = Math.ffloor(Sys.time()); // time of day: the header states it

		if (second == __httpDateSecond) {
			return __httpDateCached;
		}

		var formatted:String = __toHttpDate(second * 1000);
		__httpDateCached = formatted;
		__httpDateSecond = second;

		return formatted;
	}

	/**
	 * Reads a single `bytes=first-last` range against a file of `total`
	 * bytes, or answers null when it cannot be satisfied.
	 *
	 * By hand rather than through a regular expression, which would be
	 * compiled on every ranged request, and through `IntParse` rather than
	 * `Std.parseInt`, which on Linux native reads `bytes=4294967296-` as a
	 * range starting at 0. A number past an `Int` is still a number here:
	 * as a start it lies beyond any file this serves, as an end or a suffix
	 * it covers the whole file, which is what RFC 9110 14.1.2 makes of it.
	 */
	@:noCompletion private static function __parseRange(h:String, total:Int):Null<ByteRange> {
		if (h == null || total <= 0) {
			// A range of an empty representation is never satisfiable.
			return null;
		}

		var spec:String = StringTools.trim(h);
		if (spec.length < 7 || spec.substr(0, 6).toLowerCase() != "bytes=") {
			return null;
		}

		var dash:Int = spec.indexOf("-", 6);
		if (dash < 0) {
			return null;
		}

		var first:Int = __rangeNumber(spec.substring(6, dash));
		var last:Int = __rangeNumber(spec.substr(dash + 1));
		if (first == RANGE_INVALID || last == RANGE_INVALID || (first == RANGE_ABSENT && last == RANGE_ABSENT)) {
			return null;
		}

		if (first == RANGE_ABSENT) {
			// A suffix: the last `last` bytes.
			if (last <= 0) {
				return null;
			}
			return new ByteRange(total > last ? total - last : 0, total - 1);
		}

		if (first >= total) {
			return null;
		}

		var end:Int = (last == RANGE_ABSENT || last >= total) ? total - 1 : last;
		if (end < first) {
			return null;
		}
		return new ByteRange(first, end);
	}

	@:noCompletion private static inline var RANGE_ABSENT:Int = -1;
	@:noCompletion private static inline var RANGE_INVALID:Int = -2;

	/**
	 * One side of a byte range: `RANGE_ABSENT` when empty, `RANGE_INVALID`
	 * when not all digits, and the largest `Int` for digits past it.
	 */
	@:noCompletion private static function __rangeNumber(text:String):Int {
		if (text.length == 0) {
			return RANGE_ABSENT;
		}

		var value:Int = IntParse.decimal(text);
		if (value >= 0) {
			return value;
		}

		for (i in 0...text.length) {
			var code:Int = StringTools.fastCodeAt(text, i);
			if (code < "0".code || code > "9".code) {
				return RANGE_INVALID;
			}
		}
		return 0x7FFFFFFF;
	}

	/**
	 * `t`, milliseconds since 1970, as an IMF-fixdate in UTC.
	 *
	 * Worked out by arithmetic, as `__parseHttpDate` reads one back, rather
	 * than through `Date`, which would take the local offset at one instant
	 * and apply it at another (an hour out around a daylight-saving change),
	 * and which on neko keeps its time in 32 bits.
	 */
	@:noCompletion private static function __toHttpDate(t:Float):String {
		var days:Float = Math.ffloor(t / 86400000);
		var secondOfDay:Int = Std.int(Math.ffloor((t - days * 86400000) / 1000));
		var z:Int = Std.int(days);
		// 1 January 1970 was a Thursday, and HTTP_DATE_DAYS starts on Sunday.
		var weekday:Int = ((z % 7) + 11) % 7;

		// Howard Hinnant's civil_from_days: the proleptic Gregorian date of
		// day `z`, in eras of 400 years that each repeat exactly.
		z += 719468;
		var era:Int = Std.int((z >= 0 ? z : z - 146096) / 146097);
		var dayOfEra:Int = z - era * 146097;
		var yearOfEra:Int = Std.int((dayOfEra - Std.int(dayOfEra / 1460) + Std.int(dayOfEra / 36524) - Std.int(dayOfEra / 146096)) / 365);
		var dayOfYear:Int = dayOfEra - (365 * yearOfEra + Std.int(yearOfEra / 4) - Std.int(yearOfEra / 100));
		var shiftedMonth:Int = Std.int((5 * dayOfYear + 2) / 153);
		var day:Int = dayOfYear - Std.int((153 * shiftedMonth + 2) / 5) + 1;
		var month:Int = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9;
		var year:Int = yearOfEra + era * 400 + (month <= 2 ? 1 : 0);

		return HTTP_DATE_DAYS[weekday] + ", " + StringTools.lpad(Std.string(day), "0", 2) + " " + HTTP_DATE_MONTHS[month - 1] + " "
			+ StringTools.lpad(Std.string(year), "0", 4) + " " + StringTools.lpad(Std.string(Std.int(secondOfDay / 3600)), "0", 2) + ":"
			+ StringTools.lpad(Std.string(Std.int(secondOfDay / 60) % 60), "0", 2) + ":" + StringTools.lpad(Std.string(secondOfDay % 60), "0", 2) + " GMT";
	}
	/**
	 * Whether a static file may be served under the settled web path `path`:
	 * there is a document root to serve it from, the path names nothing the
	 * configuration keeps back (see `HTTPServerConfig.serveDotFiles`), and,
	 * for a path the resolver `found`, it is spelled the way the
	 * filesystem spells it.
	 */
	@:noCompletion private function __servesStaticPath(path:String, found:Bool):Bool {
		if (__config.rootDirectory == null) {
			return false;
		}

		if (!__config.serveDotFiles && __hasHiddenSegment(path)) {
			return false;
		}

		return !found || !__caselessFilesystem() || __isSpelledAsOnDisk(path);
	}

	/**
	 * Whether each segment of `webPath` is spelled exactly as the directory
	 * holding it lists it.
	 *
	 * Windows and macOS answer to many spellings of one name: any letter
	 * case, and on Windows a trailing dot or space, an 8.3 short name, or
	 * `name::$DATA`. A middleware guard compares the path as a string, so a
	 * guard on `/private/` would let `/PRIVATE/report.txt` through to the
	 * file under `private/`. Serving a file only under its own spelling
	 * makes those systems answer as Linux does, and a guard's comparison mean
	 * what it says: for dotfiles too, which Windows also names by a short
	 * name that has no dot.
	 *
	 * One directory listing per segment, paid only for a path the resolver
	 * found, only on those two systems, and held for a second by
	 * `DirectoryListings` so a busy directory is not listed per request.
	 */
	@:noCompletion private function __isSpelledAsOnDisk(webPath:String):Bool {
		var listings:DirectoryListings = DirectoryListings.current();
		var directory:String = __config.rootDirectory.nativePath;
		var length:Int = webPath.length;
		var start:Int = 1;

		while (start < length) {
			var end:Int = webPath.indexOf("/", start);
			if (end < 0) {
				end = length;
			}

			if (end > start) {
				var name:String = webPath.substring(start, end);
				if (!listings.lists(directory, name)) {
					return false;
				}
				directory = Path.join([directory, name]);
			}

			start = end + 1;
		}

		return true;
	}

	@:noCompletion private static var __caseless:Int = -1;

	/** Whether this machine's filesystems answer to more than one spelling of a name: Windows and macOS. */
	@:noCompletion private static function __caselessFilesystem():Bool {
		if (__caseless < 0) {
			// Asked at runtime, for the reason __normalizeContainmentPath gives.
			__caseless = (crossbyte.sys.System.isWindows || Sys.systemName() == "Mac") ? 1 : 0;
		}

		return __caseless == 1;
	}

	/**
	 * Whether any segment of `path` starts with a dot, other than a leading
	 * `/.well-known`, which RFC 8615 reserves for files meant to be public.
	 *
	 * `.` and `..` are not names but steps, and are not counted. Backslash
	 * separates segments too, because it does on the filesystem the file
	 * would be read from on Windows: `/a\.env` names `a/.env` there.
	 */
	@:noCompletion private static function __hasHiddenSegment(path:String):Bool {
		if (path == null) {
			return false;
		}

		var length:Int = path.length;
		var start:Int = 0;
		var first:Bool = true;

		while (start < length) {
			var code:Int = StringTools.fastCodeAt(path, start);
			if (code == "/".code || code == "\\".code) {
				start++;
				continue;
			}

			var end:Int = start + 1;
			while (end < length) {
				var next:Int = StringTools.fastCodeAt(path, end);
				if (next == "/".code || next == "\\".code) {
					break;
				}
				end++;
			}

			if (code == ".".code) {
				var size:Int = end - start;
				var step:Bool = size == 1 || (size == 2 && StringTools.fastCodeAt(path, start + 1) == ".".code);
				if (!step) {
					if (!(first && size == WELL_KNOWN.length && path.substr(start, size) == WELL_KNOWN)) {
						return true;
					}
				}
			}

			first = false;
			start = end;
		}

		return false;
	}

	@:noCompletion private static inline var WELL_KNOWN:String = ".well-known";

	@:noCompletion private inline function __isPhp(path:String):Bool {
		var dot:Int = path.lastIndexOf(".");
		return (dot >= 0) && (path.substr(dot + 1).toLowerCase() == "php");
	}

	@:noCompletion private function __servePhp(absPhpPath:String, headOnly:Bool, ?body:ByteArray, ?overrideScriptName:String):Void {
		// Here as well as where each route began, because a rewrite carrying
		// the PHP flag comes straight here: the one door every script goes
		// through.
		if (__keptBack(absPhpPath)) {
			__sendForbidden();
			return;
		}

		if (__php == null) {
			// A rewrite routed here with the PHP flag on a server that has no
			// PHP bridge, which the shipped defaults do to every /api path
			// while phpEnabled defaults to false. Reaching the bridge anyway
			// would dereference null and take the process down, and every other
			// connection with it; a 500 says the server is misconfigured.
			Logger.error("Request rewritten to PHP but no PHP bridge is configured; set phpEnabled or remove the PHP rewrite.");
			__sendErrorResponse(500, "Internal Server Error");
			return;
		}

		// final reqUri:String = (__queryString != "" ? (__extractPathOnly() + "?" + __queryString) : __extractPathOnly());

		var hostHeader:String = __headers.exists("host") ? __headers.get("host") : null;
		var sName:String = hostHeader;
		var sPort:String = null;
		if (hostHeader != null) {
			// The port follows the last colon, and for an IPv6 literal only a
			// colon after the closing bracket: "[::1]:8080" split at its first
			// colon named the server "[".
			var close:Int = StringTools.startsWith(hostHeader, "[") ? hostHeader.indexOf("]") : -1;
			var i:Int = hostHeader.indexOf(":", close < 0 ? 0 : close);
			if (i > 0) {
				sName = hostHeader.substr(0, i);
				// Through IntParse: Std.parseInt took trailing junk, and a
				// number past an Int differently on every target.
				var p:Int = IntParse.decimal(hostHeader.substr(i + 1), 65535);
				if (p >= 0) {
					sPort = Std.string(p);
				}
			}
		}

		final phpReq:PHPRequest = {
			scriptFilename: absPhpPath,
			requestMethod: __method,
			requestUri: (__queryString != "" ? (__extractPathOnly() + "?" + __queryString) : __extractPathOnly()),
			scriptName: overrideScriptName != null ? overrideScriptName : __extractPathOnly(),
			queryString: __queryString,
			contentType: __headers.exists("content-type") ? __headers.get("content-type") : null,
			remoteAddr: __origin.remoteAddress,
			serverName: sName,
			serverPort: sPort,
			extraHeaders: __forwardedToPhp(__headers),
			body: body
		};

		// The tail of this method is the callback, so the runtime is not held
		// for the duration of a PHP script: other requests are read,
		// responses written and timers advanced while it runs, and one slow
		// page does not stall every other client on the runtime.
		var exchange = __php.execute(phpReq);

		exchange.then(function(phpRes:PHPResponse):Void {
			// The connection may have gone while PHP was thinking (a client
			// that gave up, or a drain() closing us down). __dispatchResponse
			// guards against a second response on one request, but writing
			// into a socket that has moved on to the next one would not be a
			// second response, it would be a stray one.
			if (__origin == null || !__origin.connected || __responded) {
				return;
			}

			var ctype:String = phpRes.headers.exists("content-type") ? phpRes.headers.get("content-type") : "text/html; charset=utf-8";

			// Everything the script said but the status and what the server
			// writes itself. Only Cache-Control, Location and Set-Cookie came
			// through, so ETag, Content-Disposition, WWW-Authenticate, Vary,
			// CORS and a script's own fields never reached the client.
			var out:Array<URLRequestHeader> = [];
			for (name => value in phpRes.headers) {
				if (PHP_UNRETURNED.indexOf(name) >= 0 || (__config.corsEnabled && StringTools.startsWith(name, "access-control-"))) {
					continue;
				}
				if (name == "set-cookie") {
					// An escape, not a line break between the quotes. A literal
					// one takes the file's line ending, so a CRLF checkout split
					// on "\r\n", never separated the cookies PHPExchange joins
					// with "\n", and sent them glued into one header.
					for (cookie in value.split("\n")) {
						var c:String = StringTools.trim(cookie);
						if (c != "") {
							out.push(new URLRequestHeader("Set-Cookie", c));
						}
					}
					continue;
				}
				out.push(new URLRequestHeader(__fieldCase(name), value));
			}

			var bodyBytes:ByteArray = phpRes.body;
			__dispatchResponseBytes(phpRes.status, __statusMessage(phpRes.status), out, ctype, bodyBytes, (__method == "HEAD" || headOnly));
		}, function(message:String):Void {
			if (__origin == null || !__origin.connected || __responded) {
				return;
			}

			// 504 against 502. A backend that answered badly and one that did
			// not answer are different faults with different fixes, and only
			// one of them still has something wedged on the other side. The
			// operator gets the detail; a client cannot be told which upstream
			// is stuck.
			//
			// Decided from the failure itself, not from its wording, so
			// rewording PHPTimeout cannot turn a gateway timeout into a bad
			// gateway.
			//
			// With a body unless the request was a HEAD, so the length an
			// answer states is the text it sends.
			var bodiless:Bool = __method == "HEAD" || headOnly;
			if (Std.isOfType(exchange.cause, PHPTimeout)) {
				Logger.error("PHP backend timed out: " + message, ["path" => __requestPath]);
				__dispatchResponse(504, "Gateway Timeout", null, "text/plain", "Gateway Timeout", bodiless);
				return;
			}

			// Refused before it reached the backend: the bridge already had
			// as many exchanges with it as it holds, and as many waiting. The
			// backend did nothing wrong, and the same request may well succeed
			// in a moment, which is what 503 says and 502 does not.
			if (Std.isOfType(exchange.cause, PHPBusy)) {
				Logger.warn(message, ["path" => __requestPath]);
				__dispatchResponse(503, "Service Unavailable", null, "text/plain", "Service Unavailable", bodiless);
				return;
			}

			Logger.error("PHP backend failed: " + message, ["path" => __requestPath]);
			__dispatchResponse(502, "Bad Gateway", null, "text/plain", "Bad Gateway", bodiless);
		});
	}

	@:noCompletion private inline function __extractPathOnly():String {
		return __requestPath;
	}

	/**
	 * Request fields a script is not given as `HTTP_*`: those about this
	 * connection rather than the request, the two CGI gives variables of their
	 * own, and `Proxy`, which a script would read as `HTTP_PROXY`, where
	 * HTTP client libraries look for a proxy to send everything through
	 * (httpoxy).
	 */
	@:noCompletion private static final PHP_UNFORWARDED:Array<String> = [
		"connection", "keep-alive", "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade", "http2-settings", "content-type",
		"content-length", "proxy"
	];

	/**
	 * Response fields a script's are not passed back for: the CGI status, the
	 * framing, and what the server writes on every response itself.
	 * `access-control-*` joins them when the server's own CORS is on.
	 */
	@:noCompletion private static final PHP_UNRETURNED:Array<String> = [
		"status", "content-type", "content-length", "transfer-encoding", "connection", "keep-alive", "proxy-connection", "te", "trailer",
		"upgrade", "date", "server", "x-content-type-options"
	];

	/**
	 * The request's fields for the bridge, which gives a script each as
	 * `HTTP_<NAME>`: all of them but those in `PHP_UNFORWARDED`, those
	 * `Connection` names as its own, and any whose name is not letters,
	 * digits and hyphens (`X_Forwarded_For` would reach a script as
	 * `HTTP_X_FORWARDED_FOR`, the variable a proxy's `X-Forwarded-For`
	 * becomes).
	 */
	@:noCompletion private static function __forwardedToPhp(fields:Map<String, String>):Map<String, String> {
		var hop:Array<String> = [];
		var connection:Null<String> = fields.get("connection");
		if (connection != null) {
			for (token in connection.split(",")) {
				hop.push(StringTools.trim(token).toLowerCase());
			}
		}

		var forwarded:Map<String, String> = new Map();
		for (name => value in fields) {
			if (value == null || !__isPlainFieldName(name) || PHP_UNFORWARDED.indexOf(name) >= 0 || hop.indexOf(name) >= 0) {
				continue;
			}
			forwarded.set(name, value);
		}
		return forwarded;
	}

	@:noCompletion private static function __isPlainFieldName(name:String):Bool {
		if (name.length == 0) {
			return false;
		}
		for (i in 0...name.length) {
			var c:Int = StringTools.fastCodeAt(name, i);
			if (!((c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || (c >= "0".code && c <= "9".code) || c == "-".code)) {
				return false;
			}
		}
		return true;
	}

	/** `content-disposition` as `Content-Disposition`. */
	@:noCompletion private static function __fieldCase(name:String):String {
		var parts:Array<String> = name.split("-");
		for (i in 0...parts.length) {
			var part:String = parts[i];
			if (part.length > 0) {
				parts[i] = part.charAt(0).toUpperCase() + part.substr(1);
			}
		}
		return parts.join("-");
	}

	@:noCompletion private inline function __statusMessage(code:Int):String {
		return switch (code) {
			case 200: "OK";
			case 201: "Created";
			case 204: "No Content";
			case 301: "Moved Permanently";
			case 302: "Found";
			case 304: "Not Modified";
			case 400: "Bad Request";
			case 401: "Unauthorized";
			case 403: "Forbidden";
			case 404: "Not Found";
			case 405: "Method Not Allowed";
			case 406: "Not Acceptable";
			case 415: "Unsupported Media Type";
			case 413: "Payload Too Large";
			case 416: "Range Not Satisfiable";
			case 417: "Expectation Failed";
			case 422: "Unprocessable Content";
			case 428: "Precondition Required";
			case 429: "Too Many Requests";
			case 431: "Request Header Fields Too Large";
			case 500: "Internal Server Error";
			case 501: "Not Implemented";
			case 502: "Bad Gateway";
			case 503: "Service Unavailable";
			case 504: "Gateway Timeout";
			case 505: "HTTP Version Not Supported";
			// A status with no phrase of its own gets one for its class rather
			// than "OK": a middleware raising 503 through next(503) would
			// otherwise put "HTTP/1.1 503 OK" on the wire, a status line that
			// contradicts itself and reads as success to anything matching on
			// the phrase rather than the code. HTTP/1.1 allows the phrase to be
			// anything, including empty; it does not allow it to be a lie.
			default: __statusClass(code);
		}
	}

	@:noCompletion private inline function __statusClass(code:Int):String {
		return if (code >= 100 && code < 200) {
			"Informational";
		} else if (code < 300) {
			"Success";
		} else if (code < 400) {
			"Redirection";
		} else if (code < 500) {
			"Client Error";
		} else if (code < 600) {
			"Server Error";
		} else {
			"Unknown Status";
		}
	}

	/**
	 * Reads how the body is framed into `__bodyIsChunked` and `__expectBody`,
	 * and answers a request whose framing cannot be trusted: nothing after
	 * this reads the framing headers again.
	 *
	 * @return Whether the request may go on; false once it has been answered.
	 */
	@:noCompletion private function __readFraming():Bool {
		var transferEncoding:String = __headers.exists("transfer-encoding") ? __headers.get("transfer-encoding") : null;

		// RFC 7230 3.3.3: a message with both Transfer-Encoding and Content-Length is
		// ambiguous and a vector for request smuggling. Reject it outright.
		if (HttpSyntax.hasConflictingFraming(transferEncoding != null, __headers.exists("content-length"))) {
			__sendErrorResponse(400, "Bad Request");
			return false;
		}

		var chunked:Bool = false;
		if (transferEncoding != null) {
			var encodings = transferEncoding.toLowerCase().split(",");
			if (encodings.length == 0 || StringTools.trim(encodings[encodings.length - 1]) != "chunked") {
				__sendError(501, "Not Implemented", "Transfer-Encoding not supported");
				return false;
			}
			chunked = true;
		}

		var contentLength:Int = 0;
		if (!chunked) {
			var contentLengthHeader:String = __headers.exists("content-length") ? __headers.get("content-length") : null;
			if (contentLengthHeader != null) {
				contentLength = __parseContentLength(contentLengthHeader);
				if (contentLength < 0) {
					// A length past what an Int holds is still a length: too big,
					// not malformed, which __beginRequestBodyRead says.
					if (!HttpSyntax.isLengthPastInt(contentLengthHeader)) {
						__sendErrorResponse(400, "Bad Request");
						return false;
					}
					__lengthPastInt = true;
					contentLength = 0;
				}
			}
		}

		__bodyIsChunked = chunked;
		__expectBody = contentLength;
		return true;
	}

	@:noCompletion private function __beginRequestBodyRead(onComplete:Void->Void):Bool {
		var chunked:Bool = __bodyIsChunked;
		var contentLength:Int = __expectBody;

		// Too big is not malformed: 413, and before a byte of the body is
		// read.
		if (__lengthPastInt || contentLength > __config.maxRequestBodySize) {
			__sendErrorResponse(413, "Payload Too Large");
			return true;
		}

		// The interim 100 goes out whatever the length.
		if (!__admitExpectation(true)) {
			return true;
		}

		if (__bodyReader != null) {
			__beginBodyStream(chunked || contentLength > 0);
			return true;
		}

		if (!chunked && contentLength == 0) {
			return false;
		}

		// Made here, for a body that is coming; a request without one makes
		// none (see requestBody).
		__requestBody = new ByteArray();
		__requestBody.endian = __incomingBuffer.endian;
		__bodyBuf = __requestBody;
		__bodyComplete = onComplete;
		__bodyIsChunked = chunked;
		__chunkBytesRemaining = -1;
		__expectBody = chunked ? 0 : contentLength;
		__awaitingBody = true;

		if (__readRequestBodyFromBuffer()) {
			__finishRequestBody();
		}

		return true;
	}

	@:noCompletion private function __readBodyFromBuffer():Void {
		if (__bodyBuf == null || __expectBody <= 0) {
			__awaitingBody = false;
			return;
		}
		var avail:UInt = __incomingBuffer.length - __incomingBuffer.position;
		var need:UInt = __expectBody - __bodyBuf.length;
		var take:UInt = (avail < need) ? avail : need;
		if (take > 0) {
			// As far as there is room: what is left waits in the buffer, the
			// connection's reading stopped until room is given.
			take = __bodyRoom(take);
		}
		if (take > 0) {
			// Grown as it arrives, by half again, but never past the length
			// the request declared (grown by writing, a 4,096-byte body would
			// be held in 6,177). Room is made only for what has come, so a
			// declared length alone allocates nothing.
			var body:ByteArrayData = __bodyBuf;
			var needed:Int = body.length + (take : Int);
			if (needed > @:privateAccess body.__length) {
				var grown:Int = needed + (needed >> 1);
				body.__reserve(grown < __expectBody ? grown : __expectBody);
			}
			__bodyBuf.writeBytes(__incomingBuffer, __incomingBuffer.position, take);
			__incomingBuffer.position += take;
		}
		__awaitingBody = (__bodyBuf.length < __expectBody);
	}

	@:noCompletion private function __readRequestBodyFromBuffer():Bool {
		if (__bodyIsChunked) {
			return __readChunkedBodyFromBuffer();
		}

		__readBodyFromBuffer();
		return !__awaitingBody;
	}

	/**
	 * Reads what has arrived of a chunked body into `__bodyBuf`, and says
	 * whether it has all arrived. A chunk's data is taken as it arrives, as
	 * `__pumpChunked` takes it, rather than once the whole chunk is here: a
	 * chunk may be as large as the body, which would then be held twice, once
	 * in the connection's buffer, uncounted.
	 */
	@:noCompletion private function __readChunkedBodyFromBuffer():Bool {
		var buffer:ByteArray = __incomingBuffer;
		while (true) {
			switch (__chunkBytesRemaining) {
				case -1:
					var sizeLine:String = __readLine(buffer);
					if (sizeLine == null) {
						return false;
					}

					var semi:Int = sizeLine.indexOf(";");
					if (semi >= 0) {
						sizeLine = sizeLine.substr(0, semi);
					}

					// Hex digits only, leading zeros allowed, and nothing past the
					// bound, answered the same on every target. Std.parseInt gives
					// four answers past seven digits (-1 on eval and cpp, a throw on
					// the jvm, and on Node a number too large for an Int, which would
					// expect a four gigabyte chunk for 0xFFFFFFFF). The bound is far
					// above any body this server holds.
					var parsed:Int = IntParse.hex(StringTools.trim(sizeLine), MAX_CHUNK_SIZE);
					if (parsed < 0) {
						__sendErrorResponse(400, "Bad Request");
						return false;
					}

					// A chunk that would take the body past its limit is refused on
					// its size line, rather than once it has been read.
					if (HttpSyntax.passes(__bodyBuf.length, parsed, __config.maxRequestBodySize)) {
						__sendErrorResponse(413, "Payload Too Large");
						return false;
					}
					__chunkBytesRemaining = parsed == 0 ? CHUNK_TRAILERS : parsed;

				case CHUNK_TAIL:
					if (buffer.length - buffer.position < 2) {
						return false;
					}
					var cr:Int = buffer.readByte();
					var lf:Int = buffer.readByte();
					if (cr != 13 || lf != 10) {
						__sendErrorResponse(400, "Bad Request");
						return false;
					}
					__chunkBytesRemaining = -1;

				case CHUNK_TRAILERS:
					var trailer:String = __readLine(buffer);
					if (trailer == null) {
						return false;
					}
					if (StringTools.trim(trailer).length == 0) {
						__chunkBytesRemaining = -1;
						return true;
					}

				default:
					var waiting:Int = buffer.length - buffer.position;
					var take:Int = waiting < __chunkBytesRemaining ? waiting : __chunkBytesRemaining;
					if (take > 0) {
						take = __bodyRoom(take);
					}
					if (take <= 0) {
						return false;
					}
					__bodyBuf.writeBytes(buffer, buffer.position, take);
					buffer.position += take;
					__chunkBytesRemaining -= take;
					if (__chunkBytesRemaining == 0) {
						__chunkBytesRemaining = CHUNK_TAIL;
					}
			}
		}
	}

	/**
	 * Undoes the request's content codings, never past the ceiling the body
	 * is held to on the wire. Answers the request and returns false when that
	 * cannot be done.
	 *
	 * The ceiling is the point. The wire limit counts compressed bytes and
	 * compression ratios have none, so a 32 KB gzip body became 32 MB at the
	 * route; a decoder given a ceiling stops at it and never takes the rest.
	 *
	 * Refused with 413 when the body grows past the ceiling, and with 400
	 * when it is not what its coding says: every codec throws a RangeError
	 * for the one and an IOError for the other. A `deflate` body is read as
	 * zlib, or as raw DEFLATE when it has no zlib header.
	 */
	@:noCompletion private function __decodeRequestBody():Bool {
		if (__requestBody == null || __requestBody.length == 0 || __requestContentEncodings == null || __requestContentEncodings.length == 0) {
			return true;
		}

		var sent:Int = __requestBody.length;
		try {
			for (i in 0...__requestContentEncodings.length) {
				var algorithm = __requestContentEncodings[__requestContentEncodings.length - 1 - i];
				__requestBody.uncompress(HTTPContentCoding.codecFor(algorithm, __requestBody), __config.maxRequestBodySize);
			}
			// What it grew by is held as well, whatever room there is: it is
			// held already.
			if (__requestBody.length > sent) {
				__chargeBody(__requestBody.length - sent);
			}
		} catch (_:crossbyte.errors.RangeError) {
			// Grew past the ceiling: every codec says so with a RangeError.
			__sendErrorResponse(413, "Payload Too Large");
			return false;
		} catch (_:Dynamic) {
			// Not what its coding says it is.
			__sendErrorResponse(400, "Malformed request body");
			return false;
		}

		return true;
	}

	@:noCompletion private function __finishRequestBody():Void {
		if (!__decodeRequestBody()) {
			return;
		}

		var onComplete = __bodyComplete;
		__bodyBuf = null;
		__expectBody = 0;
		__awaitingBody = false;
		__bodyComplete = null;
		__bodyIsChunked = false;
		__chunkBytesRemaining = -1;

		if (onComplete != null) {
			onComplete();
		}
	}

	/** The count `HTTPServerConfig.maxRequestBodyMemory` keeps, shared by every connection of the configuration. */
	@:noCompletion private inline function __bodyMemory():crossbyte._internal.http.RequestBodyMemory {
		return @:privateAccess __config.__bodyMemory;
	}

	/**
	 * Room for up to `want` more bytes of a body held whole, from room given
	 * before and then from `maxRequestBodyMemory`, and how much there was.
	 * Less than `want` stops the connection's reading until more is given
	 * (`__starveBody`).
	 */
	@:noCompletion private function __bodyRoom(want:Int):Int {
		var given:Int = __bodyCredit < want ? __bodyCredit : want;
		__bodyCredit -= given;
		if (given < want && !__bodyStarved) {
			var taken:Int = __bodyMemory().take(want - given, __roomWaiter());
			__noteBodyCharge(taken);
			given += taken;
			if (given < want) {
				__starveBody();
			}
		}
		return given;
	}

	/** Counts `bytes` this request holds whatever room there is, until it ends. */
	@:noCompletion private function __chargeBody(bytes:Int):Void {
		if (bytes > 0) {
			__bodyMemory().charge(bytes);
			__noteBodyCharge(bytes);
		}
	}

	/** Takes over `bytes` counted for this request before it reached it: an HTTP/2 body, counted as it was handed over. */
	@:noCompletion private function __adoptBodyCharge(bytes:Int):Void {
		__noteBodyCharge(bytes);
	}

	@:noCompletion private function __noteBodyCharge(bytes:Int):Void {
		if (bytes <= 0) {
			return;
		}
		var was:Int = __bodyCharge;
		__bodyCharge += bytes;
		if (was == 0 && __onBodyCharged != null) {
			__onBodyCharged(this, true);
		}
	}

	@:noCompletion private function __roomWaiter():crossbyte._internal.http.RequestBodyMemory.BodyRoomWaiter {
		var waiter = __bodyWaiter;
		if (waiter == null) {
			var runtime:Null<crossbyte.core.CrossByte> = #if nodejs @:privateAccess __origin.__nodeRuntime #else @:privateAccess __origin.__cbInstance #end;
			waiter = __bodyWaiter = new crossbyte._internal.http.RequestBodyMemory.BodyRoomWaiter(runtime, __onBodyRoom);
		}
		return waiter;
	}

	/**
	 * Waits for room for the body: the connection stops reading, so what its
	 * client sends waits in the kernel, and the client is held back by TCP's
	 * window. `requestIdleTimeout` stops while it waits, the silence being
	 * the server's; `requestTimeout` does not, and passing while it waits is
	 * answered `503` (`__refuseForRoom`).
	 */
	@:noCompletion private function __starveBody():Void {
		if (__bodyStarved) {
			return;
		}
		__bodyStarved = true;
		__writer.holdRequestBody(true);
	}

	/** Room was given to this connection, on its runtime: reading goes on, and what waited in its buffer is taken. */
	@:noCompletion private function __onBodyRoom():Void {
		var waiter = __bodyWaiter;
		if (waiter == null) {
			return;
		}
		var given:Int = __bodyMemory().collect(waiter);
		if (!__bodyStarved || !__origin.connected) {
			// Its request ended while the room was on its way.
			__bodyMemory().release(given);
			return;
		}
		if (given <= 0) {
			// Told twice for one gift, the first having taken it.
			return;
		}
		__noteBodyCharge(given);
		__bodyCredit += given;
		__bodyStarved = false;
		__heardAt = haxe.Timer.stamp();
		if (__continueOwed) {
			__continueOwed = false;
			__writer.writeContinue();
			__writer.flush();
		}
		__writer.holdRequestBody(false);
		if (!__awaitingBody || __bodyBuf == null) {
			return;
		}
		try {
			if (__readRequestBodyFromBuffer()) {
				__finishRequestBody();
			}
		} catch (error:Dynamic) {
			Logger.error("Error reading data: " + error);
			__sendErrorResponse(500, "Internal Server Error");
		}
	}

	/**
	 * Answers a request whose `requestTimeout` passed while it waited for
	 * room: `503` with `Retry-After`, since the wait was the server's and not
	 * its client's, and the connection closed after it, lingering for a client
	 * still sending.
	 */
	@:noCompletion private function __refuseForRoom():Void {
		var refusals:Null<crossbyte.metrics.Counter> = __bodyMemory().refusals;
		if (refusals != null) {
			refusals.inc();
		}
		__releaseBodyMemory();
		__bodyCutShort = true;
		__closeAfterResponse = true;
		__sendError(503, "Service Unavailable", "Service Unavailable", [new URLRequestHeader("Retry-After", "1")]);
	}

	/**
	 * Under HTTP/1.1, with `maxRequestBodyMemory` set, whether a `100
	 * Continue` may go now: room is asked for the first of the body it
	 * invites, and with none the `100` is held until some is given
	 * (`__onBodyRoom`), the connection's reading stopped meanwhile.
	 */
	@:noCompletion private function __roomForContinue():Bool {
		// Not for a body read as it arrives, which the server does not hold.
		if (__writer.ownsConnection || __bodyReader != null || !__bodyMemory().active || (!__bodyIsChunked && __expectBody <= 0)) {
			return true;
		}
		var want:Int = __bodyIsChunked || __expectBody > CONTINUE_ROOM ? CONTINUE_ROOM : __expectBody;
		var taken:Int = __bodyMemory().take(want, __roomWaiter());
		__noteBodyCharge(taken);
		__bodyCredit += taken;
		if (taken < want) {
			__starveBody();
		}
		if (taken > 0) {
			return true;
		}
		__continueOwed = true;
		return false;
	}

	/**
	 * Gives back all this request holds of `maxRequestBodyMemory`, and stops
	 * waiting for more: it has been answered, refused, or its connection has
	 * gone.
	 */
	@:noCompletion private function __releaseBodyMemory():Void {
		// Asked under the count's lock, whatever this side last saw: room may
		// be on its way to it from another runtime.
		if (__bodyWaiter != null) {
			__bodyMemory().cancel(__bodyWaiter);
		}
		if (__bodyStarved) {
			__bodyStarved = false;
			if (__origin.connected && !__bodyHolding) {
				__writer.holdRequestBody(false);
			}
		}
		__continueOwed = false;
		__bodyCredit = 0;
		var held:Int = __bodyCharge + __pausedCharge;
		__pausedCharge = 0;
		if (held > 0) {
			__bodyMemory().release(held);
		}
		if (__bodyCharge > 0) {
			__bodyCharge = 0;
			if (__onBodyCharged != null) {
				__onBodyCharged(this, false);
			}
		}
	}

	/**
	 * `^https?://` case-insensitively, without building an EReg.
	 *
	 * A regex literal written inside a function is constructed every time
	 * that function runs, and on cpp constructing one compiles the pattern:
	 * about 126us a call, measured, against a request this server otherwise
	 * answers in roughly 265us. Run on every request, that would spend half
	 * the time answering on rebuilding a seven character pattern.
	 *
	 * Hand-written rather than hoisted to a static, because an EReg carries
	 * the results of its last match and two runtimes share no more than
	 * they must.
	 */
	@:noCompletion private static function __hasAbsoluteScheme(target:String):Bool {
		var length:Int = target.length;

		// "http://" is the shortest this can be, which also makes the four
		// reads below safe without checking each one.
		if (length < 7) {
			return false;
		}

		if (__lowerCode(target.charCodeAt(0)) != "h".code
			|| __lowerCode(target.charCodeAt(1)) != "t".code
			|| __lowerCode(target.charCodeAt(2)) != "t".code
			|| __lowerCode(target.charCodeAt(3)) != "p".code) {
			return false;
		}

		var at:Int = __lowerCode(target.charCodeAt(4)) == "s".code ? 5 : 4;
		if (at + 3 > length) {
			return false;
		}

		return target.charCodeAt(at) == ":".code
			&& target.charCodeAt(at + 1) == "/".code
			&& target.charCodeAt(at + 2) == "/".code;
	}

	@:noCompletion private static inline function __lowerCode(code:Null<Int>):Int {
		var c:Int = code == null ? -1 : code;
		return (c >= "A".code && c <= "Z".code) ? c + 32 : c;
	}

	/**
	 * Reads a `Content-Length` field, or answers `-1` when it is not one.
	 *
	 * Repeated values, folded into a list by the header parser, must agree;
	 * RFC 9112 6.3 lets a recipient accept `5, 5` and requires it to refuse
	 * `5, 6`.
	 *
	 * Through `IntParse` rather than `Std.parseInt`, which would make this a
	 * smuggling vector: on Linux and macOS native `Std.parseInt` is `strtol`
	 * cast to an `int`, so 4294967296 reads as 0 and 4294967396 as 100. At
	 * 0 the server would read no body and parse the body as the next
	 * request, so a request carried inside another would reach the
	 * application unseen by whatever inspected the outer one (the reason a
	 * request with both framings is refused). On the jvm the same field
	 * throws. A value too large for an `Int` answers `-1` here too, and
	 * `HttpSyntax.isLengthPastInt` says whether it was a length all the same,
	 * which is `413`, or not one at all, which is `400`.
	 */
	@:noCompletion private static function __parseContentLength(header:String):Int {
		if (header == null) {
			return -1;
		}

		// One value, as nearly every request sends: read as it is, rather than
		// split into an array of one.
		if (header.indexOf(",") < 0) {
			var single:Int = IntParse.decimal(StringTools.trim(header));
			return single < 0 ? -1 : single;
		}

		var parsed:Int = -1;
		for (raw in header.split(",")) {
			var value:Int = IntParse.decimal(StringTools.trim(raw));
			if (value < 0 || (parsed >= 0 && parsed != value)) {
				return -1;
			}
			parsed = value;
		}

		return parsed;
	}

	@:noCompletion private function __handlePost(filePath:String):Void {
		var file:File = new File(filePath);
		if (__rewrittenByFile(file, filePath)) {
			__sendNotFound();
			return;
		}

		// The same answer a GET for it gets, before anything says whether it
		// is there or what it is.
		if (__keptBack(file.nativePath)) {
			__sendForbidden();
			return;
		}

		if (!file.exists) {
			__sendNotFound();
			return;
		}

		if (file.isDirectory) {
			var indexFile:String = __findIndexFile(file);
			if (indexFile != null) {
				__handlePost(indexFile);
			} else {
				__sendNotFound();
			}
			return;
		}

		if (__php == null || !__isPhp(file.nativePath)) {
			__sendMethodNotAllowed();
			return;
		}

		__servePhp(file.nativePath, false, requestBody);
	}

	/**
	 * The `Access-Control-Allow-Origin` to answer with, or null for none.
	 *
	 * `*` is answered as `*` and never by echoing the request's `Origin`:
	 * with credentials allowed the echo would grant every site what a
	 * signed-in user can read. `validate` refuses that pairing; answering
	 * `*` here keeps it harmless for a configuration changed after the
	 * server started, since a browser will not pair `*` with credentials.
	 */
	@:noCompletion private inline function __computeAllowOrigin():Null<String> {
		if (__config.corsAllowedOrigins.indexOf("*") != -1) {
			return "*";
		}

		var origin:String = __headers.exists("origin") ? __headers.get("origin") : null;
		if (origin != null && __config.corsAllowedOrigins.indexOf(origin) != -1) {
			return origin;
		}
		return null;
	}

	/**
	 * Reads an IMF-fixdate, `Sun, 06 Nov 1994 08:49:37 GMT`, as milliseconds
	 * since 1970, or answers null.
	 *
	 * The format is fixed width, so it is read by position rather than by a
	 * regular expression, which as a literal would be compiled each time the
	 * function runs: on every conditional request, which is what a browser
	 * revalidating its cache sends for every asset.
	 *
	 * The time is worked out by arithmetic, in UTC as the date is written,
	 * not through a local `Date`: neko keeps a `Date`'s time in 32 bits, so a
	 * validator past January 2038 would come back as a date long gone there,
	 * and the revalidation it asks for would be answered with the whole file.
	 */
	@:noCompletion private static function __parseHttpDate(s:String):Null<Float> {
		var t:String = StringTools.trim(s);
		if (t.length != 29 || t.charCodeAt(3) != ",".code || t.charCodeAt(4) != " ".code || t.charCodeAt(7) != " ".code || t.charCodeAt(11) != " ".code
			|| t.charCodeAt(16) != " ".code || t.charCodeAt(19) != ":".code || t.charCodeAt(22) != ":".code || t.substr(25) != " GMT") {
			return null;
		}

		var day:Int = IntParse.decimal(t.substr(5, 2));
		var mon = switch (t.substr(8, 3)) {
			case "Jan": 0;
			case "Feb": 1;
			case "Mar": 2;
			case "Apr": 3;
			case "May": 4;
			case "Jun": 5;
			case "Jul": 6;
			case "Aug": 7;
			case "Sep": 8;
			case "Oct": 9;
			case "Nov": 10;
			case "Dec": 11;
			default: -1;
		}

		if (mon < 0) {
			return null;
		}

		var year:Int = IntParse.decimal(t.substr(12, 4));
		var hh:Int = IntParse.decimal(t.substr(17, 2));
		var mm:Int = IntParse.decimal(t.substr(20, 2));
		var ss:Int = IntParse.decimal(t.substr(23, 2));
		// Second 60 is a leap second, which the format allows.
		if (year < 0 || day < 1 || day > 31 || hh < 0 || hh > 23 || mm < 0 || mm > 59 || ss < 0 || ss > 60) {
			return null;
		}

		// Howard Hinnant's days_from_civil, the inverse of the one in
		// __toHttpDate. Floats past the day count: seconds since 1970 leave
		// neko's 31-bit Int in 2004 and everyone's in 2038.
		var month:Int = mon + 1;
		var y:Int = month <= 2 ? year - 1 : year;
		var era:Int = Std.int((y >= 0 ? y : y - 399) / 400);
		var yearOfEra:Int = y - era * 400;
		var dayOfYear:Int = Std.int((153 * (month > 2 ? month - 3 : month + 9) + 2) / 5) + day - 1;
		var dayOfEra:Int = yearOfEra * 365 + Std.int(yearOfEra / 4) - Std.int(yearOfEra / 100) + dayOfYear;
		var days:Float = era * 146097.0 + dayOfEra - 719468;
		return ((days * 24 + hh) * 60 + mm) * 60000.0 + ss * 1000.0;
	}

	@:noCompletion private inline function __sanitizeHeaderValue(v:String):String {
		return HttpSyntax.sanitizeHeaderValue(v);
	}

	@:noCompletion private inline function __sanitizeHeaderName(n:String):String {
		return HttpSyntax.sanitizeHeaderName(n);
	}

	/**
	 * Whether this status forbids a `Content-Length`.
	 *
	 * RFC 7230 3.3.2: a server must not send one on a 1xx or a 204. Such a
	 * response carries no body by definition, and 3.3.3 has the client end it
	 * at the blank line after the headers whatever the headers say, so
	 * omitting it is not merely allowed under keep-alive, it matches the
	 * framing rule the client already applies. 304 is here on the same
	 * reasoning: `Content-Length: 0` there asserts a zero-length
	 * representation rather than describing the one the client already holds.
	 */
	@:noCompletion private inline function __statusOmitsBody(statusCode:Int):Bool {
		return statusCode == 204 || statusCode == 304 || (statusCode >= 100 && statusCode < 200);
	}


	@:noCompletion private inline function __appendHeader(buf:String, name:String, value:String):String {
		var safeName:String = __sanitizeHeaderName(name);
		if (safeName.length == 0) {
			return buf;
		}
		return buf + safeName + ": " + __sanitizeHeaderValue(value) + "\r\n";
	}
}

/** Sends what calls handed over from another thread held, as the runtime's pass ends. */
private final class HandedFlush implements crossbyte.core._internal.PassFlush {
	private final handler:HTTPRequestHandler;

	public function new(handler:HTTPRequestHandler) {
		this.handler = handler;
	}

	public function __flushPass():Void {
		@:privateAccess handler.__passFlushQueued = false;
		@:privateAccess handler.__flushHeldStream();
	}
}

/** A satisfiable byte range of a file: its first and last bytes. */
private final class ByteRange {
	// Vars, so a structure of the two still reads one (the tests do).
	public var start:Int;
	public var end:Int;

	public function new(start:Int, end:Int) {
		this.start = start;
		this.end = end;
	}
}

/** A document root and its normal form for the containment check. */
private final class ContainedRoot {
	public final root:String;
	public final normalized:String;

	public function new(root:String, normalized:String) {
		this.root = root;
		this.normalized = normalized;
	}
}

/**
	What a response may be encoded with: a coding, none, or none acceptable
	(answered `406`). Made once each and shared, rather than an object per
	decision.
**/
private final class EncodingChoice {
	public static final NONE:EncodingChoice = new EncodingChoice(null, false);
	public static final REJECT:EncodingChoice = new EncodingChoice(null, true);

	public final encoding:Null<CompressionAlgorithm>;
	public final reject:Bool;

	public function new(encoding:Null<CompressionAlgorithm>, reject:Bool) {
		this.encoding = encoding;
		this.reject = reject;
	}
}

/** A coding this server writes, and the choice of it. */
private final class CodingOption {
	static final GZIP:CodingOption = new CodingOption(CompressionAlgorithm.GZIP);
	static final DEFLATE:CodingOption = new CodingOption(CompressionAlgorithm.ZLIB);
	static final BR:CodingOption = new CodingOption(CompressionAlgorithm.BROTLI);
	static final LZ4:CodingOption = new CodingOption(CompressionAlgorithm.LZ4);

	/** What a body written as it goes may be: flushed a chunk at a time. */
	public static final STREAMED:Array<CodingOption> = [GZIP, DEFLATE];

	/** For a body kept once encoded, or with native Brotli: the smallest first. */
	public static final BROTLI_FIRST:Array<CodingOption> = [BR, GZIP, DEFLATE, LZ4];

	/** For a body encoded once and sent: the fastest first. */
	public static final GZIP_FIRST:Array<CodingOption> = [GZIP, DEFLATE, BR, LZ4];

	public final algorithm:CompressionAlgorithm;
	public final choice:EncodingChoice;

	function new(algorithm:CompressionAlgorithm) {
		this.algorithm = algorithm;
		this.choice = new EncodingChoice(algorithm, false);
	}
}

/**
	An `Accept-Encoding` value, read: the `q` of each coding this server
	knows, `-1` where it is not named.
**/
private final class AcceptedCodings {
	public var gzip:Float = -1;
	public var deflate:Float = -1;
	public var br:Float = -1;
	public var lz4:Float = -1;
	public var identity:Float = -1;
	public var any:Float = -1;

	/** Whether any `identity` token said `q=0`. */
	public var identityRefused:Bool = false;

	function new() {}

	/** The `q` named for `algorithm`, or `-1`. */
	public function of(algorithm:CompressionAlgorithm):Float {
		return switch (algorithm) {
			case CompressionAlgorithm.GZIP: gzip;
			case CompressionAlgorithm.ZLIB: deflate;
			case CompressionAlgorithm.BROTLI: br;
			case CompressionAlgorithm.LZ4: lz4;
			default: -1;
		}
	}

	/**
		Reads `header`. Each token's coding is lowercased and its `q` read from
		its parameters (anything not a number from 0 to 1 is 0); a coding named
		twice takes its last `q`.
	**/
	public static function read(header:String):Null<AcceptedCodings> {
		if (StringTools.trim(header) == "") {
			return null;
		}
		var read:AcceptedCodings = new AcceptedCodings();
		for (raw in header.split(",")) {
			var token:String = StringTools.trim(raw);
			if (token == "") {
				continue;
			}

			var q:Float = 1.0;
			var parts = token.split(";");
			token = StringTools.trim(parts[0]);
			if (parts.length > 1) {
				for (i in 1...parts.length) {
					var param = StringTools.trim(parts[i]).toLowerCase();
					if (StringTools.startsWith(param, "q=")) {
						var parsed = Std.parseFloat(StringTools.trim(param.substring(2)));
						q = (parsed != parsed || parsed < 0 || parsed > 1) ? 0 : parsed;
						break;
					}
				}
			}

			switch (token.toLowerCase()) {
				case HTTPContentCoding.GZIP:
					read.gzip = q;
				case HTTPContentCoding.DEFLATE:
					read.deflate = q;
				case HTTPContentCoding.BR:
					read.br = q;
				case HTTPContentCoding.LZ4:
					read.lz4 = q;
				case HTTPContentCoding.IDENTITY:
					read.identity = q;
					if (q <= 0) {
						read.identityRefused = true;
					}
				case AcceptEncoding.DEFAULT:
					read.any = q;
				default:
			}
		}
		return read;
	}
}
#end
