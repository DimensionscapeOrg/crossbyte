import crossbyte._internal.http.h2.hpack.HpackHeader;
import crossbyte._internal.http.h3.H3ClientLoad;
import crossbyte._internal.http.h3.H3ClientPool;
import crossbyte._internal.http.h3.H3ClientRequest;
import crossbyte.http.HTTPRequestHandler;
import crossbyte.http.HTTPResponseStream;
import crossbyte.http.HTTPServer;
import crossbyte.http.HTTPServerConfig;
import crossbyte.http.HTTPTLSOptions;
import crossbyte.io.ByteArray;
import crossbyte.url.URLRequestHeader;
import haxe.io.Bytes;

/**
	The HTTP/3 half of the CrossByte end of the interoperability check.

	```
	QuicInteropPeer h3server -cert <pem> -key <pem>
	QuicInteropPeer h3client -addr <host:port> -ca <pem> -case <name>
	```

	The server is an `HTTPServer` with the routes ci/quic-interop/quic-go/h3.go
	lists, and the client makes the requests its cases do.
**/
@:access(QuicInteropPeer)
class H3Interop {
	// -------------------------------------------------------------- server

	public static function server(flags:Map<String, String>):Void {
		var config:HTTPServerConfig = new HTTPServerConfig("127.0.0.1", 0);
		config.tlsCertificatePath = flags.get("cert");
		config.tlsKeyPath = flags.get("key");
		config.http3Enabled = true;
		config.maxRequestBodySize = 8000000;
		config.rateLimiter = new crossbyte.net.RateLimiter(1000000, 60.0);
		config.middleware = [(handler, ?next) -> serve(handler)];
		crossbyte.utils.Logger.setLevel("http.access", crossbyte.utils.LogLevel.WARN);
		var server:HTTPServer = new HTTPServer(config);
		QuicInteropPeer.portOf = () -> server.http3Port;
		QuicInteropPeer.waitFor(() -> server.localPort > 0, () -> QuicInteropPeer.say("TCP " + server.localPort));
	}

	static function serve(handler:HTTPRequestHandler):Void {
		var path:String = handler.requestPath;
		if (path == "/hello") {
			handler.respond(200, "text/plain", "hello\n", [
				new URLRequestHeader("X-Method", handler.method),
				new URLRequestHeader("X-Query", handler.queryString),
				new URLRequestHeader("X-Field", handler.getHeader("x-test")),
				new URLRequestHeader("X-Proto", handler.httpVersion)
			]);
		} else if (path == "/echo") {
			handler.respondBytes(200, "application/octet-stream", handler.requestBody);
		} else if (StringTools.startsWith(path, "/bytes/")) {
			var body:Bytes = QuicInteropPeer.pattern(Std.parseInt(path.substr("/bytes/".length)), 5);
			handler.respondBytes(200, "application/octet-stream", ByteArray.fromBytes(body));
		} else if (StringTools.startsWith(path, "/status/")) {
			handler.respond(Std.parseInt(path.substr("/status/".length)), "text/plain", "");
		} else if (path == "/pieces") {
			var stream:HTTPResponseStream = handler.beginResponse(200, "text/plain");
			var next:Int = 0;
			var at:Float = 0.0;
			QuicInteropPeer.waitFor(() -> {
				if (haxe.Timer.stamp() >= at) {
					stream.writeText('piece ${next++}\n');
					at = haxe.Timer.stamp() + 0.03;
				}
				return next == 5;
			}, () -> stream.end());
		} else if (path == "/fields") {
			handler.respond(200, "text/plain", "", [for (i in 0...100) new URLRequestHeader('X-Many-$i', 'the value of field $i')]);
		} else if (path == "/count") {
			var n:Int = 0;
			for (name in handler.getAllHeaders().keys()) {
				if (StringTools.startsWith(name, "x-many-")) {
					n++;
				}
			}
			handler.respond(200, "text/plain", Std.string(n));
		} else {
			handler.respond(404, "text/plain", "no such thing");
		}
	}

	// -------------------------------------------------------------- client

	static var pool:H3ClientPool;
	static var tls:HTTPTLSOptions;
	static var address:String;
	static var port:Int;

	public static function client(flags:Map<String, String>):Void {
		var where:Array<String> = flags.get("addr").split(":");
		address = where[0];
		port = Std.parseInt(where[1]);
		pool = new H3ClientPool();
		tls = new HTTPTLSOptions(true, crossbyte.net.Certificate.fromFile(flags.get("ca")));
		start(flags.get("case"));
	}

	static function ok():Void {
		pool.close();
		QuicInteropPeer.finish(0, "OK");
	}

	static function wrong(what:String):Void {
		QuicInteropPeer.wrong(what);
	}

	/** Makes a request, and calls `then` once it is answered. **/
	static function send(method:String, path:String, then:(load:H3ClientLoad, body:Bytes) -> Void, ?body:Bytes, ?fields:Array<HpackHeader>):H3ClientLoad {
		var request:H3ClientRequest = new H3ClientRequest(method, "https", 'localhost:$port', path, fields == null ? [] : fields, body);
		var load:H3ClientLoad = new H3ClientLoad(request, 'https://localhost:$port', "localhost", address, port, tls);
		load.idleTimeout = 20.0;
		load.onDone = () -> {
			if (load.failure != null) {
				wrong('$method $path: ${load.failure}');
			} else {
				then(load, load.sent.stream.takeBody());
			}
		};
		load.start(pool);
		return load;
	}

	static function field(load:H3ClientLoad, name:String):Null<String> {
		for (f in load.sent.stream.headers) {
			if (f.name == name) {
				return f.value;
			}
		}
		return null;
	}

	static function echo(size:Int, then:Void->Void):Void {
		var data:Bytes = QuicInteropPeer.pattern(size, 7);
		send("POST", "/echo", (_, body) -> body.compare(data) == 0 ? then() : wrong('${body.length} bytes back of $size'), data);
	}

	static function start(name:String):Void {
		switch (name) {
			case "h3 get":
				send("GET", "/hello?a=1&b=2", (load, body) -> {
					var got:String = [
						Std.string(load.sent.stream.status),
						field(load, "x-method"),
						field(load, "x-query"),
						field(load, "x-field"),
						field(load, "x-proto")
					].join(" ");
					StringTools.startsWith(got, "200 GET a=1&b=2 from CrossByte HTTP/3") && body.toString() == "hello\n" ? ok() : wrong('got $got, $body');
				}, null, [new HpackHeader("x-test", "from CrossByte")]);
			case "h3 head":
				send("HEAD", "/hello", (load, body) -> {
					load.sent.stream.status == 200
					&& field(load, "content-length") == "6" && body.length == 0 ? ok() : wrong('length ${field(load, "content-length")}');
				});
			case "h3 upload":
				echo(3000000, ok);
			case "h3 download":
				send("GET", "/bytes/5000000", (_, body) -> body.compare(QuicInteropPeer.pattern(5000000, 5)) == 0 ? ok() : wrong('${body.length} bytes'));
			case "h3 many":
				var left:Int = 200;
				for (_ in 0...100) {
					echo(5000, () -> if (--left == 0) ok());
					send("GET", "/bytes/20000", (_, body) -> {
						if (body.length != 20000) {
							wrong('${body.length} bytes');
						} else if (--left == 0) {
							ok();
						}
					});
				}
			case "h3 status":
				var left:Array<Int> = [204, 304, 404, 418, 500];
				function next():Void {
					var status:Null<Int> = left.shift();
					if (status == null) {
						ok();
						return;
					}
					send("GET", '/status/$status', (load, _) -> load.sent.stream.status == status ? next() : wrong('${load.sent.stream.status} for $status'));
				}
				next();
			case "h3 pieces":
				send("GET", "/pieces", (_, body) -> body.toString() == "piece 0\npiece 1\npiece 2\npiece 3\npiece 4\n" ? ok() : wrong(body.toString()));
			case "h3 fields":
				send("GET", "/fields", (load, _) -> {
					for (i in 0...100) {
						if (field(load, 'x-many-$i') != 'the value of field $i') {
							wrong('field $i is ${field(load, 'x-many-$i')}');
							return;
						}
					}
					send("GET", "/count", (_, body) -> body.toString() == "100" ? ok() : wrong('the server counted $body'), null,
						[for (i in 0...100) new HpackHeader('x-many-$i', 'the value of field $i')]);
				});
			case "h3 cancel":
				var load:H3ClientLoad = send("GET", "/bytes/20000000", (_, _) -> wrong("it came to its end"));
				QuicInteropPeer.waitFor(() -> load.sent.stream != null && load.sent.stream.status == 200, () -> {
					load.onDone = null;
					load.cancel("enough");
					send("GET", "/hello", (_, body) -> body.toString() == "hello\n" ? ok() : wrong(body.toString()));
				});
			default:
				wrong("no such case");
		}
	}
}
