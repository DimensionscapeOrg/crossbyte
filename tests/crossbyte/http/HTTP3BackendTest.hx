package crossbyte.http;

import crossbyte.events.Event;
import crossbyte.events.HTTPStatusEvent;
import crossbyte.events.IOErrorEvent;
import crossbyte.io.ByteArray;
import crossbyte.net.TLSTestFixture;
import crossbyte.url.URLLoader;
import crossbyte.url.URLLoaderDataFormat;
import crossbyte.url.URLRequest;
import crossbyte.url.URLRequestHeader;
import haxe.io.Bytes;
import utest.Assert;

/**
	`URLLoader` over HTTP/3: `URLRequest.httpVersion` set and nothing else
	changed, against an `HTTPServer` on loopback.
**/
@:timeout(60000)
class HTTP3BackendTest extends utest.Test {
	private var __server:Null<HTTPServer> = null;
	private var __fixture:Null<TLSFixtureData> = null;

	public function teardown():Void {
		if (__server != null) {
			try {
				__server.drain(0);
			} catch (_:Dynamic) {}
			__server = null;
		}
	}

	/** Starts a server that answers with `serve`; false where there is no HTTP/3, the test then done. **/
	private function serving(serve:HTTPRequestHandler->Void, ?configure:HTTPServerConfig->Void, ?names:Array<String>):Bool {
		__fixture = HTTP3Backend.isSupported ? TLSTestFixture.trusted(names) : null;
		if (__fixture == null) {
			Assert.pass("no HTTP/3 here");
			return false;
		}
		var config:HTTPServerConfig = new HTTPServerConfig("127.0.0.1", 0);
		config.tlsCertificatePath = __fixture.certificatePath;
		config.tlsKeyPath = __fixture.keyPath;
		config.http3Enabled = true;
		config.rateLimiter = new crossbyte.net.RateLimiter(100000, 60.0);
		config.middleware = [(handler, ?next) -> serve(handler)];
		if (configure != null) {
			configure(config);
		}
		__server = new HTTPServer(config);
		return true;
	}

	private function request(path:String):URLRequest {
		var r:URLRequest = new URLRequest('https://127.0.0.1:${__server.http3Port}$path');
		r.httpVersion = HTTP_3;
		r.certAuthority = __fixture.certificate;
		return r;
	}

	/** Loads `requests` at once, and waits for them all. **/
	private function loadAll(requests:Array<URLRequest>, timeout:Float = 20):Array<Loaded> {
		var all:Array<Loaded> = [for (r in requests) new Loaded(r)];
		var done:Bool = HTTPTestSupport.pumpUntil(() -> {
			for (l in all) {
				if (!l.done) {
					return false;
				}
			}
			return true;
		}, timeout);
		Assert.isTrue(done, "a load never ended");
		return all;
	}

	private function load(r:URLRequest, timeout:Float = 20):Loaded {
		return loadAll([r], timeout)[0];
	}

	public function testAUrlLoads():Void {
		if (!serving((handler) -> handler.respond(200, "text/plain", '${handler.httpVersion} ${handler.method} ${handler.requestPath} ${handler.queryString} '
			+ '${handler.getHeader("x-test")} ${handler.getHeader("host")} [${handler.requestText}]', [new URLRequestHeader("X-Answer", "42")]))) {
			return;
		}
		var get:URLRequest = request("/some/where?a=1");
		get.requestHeaders = [new URLRequestHeader("X-Test", "yes")];
		var got:Loaded = load(get);
		Assert.isNull(got.error);
		Assert.equals(200, got.status);
		Assert.equals('HTTP/3 GET /some/where a=1 yes 127.0.0.1:${__server.http3Port} []', got.text());
		Assert.equals("42", got.header("x-answer"));

		var post:URLRequest = request("/form");
		post.method = "POST";
		post.data = {user: "alice"};
		Assert.equals('HTTP/3 POST /form  null 127.0.0.1:${__server.http3Port} [user=alice]', load(post).text());
	}

	public function testLargeBodiesGoBothWays():Void {
		if (!serving((handler) -> handler.respondBytes(200, "application/octet-stream", handler.requestBody),
			(config) -> config.maxRequestBodySize = 8000000)) {
			return;
		}
		var body:Bytes = Bytes.alloc(3000000);
		for (i in 0...body.length) {
			body.set(i, (i * 7 + (i >> 8)) & 0xff);
		}
		var post:URLRequest = request("/echo");
		post.method = "POST";
		post.contentType = "application/octet-stream";
		post.data = ByteArray.fromBytes(body);
		var got:Loaded = load(post, 40);
		Assert.isNull(got.error);
		var bytes:Bytes = got.data;
		Assert.equals(3000000, bytes.length);
		var wrong:Int = 0;
		for (i in 0...bytes.length) {
			if (bytes.get(i) != body.get(i)) {
				wrong++;
			}
		}
		Assert.equals(0, wrong);
	}

	public function testLoadsShareAConnection():Void {
		if (!serving((handler) -> handler.respond(200, "text/plain", handler.requestPath))) {
			return;
		}
		for (i in 0...5) {
			Assert.equals('/one/$i', load(request('/one/$i')).text());
		}
		var all:Array<Loaded> = loadAll([for (i in 0...40) request('/many/$i')]);
		for (i in 0...40) {
			Assert.equals('/many/$i', all[i].text());
		}
		Assert.equals(1, __server.connectionCount);
	}

	public function testARedirectIsFollowed():Void {
		if (!serving((handler) -> switch (handler.requestPath) {
			case "/start":
				handler.respond(302, "text/plain", "", [new URLRequestHeader("Location", "next?x=1")]);
			case "/next":
				handler.respond(200, "text/plain", "there " + handler.queryString);
			case _:
				handler.respond(404, "text/plain", "missing");
		})) {
			return;
		}
		var got:Loaded = load(request("/start"));
		Assert.equals("there x=1", got.text());
		Assert.isTrue(got.redirected);

		var missing:Loaded = load(request("/missing"));
		Assert.equals(404, missing.status);
		Assert.notNull(missing.error);
	}

	public function testAnIpv6UrlLoads():Void {
		try {
			if (!serving((handler) -> handler.respond(200, "text/plain", handler.remoteAddress + " " + handler.getHeader("host")),
				(config) -> config.address = "::1", ["::1", "localhost"])) {
				return;
			}
		} catch (_:Dynamic) {
			Assert.pass("no IPv6 here");
			return;
		}
		var six:URLRequest = request("/");
		six.url = 'https://[::1]:${__server.http3Port}/';
		Assert.equals('::1 [::1]:${__server.http3Port}', load(six).text());
	}

	public function testAServerThatDoesNotAnswerIsGivenUpOn():Void {
		if (!serving((handler) -> {})) {
			return;
		}
		var quiet:URLRequest = request("/never");
		quiet.readTimeout = 1.0;
		var started:Float = haxe.Timer.stamp();
		var got:Loaded = load(quiet);
		Assert.isTrue(got.error != null && got.error.indexOf("timed out after 1s") > 0, got.error);
		Assert.isTrue(haxe.Timer.stamp() - started < 8);

		var late:URLRequest = request("/never");
		late.responseHeaderTimeout = 0.5;
		got = load(late);
		Assert.isTrue(got.error != null && got.error.indexOf("did not arrive within 0.5s") > 0, got.error);

		// And where there is no server at all.
		var nowhere:URLRequest = request("/never");
		nowhere.url = "https://127.0.0.1:9/";
		nowhere.readTimeout = 1.0;
		got = load(nowhere);
		Assert.isTrue(got.error != null && got.error.indexOf("Connecting to https://127.0.0.1:9 timed out") >= 0, got.error);
	}

	public function testALoadIsCancelled():Void {
		var asked:Int = 0;
		var gone:Int = 0;
		if (!serving((handler) -> {
			if (handler.requestPath == "/wait") {
				asked++;
				handler.addEventListener(Event.CLOSE, _ -> gone++);
			} else {
				handler.respond(200, "text/plain", "fine");
			}
		})) {
			return;
		}
		var waiting:Loaded = new Loaded(request("/wait"));
		Assert.isTrue(HTTPTestSupport.pumpUntil(() -> asked == 1, 10));
		waiting.loader.close();
		Assert.isTrue(HTTPTestSupport.pumpUntil(() -> gone == 1, 10), "the server never heard");
		// The connection is not the worse for it.
		Assert.equals("fine", load(request("/after")).text());
		Assert.equals(1, __server.connectionCount);
		Assert.isFalse(waiting.done);
	}

	public function testTheServersCertificateIsChecked():Void {
		if (!serving((handler) -> handler.respond(200, "text/plain", "ok"))) {
			return;
		}
		var untrusted:URLRequest = request("/");
		untrusted.certAuthority = null;
		Assert.notNull(load(untrusted).error, "a certificate no one vouches for was taken");

		var misnamed:URLRequest = request("/");
		misnamed.url = 'https://127.0.0.2:${__server.http3Port}/';
		misnamed.readTimeout = 2;
		Assert.notNull(load(misnamed).error, "a certificate for another name was taken");

		var unchecked:URLRequest = request("/");
		unchecked.certAuthority = null;
		unchecked.verifyCert = false;
		Assert.equals("ok", load(unchecked).text());

		var pin:String = crossbyte._internal.http.PublicKeyPins.pinOf(__fixture.certificate.der);
		var pinned:URLRequest = request("/");
		pinned.pinnedPublicKeys = [pin];
		Assert.equals("ok", load(pinned).text());
		var wrong:URLRequest = request("/");
		wrong.pinnedPublicKeys = ["sha256/" + haxe.crypto.Base64.encode(Bytes.alloc(32))];
		var got:Loaded = load(wrong);
		Assert.isTrue(got.error != null && got.error.indexOf("is not one this request pins") > 0, got.error);
	}

	public function testWhatHttp3CannotDoIsRefused():Void {
		if (!serving((handler) -> handler.respond(200, "text/plain", "ok"))) {
			return;
		}
		var plain:URLRequest = request("/");
		plain.url = 'http://127.0.0.1:${__server.localPort}/';
		Assert.isTrue(load(plain).error.indexOf("needs an https URL") > 0);

		var certified:URLRequest = request("/");
		certified.clientCertificate = __fixture.certificate;
		certified.clientKey = __fixture.key;
		Assert.isTrue(load(certified).error.indexOf("client certificate") > 0);
	}

	public function testAConnectionItsServerEndsIsReplaced():Void {
		if (!serving((handler) -> handler.respond(200, "text/plain", "ok " + handler.requestPath), (config) -> config.keepAliveMaxRequests = 3)) {
			return;
		}
		// Each connection is told to go away after three requests, some of
		// which are on their way to it: those go to the next.
		var all:Array<Loaded> = loadAll([for (i in 0...12) request('/$i')]);
		for (i in 0...12) {
			Assert.isTrue(all[i].error == null || all[i].error.indexOf("closing the connection") > 0, all[i].error);
		}
		for (i in 0...12) {
			Assert.equals('ok /$i', load(request('/$i')).text());
		}
	}
}

/** A load, and how it came out. **/
private class Loaded {
	public final loader:URLLoader = new URLLoader();
	public var done:Bool = false;
	public var error:Null<String> = null;
	public var status:Int = 0;
	public var data:Dynamic = null;
	public var redirected:Bool = false;

	private var __headers:Array<URLRequestHeader> = [];

	public function new(request:URLRequest) {
		loader.dataFormat = URLLoaderDataFormat.BINARY;
		loader.addEventListener(Event.COMPLETE, _ -> {
			data = loader.data;
			done = true;
		});
		loader.addEventListener(IOErrorEvent.IO_ERROR, (e) -> {
			error = e.text;
			data = loader.data;
			done = true;
		});
		loader.addEventListener(HTTPStatusEvent.HTTP_RESPONSE_STATUS, (e) -> {
			status = e.status;
			redirected = e.redirected;
			__headers = e.responseHeaders;
		});
		loader.load(request);
	}

	public function text():Null<String> {
		if (data == null) {
			return error;
		}
		var bytes:Bytes = data;
		return bytes.toString();
	}

	public function header(name:String):Null<String> {
		for (h in __headers) {
			if (h.name.toLowerCase() == name) {
				return h.value;
			}
		}
		return null;
	}
}
