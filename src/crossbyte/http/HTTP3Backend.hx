package crossbyte.http;

// Not built for JavaScript: a page reaches HTTP/3 through the browser's own
// client, and Node's loads are made by JsHttpClient.
#if !js
import crossbyte._internal.http.FramedBackend;
import crossbyte._internal.http.Http;
import crossbyte._internal.http.h3.H3ClientLoad;
import crossbyte._internal.http.h3.H3ClientRequest;
import crossbyte._internal.http.h3.H3ClientStream;
import crossbyte._internal.net.IPv6;
import crossbyte._internal.net.Resolver;
import crossbyte._internal.quic.QuicCrypto;
import haxe.io.Bytes;
#if target.threaded
import crossbyte._internal.http.h3.H3ClientRuntime;
import sys.thread.Lock;
#end

/**
	An HTTP/3 backend for `HTTPBackendRegistry`.

	Registered on first use, as `HTTP2Backend` is: the registry resolves
	HTTP/3 to this backend the first time a request asks for it, unless
	`HTTPBackendRegistry.autoRegisterBundled` was turned off before then.

	```haxe
	var request = new URLRequest("https://example.com/");
	request.httpVersion = HTTP_3;
	```

	HTTP/3 is always encrypted, so it loads `https://` alone, and it speaks
	HTTP/3 or fails: a server that does not answer on UDP is not asked again
	over TCP. It does not look for an `Alt-Svc` either, which is how a browser
	learns that a server speaks HTTP/3.

	Connections are shared by origin, so requests at once are streams on one
	connection, and the next request to a host finds it open. What
	`HTTP2Backend` says of cancelling, redirects, cookies, timeouts and limits
	holds here too.

	Available natively and on the jvm, where QUIC's cryptography is
	(`isSupported`). A client certificate (`URLRequest.clientCertificate`) is
	not: a request with one is refused rather than sent without it.
**/
@:access(crossbyte._internal.http.Http)
class HTTP3Backend extends FramedBackend {
	/** Whether this target can carry an HTTP/3 request. **/
	public static var isSupported(get, never):Bool;

	private static inline function get_isSupported():Bool {
		return #if target.threaded QuicCrypto.isSupported #else false #end;
	}

	public function new() {
		super("HTTP/3");
	}

	public function supports(version:HTTPVersion):Bool {
		return version == HTTPVersion.HTTP_3;
	}

	private function __exchange(context:HTTPRequestContext, request:FramedRequest):Null<FramedResponse> {
		#if target.threaded
		var refusal:Null<String> = null;
		if (!isSupported) {
			refusal = "HTTP/3 is not available on this target";
		} else if (!request.secure) {
			refusal = "HTTP/3 needs an https URL: it is always encrypted";
		} else if (request.tls != null && request.tls.certificate != null) {
			refusal = "A client certificate cannot be presented over HTTP/3";
		}
		if (refusal != null) {
			context.onError(refusal);
			return null;
		}

		var token:Null<HTTPCancelToken> = context.cancelToken;
		var timeout:Float = Http.__seconds(context.readTimeout);
		try {
			// Here, on the load's own thread, which may wait.
			var address:String = IPv6.compress(Resolver.lookup(request.host, timeout, token).toString());

			var sent:H3ClientRequest = new H3ClientRequest(request.method, "https", request.authority, request.path, request.fields, request.body);
			sent.maxBodySize = context.maxBodySize;
			var load:H3ClientLoad = new H3ClientLoad(sent, request.origin, request.host, address, request.port, request.tls);
			load.idleTimeout = timeout;
			load.headTimeout = Http.__seconds(context.responseHeaderTimeout);

			var done:Lock = new Lock();
			load.onDone = () -> done.release();
			var onCancel:Void->Void = () -> H3ClientRuntime.cancel(load, "Request cancelled");
			H3ClientRuntime.start(load);
			if (token != null) {
				token.onCancel(onCancel);
			}
			done.wait();
			if (token != null) {
				token.removeHandler(onCancel);
			}

			var stream:Null<H3ClientStream> = load.sent.stream;
			var failed:Bool = load.failure != null || stream == null;
			return {
				status: stream == null ? -1 : stream.status,
				headers: stream == null ? [] : stream.headers,
				sectionBytes: stream == null ? 0 : stream.sectionBytes,
				body: failed ? Bytes.alloc(0) : stream.takeBody(),
				failure: failed ? (load.failure == null ? "HTTP/3 request failed" : load.failure) : null
			};
		} catch (e:Dynamic) {
			context.onError(__cancelled(context) ? "Request cancelled" : "HTTP/3 request failed: " + Std.string(e));
			return null;
		}
		#else
		context.onError("HTTP/3 is not available on this target");
		return null;
		#end
	}
}
#end
