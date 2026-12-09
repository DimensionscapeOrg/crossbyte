package crossbyte.http;

import crossbyte.events.Event;
import crossbyte.events.OutputProgressEvent;
import crossbyte.events.ProgressEvent;
import crossbyte.io.ByteArray;
import crossbyte.net.Socket;
import utest.Assert;
import utest.Async;

/**
	A `multipart/form-data` body read part by part as it arrives
	(`MultipartReader`) under HTTP/1.1: the parts, how the client is held back,
	and each way it can end. `HTTPServerH2Test` reads one over HTTP/2.
**/
@:timeout(30000)
class HTTPMultipartTest extends utest.Test {
	static inline var TYPE:String = "multipart/form-data; boundary=----b0und";

	/** Each part comes with its headers, then its bytes as they arrive, and the reader ends after the last. **/
	public function testPartsArriveAsTheyAreSent(async:Async):Void {
		var seen:Array<String> = [];
		var ended:Int = 0;
		var server:HTTPServer = __serve(handler -> {
			var form:MultipartReader = new MultipartReader(handler);
			form.onPart = part -> {
				var got:String = "";
				seen.push("part " + part.name + " " + part.filename + " " + part.contentType);
				part.onData = (data, offset, length) -> {
					got += MultipartFormTest.text(data, offset, length);
					seen.push("data");
					return true;
				};
				part.onEnd = () -> seen.push(part.name + "=" + got + " " + part.size);
			};
			form.onEnd = () -> {
				ended++;
				handler.respond(200, "text/plain", "stored");
			};
			return true;
		});

		var body:ByteArray = MultipartFormTest.body("----b0und", [
			['Content-Disposition: form-data; name="title"', "hello"],
			['Content-Disposition: form-data; name="file"; filename="a.txt"', "Content-Type: text/csv", "1,2\r\n3,4\r\n"]
		]);
		var client:Client = new Client(server, __head(body.length));
		client.onConnected = () -> {
			for (i in 0...body.length) {
				var piece:ByteArray = new ByteArray();
				piece.writeBytes(body, i, 1);
				client.after(0.002 * i, () -> client.write(piece));
			}
		};
		client.run(() -> client.answered, () -> {
			server.close();
			Assert.equals(200, client.status(), client.raw);
			Assert.equals("part title null text/plain", seen[0]);
			Assert.isTrue(seen.indexOf("title=hello 5") > 0, seen.join("|"));
			Assert.isTrue(seen.indexOf("part file a.txt text/csv") > seen.indexOf("title=hello 5"), "a part began before the one before it ended");
			Assert.isTrue(seen.indexOf("file=1,2\r\n3,4\r\n 10") > 0, seen.join("|"));
			Assert.isTrue(seen.filter(s -> s == "data").length > 2, "the parts came in one piece, so they were held");
			Assert.equals(1, ended);
			async.done();
		});
	}

	/**
		A part answering `false` stops the body, and after `resume` every byte
		arrives, nothing counted once it has.
	**/
	public function testAPausedPartHoldsTheClientBackAndLosesNothing(async:Async):Void {
		var form:Null<MultipartReader> = null;
		var received:Int = 0;
		var sum:Int = 0;
		var pausedOnce:Bool = false;
		var heldWhilePaused:Float = -1;
		var server:Null<HTTPServer> = null;
		server = __serve(handler -> {
			form = new MultipartReader(handler);
			form.onPart = part -> {
				part.onData = (data, offset, length) -> {
					for (i in 0...length) {
						sum = (sum + data[offset + i]) & 0xFFFFFF;
					}
					received += length;
					if (!pausedOnce && received > 256 * 1024) {
						pausedOnce = true;
						return false;
					}
					return true;
				};
			};
			form.onEnd = () -> handler.respond(200, "text/plain", "got " + received);
			return true;
		}, config -> config.maxRequestBodySize = 8 * 1024 * 1024);

		var piece:ByteArray = new ByteArray();
		for (i in 0...64 * 1024) {
			piece.writeByte(i % 251);
		}
		var count:Int = 64;
		var expected:Int = 0;
		for (_ in 0...count) {
			for (i in 0...piece.length) {
				expected = (expected + (i % 251)) & 0xFFFFFF;
			}
		}
		var open:ByteArray = MultipartFormTest.bytes('------b0und\r\nContent-Disposition: form-data; name="f"; filename="big.bin"\r\n\r\n');
		var close:ByteArray = MultipartFormTest.bytes("\r\n------b0und--\r\n");
		var client:Client = new Client(server, __head(open.length + piece.length * count + close.length));
		client.write(open);
		client.feed(piece, count);
		client.write(close);

		client.run(() -> pausedOnce && client.stalledFor() > 0.5, () -> {
			var atPause:Int = received;
			// That TCP holds the client back is HTTPBodyReaderTest's; here,
			// that the part's answer stops the body.
			Assert.isTrue(form.paused, "the reader does not say it is paused");
			heldWhilePaused = server.heldRequestBodyBytes;
			Assert.isTrue(heldWhilePaused <= 2 * 1024 * 1024, "a paused part held " + heldWhilePaused);
			HTTPTestSupport.pumpMoreAsync(10, () -> {
				Assert.equals(atPause, received, "a paused part was given more");
				form.resume();
				client.run(() -> client.answered, () -> {
					var held:Float = server.heldRequestBodyBytes;
					server.close();
					Assert.equals(200, client.status(), client.raw);
					Assert.equals(piece.length * count, received);
					Assert.equals(expected, sum, "the bytes did not arrive as they were sent");
					Assert.equals(0.0, held, "something was still counted once the body was read");
					async.done();
				}, 20.0);
			});
		}, 20.0);
	}

	/**
		A part that stops in the middle of a piece has the rest of the piece,
		the parts after it, kept and counted, and given on `resume`, from a
		later turn; the count is let go of once they have been.
	**/
	public function testWhatFollowsAPausedPartInItsPieceIsKept(async:Async):Void {
		var form:Null<MultipartReader> = null;
		var seen:Array<String> = [];
		var server:Null<HTTPServer> = null;
		server = __serve(handler -> {
			form = new MultipartReader(handler);
			form.onPart = part -> {
				part.onData = (data, offset, length) -> {
					seen.push(part.name + "=" + MultipartFormTest.text(data, offset, length));
					return part.name != "a";
				};
			};
			form.onEnd = () -> handler.respond(200, "text/plain", "read");
			return true;
		});
		var body:ByteArray = MultipartFormTest.body("----b0und", [
			['Content-Disposition: form-data; name="a"', "first"],
			['Content-Disposition: form-data; name="b"', "second"],
			['Content-Disposition: form-data; name="c"', "third"]
		]);
		var client:Client = new Client(server, __head(body.length) + MultipartFormTest.text(body));
		client.run(() -> seen.length > 0 && client.stalledFor() > 0.2, () -> {
			Assert.same(["a=first"], seen, "a paused part let the next through");
			Assert.isTrue(form.paused);
			var held:Float = server.heldRequestBodyBytes;
			Assert.isTrue(held > 0, "what was kept is not counted");
			form.resume();
			client.run(() -> client.answered, () -> {
				var after:Float = server.heldRequestBodyBytes;
				server.close();
				Assert.equals(200, client.status(), client.raw);
				Assert.same(["a=first", "b=second", "c=third"], seen);
				Assert.isFalse(form.paused);
				Assert.equals(0.0, after, "what was kept is still counted");
				async.done();
			});
		});
	}

	/** A body that is not well formed is answered `400`, and `onAbort` given why. **/
	public function testAMalformedBodyIsAnswered400(async:Async):Void {
		var aborted:Array<Null<MultipartError>> = [];
		var server:HTTPServer = __serve(handler -> {
			var form:MultipartReader = new MultipartReader(handler);
			form.onPart = part -> {};
			form.onAbort = error -> aborted.push(error);
			form.onEnd = () -> handler.respond(200, "text/plain", "read");
			return true;
		});
		var wire:String = "------b0und\r\nContent-Disposition: form-data; name=\"x\"\nbroken\r\n\r\nv\r\n------b0und--\r\n";
		var client:Client = new Client(server, __head(wire.length) + wire);
		client.run(() -> client.answered && aborted.length > 0, () -> {
			server.close();
			Assert.equals(400, client.status(), client.raw);
			Assert.equals(1, aborted.length);
			Assert.equals(400, aborted[0] == null ? -1 : aborted[0].status);
			async.done();
		});
	}

	/** A body cut off before its closing boundary, one that is not multipart, and one with a coding are each refused. **/
	public function testEachBodyThatCannotBeReadIsRefused(async:Async):Void {
		var cases:Array<{head:String, body:String, status:Int}> = [
			{head: "Content-Type: " + TYPE, body: "------b0und\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nv", status: 400},
			{head: "Content-Type: application/json", body: "{}", status: 415},
			{head: "Content-Type: multipart/form-data", body: "x", status: 400},
			{head: "Content-Type: " + TYPE + "\r\nContent-Encoding: gzip", body: "xx", status: 415},
			{head: "Content-Type: " + TYPE, body: "", status: 400}
		];
		var errors:Array<Int> = [];
		var server:HTTPServer = __serve(handler -> {
			var form:MultipartReader = new MultipartReader(handler);
			form.onPart = part -> {};
			form.onAbort = error -> errors.push(error == null ? -1 : error.status);
			form.onEnd = () -> handler.respond(200, "text/plain", "read");
			return true;
		});
		var statuses:Array<Int> = [];
		function next(i:Int):Void {
			if (i == cases.length) {
				server.close();
				Assert.same([400, 415, 400, 415, 400], statuses);
				Assert.same([400, 415, 400, 415, 400], errors);
				async.done();
				return;
			}
			var test = cases[i];
			var client:Client = new Client(server, 'POST /up HTTP/1.1\r\nHost: x\r\n${test.head}\r\nContent-Length: ${test.body.length}\r\n\r\n${test.body}');
			client.run(() -> client.answered && errors.length > i, () -> {
				statuses.push(client.answered ? client.status() : -1);
				client.hangUp();
				next(i + 1);
			});
		}
		next(0);
	}

	/** Past `maxParts` or `maxPartSize` the body is answered `413`. **/
	public function testALimitPassedIsAnswered413(async:Async):Void {
		var errors:Array<Int> = [];
		var server:HTTPServer = __serve(handler -> {
			var form:MultipartReader = new MultipartReader(handler);
			if (handler.requestPath == "/parts") {
				form.maxParts = 1;
			} else {
				form.maxPartSize = 4;
			}
			form.onPart = part -> part.onData = (_, _, _) -> true;
			form.onAbort = error -> errors.push(error == null ? -1 : error.status);
			form.onEnd = () -> handler.respond(200, "text/plain", "read");
			return true;
		});
		var body:ByteArray = MultipartFormTest.body("----b0und", [
			['Content-Disposition: form-data; name="a"', "1234"],
			['Content-Disposition: form-data; name="b"', "12345"]
		]);
		var wire:String = MultipartFormTest.text(body);
		var parts:Client = new Client(server, StringTools.replace(__head(body.length), "/up", "/parts") + wire);
		parts.run(() -> parts.answered && errors.length > 0, () -> {
			Assert.equals(413, parts.status(), parts.raw);
			var size:Client = new Client(server, __head(body.length) + wire);
			size.run(() -> size.answered && errors.length > 1, () -> {
				server.close();
				Assert.equals(413, size.status(), size.raw);
				Assert.same([413, 413], errors);
				async.done();
			});
		});
	}

	/** A client that leaves mid-part aborts the reader with no error, and the part gets no `onEnd`. **/
	public function testAClientThatLeavesAbortsWithNoError(async:Async):Void {
		var aborted:Array<Null<MultipartError>> = [];
		var partEnded:Int = 0;
		var got:Int = 0;
		var server:HTTPServer = __serve(handler -> {
			var form:MultipartReader = new MultipartReader(handler);
			form.onPart = part -> {
				part.onData = (_, _, length) -> {
					got += length;
					return true;
				};
				part.onEnd = () -> partEnded++;
			};
			form.onAbort = error -> aborted.push(error);
			return true;
		});
		var start:String = "------b0und\r\nContent-Disposition: form-data; name=\"f\"; filename=\"x\"\r\n\r\nsome of it";
		var client:Client = new Client(server, __head(1000) + start);
		client.run(() -> got > 0, () -> {
			client.hangUp();
			HTTPTestSupport.pumpUntilAsync(() -> aborted.length > 0, 5.0, _ -> {
				server.close();
				Assert.equals(1, aborted.length);
				Assert.isNull(aborted[0], "a client leaving is not the body's fault");
				Assert.equals(0, partEnded, "a part cut off was ended");
				async.done();
			});
		});
	}

	/**
		An answer from `onPart` ends the body: no part after it is read, and
		the reader is aborted with no error. A part given no `onData` is passed
		over.
	**/
	public function testAnAnswerFromAPartEndsTheBody(async:Async):Void {
		var names:Array<String> = [];
		var aborted:Array<Null<MultipartError>> = [];
		var server:HTTPServer = __serve(handler -> {
			var form:MultipartReader = new MultipartReader(handler);
			form.onPart = part -> {
				names.push(part.name);
				if (part.isFile && StringTools.endsWith(part.filename, ".exe")) {
					handler.respond(403, "text/plain", "no programs");
				}
			};
			form.onAbort = error -> aborted.push(error);
			form.onEnd = () -> handler.respond(200, "text/plain", "read");
			return true;
		});
		var body:ByteArray = MultipartFormTest.body("----b0und", [
			['Content-Disposition: form-data; name="skipped"', "nobody reads this"],
			['Content-Disposition: form-data; name="bad"; filename="run.exe"', "MZ"],
			['Content-Disposition: form-data; name="after"', "never seen"]
		]);
		var client:Client = new Client(server, __head(body.length) + MultipartFormTest.text(body));
		client.run(() -> client.answered && aborted.length > 0, () -> {
			server.close();
			Assert.equals(403, client.status(), client.raw);
			Assert.same(["skipped", "bad"], names);
			Assert.equals(1, aborted.length);
			Assert.isNull(aborted[0]);
			async.done();
		});
	}

	/** A part's callback that throws fails the request `500`, as a body reader's does. **/
	public function testAThrowingPartFailsTheRequest(async:Async):Void {
		var aborted:Array<Null<MultipartError>> = [];
		var server:HTTPServer = __serve(handler -> {
			var form:MultipartReader = new MultipartReader(handler);
			form.onPart = part -> part.onData = (_, _, _) -> throw "broken sink";
			form.onAbort = error -> aborted.push(error);
			return true;
		});
		var body:ByteArray = MultipartFormTest.body("----b0und", [['Content-Disposition: form-data; name="x"', "v"]]);
		var client:Client = new Client(server, __head(body.length) + MultipartFormTest.text(body));
		client.run(() -> client.answered && aborted.length > 0, () -> {
			server.close();
			Assert.equals(500, client.status(), client.raw);
			Assert.equals(1, aborted.length);
			Assert.isNull(aborted[0]);
			async.done();
		});
	}

	private static function __head(length:Int):String {
		return 'POST /up HTTP/1.1\r\nHost: x\r\nContent-Type: $TYPE\r\nContent-Length: $length\r\n\r\n';
	}

	private function __serve(hook:HTTPRequestHandler->Bool, ?configure:HTTPServerConfig->Void):HTTPServer {
		var config:HTTPServerConfig = new HTTPServerConfig("127.0.0.1", 0);
		config.onRequestHead = hook;
		if (configure != null) {
			configure(config);
		}
		// The application answers from its reader: nothing falls through.
		config.middleware.push(function(_:HTTPRequestHandler, _:?Dynamic->Void):Void {});
		return new HTTPServer(config);
	}
}

/** One connection's client: a head, the bytes queued after it as the connection takes them, and everything that came back. */
private class Client {
	public var raw(default, null):String = "";
	public var closed(default, null):Bool = false;
	public var fed(default, null):Float = 0;
	public var onConnected:Null<Void->Void> = null;
	public var answered(get, never):Bool;

	private final __server:HTTPServer;
	private final __socket:Socket = new Socket();
	private final __head:String;
	private final __later:Array<{at:Float, call:Void->Void}> = [];
	private final __queue:Array<{piece:ByteArray, count:Int}> = [];
	private var __started:Bool = false;
	private var __lastFedAt:Float = 0;

	public function new(server:HTTPServer, head:String) {
		__server = server;
		__head = head;
		__socket.addEventListener(Event.CONNECT, function(_):Void {
			__socket.writeUtfBytes(__head);
			__socket.flush();
			__lastFedAt = haxe.Timer.stamp();
			__feed();
			if (onConnected != null) {
				onConnected();
			}
		});
		__socket.addEventListener(OutputProgressEvent.OUTPUT_PROGRESS, _ -> __feed());
		__socket.addEventListener(ProgressEvent.SOCKET_DATA, function(_):Void {
			while (__socket.bytesAvailable > 0) {
				raw += String.fromCharCode(__socket.readUnsignedByte());
			}
		});
		__socket.addEventListener(Event.CLOSE, _ -> closed = true);
	}

	private function get_answered():Bool {
		return HTTPTestSupport.countResponses(raw) > 0;
	}

	public function status():Int {
		return HTTPTestSupport.parseResponse(raw).status;
	}

	/** Queues `bytes`, sent once what is queued before them has gone. */
	public function write(bytes:ByteArray):Void {
		feed(bytes, 1);
	}

	/** Queues `piece`, `count` times, sent as fast as the connection takes it. */
	public function feed(piece:ByteArray, count:Int):Void {
		__queue.push({piece: piece, count: count});
		if (__socket.connected) {
			__feed();
		}
	}

	/** Calls `call` in `seconds`, while `run` pumps. */
	public function after(seconds:Float, call:Void->Void):Void {
		__later.push({at: haxe.Timer.stamp() + seconds, call: call});
	}

	/** Seconds since the connection last took more of what was queued. */
	public function stalledFor():Float {
		return haxe.Timer.stamp() - __lastFedAt;
	}

	/** Closes the connection, unless the server already has: closing a closed socket throws. */
	public function hangUp():Void {
		if (!closed) {
			__socket.close();
		}
	}

	private function __feed():Void {
		var moved:Bool = false;
		while (__queue.length > 0 && __socket.connected && __socket.bytesPending < 256 * 1024) {
			var next = __queue[0];
			__socket.writeBytes(next.piece, 0, next.piece.length);
			fed += next.piece.length;
			moved = true;
			if (--next.count == 0) {
				__queue.shift();
			}
		}
		if (moved) {
			__lastFedAt = haxe.Timer.stamp();
			__socket.flush();
		}
	}

	/** Connects if it has not, and pumps until `done` says so or `timeout` passes, then calls `then`, whichever it was. */
	public function run(done:Void->Bool, then:Void->Void, timeout:Float = 5.0):Void {
		function step():Bool {
			var now:Float = haxe.Timer.stamp();
			var i:Int = 0;
			while (i < __later.length) {
				if (__later[i].at <= now) {
					__later.splice(i, 1)[0].call();
				} else {
					i++;
				}
			}
			__feed();
			return done();
		}

		function pump():Void {
			HTTPTestSupport.pumpWallUntilAsync(step, timeout, _ -> then());
		}

		if (__started) {
			pump();
			return;
		}
		__started = true;
		HTTPTestSupport.connectThen(__socket, __server, pump);
	}
}
