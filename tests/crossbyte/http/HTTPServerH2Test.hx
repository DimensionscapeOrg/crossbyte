package crossbyte.http;

import crossbyte._internal.http.h2.H2Connection;
import crossbyte._internal.http.h2.H2ErrorCode;
import crossbyte._internal.http.h2.H2Flags;
import crossbyte._internal.http.h2.H2Frame;
import crossbyte._internal.http.h2.H2FrameType;
import crossbyte._internal.http.h2.hpack.HpackDecoder;
import crossbyte._internal.http.h2.hpack.HpackEncoder;
import crossbyte._internal.http.h2.hpack.HpackHeader;
import crossbyte.events.Event;
import crossbyte.events.ProgressEvent;
import crossbyte.io.ByteArray;
import crossbyte.io.File;
import crossbyte.net.Socket;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import utest.Assert;
import utest.Async;

/**
 * `HTTPServer` serving HTTP/2 through the ordinary request pipeline.
 *
 * The point of these is the seam rather than the protocol: `H2ServerTest`
 * already covers framing against a canned handler, so what is being checked
 * here is that a request arriving as frames reaches the same static-file
 * routing, middleware and CORS an HTTP/1.1 request would, and that the
 * response comes back out as frames. Anything less and the writer split would
 * be structure without payoff.
 */
@:timeout(20000)
class HTTPServerH2Test extends utest.Test {
	public function testStaticFileIsServedOverHttp2(async:Async):Void {
		exchange(async, "GET", "/index.html", null, null, function(status, headers, body) {
			Assert.equals(200, status);
			Assert.equals("Hello over h2", body.toString());
			// The same content type the HTTP/1.1 path derives, so routing and
			// negotiation ran rather than being bypassed.
			Assert.isTrue(headers.get("content-type").indexOf("text/html") >= 0);
			// Written by the shared response assembly, not by either writer.
			Assert.equals("nosniff", headers.get("x-content-type-options"));
			Assert.equals("CrossByte", headers.get("server"));
			async.done();
		});
	}

	public function testMissingFileStillProducesA404(async:Async):Void {
		exchange(async, "GET", "/nope.html", null, null, function(status, headers, body) {
			Assert.equals(404, status);
			async.done();
		});
	}

	public function testConnectionHeadersAreNotSentOnAnHttp2Response(async:Async):Void {
		exchange(async, "GET", "/index.html", null, null, function(status, headers, body) {
			// The HTTP/1.1 writer always emits Connection. §8.2.2 makes it
			// malformed here, so the h2 writer has to drop it, and a client
			// is entitled to reject the whole response if it does not.
			Assert.isFalse(headers.exists("connection"));
			Assert.isFalse(headers.exists("keep-alive"));
			Assert.isFalse(headers.exists("transfer-encoding"));
			async.done();
		});
	}

	public function testResponseFieldNamesAreLowercase(async:Async):Void {
		exchange(async, "GET", "/index.html", null, null, function(status, headers, body) {
			// §8.2.1. The pipeline produces "Content-Type" and "Server"; the
			// writer is what has to normalise them.
			for (name in headers.keys()) {
				if (name.toLowerCase() != name) {
					Assert.fail('response field "$name" is not lowercase');
					async.done();
					return;
				}
			}
			Assert.pass();
			async.done();
		});
	}

	public function testPathTraversalIsContainedOnTheHttp2Path(async:Async):Void {
		// The containment lives in the HTTP/1.1 parser, so an HTTP/2 request
		// reaching dispatch without it would escape the document root on one
		// protocol and not the other: an injection path setting the file path
		// straight from the request target would have the dispatch fallback
		// serve it as-is.
		exchange(async, "GET", "/../../../../../../etc/passwd", null, null, function(status, headers, body) {
			// 400: a path climbing above the root is malformed, and refused
			// before middleware, as over HTTP/1.1.
			Assert.equals(400, status);
			async.done();
		});
	}

	public function testSilentCleartextConnectionsAreCountedAndTimed(async:Async):Void {
		// While the server waits to learn a cleartext connection's protocol it
		// counts the connection and times it: otherwise, with maxConnections at
		// 2 and requestTimeout at half a second, six silent sockets would all be
		// taken and all still open two seconds later.
		var config = new HTTPServerConfig("127.0.0.1", 0);
		config.http2Enabled = true;
		config.maxConnections = 2;
		config.requestTimeout = 0.5;
		var server = new HTTPServer(config);

		var clients:Array<Socket> = [];
		var closed:Array<Bool> = [];
		var peak:Int = 0;

		HTTPTestSupport.pumpUntilAsync(() -> server.localPort != 0, 2.0, function(_):Void {
			for (i in 0...6) {
				var client = new Socket();
				var index = i;
				closed.push(false);
				client.addEventListener(Event.CLOSE, _ -> closed[index] = true);
				client.connect("127.0.0.1", server.localPort);
				clients.push(client);
			}

			var started:Float = haxe.Timer.stamp();
			HTTPTestSupport.pumpUntilAsync(function():Bool {
				if (server.connectionCount > peak) {
					peak = server.connectionCount;
				}
				return haxe.Timer.stamp() - started > 2.0 || Lambda.foreach(closed, c -> c);
			}, 4.0, function(_):Void {
				var open:Int = Lambda.count(closed, c -> !c);
				for (client in clients) {
					try client.close() catch (_:Dynamic) {}
				}
				try server.close() catch (_:Dynamic) {}

				Assert.isTrue(peak <= 2, 'the server held $peak silent connections under a limit of 2');
				Assert.isTrue(peak > 0, "the silent connections were never counted");
				Assert.equals(0, open, '$open silent connections outlived a 0.5s requestTimeout');
				async.done();
			});
		});
	}

	public function testDrainSendsGoAwayFirstAndLetsStreamsFinish(async:Async):Void {
		// The GOAWAY comes at once, not only at the drain's deadline, so
		// clients stop opening streams on a connection about to close: a stream
		// opened after the final one is refused, the one in flight finishes, and
		// the drain ends with it rather than at the deadline. Answered by the
		// test rather than by a timer: the harness pumps the runtime's clock
		// faster than the wall clock, so a timed answer can land before the
		// drain it is meant to straddle.
		var working:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/work") {
						working = handler;
						return;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/work", true);
			session.until(() -> working != null || session.ended, () -> {
				var started:Float = haxe.Timer.stamp();
				var drained:Bool = false;
				session.server.drain(5.0, () -> drained = true);

				// The final GOAWAY, which follows the PING after the first.
				session.until(() -> session.goAways.length >= 2 || session.dropped, () -> {
					var goAwayAfter:Float = session.goAwayAt - started;
					session.request(3, "GET", "/index.html", true);

					session.until(() -> session.finished(3) || session.dropped, () -> {
						if (working != null) {
							working.respond(200, "text/plain", "done");
						}
					});

					session.until(() -> drained && session.finished(1) && session.finished(3), () -> {
						var took:Float = haxe.Timer.stamp() - started;
						session.close();

						Assert.isTrue(session.goAwayAt >= 0 && goAwayAfter < 0.25, 'no GOAWAY at the start of the drain (${goAwayAfter}s)');
						Assert.equals(200, session.status(1), "the stream in flight did not finish");
						Assert.equals("done", session.body(1));
						Assert.equals(7, session.resetCode(3), "a stream opened after the final GOAWAY was not refused");
						Assert.equals("2147483647,1", session.goAways.join(","), "the GOAWAYs did not say first none, then the last stream taken");
						Assert.isTrue(drained && took < 3.0, 'the drain took ${took}s, waiting on its deadline');
						async.done();
					}, 8.0);
				});
			});
		});
	}

	public function testTheRateLimiterCountsHttp2Requests(async:Async):Void {
		// The limiter is asked over HTTP/2 too, so six requests are not all
		// answered where HTTP/1.1 refuses the fourth.
		var session = new H2Session(config -> config.rateLimiter = new crossbyte.net.RateLimiter(3, 60));

		session.start(() -> {
			var streams:Array<Int> = [1, 3, 5, 7, 9, 11];
			for (id in streams) {
				session.request(id, "GET", "/index.html", true);
			}
			session.until(() -> Lambda.foreach(streams, id -> session.finished(id)) || session.ended, () -> {
				session.close();
				Assert.same([200, 200, 200, 429, 429, 429], [for (id in streams) session.status(id)]);
				// Three a minute is one every twenty seconds: when to come back.
				Assert.equals("20", session.header(7, "retry-after"));
				async.done();
			});
		});
	}

	public function testAnHttp2BodyPastTheLimitIsRefused(async:Async):Void {
		// DATA is not appended with no limit while window keeps being granted,
		// where a 3 MB upload would reach a route HTTP/1.1 would have refused: it
		// is answered 413, the stream is reset without error to stop the upload,
		// and the connection carries on.
		var reached:Bool = false;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					if (handler.method == "POST") {
						reached = true;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false);
			session.upload(1, Bytes.alloc(2 * 1024 * 1024), sent -> {
				session.until(() -> session.finished(1) || session.ended, () -> {
					Assert.equals(413, session.status(1), "an oversized HTTP/2 body was not refused");
					Assert.isFalse(reached, "an oversized HTTP/2 body reached middleware");
					Assert.isTrue(sent < 2 * 1024 * 1024, "the whole oversized body was taken");

					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.equals(200, session.status(3), "the connection did not survive the refusal");
						async.done();
					});
				});
			});
		});
	}

	public function testHttp2ResponsesAreCounted(async:Async):Void {
		var metrics = new crossbyte.metrics.Metrics();
		var session = new H2Session(config -> config.metrics = metrics);

		session.start(() -> {
			session.request(1, "GET", "/index.html", true);
			session.request(3, "GET", "/missing.html", true);
			session.until(() -> (session.finished(1) && session.finished(3)) || session.ended, () -> {
				session.close();
				Assert.equals(1.0, metrics.counter("http_requests_total", ["status" => "2xx"]).value(), "an HTTP/2 200 was not counted");
				Assert.equals(1.0, metrics.counter("http_requests_total", ["status" => "4xx"]).value(), "an HTTP/2 404 was not counted");
				async.done();
			});
		});
	}

	public function testAnHttp2BodyIsDecodedBeforeMiddleware(async:Async):Void {
		var body = new ByteArray();
		body.writeUtfBytes("hello over h2");
		body.compress(crossbyte.utils.CompressionAlgorithm.GZIP);
		var compressed = Bytes.alloc(body.length);
		compressed.blit(0, body, 0, body.length);

		var session = new H2Session(config -> {
			config.middleware = [(handler, next) -> handler.respond(200, "text/plain", "received " + handler.requestText)];
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-encoding", "gzip")]);
			session.dataBytes(1, compressed, true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.close();
				Assert.equals(200, session.status(1));
				Assert.equals("received hello over h2", session.body(1));
				async.done();
			});
		});
	}

	public function testSplitCookiesJoinWithSemicolons(async:Async):Void {
		// Browsers send each cookie as its own field over HTTP/2 (§8.2.3), and
		// joining them with a comma would make getCookie("sid") "abc123, theme=dark".
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> handler.respond(200, "text/plain", handler.getCookie("sid") + "|" + handler.getCookie("theme"))
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/me", true, [new HpackHeader("cookie", "sid=abc123"), new HpackHeader("cookie", "theme=dark")]);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.close();
				Assert.equals("abc123|dark", session.body(1));
				async.done();
			});
		});
	}

	public function testCredentialsInAResponseAreNeverIndexed(async:Async):Void {
		// Response fields carrying credentials, session tokens in Set-Cookie
		// included, stay out of the HPACK dynamic table. RFC 7541 7.1.3: a
		// credential in the table can be recovered from the compressed sizes of
		// later responses an attacker can influence, and a table full of one-off
		// tokens evicts what was worth keeping. The client sends its own this way.
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> handler.respond(401, "text/plain", "sign in", [
					new crossbyte.url.URLRequestHeader("Set-Cookie", "session=s3cr3t-token; HttpOnly"),
					new crossbyte.url.URLRequestHeader("WWW-Authenticate", "Bearer realm=\"api\""),
					new crossbyte.url.URLRequestHeader("X-Plain", "indexable")
				])
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/account", true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.close();
				Assert.equals(401, session.status(1));
				Assert.equals("session=s3cr3t-token; HttpOnly", session.header(1, "set-cookie"));
				Assert.isTrue(session.neverIndexed(1, "set-cookie"), "set-cookie was not sent never-indexed");
				Assert.isTrue(session.neverIndexed(1, "www-authenticate"), "www-authenticate was not sent never-indexed");
				Assert.isFalse(session.tableHolds("set-cookie"), "a session token was entered into the HPACK table");
				Assert.isFalse(session.tableHolds("www-authenticate"));
				// Everything else is still worth indexing.
				Assert.isFalse(session.neverIndexed(1, "x-plain"));
				async.done();
			});
		});
	}

	public function testAHeaderSectionPastTheLimitIsAnswered431(async:Async):Void {
		// 3,000 one-byte references to a single cookie crumb: about three
		// kilobytes on the wire, 117 KB by HPACK's accounting. Taken whole under
		// an unadvertised eight megabyte limit, with the crumbs joined one by one,
		// 200,000 of them would hold the runtime's thread for over twenty seconds.
		// HTTP/1.1 answers the same section 431 at 64 KB, and so does HTTP/2, on
		// that stream alone.
		var session = new H2Session(config -> {
			config.middleware = [(handler, next) -> handler.respond(200, "text/plain", "cookie=" + (handler.getCookie("a") != null))];
		});

		var crumbs:Array<HpackHeader> = [];
		for (i in 0...3000) {
			crumbs.push(new HpackHeader("cookie", "a=1"));
		}

		session.start(() -> {
			session.request(1, "GET", "/big", true, crumbs);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.request(3, "GET", "/next", true, [new HpackHeader("cookie", "a=2")]);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(431, session.status(1));
					Assert.equals(200, session.status(3), "the connection did not carry on past the refusal");
					Assert.equals("cookie=true", session.body(3));
					async.done();
				});
			});
		});
	}

	public function testAGuardSeesTheSettledPathOverHttp2(async:Async):Void {
		// The path settles the same way on both protocols, so a guard written
		// once holds on both.
		exchange(async, "GET", "/./private//report.txt", null, config -> {
			config.middleware = [
				(handler, next) -> {
					if (StringTools.startsWith(handler.requestPath, "/private/")) {
						handler.respond(401, "text/plain", "guarded " + handler.requestPath);
						return;
					}
					next();
				}
			];
		}, function(status, headers, body) {
			Assert.equals(401, status);
			Assert.equals("guarded /private/report.txt", body.toString());
			async.done();
		});
	}

	public function testMiddlewareRunsForAnHttp2Request(async:Async):Void {
		exchange(async, "GET", "/index.html", null, config -> {
			config.middleware = [
				(handler, next) -> {
					handler.respond(203, "text/plain", "from middleware");
				}
			];
		}, function(status, headers, body) {
			// Middleware lives above the framing split, so it must see an
			// HTTP/2 request exactly as it sees an HTTP/1.1 one.
			Assert.equals(203, status);
			Assert.equals("from middleware", body.toString());
			async.done();
		});
	}

	public function testCorsHeadersSurviveTheHttp2Writer(async:Async):Void {
		exchange(async, "GET", "/index.html", null, config -> config.corsEnabled = true, function(status, headers, body) {
			Assert.equals(200, status);
			Assert.equals("*", headers.get("access-control-allow-origin"));
			Assert.equals("Origin", headers.get("vary"));
			async.done();
		});
	}

	public function testLargeFileSurvivesTheFlowControlWindow(async:Async):Void {
		// Larger than both the 65535-byte default window and the 256 KB
		// streaming threshold, so this goes out through the file pump *and*
		// has to stop and wait for WINDOW_UPDATEs on the way. Writing past the
		// window is not a slow transfer: 6.9.1 makes it a FLOW_CONTROL_ERROR
		// a real client answers by killing the connection.
		var size = 300000;
		exchange(async, "GET", "/big.bin", null, null, function(status, headers, body) {
			Assert.equals(200, status);
			Assert.equals(size, body.length);

			// Compared byte for byte, not just by length: a transfer that
			// resumes at the wrong offset can lose one slice and repeat
			// another and still arrive the right size.
			for (i in 0...size) {
				if (body.get(i) != (i % 251)) {
					Assert.fail('byte $i is ${body.get(i)}, expected ${i % 251}');
					async.done();
					return;
				}
			}

			Assert.pass();
			async.done();
		}, size);
	}

	#if (java || jvm)
	// Only the jvm can make a file past 2 GB here without writing one: it
	// asks for a sparse file, which takes no disk on NTFS, ext4 or APFS.
	public function testAFileTooLargeToStateIsRefusedOverBothProtocols(async:Async):Void {
		// File.size throws past 2 GB, since an Int cannot state the length. The
		// handler catches it and refuses the file on both protocols, rather than
		// HTTP/1.1 answering 500 only through its catch-all and HTTP/2 resetting
		// the stream.
		var made:Bool = false;
		var session = new H2Session(config -> made = __makeSparseFile(config.rootDirectory.resolvePath("huge.bin").nativePath, 3221225473.0));
		if (!made) {
			session.close();
			Assert.warn("no room for a 3 GB file if this filesystem cannot make it sparse; not run");
			async.done();
			return;
		}

		session.start(function():Void {
			session.request(1, "GET", "/huge.bin", true);
			session.until(() -> session.finished(1) || session.resetCode(1) >= 0 || session.ended, function():Void {
				Assert.equals(-1, session.resetCode(1), "the stream was reset instead of answered");
				Assert.equals(500, session.status(1));

				HTTPTestSupport.exchangeEach(session.server, ["GET /huge.bin HTTP/1.1\r\nHost: localhost\r\n\r\n"], function(responses):Void {
					session.close();
					Assert.equals(500, responses[0].status);
					async.done();
				});
			});
		});
	}

	/**
	 * Makes `path` a sparse file `length` bytes long, or answers false where
	 * there would not be room for it should the filesystem ignore the request.
	 */
	private static function __makeSparseFile(path:String, length:Float):Bool {
		var directory = new java.io.File(path).getParentFile();
		var room:Float = haxe.Int64.toInt(directory.getUsableSpace() / 1048576) / 1024.0;
		if (room < 16) {
			return false;
		}

		var createNew:java.nio.file.OpenOption = cast java.nio.file.StandardOpenOption.CREATE_NEW;
		var write:java.nio.file.OpenOption = cast java.nio.file.StandardOpenOption.WRITE;
		var sparse:java.nio.file.OpenOption = cast java.nio.file.StandardOpenOption.SPARSE;
		var channel = java.nio.file.Files.newByteChannel(new java.io.File(path).toPath(), createNew, write, sparse);
		channel.position(haxe.Int64.fromFloat(length - 1));
		channel.write(java.nio.ByteBuffer.allocate(1));
		channel.close();
		return true;
	}
	#end

	public function testAThrowServingTheFirstHttp11RequestIsA500(async:Async):Void {
		// A cleartext HTTP/2 listener reads the first bytes to tell the
		// versions apart, and the handler it passes them to parses them inside
		// the catch every later read goes through, so what serving that request
		// throws does not go up through the socket's dispatch into the runtime's pump.
		var root = File.createTempDirectory();
		var config = new HTTPServerConfig("127.0.0.1", 0, root);
		config.http2Enabled = true;
		config.rateLimiter = new ThrowingRateLimiter();
		var server = new HTTPServer(config);

		HTTPTestSupport.exchangeEach(server, ["GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"], function(responses):Void {
			try server.close() catch (_:Dynamic) {}
			try root.deleteDirectory(true) catch (_:Dynamic) {}
			Assert.equals(500, responses[0].status);
			async.done();
		});
	}

	public function testHttp11IsStillServedOnAnHttp2Listener(async:Async):Void {
		// The listener offers both. A cleartext port cannot negotiate (RFC
		// 9113 3.1 retired the h2c upgrade), so this is decided by looking at
		// the first bytes, and an HTTP/1.1 request must come out the other
		// side unharmed rather than being met with frames it cannot read.
		var root = File.createTempDirectory();
		var indexFile = root.resolvePath("index.html");
		var fixture = new ByteArray();
		fixture.writeUtfBytes("Hello over h2");
		indexFile.save(fixture);

		var config = new HTTPServerConfig("127.0.0.1", 0, root, null, ["index.html"]);
		config.http2Enabled = true;

		var server = new HTTPServer(config);
		var client = new Socket();
		var response = "";
		var done = false;

		client.addEventListener(Event.CONNECT, _ -> {
			client.writeUtfBytes("GET /index.html HTTP/1.1\r\nHost: localhost\r\n\r\n");
			client.flush();
		});
		client.addEventListener(ProgressEvent.SOCKET_DATA, _ -> {
			if (client.bytesAvailable == 0) {
				return;
			}
			var chunk = new ByteArray();
			client.readBytes(chunk, 0, client.bytesAvailable);
			for (i in 0...chunk.length) {
				response += String.fromCharCode(chunk[i]);
			}
			if (response.indexOf("Hello over h2") >= 0) {
				done = true;
			}
		});

		HTTPTestSupport.connectThen(client, server, function():Void {
			HTTPTestSupport.pumpUntilAsync(() -> done, 5.0, function(_):Void {
				try client.close() catch (_:Dynamic) {}
				try server.close() catch (_:Dynamic) {}
				try root.deleteDirectory(true) catch (_:Dynamic) {}

				Assert.isTrue(response.indexOf("HTTP/1.1 200") == 0, "expected an HTTP/1.1 response, got: " + response.substr(0, 40));
				Assert.isTrue(response.indexOf("Hello over h2") >= 0);
				async.done();
			});
		});
	}

	// --------------------------------------------------- connection lifetime
	//
	// The sweep that closes quiet HTTP/2 connections must measure the quiet
	// on one clock. Sys.time() minus a haxe.Timer.stamp() is one clock on hl,
	// neko and jvm and two different ones on cpp and Node, where every
	// connection would read as idle since 1970 and be closed at the first
	// sweep, a quarter second in, with a request in flight or without. Every
	// exchange above is over before that sweep runs, so none of them could see
	// it; each case here outlasts it. Each also sets the allowance it is not
	// about so that judging by that one instead fails too: short where the
	// connection must survive, long where it must be closed.

	// Long enough to span several sweeps, which run every quarter second, and
	// well short of the allowance the surviving cases are judged by.
	private static inline var PAUSE:Float = 1.0;

	// The server's clock is Sys.time() on eval, hl and neko, which Windows
	// advances in steps of up to about 16 ms, so a close can read a little
	// early.
	private static inline var SLACK:Float = 0.1;

	public function testAnHttp2ConnectionIsNotReapedBetweenRequests(async:Async):Void {
		var session = new H2Session(config -> {
			config.keepAliveTimeout = 10;
			config.requestTimeout = 0.5;
		});

		session.start(() -> {
			session.request(1, "GET", "/index.html", true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.pause(PAUSE, () -> {
					// Sent only on a connection that is still there, so a reaped
					// one fails on what happened to it rather than on a write.
					if (!session.ended) {
						session.request(3, "GET", "/index.html", true);
					}
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.isFalse(session.ended, 'the server ended the connection after ${session.silence()}s of silence, under a 10s keepAliveTimeout');
						Assert.equals(200, session.status(3));
						Assert.equals("Hello over h2", session.body(3));
						async.done();
					});
				});
			});
		});
	}

	public function testAnHttp2RequestIsNotReapedWhileItsBodyIsArriving(async:Async):Void {
		// A slow upload: the headers now, the body after the pause, so a stream
		// is open throughout and requestTimeout is the allowance that applies.
		var session = new H2Session(config -> {
			config.requestTimeout = 10;
			config.keepAliveTimeout = 0.5;
			config.middleware = [(handler, next) -> handler.respond(200, "text/plain", "received " + handler.requestText)];
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false);
			session.pause(PAUSE, () -> {
				if (!session.ended) {
					session.data(1, "the rest");
				}
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.close();
					Assert.isFalse(session.ended, 'the server ended the connection after ${session.silence()}s of silence, under a 10s requestTimeout');
					Assert.equals(200, session.status(1));
					Assert.equals("received the rest", session.body(1));
					async.done();
				});
			});
		});
	}

	public function testAnIdleHttp2ConnectionIsReapedAfterKeepAliveTimeout(async:Async):Void {
		// The other half: whatever fixes the clock must leave the sweep able to
		// close a connection that really has gone quiet, and no sooner.
		var session = new H2Session(config -> {
			config.keepAliveTimeout = 1;
			config.requestTimeout = 10;
		});

		session.start(() -> {
			session.request(1, "GET", "/index.html", true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				// Silent from here. Waiting on the socket going, which is the
				// effect; the GOAWAY ahead of it is the courtesy.
				session.until(() -> session.dropped, () -> {
					session.close();
					Assert.equals(200, session.status(1));
					Assert.isTrue(session.dropped, "an idle HTTP/2 connection was never closed");
					Assert.isTrue(session.goAwayCode == H2ErrorCode.NO_ERROR, 'expected a GOAWAY with NO_ERROR before the close, got ${session.goAwayCode}');
					Assert.isTrue(session.silence() >= 1 - SLACK, 'closed after ${session.silence()}s of silence, inside its 1s keepAliveTimeout');
					async.done();
				}, 5.0);
			});
		});
	}

	public function testAStalledHttp2RequestIsAnswered408AfterRequestTimeout(async:Async):Void {
		// Headers promising a body that never comes. It is requestTimeout's to
		// end, as it is for an HTTP/1.1 request that stops arriving: answered
		// 408, on its own stream. The connection carries everything else, so
		// it is not the connection that goes.
		var session = new H2Session(config -> {
			config.requestTimeout = 1;
			config.keepAliveTimeout = 10;
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false);
			var opened:Float = haxe.Timer.stamp();
			session.until(() -> session.finished(1) || session.ended, () -> {
				var took:Float = session.finishedAt(1) - opened;
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(408, session.status(1), "a stalled HTTP/2 request was not answered 408");
					Assert.isTrue(took >= 1 - SLACK, 'answered after ${took}s, inside its 1s requestTimeout');
					Assert.equals(200, session.status(3), "the connection went with the stalled request");
					async.done();
				});
			}, 5.0);
		});
	}

	public function testAnHttp2BodyTrickledInIsHeldToRequestTimeout(async:Async):Void {
		// One byte of body every 0.4 s, under a requestTimeout of one second. A
		// frame read must not refresh the connection's clock, or the request
		// would still be open at 3.6 s and answered 200, where HTTP/1.1 answers
		// 408 at 1.05 s. The deadline is the stream's own, set when its headers
		// arrive, and nothing it sends moves it.
		var reached:Bool = false;
		var session = new H2Session(config -> {
			config.requestTimeout = 1;
			config.keepAliveTimeout = 10;
			config.middleware = [
				(handler, next) -> {
					if (handler.method == "POST") {
						reached = true;
					}
					handler.respond(200, "text/plain", "received " + handler.requestBody.length);
				}
			];
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false);
			var opened:Float = haxe.Timer.stamp();

			function drip():Void {
				if (session.finished(1) || session.ended || haxe.Timer.stamp() - opened > 4.0) {
					var took:Float = session.finishedAt(1) - opened;
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.equals(408, session.status(1), "a trickled body was not held to requestTimeout");
						Assert.isTrue(took >= 1 - SLACK && took < 2.5, 'answered after ${took}s under a 1s requestTimeout');
						Assert.isFalse(reached, "a request that missed its deadline reached middleware");
						Assert.equals(200, session.status(3), "the connection went with the late request");
						async.done();
					});
					return;
				}
				session.trickle(1, "x");
				session.pause(0.4, drip);
			}
			drip();
		});
	}

	public function testPingsDoNotKeepAnIdleHttp2ConnectionOpen(async:Async):Void {
		// Not every frame counts as activity, or a peer sending nothing but PING
		// could hold a connection past keepAliveTimeout for as long as it liked.
		var session = new H2Session(config -> {
			config.keepAliveTimeout = 1;
			config.requestTimeout = 10;
		});

		session.start(() -> {
			session.request(1, "GET", "/index.html", true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				var idleFrom:Float = session.finishedAt(1);

				function keepPinging():Void {
					if (session.ended || haxe.Timer.stamp() - idleFrom > 4.0) {
						var after:Float = (session.goAwayAt >= 0 ? session.goAwayAt : session.droppedAt) - idleFrom;
						session.close();
						Assert.equals(200, session.status(1));
						Assert.isTrue(session.ended, "PINGs held an idle HTTP/2 connection open past keepAliveTimeout");
						Assert.isTrue(after >= 1 - SLACK && after < 2.5, 'closed ${after}s after its last request, under a 1s keepAliveTimeout');
						async.done();
						return;
					}
					session.ping();
					session.pause(0.4, keepPinging);
				}
				keepPinging();
			});
		});
	}

	public function testKeepAliveMaxRequestsEndsAnHttp2Connection(async:Async):Void {
		// HTTP/2 honours keepAliveMaxRequests: the stream that reaches the
		// limit sends a GOAWAY as it opens, and the connection closes once the
		// streams it took have ended. A stream the client had already sent is
		// taken too, not refused with REFUSED_STREAM, which would lose a busy
		// client requests at every limit; and only once the client has answered
		// the PING after the first GOAWAY does the final one name the last stream.
		var session = new H2Session(config -> config.keepAliveMaxRequests = 2);

		session.start(() -> {
			// One write, so the third is on its way before the GOAWAY is read.
			session.requestAll([1, 3, 5], "GET", "/index.html");
			session.until(() -> session.dropped, () -> {
				session.close();
				Assert.equals(200, session.status(1));
				Assert.equals(200, session.status(3));
				Assert.equals(200, session.status(5), "a stream sent before the GOAWAY was read was not taken");
				Assert.equals(-1, session.resetCode(5));
				Assert.equals("2147483647,5", session.goAways.join(","), "the GOAWAYs did not say first none, then the last stream taken");
				Assert.equals(H2ErrorCode.NO_ERROR, session.goAwayCode);
				Assert.isTrue(session.dropped, "the connection outlived its last request");
				async.done();
			});
		});
	}

	public function testKeepAliveOffEndsAnHttp2ConnectionAfterOneRequest(async:Async):Void {
		// Off, the first stream ends the connection: what the client had
		// already sent with it is answered, and the connection then closes.
		var session = new H2Session(config -> config.keepAlive = false);

		session.start(() -> {
			session.requestAll([1, 3], "GET", "/index.html");
			session.until(() -> session.dropped, () -> {
				session.close();
				Assert.equals(200, session.status(1));
				Assert.equals(200, session.status(3), "a stream sent with the first was refused");
				Assert.equals(3, session.goAwayLastStream);
				Assert.isTrue(session.dropped, "the connection outlived its one request");
				async.done();
			});
		});
	}

	public function testAStreamOpenedAfterTheFinalGoAwayIsRefused(async:Async):Void {
		// Once the final GOAWAY has named the last stream, one opened after it
		// is refused, REFUSED_STREAM, and safe to send elsewhere (6.8). The
		// first stream's answer is held, so the connection is still there.
		var held:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			config.keepAlive = false;
			config.middleware = [(handler, next) -> {
				held = handler;
			}];
		});

		session.start(() -> {
			session.request(1, "GET", "/index.html", true);
			session.until(() -> session.goAways.length >= 2 || session.dropped, () -> {
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.dropped, () -> {
					if (held != null) {
						held.respond(200, "text/plain", "held");
					}
					session.until(() -> session.dropped, () -> {
						session.close();
						Assert.equals("2147483647,1", session.goAways.join(","));
						Assert.equals(7, session.resetCode(3), "a stream opened after the final GOAWAY was taken");
						Assert.equals(200, session.status(1));
						Assert.equals("held", session.body(1));
						async.done();
					});
				});
			});
		});
	}

	public function testAClientThatNeverAnswersThePingStillGetsTheFinalGoAway(async:Async):Void {
		// The final GOAWAY waits for the client to answer the PING after the
		// first; one that never answers gets it RETIRE_GRACE_SECONDS on, from
		// the server's sweep, whatever the timeouts are, and the connection
		// then closes: a client could otherwise keep it open for good.
		var session = new H2Session(config -> {
			config.keepAlive = false;
			config.requestTimeout = 0;
			config.keepAliveTimeout = 0;
		});
		session.answerPings = false;

		session.start(() -> {
			session.request(1, "GET", "/index.html", true);
			session.until(() -> session.finished(1) || session.dropped, () -> {
				session.pause(0.2, () -> {
					var waited:Bool = session.goAways.length == 1 && !session.dropped;
					var now:Float = haxe.Timer.stamp();
					@:privateAccess session.server.__sweep(now);
					// RETIRE_GRACE_SECONDS, two, and a second.
					@:privateAccess session.server.__sweep(now + 3);
					session.until(() -> session.dropped, () -> {
						session.close();
						Assert.equals(200, session.status(1));
						Assert.isTrue(waited, "the final GOAWAY did not wait for the PING's answer");
						Assert.equals("2147483647,1", session.goAways.join(","));
						Assert.isTrue(session.dropped, "the connection was kept for a client that never answered");
						async.done();
					});
				});
			});
		});
	}

	public function testAnHttp2ContentLengthPastTheLimitIsRefusedAtItsHeaders(async:Async):Void {
		// The limit is held against a request's declared body, not per DATA
		// frame only, which would invite a request declaring a body far past it
		// to send the first megabyte of it.
		var reached:Bool = false;
		var session = new H2Session(config -> {
			config.maxRequestBodySize = 10;
			config.middleware = [
				(handler, next) -> {
					if (handler.method == "POST") {
						reached = true;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "1000")]);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(413, session.status(1), "a declared body past the limit was not refused before it was sent");
					Assert.equals(0, session.resetCode(1), "the upload was not told to stop");
					Assert.isFalse(reached);
					Assert.equals(200, session.status(3));
					async.done();
				});
			});
		});
	}

	public function testOnExpectContinueIsAskedOfAnHttp2Request(async:Async):Void {
		// The hook is asked over HTTP/2 too, before the body is sent, which is
		// its job, rather than only once the whole body had arrived, or never.
		var asked:Int = 0;
		var session = new H2Session(config -> {
			config.onExpectContinue = handler -> {
				asked++;
				handler.respond(401, "text/plain", "sign in first");
				return false;
			};
			config.middleware = [(handler, next) -> handler.respond(200, "text/plain", "uploaded")];
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("expect", "100-continue"), new HpackHeader("content-length", "4")]);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(1, asked, "onExpectContinue was not asked");
					Assert.equals(401, session.status(1));
					Assert.equals("sign in first", session.body(1));
					Assert.equals(0, session.resetCode(1), "the body was not refused");
					Assert.equals(200, session.status(3));
					async.done();
				});
			});
		});
	}

	public function testAnHttp2RequestLetThroughIsToldToContinue(async:Async):Void {
		var session = new H2Session(config -> {
			config.onExpectContinue = handler -> handler.getHeader("authorization") == "Bearer ok";
			config.middleware = [(handler, next) -> handler.respond(200, "text/plain", "uploaded " + handler.requestText)];
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [
				new HpackHeader("expect", "100-continue"),
				new HpackHeader("authorization", "Bearer ok"),
				new HpackHeader("content-length", "4")
			]);
			session.until(() -> session.statuses(1).length > 0 || session.ended, () -> {
				session.data(1, "body");
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.close();
					Assert.same([100, 200], session.statuses(1), "expected a 100 and then the answer");
					Assert.equals("uploaded body", session.body(1));
					async.done();
				});
			});
		});
	}

	public function testAnHttp2RequestIsTimedFromItsHeaders(async:Async):Void {
		// The duration is measured from the request's first byte, as HTTP/1.1
		// measures it, not from when the body had arrived, which would record an
		// upload that took a second as taking none.
		var metrics = new crossbyte.metrics.Metrics();
		var session = new H2Session(config -> {
			config.metrics = metrics;
			config.middleware = [(handler, next) -> handler.respond(200, "text/plain", "ok")];
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false);
			session.pause(0.5, () -> {
				session.data(1, "late");
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.close();
					var seconds = metrics.histogram("http_request_seconds");
					Assert.equals(200, session.status(1));
					Assert.equals(1.0, seconds.count(), "the request was not timed");
					Assert.isTrue(seconds.sum() >= 0.5 - SLACK, 'recorded ${seconds.sum()}s for a request that took half a second to arrive');
					async.done();
				});
			});
		});
	}

	public function testAnHttp2MethodIsReadAsAnHttp11OneIs(async:Async):Void {
		// The method is upper-cased, as the HTTP/1.1 parser does and `method`
		// says, not taken as it came, which would refuse "get" 405 over HTTP/2
		// and serve it over HTTP/1.1.
		var seen:String = null;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					seen = handler.method;
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "get", "/index.html", true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.close();
				Assert.equals("GET", seen);
				Assert.equals(200, session.status(1));
				async.done();
			});
		});
	}

	public function testAnHttp2ProducerThatOutrunsItsClientHearsClose(async:Async):Void {
		// At the output cap the stream is reset, which under HTTP/1.1 is the
		// connection closing and so Event.CLOSE. Under HTTP/2 the connection
		// stays, so the producer is told by Event.CLOSE on its stream, or one
		// writing on a timer would write into a stream that refused everything,
		// for good.
		var heardClose:Bool = false;
		var accepted:Null<Bool> = null;
		var session = new H2Session(config -> {
			config.maxOutputBufferSize = 16 * 1024;
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath != "/flood") {
						next();
						return;
					}
					handler.addEventListener(crossbyte.events.Event.CLOSE, _ -> heardClose = true);
					var body = handler.beginResponse(200, "application/octet-stream");
					var big = new ByteArray();
					big.length = 128 * 1024;
					accepted = body.write(big);
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/flood", true);
			session.until(() -> heardClose || session.finished(1) || session.ended, () -> {
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.isFalse(accepted);
					Assert.isTrue(heardClose, "the producer was not told its response was ended");
					Assert.equals(2, session.resetCode(1), "the stream was not reset");
					Assert.equals(200, session.status(3));
					async.done();
				});
			});
		});
	}

	public function testAFileThatShrinksMidStreamEndsOnlyItsOwnStream(async:Async):Void {
		// The file pump gives up on a file that comes up short by resetting
		// its stream, not by closing the socket, which under HTTP/2 is the
		// connection every other stream is on: one file changing under a
		// download must not take down every request. A megabyte, so that most of
		// it is still on disk, unread, when it is cut: the pump reads ahead only
		// as far as its watermark.
		var size:Int = 1024 * 1024;
		var path:String = null;
		var session = new H2Session(config -> {
			var big = new ByteArray();
			for (i in 0...size) {
				big.writeByte(i & 0xFF);
			}
			var file = config.rootDirectory.resolvePath("big.bin");
			file.save(big);
			path = file.nativePath;
		});

		session.start(() -> {
			session.request(1, "GET", "/big.bin", true);
			// The first window's worth arrives, and the rest waits on the
			// client, the pump paused at its watermark with the file open.
			session.until(() -> session.received(1) >= 65535 || session.ended, () -> {
				__truncate(path, 1024);
				Assert.equals(1024, sys.FileSystem.stat(path).size, "the file could not be cut, so this case shows nothing");
				session.windowUpdate(0, 1 << 20);
				session.windowUpdate(1, 1 << 20);
				session.until(() -> session.finished(1) || session.ended, () -> {
					var endedWithIt:Bool = session.ended;
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.isFalse(endedWithIt, "the connection went with the stream whose file shrank");
						Assert.equals(2, session.resetCode(1), "the stream was not reset");
						Assert.isTrue(session.received(1) < size, "a file that shrank was sent whole");
						Assert.equals(200, session.status(3));
						async.done();
					});
				});
			});
		});
	}

	public function testAnHttp2DownloadResetByItsClientLetsGoOfItsFile(async:Async):Void {
		// The file pump resumes on its stream's writable callback, which a
		// reset drops, so a reset must stop it too: otherwise a client resetting
		// a large download would leave its file open, and its pump parked, for as
		// long as the connection lived.
		var held:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			__bigFile(config, 1024 * 1024);
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/big.bin") {
						held = handler;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/big.bin", true);
			session.until(() -> session.received(1) >= 65535 || session.ended, () -> {
				var pumping:Bool = held != null && @:privateAccess held.__streaming;
				session.reset(1);
				session.until(() -> (held != null && !@:privateAccess held.__streaming) || session.ended, () -> {
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.isTrue(pumping, "the download was not being pumped, so this shows nothing");
						Assert.isFalse(@:privateAccess held.__streaming, "a reset download kept its file open");
						Assert.equals(200, session.status(3));
						async.done();
					});
				}, 2.0);
			});
		});
	}

	public function testAStalledHttp2DownloadIsEndedAtTheStallDeadline(async:Async):Void {
		// The stall deadline (30 s without the client taking a byte) is checked
		// for HTTP/2 too, or a client that never opened its window would hold a
		// file, and a pump, per stream, for good.
		var held:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			__bigFile(config, 1024 * 1024);
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/big.bin") {
						held = handler;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/big.bin", true);
			session.until(() -> session.received(1) >= 65535 || session.ended, () -> {
				// The sweep, as it would run once the deadline has passed.
				@:privateAccess session.server.__sweep(haxe.Timer.stamp() + 31);
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.isFalse(held == null || @:privateAccess held.__streaming, "a stalled download was not ended");
						Assert.equals(2, session.resetCode(1), "the stalled stream was not reset");
						Assert.equals(200, session.status(3), "the connection went with the stalled stream");
						async.done();
					});
				});
			});
		});
	}

	public function testAStalledHttp2DownloadIsEndedWithBothTimeoutsOff(async:Async):Void {
		// requestTimeout and keepAliveTimeout at 0 set no deadline for what
		// they bound, and the stall deadline is not theirs: a download whose
		// client stops taking it is still ended, rather than checked only from
		// the walk those two arm, which with both off would look at nothing and
		// keep the file open for as long as the connection was. The deadline is
		// held in the past while this waits, as 30 s without a byte taken would
		// leave it: what is under test is whether the running server looks.
		var held:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			config.requestTimeout = 0;
			config.keepAliveTimeout = 0;
			__bigFile(config, 1024 * 1024);
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/big.bin") {
						held = handler;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/big.bin", true);
			session.until(() -> session.received(1) >= 65535 || session.ended, () -> {
				var pumping:Bool = held != null && @:privateAccess held.__streaming;
				session.until(() -> {
					if (held != null && @:privateAccess held.__streaming) {
						@:privateAccess held.__streamStallDeadline = haxe.Timer.stamp() - 1;
					}
					return session.finished(1) || session.ended;
				}, () -> {
					// Room on the connection for the next answer, whose body would
					// otherwise wait on the window the download spent: a response held,
					// and so swept.
					session.windowUpdate(0, 1 << 20);
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						// A few sweeps' worth, for it to find nothing left to do.
						session.pause(0.75, () -> {
							var stillSweeping:Bool = @:privateAccess session.server.__sweepArmed;
							session.close();
							Assert.isTrue(pumping, "the download was not being pumped, so this shows nothing");
							Assert.isFalse(@:privateAccess held.__streaming, "a stalled download outlived its deadline with both timeouts off");
							Assert.equals(2, session.resetCode(1), "the stalled stream was not reset");
							Assert.equals(200, session.status(3), "the connection went with the stalled stream");
							Assert.isFalse(stillSweeping, "the sweep kept running with both timeouts off and nothing being sent");
							async.done();
						});
					});
				}, 3.0);
			});
		});
	}

	#if (cpp || neko || hl || jvm)
	public function testAnHttp2ResponseStillGoingOutIsNotReapedAsIdle(async:Async):Void {
		// An HTTP/2 connection is idle from when what it sent has gone, not from
		// when its last stream ended, which for a client with a large window is
		// as soon as the last DATA is handed to the socket, the whole response
		// with it: a client slower to read it than keepAliveTimeout would have it
		// cut off by the idle close. The client is a plain socket the runtime
		// does not read, reading nothing until twice the idle allowance has
		// passed. (Not on Node, which has no such socket.)
		var size:Int = 24 * 1024 * 1024;
		var body = new ByteArray();
		body.length = size;
		var config = new HTTPServerConfig("127.0.0.1", 0);
		config.http2Enabled = true;
		config.keepAliveTimeout = 0.5;
		// Past the body, which is otherwise more than one connection may hold.
		config.maxOutputBufferSize = 32 * 1024 * 1024;
		config.middleware.push((handler, next) -> handler.respondBytes(200, "application/octet-stream", body));
		var server = new HTTPServer(config);

		var client = new sys.net.Socket();
		client.connect(new sys.net.Host("127.0.0.1"), server.localPort);
		var out = new BytesBuffer();
		out.addString(H2Connection.PREFACE);
		// INITIAL_WINDOW_SIZE as large as it goes, and the connection's window
		// opened as far: nothing but the socket holds the response back.
		var settings = Bytes.alloc(6);
		settings.set(1, 0x4);
		settings.set(2, 0x7F);
		settings.set(3, 0xFF);
		settings.set(4, 0xFF);
		settings.set(5, 0xFF);
		writeFrame(out, H2FrameType.SETTINGS, 0, 0, settings);
		var increment:Int = 0x7FFFFFFF - 65535;
		var credit = Bytes.alloc(4);
		credit.set(0, (increment >> 24) & 0x7F);
		credit.set(1, (increment >> 16) & 0xFF);
		credit.set(2, (increment >> 8) & 0xFF);
		credit.set(3, increment & 0xFF);
		writeFrame(out, H2FrameType.WINDOW_UPDATE, 0, 0, credit);
		writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | H2Flags.END_STREAM, 1, new HpackEncoder(4096).encode([
			new HpackHeader(":method", "GET"),
			new HpackHeader(":scheme", "http"),
			new HpackHeader(":authority", "127.0.0.1"),
			new HpackHeader(":path", "/big")
		]));
		client.output.write(out.getBytes());
		client.output.flush();

		// Parked: bytes in the server's socket it cannot send, the same count
		// for fifty passes.
		var pending:Int = -1;
		var still:Int = 0;
		HTTPTestSupport.pumpWallUntilAsync(function():Bool {
			var held:Int = -1;
			for (handler in @:privateAccess server.__activeHttp2) {
				held = @:privateAccess handler.__socket.outputBufferLength;
			}
			if (held > 0 && held == pending) {
				still++;
			} else {
				still = 0;
				pending = held;
			}
			return still >= 50;
		}, 10.0, function(parked:Bool):Void {
			var resumeAt:Float = haxe.Timer.stamp() + 1.0;
			HTTPTestSupport.pumpWallUntilAsync(() -> haxe.Timer.stamp() >= resumeAt, 3.0, function(_):Void {
				__readRawData(client, function(received:Int, ended:Bool):Void {
					try client.close() catch (_:Dynamic) {}
					try server.close() catch (_:Dynamic) {}
					Assert.isTrue(parked, "the response never waited on its client, so this shows nothing");
					Assert.equals(size, received, "the response was cut off");
					Assert.isTrue(ended, "the response did not end");
					async.done();
				});
			});
		});
	}

	/**
		Reads HTTP/2 frames off `client`, pumping between reads, until stream
		1's DATA ends or the server closes, then continues with the bytes of
		DATA stream 1 got and whether it ended.
	**/
	private static function __readRawData(client:sys.net.Socket, then:(Int, Bool) -> Void):Void {
		var inbound = new BytesBuffer();
		var parsedUpTo:Int = 0;
		var received:Int = 0;
		var ended:Bool = false;
		var closed:Bool = false;
		var chunk = Bytes.alloc(64 * 1024);
		HTTPTestSupport.pumpWallUntilAsync(function():Bool {
			var grew:Bool = false;
			while (!closed && sys.net.Socket.select([client], null, null, 0).read.length > 0) {
				var read:Int = 0;
				try {
					read = client.input.readBytes(chunk, 0, chunk.length);
				} catch (_:Dynamic) {
					closed = true;
				}
				if (read > 0) {
					inbound.addBytes(chunk, 0, read);
					grew = true;
				}
			}
			if (grew) {
				var all:Bytes = inbound.getBytes();
				var position:Int = parsedUpTo;
				while (position + H2Frame.HEADER_SIZE <= all.length) {
					var length:Int = H2Frame.lengthOf(all, position);
					if (position + H2Frame.HEADER_SIZE + length > all.length) {
						break;
					}
					var streamId:Int = ((all.get(position + 5) & 0x7F) << 24) | (all.get(position + 6) << 16) | (all.get(position + 7) << 8)
						| all.get(position + 8);
					if (all.get(position + 3) == (H2FrameType.DATA : Int) && streamId == 1) {
						received += length;
						if ((all.get(position + 4) & H2Flags.END_STREAM) != 0) {
							ended = true;
						}
					}
					position += H2Frame.HEADER_SIZE + length;
				}
				// Only what is still to be read on is kept.
				inbound = new BytesBuffer();
				inbound.addBytes(all, position, all.length - position);
				parsedUpTo = 0;
			}
			return ended || closed;
		}, 15.0, _ -> then(received, ended));
	}
	#end

	public function testAnHttp2ResponseItsClientTakesNoneOfIsGivenUp(async:Async):Void {
		// A response written whole (respond() with a body under the output cap)
		// that its stream's window holds back must not wait on its client's
		// WINDOW_UPDATE with no deadline at all, where a client that paused the
		// stream, or never meant to read it, would hold a megabyte here for as
		// long as the connection lasted. It is given up at the stall deadline, as
		// a file the client takes nothing of is: the stream reset, its bytes let
		// go, and the connection carrying on. Both timeouts are off, so nothing
		// else could end it.
		var size:Int = 1024 * 1024;
		var body = new ByteArray();
		body.length = size;
		var session = new H2Session(config -> {
			config.requestTimeout = 0;
			config.keepAliveTimeout = 0;
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/big") {
						handler.respondBytes(200, "application/octet-stream", body);
						return;
					}
					next();
				}
			];
		});

		session.start(() -> {
			// Room on the connection, and none on the stream past its first
			// window: the client has paused this one stream.
			session.windowUpdate(0, 16 << 20);
			session.request(1, "GET", "/big", true);
			session.until(() -> session.received(1) >= 65535 || session.ended, () -> {
				var held:Int = __heldBy(session.server);
				// The sweep, as it would run once the deadline has passed.
				@:privateAccess session.server.__sweep(haxe.Timer.stamp() + 31);
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						var after:Int = __heldBy(session.server);
						session.close();
						Assert.isTrue(held >= size - 65535, 'only $held bytes were held back, so this shows nothing');
						Assert.equals(2, session.resetCode(1), "a response its client took none of was not given up");
						Assert.equals(0, after, '$after bytes of it were kept');
						Assert.equals(200, session.status(3), "the connection went with the stream");
						async.done();
					});
				}, 2.0);
			});
		});
	}

	public function testAnHttp2ConnectionWhoseWindowStaysShutLetsGoOfWhatItHolds(async:Async):Void {
		// The same with no window opened at all: the first 64 KB spend the
		// connection's window, and nothing on the connection can be sent
		// again until the client gives more. At the stall deadline every
		// response waiting on it is reset, and the requests waiting for room
		// (the connection holds its cap) are refused, REFUSED_STREAM: never
		// handed to the application, so safe to send again, rather than
		// answered into a window that is not opening. The connection itself
		// carries on, for a client that comes back to it.
		var size:Int = 1024 * 1024;
		var body = new ByteArray();
		body.length = size;
		var served:Int = 0;
		var session = new H2Session(config -> {
			config.requestTimeout = 0;
			config.keepAliveTimeout = 0;
			config.maxOutputBufferSize = 1536 * 1024;
			config.middleware = [
				(handler, next) -> {
					served++;
					handler.respondBytes(200, "application/octet-stream", body);
				}
			];
		});

		var streams:Array<Int> = [1, 3, 5, 7];
		session.start(() -> {
			session.requestAll(streams, "GET", "/big");
			session.ping();
			session.until(() -> session.pingAcks > 0 || session.ended, () -> {
				var servedWhileHeld:Int = served;
				var held:Int = __heldBy(session.server);
				// The sweep, as it would run once the deadline has passed.
				@:privateAccess session.server.__sweep(haxe.Timer.stamp() + 31);
				session.until(() -> Lambda.foreach(streams, id -> session.finished(id)) || session.ended, () -> {
					var after:Int = __heldBy(session.server);
					// Still answering.
					session.ping();
					session.until(() -> session.pingAcks > 1 || session.ended, () -> {
						session.close();
						Assert.equals(2, servedWhileHeld, '$servedWhileHeld requests were handed over with nothing taken');
						Assert.isTrue(held >= 2 * size - 65535, 'only $held bytes were held back, so this shows nothing');
						Assert.equals(2, session.resetCode(1), "a response waiting on a shut window was not given up");
						Assert.equals(2, session.resetCode(3), "a response waiting on a shut window was not given up");
						Assert.equals(7, session.resetCode(5), "a request waiting for room was not refused");
						Assert.equals(7, session.resetCode(7), "a request waiting for room was not refused");
						Assert.equals(0, after, '$after bytes were kept');
						Assert.equals(2, served, "a refused request reached the application");
						Assert.isFalse(session.ended, "the connection went with its streams");
						async.done();
					});
				}, 2.0);
			});
		});
	}

	public function testTheOutputGaugesCountWhatAnHttp2StreamHolds(async:Async):Void {
		// The output-buffer gauges count what an HTTP/2 connection holds in its
		// streams' queues, behind flow control, not only its socket: a megabyte
		// waiting on a stream's window must not read as nothing.
		var size:Int = 1024 * 1024;
		var body = new ByteArray();
		body.length = size;
		var metrics = new crossbyte.metrics.Metrics();
		var session = new H2Session(config -> {
			config.metrics = metrics;
			config.middleware = [(handler, next) -> handler.respondBytes(200, "application/octet-stream", body)];
		});

		session.start(() -> {
			session.windowUpdate(0, 16 << 20);
			session.request(1, "GET", "/big", true);
			session.until(() -> session.received(1) >= 65535 || session.ended, () -> {
				var text:String = metrics.toPrometheus();
				session.close();
				var total:Float = __gauge(text, "http_output_buffer_bytes_total");
				var max:Float = __gauge(text, "http_output_buffer_bytes_max");
				Assert.isTrue(total >= size - 65535, 'the total gauge read $total with ${size - 65535} bytes held');
				Assert.isTrue(max >= size - 65535, 'the max gauge read $max with ${size - 65535} bytes held');
				async.done();
			});
		});
	}

	/** The value `name` has in Prometheus text, or -1. */
	private static function __gauge(text:String, name:String):Float {
		for (line in text.split("\n")) {
			if (StringTools.startsWith(line, name + " ")) {
				return Std.parseFloat(line.substr(name.length + 1));
			}
		}
		return -1;
	}

	public function testAnHttp2ConnectionHoldsNoMoreThanItsOutputCap(async:Async):Void {
		// maxOutputBufferSize is per connection, and holds over HTTP/2 too:
		// otherwise each stream's response would wait whole on its client's
		// window, up to the cap apiece, so a client that opened 128 streams and
		// no window would hold 128 times the cap (a gigabyte at the default).
		// Past the cap a connection's next requests wait to be handed to the
		// application, as an HTTP/1.1 connection's next request waits behind the
		// response going out, and go on as the client takes what is held.
		var size:Int = 100 * 1024;
		var cap:Int = 256 * 1024;
		var body = new ByteArray();
		body.length = size;
		var served:Int = 0;
		var session = new H2Session(config -> {
			config.maxOutputBufferSize = cap;
			config.middleware = [
				(handler, next) -> {
					served++;
					handler.respondBytes(200, "application/octet-stream", body);
				}
			];
		});

		var streams:Array<Int> = [for (i in 0...20) 1 + i * 2];
		session.start(() -> {
			session.requestAll(streams, "GET", "/big");
			// Answered once everything before it has been read.
			session.ping();
			session.until(() -> session.pingAcks > 0 || session.ended, () -> {
				var servedWhileHeld:Int = served;
				var held:Int = __heldBy(session.server);
				// Now the client takes all of it.
				session.windowUpdate(0, 16 << 20);
				for (id in streams) {
					session.windowUpdate(id, 16 << 20);
				}
				session.until(() -> Lambda.foreach(streams, id -> session.finished(id)) || session.ended, () -> {
					session.close();
					Assert.isTrue(servedWhileHeld <= Math.ceil(cap / size) + 1, '$servedWhileHeld requests were handed over with nothing taken');
					Assert.isTrue(held <= cap + size, 'the connection held $held bytes, past its cap of $cap and one response');
					var whole:Int = 0;
					for (id in streams) {
						if (session.status(id) == 200 && session.received(id) == size) {
							whole++;
						}
					}
					Assert.equals(streams.length, whole, "not every request was answered once the client read");
					Assert.equals(streams.length, served);
					async.done();
				}, 10.0);
			});
		});
	}

	public function testALongPollOutlivesTheRequestTimeout(async:Async):Void {
		// An open stream whose request has arrived does not count as a request
		// still arriving, or a long poll answered after requestTimeout would find
		// its connection closed with a GOAWAY, and every other stream on it gone
		// too. A request that has arrived is the application's to answer, as
		// over HTTP/1.1. Answered by the test rather than by a timer: the harness
		// runs the runtime's clock faster than the wall clock the timeout is kept on.
		var held:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			config.requestTimeout = 0.5;
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/poll") {
						held = handler;
						return;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/poll", true);
			session.until(() -> held != null || session.ended, () -> {
				// Three times the request timeout, with the answer still owed.
				session.pause(1.5, () -> {
					var endedWhileWaiting:Bool = session.ended;
					if (held != null) {
						held.respond(200, "text/plain", "late");
					}
					session.until(() -> session.finished(1) || session.ended, () -> {
						session.close();
						Assert.isFalse(endedWhileWaiting, "the connection was closed under a request being answered");
						Assert.equals(200, session.status(1));
						Assert.equals("late", session.body(1));
						async.done();
					});
				});
			});
		});
	}

	public function testAnHttp2ResponseIsWrittenAsItGoes(async:Async):Void {
		// The body goes out as DATA while the stream stays open; only
		// endResponse ends it.
		var held:HTTPResponseStream = null;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					held = handler.beginResponse(200, "text/event-stream");
					held.writeText("one ");
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/events", true);
			session.until(() -> session.body(1) == "one " || session.ended, () -> {
				var openAfterFirst:Bool = !session.finished(1);
				held.writeText("two");
				held.end();
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.close();
					Assert.equals(200, session.status(1));
					Assert.isTrue(openAfterFirst, "the stream ended with the first write");
					Assert.equals("one two", session.body(1));
					Assert.isNull(session.header(1, "content-length"));
					async.done();
				});
			});
		});
	}

	public function testAnHttp2ProducerHearsItsStreamReset(async:Async):Void {
		// A client that cancels one stream leaves the connection up, so the
		// connection closing is not how a producer on that stream would ever
		// find out. It hears Event.CLOSE, and can write no more.
		var held:HTTPRequestHandler = null;
		var events:HTTPResponseStream = null;
		var heardClose:Bool = false;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/events") {
						held = handler;
						handler.addEventListener(crossbyte.events.Event.CLOSE, _ -> heardClose = true);
						events = handler.beginResponse(200, "text/event-stream");
						events.writeText("first");
						return;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/events", true);
			session.until(() -> session.body(1) == "first" || session.ended, () -> {
				session.reset(1);
				session.until(() -> heardClose || session.ended, () -> {
					var accepted:Bool = events.writeText("after");
					var connected:Bool = held.connected || events.connected;
					// The connection carries on for everything else.
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.isTrue(heardClose, "the producer was not told its stream was reset");
						Assert.isFalse(accepted);
						Assert.isFalse(connected);
						Assert.equals(200, session.status(3));
						async.done();
					});
				});
			});
		});
	}

	public function testAProducerHearsTheServerResetItsStream(async:Async):Void {
		// A stream the server resets is as over as one the client resets, and
		// the producer hears it the same way: otherwise one the server reset for
		// the client's protocol error (DATA on a stream the client had ended,
		// STREAM_CLOSED) would hear nothing until it next wrote, and one waiting
		// on an event to write never would.
		var closes:Int = 0;
		var events:HTTPResponseStream = null;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/events") {
						handler.addEventListener(crossbyte.events.Event.CLOSE, _ -> closes++);
						events = handler.beginResponse(200, "text/event-stream");
						events.writeText("first");
						return;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/events", true);
			session.until(() -> session.body(1) == "first" || session.ended, () -> {
				session.trickle(1, "after the end");
				session.until(() -> closes > 0 || session.ended, () -> {
					var heardBeforeWriting:Int = closes;
					var accepted:Bool = events.writeText("after");
					// The connection carries on for everything else.
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						// The connection closing as well, which must not tell it again.
						HTTPTestSupport.pumpMoreAsync(5, () -> {
							Assert.equals(5, session.resetCode(1), "the server did not reset the stream, so this shows nothing");
							Assert.equals(1, heardBeforeWriting, "the producer was not told its stream was reset");
							Assert.isFalse(accepted);
							Assert.equals(1, closes, "CLOSE was dispatched " + closes + " times");
							Assert.equals(200, session.status(3));
							async.done();
						});
					});
				}, 2.0);
			});
		});
	}

	public function testAStreamTheServerResetsLetsGoOfItsFile(async:Async):Void {
		// A download parked on the client's window, whose stream the server
		// then resets for a WINDOW_UPDATE of nothing (PROTOCOL_ERROR). The
		// reset drops the stream's writable callback, which is all the pump
		// was waiting on, so without more it would hold the file until the stall
		// deadline, and, with both timeouts off, for as long as the connection lived.
		var held:HTTPRequestHandler = null;
		var closes:Int = 0;
		var session = new H2Session(config -> {
			__bigFile(config, 1024 * 1024);
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/big.bin") {
						held = handler;
						handler.addEventListener(crossbyte.events.Event.CLOSE, _ -> closes++);
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/big.bin", true);
			session.until(() -> session.received(1) >= 65535 || session.ended, () -> {
				var pumping:Bool = held != null && @:privateAccess held.__streaming;
				session.windowUpdate(1, 0);
				session.until(() -> (held != null && !@:privateAccess held.__streaming) || session.ended, () -> {
					var stillPumping:Bool = held != null && @:privateAccess held.__streaming;
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						HTTPTestSupport.pumpMoreAsync(5, () -> {
							Assert.isTrue(pumping, "the download was not being pumped, so this shows nothing");
							Assert.equals(1, session.resetCode(1), "the server did not reset the stream, so this shows nothing");
							Assert.isFalse(stillPumping, "a download whose stream the server reset kept its file open");
							Assert.equals(1, closes, "CLOSE was dispatched " + closes + " times");
							Assert.equals(200, session.status(3));
							async.done();
						});
					});
				}, 2.0);
			});
		});
	}

	public function testAThrowServingAnHttp2RequestIsAnswered500(async:Async):Void {
		// What a request's serving throws outside any middleware (here the rate
		// limiter's key) is answered 500, as over HTTP/1.1, not reset
		// INTERNAL_ERROR, which would give the client no status at all for a
		// request the server could still answer.
		var session = new H2Session(config -> {
			config.rateLimitKey = handler -> {
				if (handler.requestPath == "/broken") {
					throw "the key broke";
				}
				return null;
			};
		});

		session.start(() -> {
			session.request(1, "GET", "/broken", true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(-1, session.resetCode(1), "the stream was reset rather than answered");
					Assert.equals(500, session.status(1));
					Assert.equals(200, session.status(3), "the connection did not carry on");
					async.done();
				});
			});
		});
	}

	public function testAThrowServingAnHttp2RequestAfterItsBodyIsAnswered500(async:Async):Void {
		// The same for a request weighed at its headers and carried on when
		// its body arrives. The throw is a status listener's, on the response
		// the request was first given.
		var thrown:Bool = false;
		var session = new H2Session(config -> {
			config.onExpectContinue = handler -> {
				handler.addEventListener(crossbyte.events.HTTPStatusEvent.HTTP_RESPONSE_STATUS, _ -> {
					if (!thrown) {
						thrown = true;
						throw "the listener broke";
					}
				});
				return true;
			};
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("expect", "100-continue")]);
			session.until(() -> session.statuses(1).length > 0 || session.ended, () -> {
				session.data(1, "the body");
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.close();
					Assert.isTrue(thrown, "the listener never threw, so this shows nothing");
					Assert.equals(-1, session.resetCode(1), "the stream was reset rather than answered");
					Assert.equals("100,500", session.statuses(1).join(","));
					async.done();
				});
			});
		});
	}

	public function testAnHttp2ResponseCutShortIsResetNotAnsweredAgain():Void {
		// A write that throws after a response's head has gone out leaves no
		// status to say so with: a 500 would go in behind the head, and from a
		// middleware its text would go out as the 200's body, ended as though
		// whole. The stream is reset, from a middleware or from the files.
		for (routed in [true, false]) {
			var frames:Array<H2Frame> = __servedThroughABreakingWrite(routed);
			var types:Array<String> = [for (frame in frames) frame.type.toString()];
			var label:String = routed ? "from a middleware" : "from the files";
			Assert.equals("HEADERS,RST_STREAM", types.join(","), label + ": stream 1 got " + types.join(","));
			var reset:Null<H2Frame> = frames.length > 0 ? frames[frames.length - 1] : null;
			if (reset != null && reset.type == H2FrameType.RST_STREAM) {
				Assert.equals(2, reset.payload.get(3), label + ": the stream was reset with " + reset.payload.get(3));
			}
		}
	}

	public function testAClientsGoAwayStillGetsTheResponsesItIsOwed(async:Async):Void {
		// A client's GOAWAY is not the end of the connection: what it sends after
		// it is still read, and responses still go out, so a request being
		// answered gets its answer, and one whose body is still arriving is
		// served. RFC 9113 6.8: the streams it opened still complete; it opens no
		// more, and once they have, the connection closes.
		var working:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/work") {
						working = handler;
						return;
					}
					handler.respond(200, "text/plain", "got " + handler.requestText);
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/work", true);
			session.request(3, "POST", "/upload", false);
			session.until(() -> working != null || session.ended, () -> {
				// NO_ERROR, and no stream of the server's to process: a
				// client is never pushed one.
				session.goAway(0, 0);
				// The rest of stream 3's request, sent after the GOAWAY.
				session.data(3, "the body");
				// A stream it opens after its own GOAWAY is refused.
				session.request(5, "GET", "/index.html", true);
				session.until(() -> (session.finished(3) && session.finished(5)) || session.dropped, () -> {
					var droppedEarly:Bool = session.dropped;
					if (working != null) {
						working.respond(200, "text/plain", "done");
					}
					session.until(() -> session.dropped, () -> {
						session.close();
						Assert.isFalse(droppedEarly, "the connection closed with a response still owed");
						Assert.equals(200, session.status(1), "the response being worked on was dropped");
						Assert.equals("done", session.body(1));
						Assert.equals(200, session.status(3), "a body sent after the GOAWAY was not read");
						Assert.equals("got the body", session.body(3));
						Assert.equals(7, session.resetCode(5), "a stream opened after the GOAWAY was not refused");
						Assert.isTrue(session.dropped, "the connection outlived its last stream");
						async.done();
					}, 3.0);
				});
			});
		});
	}

	public function testAClientsGoAwayForAnErrorEndsTheConnection(async:Async):Void {
		// A GOAWAY carrying an error says the client is closing: §5.4.1 has it
		// close the connection once it has sent one, so the server closes too,
		// rather than keeping the socket, with a stream open, for good.
		var working:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					working = handler;
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/work", true);
			session.until(() -> working != null || session.ended, () -> {
				var started:Float = haxe.Timer.stamp();
				session.goAway(1, 0);
				session.until(() -> session.dropped, () -> {
					var took:Float = haxe.Timer.stamp() - started;
					session.close();
					Assert.isTrue(session.dropped, "a client's GOAWAY for an error left the connection open");
					Assert.isTrue(took < 1.0, 'closed ${took}s after the GOAWAY');
					async.done();
				}, 3.0);
			});
		});
	}

	public function testAMalformedGoAwayIsAConnectionError(async:Async):Void {
		// §6.8: a GOAWAY belongs to the connection, stream 0, and carries at
		// least eight bytes. One on a stream is a PROTOCOL_ERROR, and the
		// connection is closed, not taken as the end of the connection and kept
		// open, saying nothing.
		var session = new H2Session(config -> {});

		session.start(() -> {
			session.frame(H2FrameType.GOAWAY, 0, 1, Bytes.alloc(8));
			session.until(() -> session.dropped, () -> {
				session.close();
				Assert.equals(H2ErrorCode.PROTOCOL_ERROR, session.goAwayCode, "the server's GOAWAY said " + session.goAwayCode);
				Assert.isTrue(session.dropped, "a malformed GOAWAY left the connection open");
				async.done();
			}, 3.0);
		});
	}

	public function testACloseListenerAddedAfterItsStreamWasResetHearsIt(async:Async):Void {
		// A stream reset while nothing listened (by its client here) is told to
		// a CLOSE listener added after it, once, in a later turn rather than from
		// inside addEventListener; otherwise the listener would be registered for
		// a stream already gone, and hear only the connection closing, whenever
		// that came. The listener the HTTPResponseStream doc adds after
		// beginResponse is one such, and its producer would run on.
		var held:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/poll") {
						held = handler;
						return;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/poll", true);
			session.until(() -> held != null || session.ended, () -> {
				session.reset(1);
				session.until(() -> (held != null && !held.connected) || session.ended, () -> {
					var heard:Int = 0;
					var events = held.beginResponse(200, "text/event-stream");
					held.addEventListener(crossbyte.events.Event.CLOSE, _ -> heard++);
					var heardInsideTheCall:Int = heard;
					session.until(() -> heard > 0 || session.ended, () -> {
						var heardBeforeTheClose:Int = heard;
						session.request(3, "GET", "/index.html", true);
						session.until(() -> session.finished(3) || session.ended, () -> {
							session.close();
							// The connection closing as well, which must not tell it again.
							HTTPTestSupport.pumpMoreAsync(5, () -> {
								Assert.isFalse(events.connected);
								Assert.equals(0, heardInsideTheCall, "CLOSE was dispatched from inside addEventListener");
								Assert.equals(1, heardBeforeTheClose, "a listener added after the reset did not hear CLOSE");
								Assert.equals(1, heard, "CLOSE was dispatched " + heard + " times");
								Assert.equals(200, session.status(3));
								async.done();
							});
						});
					}, 2.0);
				});
			});
		});
	}

	public function testACloseListenerAddedAfterTheServerResetItsStreamHearsIt(async:Async):Void {
		// The same for a stream the server reset (for DATA after the client
		// had ended it, STREAM_CLOSED) before anything listened.
		var held:HTTPRequestHandler = null;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/poll") {
						held = handler;
						return;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/poll", true);
			session.until(() -> held != null || session.ended, () -> {
				session.trickle(1, "after the end");
				session.until(() -> !held.connected || session.ended, () -> {
					var late:Int = 0;
					held.addEventListener(crossbyte.events.Event.CLOSE, _ -> late++);
					// And the reset itself here, which on Node comes a turn later.
					session.until(() -> (late > 0 && session.resetCode(1) >= 0) || session.ended, () -> {
						var lateBeforeTheClose:Int = late;
						session.close();
						HTTPTestSupport.pumpMoreAsync(5, () -> {
							Assert.equals(5, session.resetCode(1), "the server did not reset the stream, so this shows nothing");
							Assert.equals(1, lateBeforeTheClose, "a listener added after the server's reset did not hear CLOSE");
							Assert.equals(1, late, "CLOSE was dispatched " + late + " times");
							async.done();
						});
					}, 2.0);
				});
			});
		});
	}

	public function testAListenerAddedAfterCloseWentOutHearsItOnce(async:Async):Void {
		// One listener hears the reset as it happens; a second, added after,
		// is told in a later turn, alone. The connection closing then tells
		// neither again, nor does the second's watch make the first hear CLOSE twice.
		var held:HTTPRequestHandler = null;
		var first:Int = 0;
		var session = new H2Session(config -> {
			config.middleware = [
				(handler, next) -> {
					if (handler.requestPath == "/poll") {
						held = handler;
						handler.addEventListener(crossbyte.events.Event.CLOSE, _ -> first++);
						return;
					}
					next();
				}
			];
		});

		session.start(() -> {
			session.request(1, "GET", "/poll", true);
			session.until(() -> held != null || session.ended, () -> {
				session.reset(1);
				session.until(() -> first > 0 || session.ended, () -> {
					var second:Int = 0;
					held.addEventListener(crossbyte.events.Event.CLOSE, _ -> second++);
					session.until(() -> second > 0 || session.ended, () -> {
						var secondBeforeTheClose:Int = second;
						session.close();
						HTTPTestSupport.pumpMoreAsync(5, () -> {
							Assert.equals(1, secondBeforeTheClose, "a listener added after CLOSE went out did not hear it");
							Assert.equals(1, first, "the first listener heard CLOSE " + first + " times");
							Assert.equals(1, second, "the second listener heard CLOSE " + second + " times");
							async.done();
						});
					}, 2.0);
				});
			});
		});
	}

	public function testARefusalWhoseAnswerThrowsIsResetAsAnError(async:Async):Void {
		// A request refused at its headers (a Content-Length past the limit)
		// whose 413 throws, and whose 500 then throws as well, has no answer at
		// all, so its stream is reset INTERNAL_ERROR, as one whose serving throws
		// after its body is, not NO_ERROR, which is §8.1's way of saying a
		// response is complete and the rest of the body is not wanted.
		var session = new H2Session(config -> {
			config.maxRequestBodySize = 10;
			config.rateLimitKey = handler -> {
				if (handler.requestPath == "/upload") {
					handler.addEventListener(crossbyte.events.HTTPStatusEvent.HTTP_RESPONSE_STATUS, _ -> throw "the listener broke");
				}
				return null;
			};
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "100")]);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(-1, session.status(1), "an answer went out after all, so this shows nothing");
					Assert.equals(2, session.resetCode(1), "a stream refused with no answer was reset " + session.resetCode(1));
					Assert.equals(200, session.status(3), "the connection did not carry on");
					async.done();
				});
			});
		});
	}

	public function testACallersFieldsStandInPlaceOfTheServersOverHttp2(async:Async):Void {
		// One of each, and a HEAD's length, as over HTTP/1.1.
		var session = new H2Session(config -> {
			config.middleware.push(function(handler:HTTPRequestHandler, _:?Dynamic->Void):Void {
				handler.respondBytes(200, null, new ByteArray(), [
					new crossbyte.url.URLRequestHeader("Server", "origin"),
					new crossbyte.url.URLRequestHeader("X-Content-Type-Options", ""),
					new crossbyte.url.URLRequestHeader("Content-Length", "123")
				]);
			});
		});

		session.start(() -> {
			session.request(1, "HEAD", "/a", true);
			session.request(3, "GET", "/a", true);
			session.until(() -> (session.finished(1) && session.finished(3)) || session.ended, () -> {
				session.close();
				Assert.equals("origin", session.header(1, "server"));
				Assert.isNull(session.header(1, "x-content-type-options"));
				Assert.isNull(session.header(1, "content-type"));
				Assert.equals("123", session.header(1, "content-length"), "a HEAD's length was not taken");
				Assert.equals(200, session.status(3));
				Assert.notEquals("123", session.header(3, "content-length"), "a length the body does not have went out");
				async.done();
			});
		});
	}

	public function testOnRequestHeadIsAskedAheadOfTheBodysLimit(async:Async):Void {
		// As over HTTP/1.1, on each stream by itself: refused for what it is,
		// a request hears that, not that its body is too large.
		var routed:Array<String> = [];
		var session = new H2Session(config -> {
			config.maxRequestBodySize = 10;
			config.onRequestHead = handler -> {
				if (handler.requestPath == "/refused") {
					handler.respond(421, "text/plain", "Misdirected Request");
					return false;
				}
				return handler.requestPath != "/silent";
			};
			config.middleware.push(function(handler:HTTPRequestHandler, _:?Dynamic->Void):Void {
				routed.push(handler.requestPath);
				handler.respond(200, "text/plain", "got " + handler.requestBody.length);
			});
		});

		session.start(() -> {
			session.request(1, "POST", "/refused", false, [new HpackHeader("content-length", "100")]);
			session.request(3, "GET", "/refused", true);
			session.request(5, "GET", "/silent", true);
			session.request(7, "POST", "/fine", false, [new HpackHeader("content-length", "100")]);
			session.request(9, "POST", "/fine", false, [new HpackHeader("content-length", "2")]);
			session.data(9, "hi");
			session.until(() -> (session.finished(1) && session.finished(3) && session.finished(5) && session.finished(7) && session.finished(9))
				|| session.ended, () -> {
				session.close();
				Assert.equals(421, session.status(1), "a refused request heard about its length");
				Assert.equals(421, session.status(3));
				Assert.equals(403, session.status(5), "a false with no answer was not 403");
				Assert.equals(413, session.status(7), "a body past the limit was let through");
				Assert.equals(200, session.status(9));
				Assert.equals("got 2", session.body(9));
				Assert.equals("/fine", routed.join(","), "a refused request reached the chain");
				async.done();
			});
		});
	}

	public function testABodyIsReadAsItArrivesOverHttp2(async:Async):Void {
		// At its headers the request goes to the chain, and each DATA to the
		// reader as it comes, with no window withheld, so a body past what
		// could be held goes through.
		var got:StringBuf = new StringBuf();
		var total:Int = 0;
		var ended:Int = 0;
		var routedBefore:Int = -1;
		var body:Bytes = Bytes.alloc(3 * 1024 * 1024);
		for (i in 0...body.length) {
			body.set(i, i & 0xFF);
		}
		var sum:Int = 0;
		var session = new H2Session(config -> {
			config.maxRequestBodySize = body.length;
			config.http2MaxRequestBodyBuffer = body.length;
			config.onRequestHead = handler -> {
				var reader:HTTPBodyReader = handler.streamRequestBody();
				reader.onData = (data, offset, length) -> {
					for (i in 0...length) {
						sum = (sum + data[offset + i]) & 0xFFFFFF;
					}
					total += length;
					return true;
				};
				reader.onEnd = () -> {
					ended++;
					handler.respond(200, "text/plain", "got " + total);
				};
				return true;
			};
			config.middleware.push(function(handler:HTTPRequestHandler, _:?Dynamic->Void):Void {
				routedBefore = total;
			});
		});
		var expected:Int = 0;
		for (i in 0...body.length) {
			expected = (expected + (i & 0xFF)) & 0xFFFFFF;
		}

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", Std.string(body.length))]);
			session.upload(1, body, sent -> {
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.close();
					Assert.equals(body.length, sent);
					Assert.equals(200, session.status(1));
					Assert.equals('got ${body.length}', session.body(1));
					Assert.equals(body.length, total);
					Assert.equals(expected, sum, "the bytes did not arrive as they were sent");
					Assert.equals(1, ended);
					Assert.equals(0, routedBefore, "the chain waited for the body");
					async.done();
				});
			}, 15.0);
		});
	}

	/**
		A `multipart/form-data` upload read part by part over HTTP/2: a part
		stopped in the middle of a frame has the rest kept, and on `resume`
		every part arrives whole, nothing counted once it has.
	**/
	public function testAMultipartUploadIsReadPartByPart(async:Async):Void {
		var form:Null<MultipartReader> = null;
		var seen:Array<String> = [];
		var fileBytes:Int = 0;
		var fileSum:Int = 0;
		var stopped:Bool = false;
		var file:Bytes = Bytes.alloc(300 * 1024);
		var expected:Int = 0;
		for (i in 0...file.length) {
			file.set(i, i % 253);
			expected = (expected + (i % 253)) & 0xFFFFFF;
		}
		var session = new H2Session(config -> {
			config.maxRequestBodySize = 1024 * 1024;
			config.onRequestHead = handler -> {
				form = new MultipartReader(handler);
				form.onPart = part -> {
					seen.push(part.name);
					part.onData = (data, offset, length) -> {
						if (part.isFile) {
							for (i in 0...length) {
								fileSum = (fileSum + data[offset + i]) & 0xFFFFFF;
							}
							fileBytes += length;
							return true;
						}
						seen.push(part.name + "=" + MultipartFormTest.text(data, offset, length));
						if (!stopped) {
							stopped = true;
							return false;
						}
						return true;
					};
				};
				form.onEnd = () -> handler.respond(200, "text/plain", "got " + fileBytes);
				return true;
			};
			config.middleware.push(function(_:HTTPRequestHandler, _:?Dynamic->Void):Void {});
		});

		var open:Bytes = MultipartFormTest.bytes('--zz\r\nContent-Disposition: form-data; name="note"\r\n\r\nhi\r\n'
			+ '--zz\r\nContent-Disposition: form-data; name="doc"; filename="d.bin"\r\n\r\n');
		var close:Bytes = MultipartFormTest.bytes("\r\n--zz--\r\n");
		var body:Bytes = Bytes.alloc(open.length + file.length + close.length);
		body.blit(0, open, 0, open.length);
		body.blit(open.length, file, 0, file.length);
		body.blit(open.length + file.length, close, 0, close.length);
		var first:Int = 1000;

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [
				new HpackHeader("content-type", "multipart/form-data; boundary=zz"),
				new HpackHeader("content-length", Std.string(body.length))
			]);
			session.dataBytes(1, body.sub(0, first), false);
			session.spent(1, first);
			session.until(() -> stopped, () -> {
				session.pause(0.2, () -> {
					Assert.same(["note", "note=hi"], seen, "a stopped part let the next through");
					Assert.isTrue(form.paused);
					Assert.isTrue(session.server.heldRequestBodyBytes > 0, "what was kept is not counted");
					form.resume();
					session.upload(1, body.sub(first, body.length - first), sent -> {
						session.until(() -> session.finished(1) || session.ended, () -> {
							var held:Float = session.server.heldRequestBodyBytes;
							session.close();
							Assert.equals(200, session.status(1));
							Assert.same(["note", "note=hi", "doc"], seen);
							Assert.equals(file.length, fileBytes);
							Assert.equals(expected, fileSum, "the file did not arrive as it was sent");
							Assert.equals(0.0, held, "something was still counted once the body was read");
							async.done();
						});
					}, 15.0);
				});
			});
		});
	}

	public function testAPausedBodyHoldsItsStreamToItsWindow(async:Async):Void {
		// Stopped, a stream gets no more window: what the client can send is
		// what was open, and it is held to deliver on resume. Another stream on
		// the connection goes on, since the wait is this one's alone.
		var reader:Null<HTTPBodyReader> = null;
		var total:Int = 0;
		var ended:Int = 0;
		var body:Bytes = Bytes.alloc(4 * 1024 * 1024);
		var session = new H2Session(config -> {
			config.maxRequestBodySize = body.length;
			config.onRequestHead = handler -> {
				if (handler.requestPath == "/other") {
					return true;
				}
				reader = handler.streamRequestBody();
				reader.onData = (_, _, length) -> {
					total += length;
					return total < 100 * 1024;
				};
				reader.onEnd = () -> {
					ended++;
					handler.respond(200, "text/plain", "got " + total);
				};
				return true;
			};
			config.middleware.push(function(handler:HTTPRequestHandler, _:?Dynamic->Void):Void {
				if (handler.requestPath == "/other") {
					handler.respond(200, "text/plain", "other");
				}
			});
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", Std.string(body.length))]);
			session.upload(1, body, sent -> {
				Assert.isTrue(sent < body.length, "a stopped stream took everything: " + sent);
				Assert.isTrue(reader.paused, "the reader was not stopped");
				var atPause:Int = total;

				session.request(3, "GET", "/other", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					Assert.equals(200, session.status(3), "a stopped stream held up the connection");
					Assert.equals(atPause, total, "a stopped reader was given more");

					reader.onData = (_, _, length) -> {
						total += length;
						return true;
					};
					reader.resume();
					session.upload(1, body.sub(sent, body.length - sent), _ -> {
						session.until(() -> session.finished(1) || session.ended, () -> {
							session.close();
							Assert.equals(200, session.status(1));
							Assert.equals(body.length, total, "bytes were lost across the stop");
							Assert.equals(1, ended);
							async.done();
						});
					}, 15.0);
				});
			}, 3.0);
		});
	}

	public function testAnAnswerBeforeTheBodyEndsResetsItsStreamNoError(async:Async):Void {
		// The response is complete, so the rest of the body is not wanted: a
		// reset NO_ERROR, 8.1, after the answer rather than in place of it.
		var aborted:Int = 0;
		var session = new H2Session(config -> {
			config.onRequestHead = handler -> {
				var reader:HTTPBodyReader = handler.streamRequestBody();
				reader.onData = (_, _, _) -> {
					handler.respond(200, "text/plain", "enough");
					return true;
				};
				reader.onAbort = () -> aborted++;
				return true;
			};
			config.middleware.push(function(_:HTTPRequestHandler, _:?Dynamic->Void):Void {});
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "100")]);
			session.trickle(1, "hi");
			session.until(() -> session.resetCode(1) >= 0 || session.ended, () -> {
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(200, session.status(1), "the answer did not go out");
					Assert.equals("enough", session.body(1));
					Assert.equals(0, session.resetCode(1), "the stream was reset " + session.resetCode(1));
					Assert.equals(1, aborted);
					async.done();
				});
			});
		});
	}

	public function testAClientResetAbortsTheBody(async:Async):Void {
		var aborted:Int = 0;
		var heard:Int = 0;
		var session = new H2Session(config -> {
			config.onRequestHead = handler -> {
				var reader:HTTPBodyReader = handler.streamRequestBody();
				reader.onData = (_, _, length) -> {
					heard += length;
					return true;
				};
				reader.onAbort = () -> aborted++;
				return true;
			};
			config.middleware.push(function(_:HTTPRequestHandler, _:?Dynamic->Void):Void {});
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "100")]);
			session.trickle(1, "hi");
			session.until(() -> heard == 2 || session.ended, () -> {
				session.reset(1);
				session.until(() -> aborted > 0 || session.ended, () -> {
					session.close();
					Assert.equals(1, aborted, "a reset was not heard");
					async.done();
				});
			});
		});
	}

	public function testAStreamedBodyIsHeldToItsLimitAndLength(async:Async):Void {
		// maxRequestBodySize holds for a body not held here, and so does
		// content-length, which a proxy passing the bytes on is trusting.
		var aborted:Int = 0;
		var session = new H2Session(config -> {
			config.maxRequestBodySize = 10;
			config.onRequestHead = handler -> {
				var reader:HTTPBodyReader = handler.streamRequestBody();
				reader.onData = (_, _, _) -> true;
				reader.onEnd = () -> handler.respond(200, "text/plain", "ok");
				reader.onAbort = () -> aborted++;
				return true;
			};
			config.middleware.push(function(_:HTTPRequestHandler, _:?Dynamic->Void):Void {});
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false);
			session.trickle(1, "more than ten bytes");
			session.request(3, "POST", "/upload", false, [new HpackHeader("content-length", "5")]);
			session.trickle(3, "toolong");
			session.request(5, "POST", "/upload", false, [new HpackHeader("content-length", "5")]);
			session.data(5, "shrt");
			session.until(() -> (session.finished(1) && session.finished(3) && session.finished(5)) || session.ended, () -> {
				session.close();
				Assert.equals(413, session.status(1), "a body past the limit was taken");
				Assert.equals(1, session.resetCode(3), "more than its content-length was taken: " + session.resetCode(3));
				Assert.equals(1, session.resetCode(5), "less than its content-length ended it: " + session.resetCode(5));
				Assert.equals(3, aborted);
				async.done();
			});
		});
	}

	public function testAStreamedBodyHasItsDeadlinesExceptWhileStopped(async:Async):Void {
		// A silent body is 408 on its stream. One its reader has stopped is
		// not: the wait is not its client's.
		var aborted:Array<String> = [];
		var stopped:Null<HTTPBodyReader> = null;
		var session = new H2Session(config -> {
			config.requestTimeout = 0;
			config.requestIdleTimeout = 0.3;
			config.onRequestHead = handler -> {
				var path:String = handler.requestPath;
				var reader:HTTPBodyReader = handler.streamRequestBody();
				reader.onData = (_, _, _) -> path != "/stopped";
				reader.onEnd = () -> handler.respond(200, "text/plain", "ok");
				reader.onAbort = () -> aborted.push(path);
				if (path == "/stopped") {
					stopped = reader;
				}
				return true;
			};
			config.middleware.push(function(_:HTTPRequestHandler, _:?Dynamic->Void):Void {});
		});

		session.start(() -> {
			session.request(1, "POST", "/silent", false, [new HpackHeader("content-length", "4")]);
			session.request(3, "POST", "/stopped", false, [new HpackHeader("content-length", "4")]);
			session.trickle(3, "hi");
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.pause(0.6, () -> {
					Assert.equals(408, session.status(1), "a silent stream was not timed out");
					Assert.equals("/silent", aborted.join(","), "a stopped stream was timed out");
					Assert.isFalse(session.finished(3), "a stopped stream was answered");

					session.data(3, "ya");
					stopped.onData = (_, _, _) -> true;
					stopped.resume();
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.equals(200, session.status(3));
						async.done();
					});
				});
			}, 5.0);
		});
	}

	public function testARequestRefusedPastTheHookAbortsItsReaderOverHttp2(async:Async):Void {
		// Nothing of it was read, so onEnd is not what hears. Its stream is
		// reset once, by what refused it.
		var ended:Int = 0;
		var aborted:Int = 0;
		var session = new H2Session(config -> {
			config.maxRequestBodySize = 10;
			config.onRequestHead = handler -> {
				var reader:HTTPBodyReader = handler.streamRequestBody();
				reader.onEnd = () -> ended++;
				reader.onAbort = () -> aborted++;
				return true;
			};
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "100")]);
			session.until(() -> session.resetCode(1) >= 0 || session.ended, () -> {
				session.request(3, "GET", "/index.html", false);
				session.data(3, "");
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(413, session.status(1));
					Assert.equals(0, session.resetCode(1), "the stream was reset " + session.resetCode(1));
					Assert.equals(0, ended, "a body that was never read ended");
					Assert.equals(1, aborted);
					async.done();
				});
			});
		});
	}

	public function testAReaderIsTheApplicationsToAnswerOverHttp2(async:Async):Void {
		// No middleware: the hook and the reader are the whole application.
		var session = new H2Session(config -> {
			config.onRequestHead = handler -> {
				var reader:HTTPBodyReader = handler.streamRequestBody();
				reader.onData = (_, _, _) -> true;
				reader.onEnd = () -> handler.respond(201, "text/plain", "stored");
				return true;
			};
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "4")]);
			session.trickle(1, "hi");
			session.pause(0.1, () -> {
				session.data(1, "ya");
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.close();
					Assert.equals(201, session.status(1));
					async.done();
				});
			});
		});
	}

	public function testAHeldBodyGetsNoWindowFromASettingsAck(async:Async):Void {
		// A first window smaller than the protocol's, so the client's
		// acknowledgement has every stream's window opened again, where one
		// held for its reader is to get none until it goes on.
		var reader:Null<HTTPBodyReader> = null;
		var session = new H2Session(config -> {
			config.onRequestHead = handler -> {
				reader = handler.streamRequestBody();
				reader.onEnd = () -> handler.respond(200, "text/plain", "ok");
				return true;
			};
		});
		session.ackSettings = false;

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "500000")]);
			session.until(() -> reader != null || session.ended, () -> {
				var before:Int = session.streamWindow(1);
				session.ackSettings = true;
				session.until(() -> true, () -> {
					// Answered once all that came before it has been read.
					session.ping();
					session.until(() -> session.pingAcks > 0 || session.ended, () -> {
						var after:Int = session.streamWindow(1);
						session.close();
						Assert.equals(before, after, "a held stream was given window");
						async.done();
					});
				});
			});
		});
	}

	public function testABodilessRequestEndsItsReaderOverHttp2(async:Async):Void {
		var ended:Int = 0;
		var session = new H2Session(config -> {
			config.onRequestHead = handler -> {
				handler.streamRequestBody().onEnd = () -> {
					ended++;
					handler.respond(200, "text/plain", "ok");
				};
				return true;
			};
			config.middleware.push(function(_:HTTPRequestHandler, _:?Dynamic->Void):Void {});
		});

		session.start(() -> {
			session.request(1, "GET", "/a", true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.close();
				Assert.equals(200, session.status(1));
				Assert.equals(1, ended);
				async.done();
			});
		});
	}

	public function testAStreamThatFallsSilentIs408AndTheOthersGoOn(async:Async):Void {
		// requestIdleTimeout is each stream's, and answered on that stream.
		var session = new H2Session(config -> {
			config.requestTimeout = 0;
			config.requestIdleTimeout = 0.3;
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "4")]);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.request(3, "GET", "/index.html", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals(408, session.status(1), "a silent stream was not timed out");
					Assert.equals(200, session.status(3), "the connection did not carry on");
					async.done();
				});
			}, 5.0);
		});
	}

	public function testTheRequestTargetIsTheStreamsPath(async:Async):Void {
		// :path as it came, with or without a body to come, on a handler a
		// connection may keep from stream to stream.
		var targets:Array<String> = [];
		var ports:Array<Int> = [];
		var session = new H2Session(config -> {
			config.middleware.push(function(handler:HTTPRequestHandler, _:?Dynamic->Void):Void {
				targets.push(handler.requestTarget);
				ports.push(handler.remotePort);
				handler.respond(200, "text/plain", "ok");
			});
		});

		session.start(() -> {
			session.request(1, "GET", "/a%2Fb/../c?x=1", true);
			session.until(() -> session.finished(1) || session.ended, () -> {
				session.request(3, "GET", "/empty?", true);
				session.until(() -> session.finished(3) || session.ended, () -> {
					session.close();
					Assert.equals("/a%2Fb/../c?x=1", targets[0]);
					Assert.equals("/empty?", targets[1]);
					Assert.isTrue(ports[0] > 0, "no port was read");
					Assert.equals(ports[0], ports[1], "one connection read two ports");
					async.done();
				});
			});
		});
	}

	public function testALengthPastAnIntIs413(async:Async):Void {
		// As over HTTP/1.1: digits no Int can hold are a length, and too large.
		// The stream was reset PROTOCOL_ERROR, as though the request were
		// malformed. With no body to come it does not match the DATA it
		// carried, which is malformed whatever the number.
		var session = new H2Session(_ -> {});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "5000000000")]);
			session.request(3, "POST", "/upload", true, [new HpackHeader("content-length", "5000000000")]);
			session.request(5, "POST", "/upload", false, [new HpackHeader("content-length", "5000000000x")]);
			session.until(() -> (session.finished(1) && session.finished(3) && session.finished(5)) || session.ended, () -> {
				session.close();
				Assert.equals(413, session.status(1), "a length past an Int was not refused as too large");
				Assert.equals(-1, session.status(3), "a length with no body behind it was answered");
				Assert.equals(1, session.resetCode(3), "a length with no body behind it was reset " + session.resetCode(3));
				Assert.equals(-1, session.status(5), "a field of more than digits was answered");
				Assert.equals(1, session.resetCode(5), "a field of more than digits was reset " + session.resetCode(5));
				async.done();
			});
		});
	}

	public function testARefusalIsCompleteBeforeItsStreamIsReset(async:Async):Void {
		// A refusal at the headers asks the client to stop sending its body
		// with a reset, NO_ERROR, which §8.1 allows after a complete response.
		// The reset waits for the answer to end: sent straight after the answer
		// was handed over, it would cut off an answer the client's window could
		// not take whole (an errorDocument of 100 KB) after its first 64 KB.
		var page = new ByteArray();
		for (i in 0...100 * 1024) {
			page.writeByte(0x61 + (i % 26));
		}
		var session = new H2Session(config -> {
			config.maxRequestBodySize = 10;
			var document = config.rootDirectory.resolvePath("error.html");
			document.save(page);
			config.errorDocument = document;
		});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "100")]);
			session.until(() -> session.received(1) >= 65535 || session.finished(1) || session.ended, () -> {
				var resetEarly:Int = session.resetCode(1);
				session.windowUpdate(0, 1 << 20);
				session.windowUpdate(1, 1 << 20);
				session.until(() -> session.resetCode(1) >= 0 || session.ended, () -> {
					session.close();
					Assert.equals(413, session.status(1));
					Assert.equals(-1, resetEarly, "the stream was reset before its answer had all gone out");
					Assert.equals(page.length, session.received(1), "the answer was cut short");
					Assert.equals(0, session.resetCode(1), "the stream was not reset NO_ERROR once answered");
					async.done();
				});
			});
		});
	}

	/**
		The frames written for stream 1 of one GET for `/index.html` through an
		`H2ConnectionHandler`, on a socket that throws when the response's
		first DATA is written: answered by a middleware, or, with none, by the
		files.
	**/
	private static function __servedThroughABreakingWrite(routed:Bool):Array<H2Frame> {
		var root = File.createTempDirectory();
		var fixture = new ByteArray();
		fixture.writeUtfBytes("Hello over h2");
		root.resolvePath("index.html").save(fixture);

		var config = new HTTPServerConfig("127.0.0.1", 0, root, null, ["index.html"]);
		config.http2Enabled = true;
		if (routed) {
			config.middleware.push((handler, next) -> handler.respond(200, "text/plain", "routed"));
		}
		var socket = new BreakingDataSocket(1);
		var connection = new crossbyte._internal.http.H2ConnectionHandler(socket, config);

		var out = new BytesBuffer();
		out.addString(H2Connection.PREFACE);
		writeFrame(out, H2FrameType.SETTINGS, 0, 0, Bytes.alloc(0));
		var block = new HpackEncoder(4096).encode([
			new HpackHeader(":method", "GET"),
			new HpackHeader(":scheme", "http"),
			new HpackHeader(":authority", "127.0.0.1"),
			new HpackHeader(":path", "/index.html")
		]);
		writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | H2Flags.END_STREAM, 1, block);
		socket.arrive(out.getBytes());
		connection.close();
		try root.deleteDirectory(true) catch (_:Dynamic) {}

		var written = socket.writtenSoFar();
		var frames:Array<H2Frame> = [];
		var position = 0;
		while (position + H2Frame.HEADER_SIZE <= written.length) {
			var frame = H2Frame.read(written, position);
			position += H2Frame.HEADER_SIZE + H2Frame.lengthOf(written, position);
			if (frame.streamId == 1) {
				frames.push(frame);
			}
		}
		return frames;
	}

	// ---------------------------------------------------------------- driver

	/**
	 * Runs one request against a real `HTTPServer` over a real socket.
	 *
	 * The client side is hand-built rather than `H2Connection`, because that
	 * one blocks on reads and this has to run on the same runtime loop as the
	 * server it is talking to.
	 */
	private function exchange(async:Async, method:String, path:String, body:Null<String>, configure:Null<HTTPServerConfig->Void>,
			done:(Int, Map<String, String>, Bytes) -> Void, largeFileSize:Int = 0):Void {
		var root = File.createTempDirectory();
		var indexFile = root.resolvePath("index.html");
		var fixture = new ByteArray();
		fixture.writeUtfBytes("Hello over h2");
		indexFile.save(fixture);

		if (largeFileSize > 0) {
			var big = new ByteArray();
			for (i in 0...largeFileSize) {
				big.writeByte(i % 251);
			}
			root.resolvePath("big.bin").save(big);
		}

		var config = new HTTPServerConfig("127.0.0.1", 0, root, null, ["index.html"]);
		config.http2Enabled = true;
		if (configure != null) {
			configure(config);
		}

		var server = new HTTPServer(config);
		var client = new Socket();
		var inbound = new BytesBuffer();
		var inboundLength = 0;
		var parsedUpTo = 0;
		var finished = false;
		var pendingCredit = 0;

		var decoder = new HpackDecoder(4096);
		var status = -1;
		var headers = new Map<String, String>();
		var payload = new BytesBuffer();
		var payloadLength = 0;

		// One teardown shared by the success path and the timeout path.
		// The document root is a temp directory of our own making, and a
		// driver that leaks one per request leaks thousands over a week of
		// runs.
		var shutdown = function():Void {
			try {
				client.close();
			} catch (_:Dynamic) {}
			try {
				server.close();
			} catch (_:Dynamic) {}
			try {
				root.deleteDirectory(true);
			} catch (_:Dynamic) {}
		};

		client.addEventListener(Event.CONNECT, _ -> {
			var out = new BytesBuffer();
			out.addString(H2Connection.PREFACE);
			writeFrame(out, H2FrameType.SETTINGS, 0, 0, Bytes.alloc(0));

			var encoder = new HpackEncoder(4096);
			var block = encoder.encode([
				new HpackHeader(":method", method),
				new HpackHeader(":scheme", "http"),
				new HpackHeader(":authority", "127.0.0.1"),
				new HpackHeader(":path", path)
			]);

			var hasBody = body != null && body.length > 0;
			writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | (hasBody ? 0 : H2Flags.END_STREAM), 1, block);
			if (hasBody) {
				writeFrame(out, H2FrameType.DATA, H2Flags.END_STREAM, 1, Bytes.ofString(body));
			}

			var bytes = out.getBytes();
			var wrapper = new ByteArray();
			wrapper.writeBytes(bytes, 0, bytes.length);
			client.writeBytes(wrapper, 0, wrapper.length);
			client.flush();
		});

		client.addEventListener(ProgressEvent.SOCKET_DATA, _ -> {
			if (finished || client.bytesAvailable == 0) {
				return;
			}

			var chunk = new ByteArray();
			client.readBytes(chunk, 0, client.bytesAvailable);
			for (i in 0...chunk.length) {
				inbound.addByte(chunk[i]);
			}
			inboundLength += chunk.length;

			// Kept whole and re-read from a running offset. Re-parsing from
			// the top each time counts every earlier frame again, which a
			// single-frame response hides completely and a transfer spread
			// over many reads does not.
			var all = inbound.getBytes();
			inbound = new BytesBuffer();
			inbound.addBytes(all, 0, all.length);

			var position = parsedUpTo;
			while (position + H2Frame.HEADER_SIZE <= all.length) {
				var length = H2Frame.lengthOf(all, position);
				if (position + H2Frame.HEADER_SIZE + length > all.length) {
					break;
				}

				var frame = H2Frame.read(all, position);
				position += H2Frame.HEADER_SIZE + length;
				parsedUpTo = position;

				if (frame.type == H2FrameType.HEADERS && frame.streamId == 1) {
					for (field in decoder.decode(frame.payload)) {
						if (field.name == ":status") {
							status = Std.parseInt(field.value);
						} else {
							headers.set(field.name, field.value);
						}
					}
				} else if (frame.type == H2FrameType.DATA && frame.streamId == 1) {
					payload.addBytes(frame.payload, 0, frame.payload.length);
					payloadLength += frame.payload.length;

					// The client half of flow control, and only where a body actually
					// needs it: without this a transfer past the opening window stops and
					// never resumes (correctly, which is what makes it the thing under test).
					if (largeFileSize > 0 && frame.payload.length > 0) {
						pendingCredit += frame.payload.length;
					}
				}

				if (frame.streamId == 1 && frame.has(H2Flags.END_STREAM)) {
					finished = true;
					var received:Bytes = payloadLength > 0 ? payload.getBytes() : Bytes.alloc(0);
					shutdown();
					done(status, headers, received);
					return;
				}
			}

		});

		HTTPTestSupport.connectThen(client, server, function():Void {
			// Credit goes out from the pump, not from the socket's own data
			// dispatch: writing to a socket while it is delivering a read
			// throws, and swallowing that only turns a visible failure into a
			// transfer that stalls for no stated reason.
			HTTPTestSupport.pumpUntilAsync(function():Bool {
				if (pendingCredit > 0 && !finished && client.connected) {
					var credit = pendingCredit;
					pendingCredit = 0;
					sendWindowUpdate(client, 0, credit);
					sendWindowUpdate(client, 1, credit);
				}
				return finished;
			}, 10.0, function(reached:Bool):Void {
				if (!reached && !finished) {
					finished = true;
					shutdown();
					Assert.fail("Timed out waiting for the HTTP/2 response");
					async.done();
				}
			});
		});
	}

	public function testAnHttp2ConnectionHoldsNoMoreRequestBodyThanItsBudget(async:Async):Void {
		// A body may not grow to maxRequestBodySize on every stream with both
		// windows opened again as each byte arrives, or a client uploading
		// slowly on every stream would make the server hold a megabyte apiece
		// (128 MB on 128 streams) and, with requestTimeout off, for as long as it
		// liked. Eight uploads of a megabyte, from a client keeping to the
		// windows and stopping each a byte short: at the defaults the connection
		// holds no more than its 4 MB budget and refuses none of them, and once
		// the client goes on, every one arrives whole. They do not all fit at
		// once, so some wait for window while the others go first.
		var size:Int = 1024 * 1024;
		var count:Int = 8;
		var bodies:Map<Int, Bytes> = new Map();
		var session = new H2Session(config -> {
			config.requestTimeout = 0;
			config.keepAliveTimeout = 0;
			config.middleware = [(handler, next) -> handler.respond(200, "text/plain", "got " + handler.requestBody.length)];
		});

		session.start(() -> {
			for (i in 0...count) {
				var id:Int = 1 + i * 2;
				bodies.set(id, Bytes.alloc(size));
				session.request(id, "POST", "/upload", false, [new HpackHeader("content-length", Std.string(size))]);
			}
			session.uploadAll(bodies, 1, () -> {
				var held:Int = __requestBodyHeldBy(session.server);
				var refused:Int = Lambda.count([for (id in bodies.keys()) id], id -> session.resetCode(id) >= 0);
				session.uploadAll(bodies, 0, () -> {
					var whole:Int = Lambda.count([for (id in bodies.keys()) id], id -> session.status(id) == 200 && session.body(id) == 'got $size');
					session.close();
					Assert.isTrue(held >= 2 * size, 'only $held bytes were held, so this shows nothing');
					Assert.isTrue(held <= 4 * 1024 * 1024, 'one connection held $held bytes of request body');
					Assert.equals(0, refused, "an upload keeping to its windows was refused");
					Assert.equals(count, whole, 'only $whole of the $count uploads arrived whole');
					async.done();
				}, 30.0);
			});
		});
	}

	public function testDataPastAnHttp2StreamsWindowIsAFlowControlError(async:Async):Void {
		// A client must keep to the windows the server opened: one that ignored
		// them would send whatever it liked, and what the windows held the
		// connection to would mean nothing. A stream sent past its window is
		// reset FLOW_CONTROL_ERROR, and the connection carries on. Its
		// content-length is what its window is opened to.
		var session = new H2Session(config -> {});

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", "100000")]);
			session.ping();
			session.until(() -> session.pingAcks > 0 || session.ended, () -> {
				session.dataBytes(1, Bytes.alloc(100000 + 65536), false);
				session.until(() -> session.finished(1) || session.ended, () -> {
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						session.close();
						Assert.equals(3, session.resetCode(1), "DATA past the stream's window was taken");
						Assert.equals(200, session.status(3), "the connection went with the stream");
						async.done();
					});
				});
			});
		});
	}

	public function testAnHttp2UploadLeftWaitingForWindowIsRefusedAtTheStallDeadline(async:Async):Void {
		// Room for request bodies goes to the oldest stream first, so a newer
		// one can be left waiting for window, and when the bodies ahead of it
		// stop coming it would wait for good: requestTimeout is off. Two
		// megabyte uploads whose client sends nothing take the budget; two more
		// spend their first windows and wait. At the stall deadline, nothing
		// having moved, those two are refused with REFUSED_STREAM (never
		// handed to the application, so safe to send again), and the two
		// still holding windows are left be.
		var size:Int = 1024 * 1024;
		var session = new H2Session(config -> {
			config.requestTimeout = 0;
			config.keepAliveTimeout = 0;
		});

		session.start(() -> {
			for (id in [1, 3, 5, 7]) {
				session.request(id, "POST", "/upload", false, [new HpackHeader("content-length", Std.string(size))]);
			}
			var waiting:Map<Int, Bytes> = [5 => Bytes.alloc(size), 7 => Bytes.alloc(size)];
			session.uploadAll(waiting, 0, () -> {
				var answeredBefore:Bool = session.finished(5) || session.finished(7);
				// The sweep, once to set its clock and once past the deadline.
				var now:Float = haxe.Timer.stamp();
				@:privateAccess session.server.__sweep(now);
				@:privateAccess session.server.__sweep(now + 31);
				session.until(() -> (session.finished(5) && session.finished(7)) || session.ended, () -> {
					session.request(9, "GET", "/index.html", true);
					session.until(() -> session.finished(9) || session.ended, () -> {
						session.close();
						Assert.isFalse(answeredBefore, "the uploads were not left waiting, so this shows nothing");
						Assert.equals(7, session.resetCode(5), "an upload left waiting for window was not refused");
						Assert.equals(7, session.resetCode(7), "an upload left waiting for window was not refused");
						Assert.equals(-1, session.resetCode(1), "an upload holding its window was refused");
						Assert.equals(-1, session.resetCode(3), "an upload holding its window was refused");
						Assert.equals(200, session.status(9), "the connection went with the streams");
						async.done();
					});
				}, 2.0);
			});
		});
	}

	public function testAnHttp2UploadWaitsForRoomEveryConnectionShares(async:Async):Void {
		// maxRequestBodyMemory is every connection's together. With it taken
		// (by other connections; here, charged directly), an upload's
		// connection window is not opened past the 64 KB the protocol gives it,
		// so a client keeping to its windows stops there and the server holds
		// no more of it. Once room comes back, the window opens and the upload
		// arrives whole, and nothing of it stays counted once it is answered.
		var size:Int = 200 * 1024;
		var config:Null<HTTPServerConfig> = null;
		var session = new H2Session(c -> {
			config = c;
			c.maxRequestBodySize = 256 * 1024;
			c.maxRequestBodyMemory = 256 * 1024;
			c.requestTimeout = 0;
			c.keepAliveTimeout = 0;
			c.middleware = [(handler, next) -> handler.respond(200, "text/plain", "got " + handler.requestBody.length)];
		});
		var memory = @:privateAccess config.__bodyMemory;
		memory.charge(256 * 1024);

		session.start(() -> {
			var bodies:Map<Int, Bytes> = [1 => Bytes.alloc(size)];
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", Std.string(size))]);
			session.uploadAll(bodies, 0, () -> {
				var heldWhileFull:Int = __requestBodyHeldBy(session.server);
				var finishedWhileFull:Bool = session.finished(1);
				var starved:Bool = Lambda.exists([for (h in @:privateAccess session.server.__activeHttp2) h], h -> @:privateAccess h.__connection.starved);
				memory.release(256 * 1024);
				session.uploadAll(bodies, 0, () -> {
					session.until(() -> memory.held == 0, () -> {
						var heldAfter:Float = memory.held;
						session.close();
						Assert.isFalse(finishedWhileFull, "the upload finished with no room for it");
						Assert.isTrue(starved, "the connection did not wait for room");
						Assert.isTrue(heldWhileFull <= 65535, 'the connection held $heldWhileFull bytes with no room');
						Assert.equals(200, session.status(1));
						Assert.equals('got $size', session.body(1));
						Assert.equals(0.0, heldAfter, "what was answered stayed counted");
						async.done();
					});
				}, 10.0);
			});
		});
	}

	public function testAnHttp2UploadLateWhileWaitingForRoomIsRefusedToBeSentAgain(async:Async):Void {
		// requestTimeout passing while the connection's window waited for room
		// is the server's wait: a body not yet handed to the application is
		// reset REFUSED_STREAM, which tells the client it may send it again,
		// rather than answered 408. The connection carries on.
		var size:Int = 200 * 1024;
		var config:Null<HTTPServerConfig> = null;
		var session = new H2Session(c -> {
			config = c;
			c.maxRequestBodySize = 256 * 1024;
			c.maxRequestBodyMemory = 256 * 1024;
			c.requestTimeout = 1;
			c.middleware = [(handler, next) -> handler.respond(200, "text/plain", "got " + handler.requestBody.length)];
		});
		var memory = @:privateAccess config.__bodyMemory;
		memory.charge(256 * 1024);

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", Std.string(size))]);
			session.uploadAll([1 => Bytes.alloc(size)], 0, () -> {
				@:privateAccess session.server.__sweep(haxe.Timer.stamp() + 2);
				session.until(() -> session.finished(1) || session.ended, () -> {
					memory.release(256 * 1024);
					session.request(3, "GET", "/index.html", true);
					session.until(() -> session.finished(3) || session.ended, () -> {
						var heldAfter:Float = memory.held;
						session.close();
						Assert.equals(7, session.resetCode(1), "an upload late from waiting for room was not refused to be sent again");
						Assert.equals(-1, session.status(1), "it was answered");
						Assert.equals(200, session.status(3), "the connection went with the stream");
						Assert.equals(0.0, heldAfter, "what the refused stream held stayed counted");
						async.done();
					});
				});
			});
		});
	}

	public function testAStreamedHttp2BodyLateWhileWaitingForRoomIs503(async:Async):Void {
		// A body read as it arrives holds nothing once its reader has it, so
		// it waits for room only when the connection's window is spent on
		// another: here a buffered upload holding the 64 KB the protocol gives
		// the connection, with no room for more. Both are late. The buffered
		// one, never handed to the application, is refused to be sent again;
		// the streamed one, which the application has seen, is answered 503
		// with Retry-After, and its reader told the body will not finish.
		var size:Int = 200 * 1024;
		var config:Null<HTTPServerConfig> = null;
		var aborted:Int = 0;
		var session = new H2Session(c -> {
			config = c;
			c.maxRequestBodySize = 256 * 1024;
			c.maxRequestBodyMemory = 256 * 1024;
			c.requestTimeout = 1;
			c.onRequestHead = handler -> {
				if (handler.requestPath == "/streamed") {
					var body:HTTPBodyReader = handler.streamRequestBody();
					body.onData = (_, _, _) -> true;
					body.onAbort = () -> aborted++;
				}
				return true;
			};
			c.middleware = [(handler, next) -> {}];
		});
		var memory = @:privateAccess config.__bodyMemory;
		memory.charge(256 * 1024);

		session.start(() -> {
			session.request(1, "POST", "/upload", false, [new HpackHeader("content-length", Std.string(size))]);
			session.uploadAll([1 => Bytes.alloc(size)], 0, () -> {
				session.request(3, "POST", "/streamed", false, [new HpackHeader("content-length", "1000")]);
				session.uploadAll([3 => Bytes.alloc(1000)], 0, () -> {
					var streamedBeforeSweep:Bool = session.finished(3);
					@:privateAccess session.server.__sweep(haxe.Timer.stamp() + 2);
					session.until(() -> (session.finished(1) && session.finished(3)) || session.ended, () -> {
						memory.release(256 * 1024);
						session.close();
						Assert.isFalse(streamedBeforeSweep, "the streamed body did not wait, so this shows nothing");
						Assert.equals(7, session.resetCode(1), "the buffered upload was not refused to be sent again");
						Assert.equals(503, session.status(3), "a streamed body late from waiting for room was not answered 503");
						Assert.equals("1", session.header(3, "retry-after"));
						Assert.equals(1, aborted, "its reader was not told");
						async.done();
					});
				});
			});
		});
	}

	/** Request body the server's HTTP/2 connections hold in streams still receiving one. **/
	private static function __requestBodyHeldBy(server:HTTPServer):Int {
		var total:Int = 0;
		for (handler in @:privateAccess server.__activeHttp2) {
			for (stream in @:privateAccess handler.__connection.__streams) {
				total += stream.bodyLength;
			}
		}
		return total;
	}

	/**
		Bytes the server's HTTP/2 connections hold for their clients: what each
		stream has queued behind flow control, and what each socket has not
		sent.
	**/
	private static function __heldBy(server:HTTPServer):Int {
		var total:Int = 0;
		for (handler in @:privateAccess server.__activeHttp2) {
			for (stream in @:privateAccess handler.__connection.__streams) {
				total += stream.queued;
			}
			total += @:privateAccess handler.__socket.outputBufferLength;
		}
		return total;
	}

	/** Writes `size` patterned bytes to big.bin under the configuration's root, and answers its path. */
	private static function __bigFile(config:HTTPServerConfig, size:Int):String {
		var bytes:Bytes = Bytes.alloc(size);
		for (i in 0...size) {
			bytes.set(i, i & 0xFF);
		}
		var file = config.rootDirectory.resolvePath("big.bin");
		file.save(ByteArray.fromBytes(bytes));
		return file.nativePath;
	}

	/**
	 * Cuts the file at `path` to `length` bytes, where another handle has it
	 * open for reading. `sys.io.File.saveBytes` does that on every target but
	 * the jvm: there, with a reader open on the file, it overwrites the start
	 * and leaves the length, throwing nothing. With none open it truncates.
	 */
	private static function __truncate(path:String, length:Int):Void {
		#if (jvm || java)
		var file = new java.io.RandomAccessFile(path, "rw");
		file.setLength(haxe.Int64.ofInt(length));
		file.close();
		#else
		sys.io.File.saveBytes(path, Bytes.alloc(length));
		#end
	}

	private static function sendWindowUpdate(client:Socket, streamId:Int, increment:Int):Void {
		if (!client.connected) {
			return;
		}

		var payload = Bytes.alloc(4);
		payload.set(0, (increment >> 24) & 0xff);
		payload.set(1, (increment >> 16) & 0xff);
		payload.set(2, (increment >> 8) & 0xff);
		payload.set(3, increment & 0xff);

		var out = new BytesBuffer();
		writeFrame(out, H2FrameType.WINDOW_UPDATE, 0, streamId, payload);

		var bytes = out.getBytes();
		var wrapper = new ByteArray();
		wrapper.writeBytes(bytes, 0, bytes.length);

		// The peer can finish and close between the connected check above and
		// this write; returning credit to a connection that no longer needs it
		// is not a failure of what is under test.
		try {
			client.writeBytes(wrapper, 0, wrapper.length);
			client.flush();
		} catch (_:Dynamic) {}
	}

	private static function writeFrame(out:BytesBuffer, type:H2FrameType, flags:Int, streamId:Int, payload:Bytes):Void {
		H2Frame.writeHeader(out, payload.length, type, flags, streamId);
		if (payload.length > 0) {
			out.addBytes(payload, 0, payload.length);
		}
	}

	/**
		What one read asks for goes out in one write, rather than every frame
		flushed on its own (the SETTINGS, its acknowledgement, and each
		response's HEADERS and DATA), a system call apiece, which would cost an
		HTTP/2 request two where HTTP/1.1 costs one.
	**/
	public function testWhatOneReadAsksForGoesOutInOneWrite():Void {
		var config = new HTTPServerConfig("127.0.0.1", 0);
		config.http2Enabled = true;
		config.middleware.push((handler, next) -> handler.respond(200, "text/plain", "ok " + handler.requestPath));
		var socket = new FlushCountingSocket();
		var connection = new crossbyte._internal.http.H2ConnectionHandler(socket, config);

		var out = new BytesBuffer();
		out.addString(H2Connection.PREFACE);
		writeFrame(out, H2FrameType.SETTINGS, 0, 0, Bytes.alloc(0));
		var encoder = new HpackEncoder(4096);
		for (stream in [1, 3]) {
			var block = encoder.encode([
				new HpackHeader(":method", "GET"),
				new HpackHeader(":scheme", "http"),
				new HpackHeader(":authority", "127.0.0.1"),
				new HpackHeader(":path", "/" + stream)
			]);
			writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | H2Flags.END_STREAM, stream, block);
		}
		socket.arrive(out.getBytes());

		Assert.equals(1, socket.flushes, "one read was answered in " + socket.flushes + " writes");

		var written = socket.writtenSoFar();
		var answered:Array<Int> = [];
		var position = 0;
		while (position + H2Frame.HEADER_SIZE <= written.length) {
			var frame = H2Frame.read(written, position);
			position += H2Frame.HEADER_SIZE + H2Frame.lengthOf(written, position);
			if (frame.type == H2FrameType.HEADERS) {
				answered.push(frame.streamId);
			}
		}
		Assert.equals("1,3", answered.join(","), "the responses written");
		connection.close();
	}

	/**
		A stream's handler, once its response has ended, is kept by its
		connection and given a later stream, as an HTTP/1.1 connection keeps
		its one handler from request to request: and it carries nothing of the
		request it answered into the next, neither the request's fields nor a
		listener added while answering it.
	**/
	public function testAHandlerGivenALaterStreamKeepsNothingOfItsLastRequest():Void {
		var config = new HTTPServerConfig("127.0.0.1", 0);
		config.http2Enabled = true;
		var seen:Array<{handler:HTTPRequestHandler, first:Null<String>, path:String, query:String, listening:Bool}> = [];
		var heard:Array<Int> = [];
		config.middleware.push((handler, next) -> {
			seen.push({
				handler: handler,
				first: handler.getHeader("x-first"),
				path: handler.requestPath,
				query: handler.queryString,
				listening: handler.hasEventListener(crossbyte.events.HTTPStatusEvent.HTTP_RESPONSE_STATUS)
			});
			if (seen.length == 1) {
				handler.addEventListener(crossbyte.events.HTTPStatusEvent.HTTP_RESPONSE_STATUS,
					(e:crossbyte.events.HTTPStatusEvent) -> heard.push(e.status));
			}
			handler.respond(seen.length == 1 ? 201 : 200, "text/plain", "ok");
		});
		var socket = new FlushCountingSocket();
		var connection = new crossbyte._internal.http.H2ConnectionHandler(socket, config);
		var encoder = new HpackEncoder(4096);

		var out = new BytesBuffer();
		out.addString(H2Connection.PREFACE);
		writeFrame(out, H2FrameType.SETTINGS, 0, 0, Bytes.alloc(0));
		writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | H2Flags.END_STREAM, 1, encoder.encode([
			new HpackHeader(":method", "GET"),
			new HpackHeader(":scheme", "http"),
			new HpackHeader(":authority", "127.0.0.1"),
			new HpackHeader(":path", "/first?q=1"),
			new HpackHeader("x-first", "yes")
		]));
		socket.arrive(out.getBytes());

		out = new BytesBuffer();
		writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | H2Flags.END_STREAM, 3, encoder.encode([
			new HpackHeader(":method", "GET"),
			new HpackHeader(":scheme", "http"),
			new HpackHeader(":authority", "127.0.0.1"),
			new HpackHeader(":path", "/second")
		]));
		socket.arrive(out.getBytes());

		Assert.equals(2, seen.length, "both requests reached the middleware");
		if (seen.length == 2) {
			Assert.isTrue(seen[1].handler == seen[0].handler, "the first stream's handler was not given the second");
			Assert.equals("yes", seen[0].first);
			Assert.isNull(seen[1].first, "the second request read the first's field");
			Assert.equals("/second", seen[1].path);
			Assert.equals("", seen[1].query, "the second request read the first's query");
			Assert.isFalse(seen[1].listening, "a listener added for the first stream was still there for the second");
		}
		Assert.equals("201", heard.join(","), "the first stream's listener heard another stream's response");
		connection.close();
	}

	/**
		A handler whose response is still being written is not given another
		stream: two streams answered at once each keep their own.
	**/
	public function testAHandlerStillAnsweringIsNotGivenAnotherStream():Void {
		var config = new HTTPServerConfig("127.0.0.1", 0);
		config.http2Enabled = true;
		var handlers:Array<HTTPRequestHandler> = [];
		var open:Null<HTTPResponseStream> = null;
		config.middleware.push((handler, next) -> {
			handlers.push(handler);
			if (handler.requestPath == "/held") {
				open = handler.beginResponse(200, "text/plain");
				open.writeText("held ");
				return;
			}
			handler.respond(200, "text/plain", "quick");
		});
		var socket = new FlushCountingSocket();
		var connection = new crossbyte._internal.http.H2ConnectionHandler(socket, config);
		var encoder = new HpackEncoder(4096);

		var out = new BytesBuffer();
		out.addString(H2Connection.PREFACE);
		writeFrame(out, H2FrameType.SETTINGS, 0, 0, Bytes.alloc(0));
		for (request in [{stream: 1, path: "/held"}, {stream: 3, path: "/quick"}, {stream: 5, path: "/quick"}]) {
			writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | H2Flags.END_STREAM, request.stream, encoder.encode([
				new HpackHeader(":method", "GET"),
				new HpackHeader(":scheme", "http"),
				new HpackHeader(":authority", "127.0.0.1"),
				new HpackHeader(":path", request.path)
			]));
		}
		socket.arrive(out.getBytes());
		Assert.notNull(open, "the first stream's response was not begun");
		if (open != null) {
			open.writeText("still");
			open.end();
		}

		Assert.equals(3, handlers.length);
		if (handlers.length == 3) {
			Assert.isTrue(handlers[1] != handlers[0], "the handler still answering was given another stream");
			Assert.isTrue(handlers[2] == handlers[1], "a finished handler was not given the next stream");
		}

		// Each stream's DATA, joined: what went out on it, and nothing of another's.
		var written = socket.writtenSoFar();
		var bodies:Map<Int, String> = new Map();
		var ended:Array<Int> = [];
		var position = 0;
		while (position + H2Frame.HEADER_SIZE <= written.length) {
			var frame = H2Frame.read(written, position);
			position += H2Frame.HEADER_SIZE + H2Frame.lengthOf(written, position);
			if (frame.type == H2FrameType.DATA) {
				var text = bodies.exists(frame.streamId) ? bodies.get(frame.streamId) : "";
				bodies.set(frame.streamId, text + frame.payload.toString());
				if (frame.has(H2Flags.END_STREAM)) {
					ended.push(frame.streamId);
				}
			}
		}
		Assert.equals("held still", bodies.get(1));
		Assert.equals("quick", bodies.get(3));
		Assert.equals("quick", bodies.get(5));
		ended.sort((a, b) -> a - b);
		Assert.equals("1,3,5", ended.join(","), "the streams ended");
		connection.close();
	}
}

/**
	A connected socket with nothing behind it: what is written is kept, flushes
	are counted, and what `arrive` is given is read as if it came off the wire.
**/
private class FlushCountingSocket extends Socket {
	public var flushes:Int = 0;

	private var __written:BytesBuffer = new BytesBuffer();
	private var __arriving:Null<Bytes> = null;

	public function new() {
		super();
	}

	/** Everything written so far, the record kept going: getBytes() spends a BytesBuffer. **/
	public function writtenSoFar():Bytes {
		var bytes = __written.getBytes();
		__written = new BytesBuffer();
		__written.addBytes(bytes, 0, bytes.length);
		return bytes;
	}

	public function arrive(bytes:Bytes):Void {
		__arriving = bytes;
		dispatchEvent(new ProgressEvent(ProgressEvent.SOCKET_DATA, bytes.length, 0));
	}

	override private function get_connected():Bool {
		return true;
	}

	// The peer the rate limiter and the access log ask for; there is no
	// descriptor here to ask.
	override private function get_remoteAddress():String {
		return "127.0.0.1";
	}

	override private function get_remotePort():Int {
		return 50000;
	}

	override public function __readBytes(bytes:ByteArray, offset:Int, length:Int):Void {
		if (__arriving != null) {
			bytes.position = offset;
			bytes.writeBytes(__arriving, 0, __arriving.length);
			__arriving = null;
		}
	}

	override public function __writeBytes(bytes:ByteArray, offset:Int, length:Int):Void {
		var count:Int = length == 0 ? bytes.length - offset : length;
		for (i in 0...count) {
			__written.addByte(bytes[offset + i]);
		}
	}

	// How the HTTP/2 server writes its frames: a Bytes slice, unwrapped.
	override public function __writeRawBytes(bytes:Bytes, offset:Int, length:Int):Void {
		__written.addBytes(bytes, offset, length);
	}

	override public function flush():Void {
		flushes++;
	}

	override public function close():Void {}
}

/**
	A `FlushCountingSocket` whose write of the first DATA frame on one stream
	throws, as a socket refusing a write mid-response does: one past its
	output cap under `OutputOverflowPolicy.THROW`, say. Each frame is one
	write here, so the frame's type and stream are the first bytes given.
**/
private class BreakingDataSocket extends FlushCountingSocket {
	private final __streamId:Int;
	private var __broken:Bool = false;

	public function new(streamId:Int) {
		super();
		__streamId = streamId;
	}

	override public function __writeBytes(bytes:ByteArray, offset:Int, length:Int):Void {
		__breakOnData(bytes, offset, length == 0 ? bytes.length - offset : length);
		super.writeBytes(bytes, offset, length);
	}

	override public function __writeRawBytes(bytes:Bytes, offset:Int, length:Int):Void {
		__breakOnData(bytes, offset, length);
		super.__writeRawBytes(bytes, offset, length);
	}

	private function __breakOnData(bytes:Bytes, offset:Int, count:Int):Void {
		if (!__broken && count >= H2Frame.HEADER_SIZE && bytes.get(offset + 3) == (H2FrameType.DATA : Int)) {
			var streamId:Int = ((bytes.get(offset + 5) & 0x7F) << 24) | (bytes.get(offset + 6) << 16) | (bytes.get(offset + 7) << 8)
				| bytes.get(offset + 8);
			if (streamId == __streamId) {
				__broken = true;
				throw new crossbyte.errors.IOError("the write broke");
			}
		}
	}
}

/** A limiter that throws: something the parse path calls outside any middleware. */
private class ThrowingRateLimiter extends crossbyte.net.RateLimiter {
	override public function isRateLimited(key:String):Bool {
		throw "the limiter broke";
	}
}

/**
 * One HTTP/2 connection to a real `HTTPServer`, kept open across steps.
 *
 * `exchange` answers one request and tears everything down, which suits what a
 * response contains and says nothing about how long a connection lives. This
 * holds the connection, sends each frame when told to, and records what comes
 * back, including the server ending the connection, and how long after this
 * side last spoke.
 *
 * Every write is made between pumps, never from the socket's data dispatch, for
 * the reason `exchange` gives.
 */
private class H2Session {
	/** `haxe.Timer.stamp()` when this side last wrote a frame. */
	public var lastSentAt(default, null):Float = -1;

	/** When the first GOAWAY arrived, or -1. */
	public var goAwayAt(default, null):Float = -1;

	/** The error code the latest GOAWAY carried, or -1. */
	public var goAwayCode(default, null):Int = -1;

	/** The last stream the latest GOAWAY said the server would process, or -1. */
	public var goAwayLastStream(default, null):Int = -1;

	/**
		The last stream each GOAWAY named, in the order they came: a server
		going away gracefully sends two, the first naming none (2^31-1).
	**/
	public final goAways:Array<Int> = [];

	/** Whether the server's PINGs are answered: false for a case about a client that does not. */
	public var answerPings:Bool = true;

	/** Whether the server's SETTINGS are acknowledged, for a case about when that comes. */
	public var ackSettings:Bool = true;

	/**
		PINGs the server has acknowledged. It answers one once it has read
		everything sent before it, so this is how a case knows the server has
		taken in a run of frames, whatever it made of them.
	**/
	public var pingAcks(default, null):Int = 0;

	/**
	 * When the far end closed the socket, or -1. Never set by `close()`: the
	 * socket dispatches `Event.CLOSE` for a local close too, and counting that
	 * would report every session as reaped.
	 */
	public var droppedAt(default, null):Float = -1;

	/** Whether the server closed the socket. */
	public var dropped(get, never):Bool;

	/** Whether the server has ended the connection, by GOAWAY or by closing. */
	public var ended(get, never):Bool;

	private final __root:File;
	private final __server:HTTPServer;
	private final __client:Socket;

	// One of each for the life of the connection. HPACK is connection state: a
	// block skipped, or encoded against a fresh table, leaves the two ends
	// disagreeing about every block after it.
	private final __encoder:HpackEncoder = new HpackEncoder(4096);
	private final __decoder:HpackDecoder = new HpackDecoder(4096);

	private var __inbound:BytesBuffer = new BytesBuffer();
	private var __parsedUpTo:Int = 0;
	private var __settingsArrived:Bool = false;
	private var __closing:Bool = false;
	private final __status:Map<Int, Int> = new Map();
	// Every :status each stream was sent, interim ones included, in order.
	private final __statuses:Map<Int, Array<Int>> = new Map();
	private final __bodies:Map<Int, Bytes> = new Map();
	private final __finished:Map<Int, Bool> = new Map();
	private final __finishedAt:Map<Int, Float> = new Map();
	private final __headers:Map<Int, Map<String, String>> = new Map();
	private final __resets:Map<Int, Int> = new Map();
	// Names each stream's response sent never-indexed (RFC 7541 6.2.3).
	private final __neverIndexed:Map<Int, Array<String>> = new Map();

	// What the server lets this side send, for uploads that keep to flow
	// control. Both start at the RFC 9113 default; a new stream's first
	// window is what the server's SETTINGS says, once this side has seen it.
	private var __connectionWindow:Int = 65535;
	private final __streamWindows:Map<Int, Int> = new Map();
	private var __initialWindow:Int = 65535;

	// SETTINGS and PING acknowledgements owed, sent from the pump rather than
	// from the socket's data dispatch, for the reason `exchange` gives.
	private var __acksOwed:Int = 0;
	private final __pingsOwed:Array<Bytes> = [];

	// Bytes of each stream's body uploadAll has sent, and when the server
	// last opened a window.
	private final __uploaded:Map<Int, Int> = new Map();
	private var __windowOpenedAt:Float = 0;

	public function new(configure:HTTPServerConfig->Void) {
		__root = File.createTempDirectory();
		var fixture = new ByteArray();
		fixture.writeUtfBytes("Hello over h2");
		__root.resolvePath("index.html").save(fixture);

		var config = new HTTPServerConfig("127.0.0.1", 0, __root, null, ["index.html"]);
		config.http2Enabled = true;
		configure(config);

		__server = new HTTPServer(config);
		__client = new Socket();

		__client.addEventListener(Event.CONNECT, _ -> {
			var out = new BytesBuffer();
			out.addString(H2Connection.PREFACE);
			__writeFrame(out, H2FrameType.SETTINGS, 0, 0, Bytes.alloc(0));
			__send(out);
		});
		__client.addEventListener(ProgressEvent.SOCKET_DATA, __onData);
		__client.addEventListener(Event.CLOSE, _ -> {
			if (!__closing && droppedAt < 0) {
				droppedAt = haxe.Timer.stamp();
			}
		});
	}

	/** Connects, and continues once the server's SETTINGS shows it is speaking HTTP/2. */
	public function start(then:Void->Void):Void {
		HTTPTestSupport.connectThen(__client, __server, function():Void {
			until(() -> __settingsArrived || ended, function():Void {
				if (!__settingsArrived) {
					Assert.fail("the server never sent its SETTINGS, so this is not an HTTP/2 connection");
				}
				then();
			});
		});
	}

	/**
	 * Opens each of `streamIds` with a bodiless request for `path`, in one
	 * write, so the server reads them together however its reads fall.
	 */
	public function requestAll(streamIds:Array<Int>, method:String, path:String):Void {
		var out = new BytesBuffer();
		for (streamId in streamIds) {
			__streamWindows.set(streamId, __initialWindow);
			var block:Bytes = __encoder.encode([
				new HpackHeader(":method", method),
				new HpackHeader(":scheme", "http"),
				new HpackHeader(":authority", "127.0.0.1"),
				new HpackHeader(":path", path)
			]);
			__writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | H2Flags.END_STREAM, streamId, block);
		}
		__send(out);
	}

	/** Opens `streamId` with a request, left open for a body unless `endStream`. */
	public function request(streamId:Int, method:String, path:String, endStream:Bool, ?extra:Array<HpackHeader>):Void {
		var fields:Array<HpackHeader> = [
			new HpackHeader(":method", method),
			new HpackHeader(":scheme", "http"),
			new HpackHeader(":authority", "127.0.0.1"),
			new HpackHeader(":path", path)
		];
		if (extra != null) {
			for (field in extra) {
				fields.push(field);
			}
		}

		__streamWindows.set(streamId, __initialWindow);
		var out = new BytesBuffer();
		__writeFrame(out, H2FrameType.HEADERS, H2Flags.END_HEADERS | (endStream ? H2Flags.END_STREAM : 0), streamId, __encoder.encode(fields));
		__send(out);
	}

	/**
		Sends `bodies` (stream id to body) round robin, a frame at a time,
		only as fast as the server's windows allow, each stream ended with its
		last byte; or, with `short` above 0, each stopped that many bytes short
		of its end and left open, as a client uploading slowly leaves it.
		Continues once every stream has been answered or reset, or once the
		server has answered a PING sent after everything that could be sent
		was, with nothing more allowed since: then it is opening no more.
	**/
	public function uploadAll(bodies:Map<Int, Bytes>, short:Int, then:Void->Void, timeout:Float = 20.0):Void {
		var ids:Array<Int> = [for (id in bodies.keys()) id];
		ids.sort((a, b) -> a - b);
		// Carried across calls, so one that stopped short is taken up again.
		var sent:Map<Int, Int> = __uploaded;
		for (id in ids) {
			if (!sent.exists(id)) {
				sent.set(id, 0);
			}
		}

		function pass():Bool {
			var any:Bool = false;
			var progress:Bool = true;
			while (progress && !ended) {
				progress = false;
				var out = new BytesBuffer();
				for (id in ids) {
					var body:Bytes = bodies.get(id);
					var done:Int = sent.get(id);
					if (done >= body.length - short || finished(id)) {
						continue;
					}
					var window:Int = __streamWindows.get(id);
					var size:Int = body.length - short - done;
					if (size > 16384) {
						size = 16384;
					}
					if (size > window) {
						size = window;
					}
					if (size > __connectionWindow) {
						size = __connectionWindow;
					}
					if (size <= 0) {
						continue;
					}
					var last:Bool = short == 0 && done + size >= body.length;
					__writeFrame(out, H2FrameType.DATA, last ? H2Flags.END_STREAM : 0, id, body.sub(done, size));
					sent.set(id, done + size);
					__connectionWindow -= size;
					__streamWindows.set(id, window - size);
					progress = true;
					any = true;
				}
				if (progress) {
					__send(out);
				}
			}
			return any;
		}

		// pingAcks as it stood when the PING asking whether more is coming
		// went out, or -1 while none is out; and whether anything was sent
		// since. One is sent only once no window has opened for a while: a
		// PING each time this caught up with the windows would be a PING flood,
		// which the server ends the connection for.
		var asked:Int = -1;
		var movedSinceAsked:Bool = false;
		until(() -> {
			if (ended || Lambda.foreach(ids, id -> finished(id))) {
				return true;
			}
			if (pass()) {
				movedSinceAsked = true;
				return false;
			}
			if (asked >= 0) {
				if (pingAcks <= asked) {
					return false;
				}
				if (!movedSinceAsked && haxe.Timer.stamp() - __windowOpenedAt > 0.05) {
					return true;
				}
				asked = -1;
			}
			if (haxe.Timer.stamp() - __windowOpenedAt > 0.05) {
				asked = pingAcks;
				movedSinceAsked = false;
				ping();
			}
			return false;
		}, then, timeout);
	}

	/** Counts `bytes` sent on `streamId` by other than `upload` against the windows `upload` keeps to. */
	public function spent(streamId:Int, bytes:Int):Void {
		__connectionWindow -= bytes;
		__streamWindows.set(streamId, __streamWindows.get(streamId) - bytes);
	}

	/** Sends `body` on `streamId` in frames no larger than the default maximum. */
	public function dataBytes(streamId:Int, body:Bytes, endStream:Bool):Void {
		var out = new BytesBuffer();
		var offset:Int = 0;
		do {
			var size:Int = body.length - offset > 16384 ? 16384 : body.length - offset;
			var last:Bool = offset + size >= body.length;
			__writeFrame(out, H2FrameType.DATA, (endStream && last) ? H2Flags.END_STREAM : 0, streamId, body.sub(offset, size));
			offset += size;
		} while (offset < body.length);
		__send(out);
	}

	/**
	 * Sends `body` on `streamId` only as fast as the server's windows allow,
	 * pumping between frames, and continues once it is all sent or the
	 * stream has been answered or reset. Continues with the bytes sent.
	 */
	public function upload(streamId:Int, body:Bytes, then:Int->Void, timeout:Float = 10.0):Void {
		var sent:Int = 0;
		function pushWhatFits():Bool {
			while (sent < body.length && !finished(streamId) && !ended) {
				var window:Int = __streamWindows.get(streamId);
				var allowed:Int = window < __connectionWindow ? window : __connectionWindow;
				if (allowed <= 0) {
					return false;
				}
				var size:Int = body.length - sent;
				if (size > 16384) {
					size = 16384;
				}
				if (size > allowed) {
					size = allowed;
				}
				var last:Bool = sent + size >= body.length;
				var out = new BytesBuffer();
				__writeFrame(out, H2FrameType.DATA, last ? H2Flags.END_STREAM : 0, streamId, body.sub(sent, size));
				__send(out);
				sent += size;
				__connectionWindow -= size;
				__streamWindows.set(streamId, window - size);
			}
			return true;
		}

		until(() -> pushWhatFits() && (sent >= body.length || finished(streamId) || ended), () -> then(sent), timeout);
	}

	/** The response header `name` on `streamId`, or null. */
	public function header(streamId:Int, name:String):Null<String> {
		var fields:Null<Map<String, String>> = __headers.get(streamId);
		return fields == null ? null : fields.get(name);
	}

	/** Whether the response on `streamId` sent `name` as a never-indexed literal. */
	public function neverIndexed(streamId:Int, name:String):Bool {
		var hidden:Null<Array<String>> = __neverIndexed.get(streamId);
		return hidden != null && hidden.indexOf(name) >= 0;
	}

	/** Whether this side's HPACK table holds an entry named `name`: what the server indexed. */
	public function tableHolds(name:String):Bool {
		for (slot in 0...__decoder.tableLength) {
			if (__decoder.dynamicEntry(slot).name == name) {
				return true;
			}
		}
		return false;
	}

	/** The error code of an RST_STREAM the server sent for `streamId`, or -1. */
	public function resetCode(streamId:Int):Int {
		return __resets.exists(streamId) ? __resets.get(streamId) : -1;
	}

	/** Resets `streamId` from this side, CANCEL by default: a client giving up. */
	public function reset(streamId:Int, code:Int = 8):Void {
		var payload:Bytes = Bytes.alloc(4);
		payload.set(0, (code >> 24) & 0xFF);
		payload.set(1, (code >> 16) & 0xFF);
		payload.set(2, (code >> 8) & 0xFF);
		payload.set(3, code & 0xFF);
		var out = new BytesBuffer();
		__writeFrame(out, H2FrameType.RST_STREAM, 0, streamId, payload);
		__send(out);
	}

	/** Sends the rest of a request's body and ends its stream. */
	public function data(streamId:Int, text:String):Void {
		var out = new BytesBuffer();
		__writeFrame(out, H2FrameType.DATA, H2Flags.END_STREAM, streamId, Bytes.ofString(text));
		__send(out);
	}

	/** Sends `text` on `streamId` and leaves the stream open for more. */
	public function trickle(streamId:Int, text:String):Void {
		var out = new BytesBuffer();
		__writeFrame(out, H2FrameType.DATA, 0, streamId, Bytes.ofString(text));
		__send(out);
	}

	/** Grants the server `increment` more bytes on `streamId`, or on the connection for 0. */
	public function windowUpdate(streamId:Int, increment:Int):Void {
		var payload:Bytes = Bytes.alloc(4);
		payload.set(0, (increment >> 24) & 0x7F);
		payload.set(1, (increment >> 16) & 0xFF);
		payload.set(2, (increment >> 8) & 0xFF);
		payload.set(3, increment & 0xFF);
		var out = new BytesBuffer();
		__writeFrame(out, H2FrameType.WINDOW_UPDATE, 0, streamId, payload);
		__send(out);
	}

	/** What the server has left open of `streamId`'s window, as this side counts it. */
	public function streamWindow(streamId:Int):Int {
		return __streamWindows.get(streamId);
	}

	/** Bytes of body the server has sent on `streamId` so far. */
	public function received(streamId:Int):Int {
		return __bodies.exists(streamId) ? __bodies.get(streamId).length : 0;
	}

	/** Sends a PING, which asks the server only for its acknowledgement. */
	public function ping():Void {
		var out = new BytesBuffer();
		__writeFrame(out, H2FrameType.PING, 0, 0, Bytes.alloc(8));
		__send(out);
	}

	/**
		Sends a GOAWAY: `code`, NO_ERROR by default, and `lastStreamId`, the
		last stream the server opened that this side will process (0 for a
		client, which is never pushed one).
	**/
	public function goAway(code:Int = 0, lastStreamId:Int = 0):Void {
		var payload:Bytes = Bytes.alloc(8);
		payload.set(0, (lastStreamId >> 24) & 0x7F);
		payload.set(1, (lastStreamId >> 16) & 0xFF);
		payload.set(2, (lastStreamId >> 8) & 0xFF);
		payload.set(3, lastStreamId & 0xFF);
		payload.set(4, (code >> 24) & 0xFF);
		payload.set(5, (code >> 16) & 0xFF);
		payload.set(6, (code >> 8) & 0xFF);
		payload.set(7, code & 0xFF);
		var out = new BytesBuffer();
		__writeFrame(out, H2FrameType.GOAWAY, 0, 0, payload);
		__send(out);
	}

	/** Sends one frame as given, well formed or not. */
	public function frame(type:H2FrameType, flags:Int, streamId:Int, payload:Bytes):Void {
		var out = new BytesBuffer();
		__writeFrame(out, type, flags, streamId, payload);
		__send(out);
	}

	/** Every `:status` the server sent on `streamId`, interim ones first. */
	public function statuses(streamId:Int):Array<Int> {
		return __statuses.exists(streamId) ? __statuses.get(streamId).copy() : [];
	}

	/** When `streamId` was answered in full or reset, or -1. */
	public function finishedAt(streamId:Int):Float {
		return __finishedAt.exists(streamId) ? __finishedAt.get(streamId) : -1;
	}

	/**
	 * Pumps until `done` holds or `timeout` seconds pass, then continues. On
	 * the wall's clock, for the reason `pause` gives: several cases here wait
	 * for the server to enforce a deadline.
	 */
	public function until(done:Void->Bool, then:Void->Void, timeout:Float = 5.0):Void {
		HTTPTestSupport.pumpWallUntilAsync(() -> {
			__sendOwed();
			return done();
		}, timeout, _ -> then());
	}

	/** Acknowledges the server's SETTINGS (6.5.3) and PINGs (6.7), as a client keeping to the protocol does. */
	private function __sendOwed():Void {
		while (ackSettings && __acksOwed > 0 && !ended) {
			__acksOwed--;
			var out = new BytesBuffer();
			__writeFrame(out, H2FrameType.SETTINGS, H2Flags.ACK, 0, Bytes.alloc(0));
			__send(out);
		}
		// Answered after a GOAWAY too: a server going away gracefully sends
		// one and waits for its answer.
		while (__pingsOwed.length > 0 && !dropped) {
			var out = new BytesBuffer();
			__writeFrame(out, H2FrameType.PING, H2Flags.ACK, 0, __pingsOwed.shift());
			__send(out);
		}
	}

	/**
	 * Pumps for `seconds` without sending anything. Cut short if the server
	 * ends the connection, since then there is nothing left to wait for.
	 *
	 * Each pump advances the runtime by the wall time it took. A fixed step
	 * cannot keep to the wall: a sixtieth runs the runtime's clock about
	 * fifteen times faster than the wall clock this waits on wherever a
	 * millisecond's sleep takes one (Linux, not Windows), and utest's timeout
	 * runs on the runtime's clock, so a 1.5 s pause would spend some 24 s of
	 * it; a millisecond runs it as much slower on Windows, where the sleep
	 * takes a timer tick, so the server's sweep would come seconds late to a
	 * deadline a case was waiting on.
	 */
	public function pause(seconds:Float, then:Void->Void):Void {
		var resumeAt:Float = haxe.Timer.stamp() + seconds;
		HTTPTestSupport.pumpWallUntilAsync(() -> {
			__sendOwed();
			return ended || haxe.Timer.stamp() >= resumeAt;
		}, seconds + 5.0, _ -> then());
	}

	/** The server this session talks to. */
	public var server(get, never):HTTPServer;

	private inline function get_server():HTTPServer {
		return __server;
	}

	/** Whether `streamId` has been answered in full, or refused. */
	public function finished(streamId:Int):Bool {
		return __finished.exists(streamId);
	}

	public function status(streamId:Int):Int {
		return __status.exists(streamId) ? __status.get(streamId) : -1;
	}

	public function body(streamId:Int):String {
		return __bodies.exists(streamId) ? __bodies.get(streamId).toString() : "";
	}

	/**
	 * Seconds from this side's last frame to the server ending the connection,
	 * to the millisecond, or -1 if it has not.
	 */
	public function silence():Float {
		var endedAt:Float = goAwayAt >= 0 && (droppedAt < 0 || goAwayAt < droppedAt) ? goAwayAt : droppedAt;
		return endedAt < 0 ? -1 : Math.round((endedAt - lastSentAt) * 1000) / 1000;
	}

	/** Closes both ends and removes the document root. */
	public function close():Void {
		__closing = true;
		try {
			__client.close();
		} catch (_:Dynamic) {}
		try {
			__server.close();
		} catch (_:Dynamic) {}
		try {
			__root.deleteDirectory(true);
		} catch (_:Dynamic) {}
	}

	private function get_dropped():Bool {
		return droppedAt >= 0;
	}

	private function get_ended():Bool {
		return goAwayAt >= 0 || droppedAt >= 0;
	}

	private function __send(out:BytesBuffer):Void {
		var bytes:Bytes = out.getBytes();
		var wrapper = new ByteArray();
		wrapper.writeBytes(bytes, 0, bytes.length);

		// A write refused because the server has already hung up is the
		// connection ending, noticed by the side that had not heard yet.
		try {
			__client.writeBytes(wrapper, 0, wrapper.length);
			__client.flush();
		} catch (_:Dynamic) {
			if (droppedAt < 0) {
				droppedAt = haxe.Timer.stamp();
			}
		}
		lastSentAt = haxe.Timer.stamp();
	}

	private function __onData(_:ProgressEvent):Void {
		if (__client.bytesAvailable == 0) {
			return;
		}

		var chunk = new ByteArray();
		__client.readBytes(chunk, 0, __client.bytesAvailable);
		for (i in 0...chunk.length) {
			__inbound.addByte(chunk[i]);
		}

		// Kept whole and read on from a running offset, as `exchange` does.
		var all:Bytes = __inbound.getBytes();
		__inbound = new BytesBuffer();
		__inbound.addBytes(all, 0, all.length);

		while (__parsedUpTo + H2Frame.HEADER_SIZE <= all.length) {
			var length:Int = H2Frame.lengthOf(all, __parsedUpTo);
			if (__parsedUpTo + H2Frame.HEADER_SIZE + length > all.length) {
				break;
			}

			var frame:H2Frame = H2Frame.read(all, __parsedUpTo);
			__parsedUpTo += H2Frame.HEADER_SIZE + length;
			__onFrame(frame);
		}
	}

	private function __onFrame(frame:H2Frame):Void {
		if (frame.type == H2FrameType.SETTINGS) {
			if (!frame.has(H2Flags.ACK)) {
				__settingsArrived = true;
				// INITIAL_WINDOW_SIZE moves every stream's window by the
				// difference, those already open included (6.9.2).
				var payload:Bytes = frame.payload;
				var offset:Int = 0;
				while (offset + 6 <= payload.length) {
					if (((payload.get(offset) << 8) | payload.get(offset + 1)) == 4) {
						var value:Int = (payload.get(offset + 2) << 24) | (payload.get(offset + 3) << 16) | (payload.get(offset + 4) << 8)
							| payload.get(offset + 5);
						var delta:Int = value - __initialWindow;
						__initialWindow = value;
						for (id in [for (id in __streamWindows.keys()) id]) {
							__streamWindows.set(id, __streamWindows.get(id) + delta);
						}
					}
					offset += 6;
				}
				__acksOwed++;
			}
		} else if (frame.type == H2FrameType.HEADERS) {
			// Every block is decoded, whichever stream it belongs to; see the
			// decoder above.
			var fields:Map<String, String> = new Map();
			var hidden:Array<String> = [];
			for (field in __decoder.decode(frame.payload)) {
				if (field.name == ":status") {
					var code:Int = Std.parseInt(field.value);
					__status.set(frame.streamId, code);
					if (!__statuses.exists(frame.streamId)) {
						__statuses.set(frame.streamId, []);
					}
					__statuses.get(frame.streamId).push(code);
				} else {
					fields.set(field.name, field.value);
				}
				if (field.sensitive) {
					hidden.push(field.name);
				}
			}
			__headers.set(frame.streamId, fields);
			__neverIndexed.set(frame.streamId, hidden);
		} else if (frame.type == H2FrameType.DATA) {
			__append(frame.streamId, frame.payload);
		} else if (frame.type == H2FrameType.WINDOW_UPDATE) {
			var payload:Bytes = frame.payload;
			var increment:Int = ((payload.get(0) & 0x7f) << 24) | (payload.get(1) << 16) | (payload.get(2) << 8) | payload.get(3);
			__windowOpenedAt = haxe.Timer.stamp();
			if (frame.streamId == 0) {
				__connectionWindow += increment;
			} else if (__streamWindows.exists(frame.streamId)) {
				__streamWindows.set(frame.streamId, __streamWindows.get(frame.streamId) + increment);
			}
		} else if (frame.type == H2FrameType.RST_STREAM) {
			// Refused rather than answered, which is also the end of it.
			var payload:Bytes = frame.payload;
			__resets.set(frame.streamId, (payload.get(0) << 24) | (payload.get(1) << 16) | (payload.get(2) << 8) | payload.get(3));
			__finish(frame.streamId);
		} else if (frame.type == H2FrameType.PING && frame.has(H2Flags.ACK)) {
			pingAcks++;
		} else if (frame.type == H2FrameType.PING) {
			// Answered, as 6.7 requires, unless the case is a client that does
			// not.
			if (answerPings) {
				__pingsOwed.push(frame.payload);
			}
		} else if (frame.type == H2FrameType.GOAWAY) {
			if (goAwayAt < 0) {
				goAwayAt = haxe.Timer.stamp();
			}
			var payload:Bytes = frame.payload;
			goAwayLastStream = ((payload.get(0) & 0x7f) << 24) | (payload.get(1) << 16) | (payload.get(2) << 8) | payload.get(3);
			goAwayCode = (payload.get(4) << 24) | (payload.get(5) << 16) | (payload.get(6) << 8) | payload.get(7);
			goAways.push(goAwayLastStream);
		}

		if ((frame.type == H2FrameType.HEADERS || frame.type == H2FrameType.DATA) && frame.has(H2Flags.END_STREAM)) {
			__finish(frame.streamId);
		}
	}

	private function __finish(streamId:Int):Void {
		if (!__finished.exists(streamId)) {
			__finished.set(streamId, true);
			__finishedAt.set(streamId, haxe.Timer.stamp());
		}
	}

	private function __append(streamId:Int, payload:Bytes):Void {
		var before:Null<Bytes> = __bodies.get(streamId);
		if (before == null) {
			__bodies.set(streamId, payload);
			return;
		}

		var joined:Bytes = Bytes.alloc(before.length + payload.length);
		joined.blit(0, before, 0, before.length);
		joined.blit(before.length, payload, 0, payload.length);
		__bodies.set(streamId, joined);
	}

	private static function __writeFrame(out:BytesBuffer, type:H2FrameType, flags:Int, streamId:Int, payload:Bytes):Void {
		H2Frame.writeHeader(out, payload.length, type, flags, streamId);
		if (payload.length > 0) {
			out.addBytes(payload, 0, payload.length);
		}
	}
}
