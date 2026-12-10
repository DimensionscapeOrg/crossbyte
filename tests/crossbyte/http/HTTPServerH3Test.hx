package crossbyte.http;

import utest.Assert;
import utest.Async;
#if !(js && !nodejs)
import crossbyte._internal.http.h2.hpack.HpackHeader;
import crossbyte._internal.http.h3.H3ClientRequest;
import crossbyte._internal.http.h3.H3ClientSession;
import crossbyte._internal.http.h3.H3ErrorCode;
import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicConnectionConfig;
import crossbyte._internal.quic.QuicCrypto;
import crossbyte._internal.quic.QuicEndpoint;
import crossbyte._internal.quic.QuicStream;
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte.events.Event;
import crossbyte.io.ByteArray;
import crossbyte.io.File;
import crossbyte.net.TLSTestFixture;
import haxe.io.Bytes;
#end

/**
	`HTTPServer` answering HTTP/3 over loopback, through the pipeline its
	HTTP/1.1 and HTTP/2 requests take: what `H3ConnectionTest` cannot show,
	since it has no server behind the streams.
**/
@:timeout(30000)
class HTTPServerH3Test extends utest.Test {
	#if !(js && !nodejs)
	public function testARequestGoesThroughTheMiddleware(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> {
			handler.respond(201, "text/plain", [
				handler.httpVersion,
				handler.method,
				handler.requestPath,
				handler.queryString,
				handler.requestTarget,
				handler.getHeader("host"),
				handler.getHeader("x-test"),
				handler.getCookie("b"),
				handler.remoteAddress,
				Std.string(handler.remotePort > 0)
			].join(" "));
		});
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			var fields:Array<HpackHeader> = [
				new HpackHeader("x-test", "one"),
				new HpackHeader("x-test", "two"),
				new HpackHeader("cookie", "a=1"),
				new HpackHeader("cookie", "b=2")
			];
			rig.send("GET", "/some%20where/?q=1&r=2", fields, null, (r) -> {
				Assert.isNull(r.failure);
				Assert.equals(201, r.stream.status);
				Assert.equals("HTTP/3 GET /some where/ q=1&r=2 /some%20where/?q=1&r=2 127.0.0.1 one, two 2 127.0.0.1 true", r.stream.takeBody().toString());
				var names:Array<String> = [for (f in r.stream.headers) f.name];
				Assert.isTrue(names.indexOf("content-type") >= 0 && names.indexOf("content-length") >= 0 && names.indexOf("server") >= 0);
				Assert.isFalse(names.indexOf("connection") >= 0 || names.indexOf("alt-svc") >= 0);
				Assert.equals(1, rig.server.connectionCount);
				rig.close();
			});
		});
	}

	public function testFilesAreServed(async:Async):Void {
		var root:File = File.createTempDirectory();
		var page:ByteArray = new ByteArray();
		page.writeUtfBytes("<p>hello over three</p>");
		root.resolvePath("index.html").save(page);
		var big:ByteArray = new ByteArray();
		for (i in 0...3000000) {
			big.writeByte(i * 31 + (i >> 8));
		}
		root.resolvePath("big.bin").save(big);
		var rig:Null<H3Rig> = H3Rig.make(async, null, (config) -> config.rootDirectory = root);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.send("GET", "/", null, null, (index) -> {
				Assert.equals("<p>hello over three</p>", index.stream.takeBody().toString());
				rig.send("GET", "/big.bin", null, null, (file) -> {
					Assert.isNull(file.failure);
					Assert.equals(200, file.stream.status);
					var got:Bytes = file.stream.takeBody();
					Assert.equals(3000000, got.length);
					var wrong:Int = 0;
					for (i in 0...got.length) {
						if (got.get(i) != ((i * 31 + (i >> 8)) & 0xff)) {
							wrong++;
						}
					}
					Assert.equals(0, wrong, "the file came through changed");
					rig.send("GET", "/big.bin", [new HpackHeader("range", "bytes=1000000-1000099")], null, (part) -> {
						Assert.equals(206, part.stream.status);
						var bytes:Bytes = part.stream.takeBody();
						Assert.equals(0, bytes.compare(got.sub(1000000, 100)));
						rig.send("HEAD", "/big.bin", null, null, (head) -> {
							Assert.isNull(head.failure);
							Assert.equals(0, head.stream.takeBody().length);
							Assert.equals("3000000", rig.field(head, "content-length"));
							rig.send("GET", "/no-such-file", null, null, (missing) -> {
								Assert.equals(404, missing.stream.status);
								rig.close();
							});
						});
					});
				});
			});
		});
	}

	public function testAPathStaysInsideTheRoot(async:Async):Void {
		var root:File = File.createTempDirectory();
		var rig:Null<H3Rig> = H3Rig.make(async, null, (config) -> config.rootDirectory = root);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			var paths:Array<String> = ["/../../../../../../etc/passwd", "/..%2f..%2fetc/passwd", "/%2e%2e/%2e%2e/x"];
			var left:Int = paths.length;
			for (path in paths) {
				rig.send("GET", path, null, null, (r) -> {
					Assert.isTrue(r.stream.status == 400 || r.stream.status == 403 || r.stream.status == 404, '$path: ${r.stream.status}');
					if (--left == 0) {
						rig.close();
					}
				});
			}
		});
	}

	public function testBodiesArrive(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respondBytes(200, "application/octet-stream", handler.requestBody),
			(config) -> config.maxRequestBodySize = 600000);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			var sizes:Array<Int> = [0, 1, 5000, 600000];
			var left:Int = sizes.length + 2;
			var over:Int = 0;
			function done():Void {
				if (--left == 0) {
					Assert.equals(2, over);
					Assert.equals(0.0, rig.server.heldRequestBodyBytes);
					rig.close();
				}
			}
			for (size in sizes) {
				var body:Bytes = H3Rig.bytesOf(size);
				rig.send("POST", "/echo", null, body, (r) -> {
					Assert.isNull(r.failure);
					Assert.equals(0, r.stream.takeBody().compare(body), 'a body of $size');
					done();
				});
			}
			// One that says it is too large, and one that only turns out to be.
			rig.send("POST", "/echo", [new HpackHeader("content-length", "700000")], H3Rig.bytesOf(700000), (r) -> {
				Assert.equals(413, r.stream.status);
				over++;
				done();
			});
			rig.send("POST", "/echo", null, H3Rig.bytesOf(700000), (r) -> {
				Assert.equals(413, r.stream.status);
				over++;
				done();
			});
		});
	}

	public function testManyRequestsShareAConnection(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", handler.requestPath + "|" + handler.requestText));
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			var left:Int = 250;
			for (i in 0...250) {
				rig.send("POST", '/$i', null, Bytes.ofString('body $i'), (r) -> {
					if (r.failure != null || r.stream.takeBody().toString() != '/$i|body $i') {
						Assert.fail('request $i: ${r.failure}');
					}
					if (--left == 0) {
						Assert.equals(1, rig.server.connectionCount);
						rig.close();
					}
				});
			}
		});
	}

	public function testABodyIsReadAsItArrives(async:Async):Void {
		var reader:HTTPBodyReader = null;
		var read:Int = 0;
		var sum:Int = 0;
		var paused:Bool = false;
		var most:Int = 0;
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> {
			reader.onData = (data, offset, length) -> {
				read += length;
				for (i in offset...offset + length) {
					sum = (sum + data[i]) & 0xffffff;
				}
				if (read > 200000 && !paused) {
					// No more for now: what is on its way is bounded by the
					// windows, and the rest waits with the client.
					paused = true;
					reader.pause();
				}
				return true;
			};
			reader.onEnd = () -> handler.respond(200, "text/plain", '$read $sum');
		}, (config) -> config.onRequestHead = (handler) -> {
			reader = handler.streamRequestBody();
			return true;
		});
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			var body:Bytes = H3Rig.bytesOf(900000);
			var expected:Int = 0;
			for (i in 0...body.length) {
				expected = (expected + body.get(i)) & 0xffffff;
			}
			var answered:Bool = false;
			rig.send("POST", "/upload", null, body, (r) -> {
				answered = true;
				Assert.isNull(r.failure);
				Assert.equals('900000 $expected', r.stream.takeBody().toString());
				rig.close();
			});
			rig.wait(() -> paused, 10, () -> {
				var at:Int = read;
				rig.idle(0.3, () -> {
					Assert.equals(at, read, "read on while paused");
					Assert.isFalse(answered);
					reader.resume();
					rig.wait(() -> answered, 10);
				});
			});
		});
	}

	public function testAResponseIsWrittenAsItGoes(async:Async):Void {
		var stream:HTTPResponseStream = null;
		var held:Bool = false;
		var sent:Int = 0;
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> {
			stream = handler.beginResponse(200, "application/octet-stream");
			var piece:ByteArray = ByteArray.fromBytes(H3Rig.bytesOf(50000));
			function more():Void {
				while (sent < 40) {
					sent++;
					if (!stream.write(piece)) {
						held = true;
						return;
					}
				}
				stream.onDrain = null;
				stream.end();
			}
			stream.onDrain = more;
			more();
		});
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.send("GET", "/", null, null, (r) -> {
				Assert.isNull(r.failure);
				var body:Bytes = r.stream.takeBody();
				Assert.equals(2000000, body.length);
				Assert.equals(0, body.sub(1950000, 50000).compare(H3Rig.bytesOf(50000)));
				Assert.isTrue(held, "two megabytes went out with nothing to wait for");
				rig.close();
			});
		});
	}

	public function testARequestItsClientGivesUpIsHeardOf(async:Async):Void {
		var gone:Int = 0;
		var streams:Array<HTTPResponseStream> = [];
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> {
			if (handler.requestPath == "/other") {
				handler.respond(200, "text/plain", "still here");
				return;
			}
			handler.addEventListener(Event.CLOSE, _ -> gone++);
			streams.push(handler.beginResponse(200, "text/plain"));
			streams[streams.length - 1].writeText("begun");
		});
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			var failure:String = null;
			var given:H3ClientRequest = rig.send("GET", "/long", null, null, (r) -> failure = r.failure);
			rig.wait(() -> streams.length == 1 && given.stream != null && given.stream.status == 200, 5, () -> {
				rig.session.cancel(given, "no longer wanted");
				Assert.equals("no longer wanted", failure);
				rig.wait(() -> gone == 1, 5, () -> {
					Assert.isFalse(streams[0].connected);
					Assert.isFalse(streams[0].writeText("unheard"));
					rig.send("GET", "/other", null, null, (r) -> {
						Assert.equals("still here", r.stream.takeBody().toString());
						// And one whose whole connection goes.
						rig.send("GET", "/long", null, null, (_) -> {});
						rig.wait(() -> streams.length == 2, 5, () -> {
							rig.session.close();
							rig.wait(() -> gone == 2 && rig.server.connectionCount == 0, 5, () -> rig.close());
						});
					});
				});
			});
		});
	}

	public function testAHandlerThatThrowsIsA500(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> throw "broken");
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.send("GET", "/", null, null, (r) -> {
				Assert.equals(500, r.stream.status);
				rig.send("POST", "/", null, Bytes.ofString("body"), (r) -> {
					Assert.equals(500, r.stream.status);
					rig.close();
				});
			});
		});
	}

	public function testAHeadPastTheLimitIs431(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"));
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.send("GET", "/", [for (i in 0...700) new HpackHeader('x-$i', H3Rig.text(100))], null, (r) -> {
				Assert.equals(431, r.stream.status);
				rig.send("GET", "/", null, null, (r) -> {
					Assert.equals(200, r.stream.status);
					rig.close();
				});
			});
		});
	}

	public function testABodyThatNeverEndsIs408(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"), (config) -> config.requestTimeout = 0.6);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.wait(() -> rig.session.connection != null, 5, () -> {
				// A head and half of a body, by hand; and a stream with nothing at all.
				var silent:QuicStream = rig.session.quic.openStream(true);
				silent.write(Bytes.ofHex("01"));
				var slow:H3ClientRequest = new H3ClientRequest("POST", "https", "127.0.0.1", "/", [new HpackHeader("content-length", "10")], null);
				var status:Int = 0;
				slow.onDone = (_) -> {};
				var stream:QuicStream = rig.session.quic.openStream(true);
				var encoder = rig.session.connection.encoder;
				encoder.begin();
				for (f in [":method" => "POST", ":scheme" => "https", ":authority" => "127.0.0.1", ":path" => "/"].keyValueIterator()) {
					encoder.field(f.key, f.value);
				}
				encoder.field("content-length", "10");
				rig.session.connection.writeHeaders(stream);
				rig.session.connection.writeData(stream, Bytes.ofString("hello"), 0, 5);
				rig.wait(() -> stream.readable > 0 && silent.resetByPeer >= 0, 5, () -> {
					// HEADERS, whose :status is 408: the two-byte prefix, then a
					// literal with the static table's name.
					var got:Bytes = stream.readAll();
					Assert.equals(0x01, got.get(0));
					Assert.isTrue(stream.stopRequested >= 0, "the client was not told to stop");
					Assert.equals("H3_REQUEST_INCOMPLETE", H3ErrorCode.nameOf(silent.resetByPeer));
					rig.send("GET", "/", null, null, (r) -> {
						Assert.equals(200, r.stream.status);
						rig.close();
					});
				});
			});
		});
	}

	public function testABodyWaitsForTheRoomEveryConnectionShares(async:Async):Void {
		var held:Array<HTTPRequestHandler> = [];
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> {
			if (handler.requestPath == "/hold") {
				held.push(handler);
			} else {
				handler.respond(200, "text/plain", Std.string(handler.requestBody.length));
			}
		}, (config) -> {
			config.maxRequestBodySize = 100000;
			config.maxRequestBodyMemory = 100000;
			config.requestTimeout = 1.5;
		});
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.send("POST", "/hold", null, H3Rig.bytesOf(90000), (_) -> {});
			rig.wait(() -> held.length == 1, 5, () -> {
				Assert.equals(90000.0, rig.server.heldRequestBodyBytes);
				var length:String = null;
				rig.send("POST", "/next", null, H3Rig.bytesOf(50000), (r) -> length = r.failure == null ? r.stream.takeBody().toString() : r.failure);
				rig.idle(0.5, () -> {
					Assert.isNull(length, "a body was read with no room for it");
					// The first is answered, and its room goes to the second.
					held[0].respond(200, "text/plain", "ok");
					rig.wait(() -> length != null, 5, () -> {
						Assert.equals("50000", length);
						rig.send("POST", "/hold", null, H3Rig.bytesOf(90000), (_) -> {});
						rig.wait(() -> held.length == 2, 5, () -> {
							// No one answers this time, and the wait is the
							// server's, so the client may send it again.
							rig.send("POST", "/late", null, H3Rig.bytesOf(50000), (r) -> {
								Assert.isTrue(r.retryable, r.failure);
								held[1].respond(200, "text/plain", "ok");
								rig.wait(() -> rig.server.heldRequestBodyBytes == 0, 5, () -> rig.close());
							});
						});
					});
				});
			});
		});
	}

	public function testAnIdleConnectionIsClosed(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"), (config) -> config.keepAliveTimeout = 0.5);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.send("GET", "/", null, null, (r) -> {
				Assert.equals(200, r.stream.status);
				var quic:QuicConnection = rig.session.quic;
				rig.wait(() -> quic.state >= QuicConnection.DRAINING, 5, () -> {
					Assert.equals("H3_NO_ERROR", H3ErrorCode.nameOf(quic.closeCode));
					rig.wait(() -> rig.server.connectionCount == 0, 5, () -> rig.close());
				});
			});
		});
	}

	public function testAConnectionServesSoManyRequests(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"), (config) -> config.keepAliveMaxRequests = 3);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			var answered:Int = 0;
			var refused:Int = 0;
			for (i in 0...5) {
				rig.send("GET", '/$i', null, null, (r) -> {
					if (r.failure == null) {
						answered++;
					} else {
						Assert.isTrue(r.retryable, r.failure);
						refused++;
					}
				});
			}
			rig.wait(() -> answered + refused == 5 && rig.server.connectionCount == 0, 5, () -> {
				Assert.equals(3, answered);
				Assert.isTrue(rig.session.retired);
				rig.close();
			});
		});
	}

	public function testADrainLetsRequestsFinish(async:Async):Void {
		var waiting:HTTPRequestHandler = null;
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> waiting = handler);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			var answer:String = null;
			rig.send("GET", "/", null, null, (r) -> answer = r.failure == null ? r.stream.takeBody().toString() : r.failure);
			rig.wait(() -> waiting != null, 5, () -> {
				var drained:Bool = false;
				rig.server.drain(10, () -> drained = true);
				rig.wait(() -> rig.session.retired, 5, () -> {
					Assert.isFalse(drained);
					waiting.respond(200, "text/plain", "at last");
					rig.wait(() -> drained && answer != null, 5, () -> {
						Assert.equals("at last", answer);
						rig.close();
					});
				});
			});
		});
	}

	public function testConnectionsPastTheLimitAreRefused(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"), (config) -> config.maxConnections = 1);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.send("GET", "/", null, null, (_) -> {
				var second:H3ClientSession = rig.connect();
				rig.wait(() -> second.quic.state >= QuicConnection.DRAINING, 5, () -> {
					Assert.equals("H3_EXCESSIVE_LOAD", H3ErrorCode.nameOf(second.quic.closeCode));
					Assert.equals(1, rig.server.connectionCount);
					rig.close();
				});
			});
		});
	}

	public function testAnAddressIsHeldToItsLimitAndAskedOf(async:Async):Void {
		var asked:Array<String> = [];
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"));
		if (rig == null) {
			return;
		}
		rig.server.maxConnectionsPerAddress = 2;
		rig.server.admit = (address, port) -> {
			asked.push(address);
			return asked.length != 2;
		};
		rig.run(() -> rig.wait(() -> rig.server.connectionCount == 1, 5, () -> {
			// The second is turned away by `admit`, and the fourth by the limit.
			var second:H3ClientSession = rig.connect();
			rig.wait(() -> second.quic.state >= QuicConnection.DRAINING, 5, () -> {
				var third:H3ClientSession = rig.connect();
				rig.wait(() -> rig.server.connectionCount == 2, 5, () -> {
					var fourth:H3ClientSession = rig.connect();
					rig.wait(() -> fourth.quic.state >= QuicConnection.DRAINING, 5, () -> {
						Assert.equals("127.0.0.1,127.0.0.1,127.0.0.1,127.0.0.1", asked.join(","));
						Assert.equals(1.0, rig.server.refusedConnections);
						// One that ends gives its place to another.
						third.close();
						rig.wait(() -> rig.server.connectionCount == 1, 5, () -> {
							var fifth:H3ClientSession = rig.connect();
							rig.wait(() -> rig.server.connectionCount == 2 && fifth.connection != null, 5, () -> rig.close());
						});
					});
				});
			});
		}));
	}

	public function testAServerThatStopsAcceptingServesWhatItHas(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"));
		if (rig == null) {
			return;
		}
		rig.run(() -> rig.send("GET", "/", null, null, (_) -> {
			rig.server.stopAccepting();
			var late:H3ClientSession = rig.connect("127.0.0.1", null, rig.session.quic.peerPort);
			rig.send("GET", "/", null, null, (r) -> {
				Assert.equals(200, r.stream.status);
				Assert.isNull(@:privateAccess rig.server.__config.__altSvc);
				rig.idle(0.5, () -> {
					Assert.isNull(late.connection, "a connection was taken after the server stopped");
					// Its port goes with the last of its connections.
					rig.session.close();
					rig.wait(() -> rig.server.connectionCount == 0 && rig.server.http3Port == 0, 5, () -> rig.close());
				});
			});
		}));
	}

	public function testALongPollKeepsItsConnectionUp(async:Async):Void {
		var waiting:HTTPRequestHandler = null;
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> waiting = handler);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.send("GET", "/", null, null, (_) -> {
				rig.wait(() -> !@:privateAccess rig.server.__http3.__connections[0].__quic.keepAlive, 5, () -> rig.close());
			});
			rig.wait(() -> waiting != null, 5, () -> {
				Assert.isTrue(@:privateAccess rig.server.__http3.__connections[0].__quic.keepAlive);
				waiting.respond(200, "text/plain", "ok");
			});
		});
	}

	public function testRequestsGivenUpInARushEndTheConnection(async:Async):Void {
		var served:Int = 0;
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> served++, (config) -> config.http2MaxResetStreams = 20);
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			rig.wait(() -> rig.session.connection != null, 5, () -> {
				var quic:QuicConnection = rig.session.quic;
				rig.wait(() -> {
					for (_ in 0...5) {
						var r:H3ClientRequest = rig.send("GET", "/", null, null, (_) -> {});
						if (r.stream != null && served > 0) {
							rig.session.cancel(r, "never mind");
						}
					}
					return quic.state >= QuicConnection.DRAINING;
				}, 10, () -> {
					Assert.equals("H3_EXCESSIVE_LOAD", H3ErrorCode.nameOf(quic.closeCode));
					rig.close();
				});
			});
		});
	}

	/** Six requests whose 400 KB answers their client does not read, each past its stream's window. **/
	private static function unread(rig:H3Rig):Array<QuicStream> {
		var encoder = rig.session.connection.encoder;
		return [
			for (i in 0...6) {
				var s:QuicStream = rig.session.quic.openStream(true);
				encoder.begin();
				encoder.field(":method", "GET");
				encoder.field(":scheme", "https");
				encoder.field(":authority", "127.0.0.1");
				encoder.field(":path", '/$i');
				rig.session.connection.writeHeaders(s);
				s.finish();
				s;
			}
		];
	}

	public function testAClientThatDoesNotReadIsHeldToTheOutputCap(async:Async):Void {
		var served:Int = 0;
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> {
			served++;
			handler.respondBytes(200, "application/octet-stream", ByteArray.fromBytes(H3Rig.bytesOf(400000)));
		}, (config) -> config.maxOutputBufferSize = 200000);
		if (rig == null) {
			return;
		}
		rig.run(() -> rig.wait(() -> rig.session.connection != null, 5, () -> {
			var streams:Array<QuicStream> = unread(rig);
			rig.idle(1.0, () -> {
				// 144,000 bytes of each wait at the server: two are past the cap.
				Assert.equals(2, served, "requests served past the cap");
				var read:Int = 0;
				rig.wait(() -> {
					var ended:Int = 0;
					for (s in streams) {
						read += s.readAll().length;
						if (s.finished) {
							ended++;
						}
					}
					return ended == 6;
				}, 10, () -> {
					Assert.equals(6, served);
					Assert.isTrue(read > 2400000 && read < 2410000, 'read $read');
					rig.close();
				});
			});
		}));
	}

	public function testAResponseItsClientTakesNoneOfIsGivenUp(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> {
			handler.respondBytes(200, "application/octet-stream", ByteArray.fromBytes(H3Rig.bytesOf(400000)));
		});
		if (rig == null) {
			return;
		}
		rig.run(() -> rig.wait(() -> rig.session.connection != null, 5, () -> {
			var streams:Array<QuicStream> = unread(rig);
			rig.idle(0.6, () -> @:privateAccess {
				var handler = rig.server.__http3.__connections[0];
				Assert.equals(6, handler.__open.length);
				var now:Float = haxe.Timer.stamp();
				// Two of them go on as the deadline nears.
				handler.__checkHeld(now);
				streams[0].readAll();
				streams[1].readAll();
				rig.idle(0.6, () -> @:privateAccess {
					handler.__checkHeld(now + 31);
					rig.wait(() -> {
						var reset:Int = 0;
						for (s in streams) {
							if (s.resetByPeer >= 0) {
								reset++;
							}
						}
						return reset == 4;
					}, 5, () -> {
						Assert.isTrue(streams[0].resetByPeer < 0 && streams[1].resetByPeer < 0);
						streams[0].readAll();
						rig.wait(() -> {
							streams[0].readAll();
							return streams[0].finished;
						}, 5, () -> rig.close());
					});
				});
			});
		}));
	}

	public function testTheServerSaysItSpeaksHttp3(async:Async):Void {
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"));
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			Assert.equals('h3=":${rig.server.http3Port}"; ma=86400', @:privateAccess rig.server.__config.__altSvc);
			var client:crossbyte.net.Socket = new crossbyte.net.Socket();
			client.secure = true;
			client.verifyCert = false;
			var raw:String = "";
			client.addEventListener(Event.CONNECT, _ -> {
				client.writeUtfBytes("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
				client.flush();
			});
			client.addEventListener(crossbyte.events.ProgressEvent.SOCKET_DATA, _ -> raw += client.readUtfBytes(client.bytesAvailable));
			client.connect("127.0.0.1", rig.server.localPort);
			rig.wait(() -> raw.indexOf("\r\n\r\n") > 0, 10, () -> {
				Assert.isTrue(raw.toLowerCase().indexOf('alt-svc: h3=":${rig.server.http3Port}"') > 0, raw);
				try {
					client.close();
				} catch (_:Dynamic) {}
				rig.close();
			});
		});
	}

	public function testANameHasItsOwnCertificate(async:Async):Void {
		var other = TLSTestFixture.trusted(["other.test"]);
		var rig:Null<H3Rig> = H3Rig.make(async, (handler) -> handler.respond(200, "text/plain", "ok"));
		if (rig == null) {
			return;
		}
		rig.run(() -> {
			if (other == null) {
				Assert.pass();
				rig.close();
				return;
			}
			rig.server.addSniCertificate((name) -> name == "other.test", other.certificate, other.key);
			var named:H3ClientSession = rig.connect("other.test", other.certificate);
			rig.wait(() -> named.connection != null || named.retired, 5, () -> {
				Assert.notNull(named.connection, named.quic.closeReason);
				var plain:H3ClientSession = rig.connect();
				rig.wait(() -> plain.connection != null || plain.retired, 5, () -> {
					Assert.notNull(plain.connection, plain.quic.closeReason);
					rig.server.clearSniCertificates();
					var gone:H3ClientSession = rig.connect("other.test", other.certificate);
					rig.wait(() -> gone.connection != null || gone.retired, 5, () -> {
						Assert.isNull(gone.connection, "the certificate taken back was still presented");
						rig.close();
					});
				});
			});
		});
	}

	public function testHttp3NeedsTls():Void {
		var config:HTTPServerConfig = new HTTPServerConfig("127.0.0.1", 0);
		config.http3Enabled = true;
		Assert.raises(() -> config.validate(), crossbyte.errors.ArgumentError);
	}
	#end
}

#if !(js && !nodejs)
/** A server on loopback with HTTP/3, and a client's session with it. **/
private class H3Rig {
	public final server:HTTPServer;
	public final client:QuicEndpoint;
	public var session(default, null):Null<H3ClientSession> = null;

	private final __async:Async;
	private final __fixture:TLSFixtureData;
	private var __closed:Bool = false;

	private function new(async:Async, server:HTTPServer, fixture:TLSFixtureData) {
		__async = async;
		__fixture = fixture;
		this.server = server;
		// So that a stream not read holds up itself and no other.
		var config:QuicConnectionConfig = new QuicConnectionConfig();
		config.initialMaxData = 4194304.0;
		client = new QuicEndpoint(config);
	}

	/** A rig whose server's one middleware is `serve`, or none; or null where there is no HTTP/3, the test then done. **/
	public static function make(async:Async, serve:Null<HTTPRequestHandler->Void>, ?configure:HTTPServerConfig->Void):Null<H3Rig> {
		var fixture = QuicCrypto.isSupported ? TLSTestFixture.trusted() : null;
		if (fixture == null) {
			Assert.pass("no HTTP/3 here");
			async.done();
			return null;
		}
		var config:HTTPServerConfig = new HTTPServerConfig("127.0.0.1", 0);
		config.tlsCertificatePath = fixture.certificatePath;
		config.tlsKeyPath = fixture.keyPath;
		config.http3Enabled = true;
		config.rateLimiter = new crossbyte.net.RateLimiter(100000, 60.0);
		if (serve != null) {
			config.middleware = [(handler, ?next) -> serve(handler)];
		}
		if (configure != null) {
			configure(config);
		}
		return new H3Rig(async, new HTTPServer(config), fixture);
	}

	public function connect(name:String = "127.0.0.1", ?root:crossbyte.net.Certificate, port:Int = 0):H3ClientSession {
		var tls:QuicTlsClientConfig = new QuicTlsClientConfig();
		tls.serverName = name;
		tls.alpn = ["h3"];
		tls.trustedRoots = [(root == null ? __fixture.certificate : root).der];
		return new H3ClientSession(client.connect("127.0.0.1", port > 0 ? port : server.http3Port, tls));
	}

	public function send(method:String, path:String, fields:Null<Array<HpackHeader>>, body:Null<Bytes>, done:H3ClientRequest->Void):H3ClientRequest {
		var request:H3ClientRequest = new H3ClientRequest(method, "https", "127.0.0.1", path, fields == null ? [] : fields, body);
		request.onDone = done;
		session.send(request);
		return request;
	}

	// What the test waits for, each with when to give up and what comes next.
	private final __waits:Array<{until:Void->Bool, deadline:Float, then:Null<Void->Void>}> = [];

	/** Calls `then` once `until` holds; or fails the test after `timeout` seconds. **/
	public function wait(until:Void->Bool, timeout:Float, ?then:Void->Void):Void {
		__waits.push({until: until, deadline: haxe.Timer.stamp() + timeout, then: then});
	}

	/** Runs `test`, as the last thing its method does, until it closes this. **/
	public function run(test:Void->Void):Void {
		// On Node the server's port is known only once it listens.
		wait(() -> @:privateAccess server.__config.__altSvc != null, 5, () -> {
			session = connect();
			test();
		});
		HTTPTestSupport.pumpWallUntilAsync(() -> {
			for (w in __waits.copy()) {
				if (__closed) {
					break;
				}
				if (w.until()) {
					__waits.remove(w);
					if (w.then != null) {
						w.then();
					}
				} else if (haxe.Timer.stamp() > w.deadline) {
					Assert.fail('it did not come in time; the connection says "${session == null ? "" : session.quic.closeReason}"');
					close();
				}
			}
			return __closed;
		}, 20, (ok) -> {
			if (!ok) {
				Assert.fail('the test did not end; the connection says "${session == null ? "" : session.quic.closeReason}"');
				close();
			}
		});
	}

	public function idle(seconds:Float, then:Void->Void):Void {
		var at:Float = haxe.Timer.stamp() + seconds;
		wait(() -> haxe.Timer.stamp() >= at, seconds + 5, then);
	}

	public function close():Void {
		if (__closed) {
			return;
		}
		__closed = true;
		try {
			server.close();
		} catch (_:Dynamic) {}
		@:privateAccess server.__http3.close();
		client.close();
		__async.done();
	}

	public function field(r:H3ClientRequest, name:String):Null<String> {
		for (f in r.stream.headers) {
			if (f.name == name) {
				return f.value;
			}
		}
		return null;
	}

	public static function bytesOf(length:Int):Bytes {
		var b:Bytes = Bytes.alloc(length);
		for (i in 0...length) {
			b.set(i, (i * 7 + (i >> 8)) & 0xff);
		}
		return b;
	}

	public static function text(length:Int):String {
		var out:StringBuf = new StringBuf();
		for (i in 0...length) {
			out.addChar("a".code + i % 26);
		}
		return out.toString();
	}
}
#end
