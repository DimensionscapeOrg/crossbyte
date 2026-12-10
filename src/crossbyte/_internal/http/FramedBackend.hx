package crossbyte._internal.http;

// Not built for JavaScript, whose clients are Node's and the browser's own.
#if !js
import crossbyte._internal.http.h2.hpack.HpackHeader;
import crossbyte.http.HTTPBackend;
import crossbyte.http.HTTPRequestBody;
import crossbyte.http.HTTPRequestContext;
import crossbyte.http.HTTPTLSOptions;
import crossbyte.http.HTTPVersion;
import crossbyte.url.URL;
import haxe.io.Bytes;

/**
	What the HTTP/2 and HTTP/3 clients share, both sending fields where
	HTTP/1.1 sends lines: a request made from its context, its response
	reported as the HTTP/1.1 client reports one, and redirects followed as
	that follows them. How a request travels is the subclass's, in
	`__exchange`.
**/
@:access(crossbyte._internal.http.Http)
abstract class FramedBackend implements HTTPBackend {
	// "HTTP/2" or "HTTP/3", for its errors.
	private final __name:String;

	private function new(name:String) {
		__name = name;
	}

	public abstract function supports(version:HTTPVersion):Bool;

	/** Sends one request and waits for its response, or reports why it could not and answers null. **/
	private abstract function __exchange(context:HTTPRequestContext, request:FramedRequest):Null<FramedResponse>;

	public function load(context:HTTPRequestContext):Void {
		// What a redirect may change about the request, hop to hop.
		var url:URL = new URL(context.url);
		var method:String = context.method;
		var headers:Array<String> = context.headers;
		var data:Null<HTTPRequestBody> = context.data;
		var contentType:Null<String> = context.contentType;
		var cookies:Null<CookieJar> = context.manageCookies == true ? new CookieJar() : null;

		// `requestData`, encoded as the HTTP/1.1 client encodes it (a
		// URLVariables, or an object's fields) and ignored beside a body of
		// the caller's own: a GET's or HEAD's query, any other method's form.
		var query:Null<String> = null;
		if (data == null && context.requestData != null && Reflect.isObject(context.requestData)) {
			var form:String = Http.__buildQuery(context.requestData);
			if (method == "GET" || method == "HEAD") {
				query = form;
			} else {
				data = form;
				if (contentType == null) {
					contentType = "application/x-www-form-urlencoded; charset=utf-8";
				}
			}
		}

		// The HTTP/1.1 client's redirect policy, through the same functions:
		// a 3xx completed here with its Location unfollowed, where the
		// HTTP/1.1 client, Node and the browser all followed it.
		var visited:Array<String> = [url];
		var origin:String = Http.__originOf(url);
		var credentialsDropped:Bool = false;

		while (true) {
			var response:Null<FramedResponse> = __send(context, url, method, headers, query, data, contentType, cookies, credentialsDropped);
			if (response == null) {
				// Reported already.
				return;
			}
			// The first hop's only, as over HTTP/1.1: a redirect's Location is
			// the whole of the next hop's target.
			query = null;

			// The request's own limit on the header section, under the
			// connection's: counted as the sections arrived, 1xx included,
			// and held to here.
			var headerLimit:Int = context.maxResponseHeaderSize;
			if (headerLimit > 0 && response.sectionBytes > headerLimit && !__cancelled(context)) {
				context.onError("Response header section exceeded " + headerLimit + " bytes");
				return;
			}
			if (!context.followRedirects || !Http.__isRedirect(response.status) || response.failure != null || __cancelled(context)) {
				__report(context, response);
				return;
			}

			// Each hop is reported as it goes, as the HTTP/1.1 client reports
			// them: a caller watching onStatus sees the chain, and only the
			// final response reaches onComplete.
			var fields:Map<String, String> = __fields(response);
			context.onStatus(response.status);
			context.onHeaders(fields);
			if (cookies != null) {
				// While `url` is still the host that set them.
				cookies.store(fields.get("set-cookie"), url.host);
			}

			var location:Null<String> = fields.get("location");
			if (location == null || location.length == 0) {
				context.onError("Could not complete redirect");
				return;
			}
			if (visited.length - 1 >= (context.maxRedirects > 0 ? context.maxRedirects : 0)) {
				context.onError("Exceeded the number of allowed redirects");
				return;
			}

			var next:URL;
			try {
				next = new URL(Http.__resolveLocation(url, location));
			} catch (_:Dynamic) {
				context.onError("Could not complete redirect: malformed Location " + location);
				return;
			}
			if (visited.indexOf(next) > -1) {
				context.onError("Redirect loop detected");
				return;
			}
			var refusal:Null<String> = Http.__redirectRefusal(url, next, context.followInsecureRedirects == true);
			if (refusal != null) {
				context.onError(refusal);
				return;
			}

			// Written for the origin the caller asked, and not handed to
			// another because a response names it, for the rest of the
			// exchange, even should a later hop come back.
			if (!credentialsDropped && Http.__originOf(next) != origin) {
				credentialsDropped = true;
				headers = Http.__withoutCredentials(headers);
			}

			var nextMethod:String = Http.__methodAfterRedirect(response.status, method);
			if (nextMethod != method) {
				method = nextMethod;
				data = null;
				contentType = null;
			}

			if (context.onRedirect != null) {
				context.onRedirect(next);
			}
			visited.push(next);
			url = next;
		}
	}

	/** Makes one hop's request, and has it sent: null when that failed, and has been reported. **/
	private function __send(context:HTTPRequestContext, url:URL, method:String, headers:Array<String>, query:Null<String>, data:Null<HTTPRequestBody>,
			contentType:Null<String>, cookies:Null<CookieJar>, leftOrigin:Bool):Null<FramedResponse> {
		if (__cancelled(context)) {
			// Between two hops, or before the first. Nothing is opened for it,
			// and nothing already open is disturbed.
			context.onError("Request cancelled");
			return null;
		}

		var secure:Bool = url.scheme == "https";
		var port:Int = url.port != null ? url.port : (secure ? 443 : 80);
		var request:FramedRequest;
		try {
			// The request's TLS, as the HTTP/1.1 client applies it: less its
			// client certificate once a redirect has left the origin it was
			// made to.
			var tls:Null<HTTPTLSOptions> = null;
			if (secure && context.tls != null && !context.tls.isDefault()) {
				tls = leftOrigin ? context.tls.withoutClientCertificate() : context.tls;
			}
			var body:Null<Bytes> = __body(method, data);
			var cookie:Null<String> = cookies != null ? cookies.headerFor(url.host, secure) : null;
			request = {
				origin: (secure ? "https" : "http") + "://" + HttpSyntax.authority(url.host.toLowerCase(), port, -1),
				secure: secure,
				host: url.host,
				port: port,
				// Bracketed for an IPv6 host: 2001:db8::1:8080 cannot be split.
				authority: HttpSyntax.authority(url.host, port, secure ? 443 : 80),
				method: method,
				path: __target(url, query),
				fields: __headers(headers, context.userAgent, contentType, body, cookie),
				body: body,
				tls: tls
			};
		} catch (e:Dynamic) {
			context.onError(__name + " request failed: " + Std.string(e));
			return null;
		}
		return __exchange(context, request);
	}

	private inline function __cancelled(context:HTTPRequestContext):Bool {
		return context.cancelToken != null && context.cancelToken.cancelled;
	}

	/**
	 * A response's header fields by name, repeats joined as the HTTP/1 client
	 * joins them, so a caller sees one shape whichever version served it.
	 *
	 * Collected, then joined once per name: appending each repeat to the
	 * whole value so far would be quadratic in the repeats, and the server
	 * chooses how many there are.
	 */
	private static function __fields(response:FramedResponse):Map<String, String> {
		var fields:Map<String, String> = new Map();
		var repeats:Null<Map<String, Array<String>>> = null;
		for (header in response.headers) {
			var first:Null<String> = fields.get(header.name);
			if (first == null) {
				fields.set(header.name, header.value);
				continue;
			}
			if (repeats == null) {
				repeats = new Map();
			}
			var values:Null<Array<String>> = repeats.get(header.name);
			if (values == null) {
				values = [first];
				repeats.set(header.name, values);
			}
			values.push(header.value);
		}
		if (repeats != null) {
			for (name => values in repeats) {
				fields.set(name, values.join(name == "set-cookie" ? "\n" : ", "));
			}
		}
		return fields;
	}

	private function __report(context:HTTPRequestContext, response:FramedResponse):Void {
		if (response.failure != null) {
			// A cancel is reported as one rather than as the reset it
			// produced, which would read as the peer having done something;
			// but only of a response that had not ended. One whose last byte
			// had come when the cancel did is complete.
			context.onError(__cancelled(context) ? "Request cancelled" : response.failure);
			return;
		}

		if (response.status < 0) {
			// RFC 9113 8.3 and RFC 9114 4.3 require exactly one :status on a
			// response, so its absence is a malformed message rather than a
			// missing default.
			context.onError("Response had no :status pseudo-header");
			return;
		}

		context.onStatus(response.status);

		var headers:Map<String, String> = __fields(response);
		context.onHeaders(headers);

		var body:Bytes = response.body;

		// Decoded as the HTTP/1.1 client decodes, within the same limits. A
		// request sent with no Accept-Encoding accepts any coding (RFC 9110
		// 12.5.3), and a gzip body reached the caller still compressed.
		try {
			body = Http.decodeResponseBody(body, headers.get("content-encoding"), context.maxDecompressedSize);
		} catch (error:Dynamic) {
			if (Std.isOfType(error, String)) {
				context.onError('Unsupported content encoding: ${error}', body);
			} else {
				context.onError('Failed to decode response body: ' + Std.string(error), body);
			}
			return;
		}

		context.onProgress(body.length, body.length);

		// The HTTP/1.1 client's contract, kept: a 4xx or 5xx is
		// an error carrying its body.
		if (response.status >= 400) {
			context.onError('HTTP error ' + response.status, body);
			return;
		}

		context.onComplete(body);
	}

	/**
	 * `:path` is the path and query together, and is never empty.
	 * Encoded as the HTTP/1.1 client encodes its request target: a space or a
	 * byte past ASCII left raw is a malformed `:path` to a strict server.
	 * `extra` is a form's fields, after any query the URL has already.
	 */
	private function __target(url:URL, ?extra:String):String {
		var path:String = (url.path != null && url.path.length > 0) ? url.path : "/";
		var query:String = url.query;
		if (extra != null && extra.length > 0) {
			query = (query != null && query.length > 0) ? query + "&" + extra : extra;
		}
		return HttpSyntax.encodeRequestTarget((query != null && query.length > 0) ? '$path?$query' : path);
	}

	private function __body(method:String, data:Null<HTTPRequestBody>):Null<Bytes> {
		if (method == "HEAD" || method == "GET") {
			return null;
		}
		if (data == null) {
			return null;
		}
		return data.toBytes();
	}

	/**
	 * Turns the caller's `"Name: value"` list into fields.
	 *
	 * Field names are lowercased because RFC 9113 8.2.1 and RFC 9114 4.2
	 * require it: an uppercase name is malformed, not merely unusual.
	 * Connection-specific fields are dropped for the same reason: both
	 * versions have their own framing, which makes `Connection`,
	 * `Keep-Alive`, `Transfer-Encoding`, `Upgrade` and `Proxy-Connection`
	 * malformed. `Host` is dropped because `:authority` already carries it.
	 */
	private function __headers(lines:Array<String>, userAgent:Null<String>, contentType:Null<String>, body:Null<Bytes>,
			jarCookie:Null<String>):Array<HpackHeader> {
		var out:Array<HpackHeader> = [];
		var seenContentType:Bool = false;
		var seenUserAgent:Bool = false;
		var seenCookie:Bool = false;
		var seenAcceptEncoding:Bool = false;

		if (lines != null) {
			for (raw in lines) {
				var split:Int = raw.indexOf(":");
				if (split <= 0) {
					continue;
				}

				var name:String = HttpSyntax.sanitizeHeaderName(raw.substr(0, split)).toLowerCase();
				// RFC 9113 8.2.1 makes a CR, LF or NUL in a value a malformed
				// request, which a strict server answers by resetting the stream;
				// stripped here as the HTTP/1.1 client strips them.
				var value:String = StringTools.trim(HttpSyntax.sanitizeHeaderValue(raw.substr(split + 1)));
				if (name.length == 0) {
					continue;
				}

				switch (name) {
					case "connection" | "keep-alive" | "transfer-encoding" | "upgrade" | "proxy-connection" | "host":
						continue;
					case "content-type":
						seenContentType = true;
					case "user-agent":
						seenUserAgent = true;
					case "cookie":
						seenCookie = true;
					case "accept-encoding":
						seenAcceptEncoding = true;
					case _:
				}

				// A credential must not be entered into the dynamic table,
				// where its presence is inferable from later compressed sizes.
				var sensitive:Bool = name == "authorization" || name == "proxy-authorization" || name == "cookie";
				out.push(new HpackHeader(name, value, sensitive));
			}
		}

		// What an earlier hop of this request was handed, unless the caller
		// wrote a Cookie of its own: the HTTP/1.1 client's rule.
		if (jarCookie != null && !seenCookie) {
			out.push(new HpackHeader("cookie", jarCookie, true));
		}
		if (!seenUserAgent && userAgent != null) {
			out.push(new HpackHeader("user-agent", HttpSyntax.sanitizeHeaderValue(userAgent)));
		}
		// What the HTTP/1.1 client and Node ask for unless told otherwise, as
		// URLRequest.requestHeaders says the client does. With none, RFC 9110
		// 12.5.3 lets a server pick any coding, one this client cannot decode
		// among them. Indexed after the first request, so it costs a byte.
		if (!seenAcceptEncoding) {
			out.push(new HpackHeader("accept-encoding", crossbyte._internal.http.headers.AcceptEncoding.IDENTITY));
		}
		if (!seenContentType && contentType != null && body != null) {
			out.push(new HpackHeader("content-type", HttpSyntax.sanitizeHeaderValue(contentType)));
		}
		if (body != null) {
			out.push(new HpackHeader("content-length", Std.string(body.length)));
		}

		return out;
	}
}

/** One hop's request. **/
@:structInit
final class FramedRequest {
	/** Scheme, host and port, spelled one way: what a connection is pooled by. **/
	public final origin:String;

	public final secure:Bool;
	public final host:String;
	public final port:Int;

	/** `:authority`. **/
	public final authority:String;

	public final method:String;

	/** `:path`. **/
	public final path:String;

	public final fields:Array<HpackHeader>;
	public final body:Null<Bytes>;

	/** The TLS it asks for, when that is not the defaults. **/
	public final tls:Null<HTTPTLSOptions>;
}

/** A response that came to its end, or that `failure` says did not. **/
@:structInit
final class FramedResponse {
	/** The status, or -1 when none arrived. **/
	public final status:Int;

	public final headers:Array<HpackHeader>;

	/** The header section's size, interim responses' included. **/
	public final sectionBytes:Int;

	public final body:Bytes;
	public final failure:Null<String>;
}
#end
