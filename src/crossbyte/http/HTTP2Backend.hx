package crossbyte.http;

// Not built for JavaScript. This drives HTTP/2 framing over a raw socket, and
// neither a browser nor Node exposes one through `FlexSocket`; a page reaches
// HTTP/2 through fetch, which negotiates it below the API surface.
#if !js
import crossbyte._internal.http.FramedBackend;
import crossbyte._internal.http.Http;
import crossbyte._internal.http.h2.H2ClientSession;
import crossbyte._internal.http.h2.H2Connection;
import crossbyte._internal.http.h2.H2ConnectionPool;
import crossbyte._internal.http.h2.H2ConnectionError;
import crossbyte._internal.http.h2.H2ErrorCode;
import crossbyte._internal.http.h2.H2Stream;
import crossbyte._internal.http.h2.H2StreamError;
import crossbyte._internal.socket.FlexSocket;

/**
 * An HTTP/2 backend for `HTTPBackendRegistry`.
 *
 * Registered on first use: the registry resolves HTTP/2 to this backend the
 * first time a request asks for it, unless
 * `HTTPBackendRegistry.autoRegisterBundled` was turned off before then.
 * Register one yourself only in that case, or to give it settings of its
 * own; a backend registered later takes precedence over the bundled one:
 *
 * ```haxe
 * HTTPBackendRegistry.register(new HTTP2Backend());
 * ```
 *
 * A build that never asks for HTTP/2 and should not link the framing layer
 * is compiled with `-D crossbyte_no_http2`; see `autoRegisterBundled`.
 *
 * `http://` uses prior-knowledge h2c: the client opens with the connection
 * preface and assumes the server speaks HTTP/2. That is the only cleartext
 * mode left (RFC 9113 §3.1 retired the `Upgrade: h2c` handshake), and it
 * means a server that does *not* speak HTTP/2 fails rather than negotiating
 * down, which is why the version has to be asked for explicitly.
 *
 * `https://` negotiates `h2` through ALPN and fails if the server declines,
 * for the same reason. ALPN needs native TLS support, so this path works
 * wherever `FlexSocket.alpnSupported` is true and errors where it is not,
 * rather than silently sending HTTP/2 framing into an HTTP/1.1 server.
 *
 * Connections are pooled by origin and shared, so concurrent requests to the
 * same host travel as concurrent streams over one connection rather than
 * opening one each. That is the point of HTTP/2, and it also means the second
 * request to a host skips the handshakes and starts with a warm HPACK table.
 *
 * Cancelling through the request's `cancelToken` resets its stream and
 * leaves the connection to the other requests on it. A request cancelled
 * before the end of its response reports `"Request cancelled"` and never
 * completes, however much of the response then arrives; one whose response
 * had already ended when the cancel came completes as usual.
 *
 * Redirects are followed as the HTTP/1.1 client follows them, through the
 * same code: the request's `maxRedirects` at most, a relative `Location`
 * resolved against the request's URL, a 301, 302 or 303 turned into a
 * bodiless GET, `https` to `http` only with `followInsecureRedirects`, and
 * the caller's `Authorization`, `Proxy-Authorization` and `Cookie` dropped
 * once a hop leaves the origin the request started at. A hop to an origin
 * already connected to rides that connection.
 *
 * The request's `readTimeout` is an idle limit on its stream, as it is on
 * the HTTP/1.1 client's socket: the longest the response may go with
 * nothing arriving for it. `0` or less is none, as it is there. Its
 * `responseHeaderTimeout` is a deadline on each hop's response head, counted
 * from the request
 * being sent, and its `maxBodySize` and `maxResponseHeaderSize` hold the
 * response as they hold it over HTTP/1.1: the header section counted as
 * HPACK counts it, and never past the 64 KB a connection tells the server
 * it takes, since the connection, and that setting, are shared.
 *
 * A host's name is looked up through the resolver's threads, as the
 * HTTP/1.1 client's is: within the request's idle timeout, and a cancel
 * ends the wait.
 */
class HTTP2Backend extends FramedBackend {
	/**
	 * Whether this target can carry an HTTP/2 request at all: true on every
	 * target this class is built for, which is every one but JavaScript.
	 *
	 * eval included, since its socket errors can be caught.
	 *
	 * The framing and HPACK layers run everywhere, the browser included.
	 * This is about driving a socket with them.
	 */
	public static var isSupported(default, null):Bool = true;

	/**
		The settings this client advertises, sent at the head of every
		connection it makes from then on. Unless given, the protocol's
		defaults with `enablePush` false and `maxHeaderListSize` 64 KiB.
		Push is refused whatever these say (nothing here takes a pushed
		stream), and a connection's HPACK encoder holds no more than the
		protocol's default 4 KB, whatever table the server offers.
	**/
	public var settings:HTTP2Settings;

	public function new(?settings:HTTP2Settings) {
		super("HTTP/2");
		this.settings = settings != null ? settings : __defaultSettings();
	}

	public function supports(version:HTTPVersion):Bool {
		return version == HTTPVersion.HTTP_2;
	}

	private function __exchange(context:HTTPRequestContext, request:FramedRequest):Null<FramedResponse> {
		var origin:String = request.origin;
		var tls:Null<HTTPTLSOptions> = request.tls;

		if (request.secure && !FlexSocket.alpnSupported) {
			context.onError("HTTP/2 over TLS needs ALPN, which this target does not support");
			return null;
		}

		var session:H2ClientSession = null;
		try {
			// 0, for 0 or less, is none: see Http.__seconds.
			var timeout:Float = Http.__seconds(context.readTimeout);

			// Sent once more, on whatever session the pool hands over next,
			// when the first refuses the stream before anything goes out: it
			// was retired as idle a moment after being handed over, or its
			// peer has said GOAWAY. REFUSED_STREAM promises the request was
			// not processed (RFC 9113, 8.7), so sending it again is safe. The
			// session is retired, not discarded, so the other requests still
			// in flight on it carry on.
			var stream:H2Stream = null;
			var refused:Int = 0;
			while (stream == null) {
				session = H2ConnectionPool.acquire(origin, () -> __open(origin, request.host, request.port, request.secure, context, tls), timeout,
					context.cancelToken, tls);
				try {
					// The request's limit on a body, and its deadline on the
					// head, as the HTTP/1.1 client holds them.
					stream = session.execute(request.method, request.secure ? "https" : "http", request.authority, request.path, request.fields,
						request.body, timeout, context.cancelToken, context.maxBodySize, Http.__seconds(context.responseHeaderTimeout));
				} catch (e:H2ConnectionError) {
					if (e.code == H2ErrorCode.CANCEL && __cancelled(context)) {
						// Cancelled as it was about to start: refused before
						// the session was touched, which stays for the rest.
						context.onError("Request cancelled");
						return null;
					}
					if (e.code != H2ErrorCode.REFUSED_STREAM || refused > 0) {
						throw e;
					}
					refused++;
					H2ConnectionPool.retire(session);
					session = null;
				}
			}

			// A session that died mid-request must not be handed to the next
			// caller; one that merely finished a stream stays pooled, which is
			// the whole point.
			if (session.dead) {
				H2ConnectionPool.discard(session);
			}
			return {
				status: stream.status,
				headers: stream.headers,
				sectionBytes: stream.sectionBytes,
				body: stream.takeBody(),
				failure: __failureOf(stream)
			};
		} catch (e:H2StreamError) {
			// One stream failed (a timeout) and has been reset. The connection
			// is left pooled for the requests still on it and the next.
			if (session != null && session.dead) {
				H2ConnectionPool.discard(session);
			}
			context.onError(e.message);
		} catch (e:H2ConnectionError) {
			if (session != null) {
				H2ConnectionPool.discard(session);
			}
			// A cancel that ended the connect, or the wait on another
			// request's, is reported as the cancel it was.
			context.onError(__cancelled(context) ? "Request cancelled" : "HTTP/2 connection error: " + e.message);
		} catch (e:Dynamic) {
			if (session != null) {
				H2ConnectionPool.discard(session);
			}
			context.onError(__cancelled(context) ? "Request cancelled" : "HTTP/2 request failed: " + Std.string(e));
		}
		return null;
	}

	/** Why a response did not come to its end, or null when it did. **/
	private static function __failureOf(stream:H2Stream):Null<String> {
		if (stream.endOfStream) {
			return null;
		}
		if (stream.failure != null) {
			// Given up on here, for a reason of this side's own: a header
			// section past the limit.
			return stream.failure;
		}
		if (stream.resetCode != null) {
			var code:H2ErrorCode = stream.resetCode;
			return 'Stream reset by peer: ${code.toString()}';
		}
		// The peer hung up. Before the response headers is distinct from
		// after them, and the distinction is what tells a caller whether
		// retrying is worth anything.
		return stream.status < 0 ? "Connection closed before the response headers arrived" : "Connection closed before the response body completed";
	}

	/**
	 * Opens a connection for the pool.
	 *
	 * The connect and the TLS handshake are held to the request's timeout,
	 * and its cancel token reaches the socket while they run, so a server
	 * that accepts TCP and then says nothing cannot hold this request, or
	 * any other request to its origin waiting on this connect, for good.
	 *
	 * Once open, the socket has no read timeout. A pooled connection is idle
	 * between requests by design, and a deadline on the reader would tear down
	 * a perfectly good connection for the crime of waiting; per-request
	 * deadlines live on the stream instead.
	 */
	private function __open(origin:String, host:String, port:Int, secure:Bool, context:HTTPRequestContext, ?tls:HTTPTLSOptions):H2ClientSession {
		var socket:FlexSocket = new FlexSocket(secure);

		if (secure) {
			// Only h2 is offered. Accepting http/1.1 here would hand back a
			// connection this backend cannot speak.
			socket.setAlpn(["h2"]);
			if (tls != null) {
				tls.configure(socket);
			}
		}

		// An idle limit, as the HTTP/1.1 client sets on its socket: the
		// handshake's reads give up after it, however many there are.
		var timeout:Float = Http.__seconds(context.readTimeout);
		socket.setTimeout(timeout);

		// Published to the token for as long as the connect runs, which is
		// how a cancel from another thread reaches a blocking call: by ending
		// it under the thread, as the HTTP/1.1 client does.
		var token:Null<HTTPCancelToken> = context.cancelToken;
		var interrupt:Void->Void = () -> Http.__interrupt(socket);
		if (token != null) {
			token.onCancel(interrupt);
		}

		try {
			// The name through the resolver's threads, waited for here, on the
			// load's own thread: within the idle timeout and the resolver's own
			// limit, and a cancel ends the wait, so a wedged resolver cannot
			// hold the request (or every request to its origin waiting on this
			// connect). The host keeps the name, so TLS asks for it and checks
			// the certificate against it.
			var address:sys.net.Host = crossbyte._internal.net.Resolver.lookup(host, timeout, token);
			socket.connectHost(address, port);
		} catch (e:Dynamic) {
			if (token != null) {
				token.removeHandler(interrupt);
			}
			__closeQuietly(socket);
			if (token != null && token.cancelled) {
				throw new H2ConnectionError(H2ErrorCode.CANCEL, "Request was cancelled while connecting to " + origin);
			}
			// Said as the timeout it was, the same way on every target.
			if (Http.__isTimeout(e)) {
				throw new H2ConnectionError(H2ErrorCode.CANCEL, 'Connecting to $origin timed out after ${timeout}s');
			}
			throw e;
		}

		if (token != null) {
			token.removeHandler(interrupt);
			if (token.cancelled) {
				// Cancelled as the connect finished: the socket may have been
				// shut down under it, so it is no connection to keep.
				__closeQuietly(socket);
				throw new H2ConnectionError(H2ErrorCode.CANCEL, "Request was cancelled while connecting to " + origin);
			}
		}

		if (secure && socket.getAlpn() != "h2") {
			__closeQuietly(socket);
			throw new H2ConnectionError(H2ErrorCode.PROTOCOL_ERROR, "Server did not negotiate h2 over ALPN");
		}

		// Once the handshake is done and before the preface: a server whose
		// key is not pinned is sent nothing.
		if (tls != null) {
			var refusal:Null<String> = tls.checkPins(socket);
			if (refusal != null) {
				__closeQuietly(socket);
				throw new H2ConnectionError(H2ErrorCode.CONNECT_ERROR, refusal);
			}
		}

		socket.setTimeout(0);
		return new H2ClientSession(origin, socket, new H2Connection(socket.input, socket.output, settings), tls);
	}

	private static function __closeQuietly(socket:FlexSocket):Void {
		try {
			socket.close();
		} catch (_:Dynamic) {}
	}

	private static function __defaultSettings():HTTP2Settings {
		var settings = new HTTP2Settings();
		// Nothing here can consume a promised stream, and §8.4 lets us make
		// one a connection error by saying so up front.
		settings.enablePush = false;
		// Said as well as enforced, so a server knows to keep under it rather
		// than have its response refused.
		settings.maxHeaderListSize = H2Connection.DEFAULT_MAX_HEADER_LIST_SIZE;
		return settings;
	}
}
#end
