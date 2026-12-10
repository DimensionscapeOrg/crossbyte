package crossbyte._internal.http.h3;

import crossbyte._internal.http.h2.hpack.HpackHeader;
import crossbyte._internal.http.h3.qpack.QpackEncoder;
import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicConnectionConfig;
import crossbyte._internal.quic.QuicStream;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import utest.Assert;
#if !(js && !nodejs)
import crossbyte._internal.quic.QuicCrypto;
import crossbyte._internal.quic.QuicNetwork;
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.QuicTlsFixture;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import crossbyte._internal.quic.tls.TlsSigner;
#end

/**
	HTTP/3 connections over the simulated QUIC network: a client's and a
	server's against each other, and each against a peer that writes its own
	bytes, for what RFC 9114 says to refuse.
**/
class H3ConnectionTest extends utest.Test {
	#if !(js && !nodejs)
	private static function ready():Bool {
		if (!QuicCrypto.isSupported || QuicTlsFixture.get() == null) {
			Assert.pass("no QUIC here");
			return false;
		}
		return true;
	}

	private static function network(?config:QuicConnectionConfig):QuicNetwork {
		var fixture:QuicTlsFixture = QuicTlsFixture.get();
		var tls:QuicTlsServerConfig = new QuicTlsServerConfig([fixture.ecLeaf], new TlsSigner(fixture.ecKey));
		tls.alpn = ["h3"];
		var clientTls:QuicTlsClientConfig = new QuicTlsClientConfig();
		clientTls.serverName = "localhost";
		clientTls.alpn = ["h3"];
		clientTls.trustedRoots = [fixture.root];
		return new QuicNetwork(config == null ? new QuicConnectionConfig() : config, clientTls, config == null ? new QuicConnectionConfig() : config, tls);
	}

	/** A network whose server answers each request with what it was: see `EchoStream`. **/
	private static function serving(?config:QuicConnectionConfig, ?onServer:H3Connection->Void):QuicNetwork {
		var n:QuicNetwork = network(config);
		n.onServer = (quic) -> {
			quic.onHandshake = () -> {
				var h3:H3Connection = new H3Connection(quic, 4096);
				h3.onRequestStream = (s) -> new EchoStream(h3, s);
				h3.start();
				if (onServer != null) {
					onServer(h3);
				}
			};
		};
		return n;
	}

	private static function request(path:String, ?body:Bytes, method:String = "GET"):H3ClientRequest {
		return new H3ClientRequest(method, "https", "localhost", path, [new HpackHeader("x-test", "one")], body);
	}

	private static function bytesOf(length:Int):Bytes {
		var b:Bytes = Bytes.alloc(length);
		for (i in 0...length) {
			b.set(i, (i * 7 + (i >> 8)) & 0xff);
		}
		return b;
	}

	public function testRequestsAreAnswered():Void {
		if (!ready()) {
			return;
		}
		var n:QuicNetwork = serving();
		var session:H3ClientSession = new H3ClientSession(n.client);
		var done:Array<H3ClientRequest> = [];
		var big:Bytes = bytesOf(300000);
		var all:Array<H3ClientRequest> = [request("/one"), request("/two", big, "POST"), request("/three", Bytes.alloc(0), "POST")];
		for (r in all) {
			r.onDone = (r) -> done.push(r);
			session.send(r);
		}
		Assert.isTrue(n.run(() -> done.length == 3, 30.0), 'answered ${done.length}');
		for (r in all) {
			Assert.isNull(r.failure);
			Assert.equals(200, r.stream.status);
		}
		Assert.equals("GET /one one 0", all[0].stream.takeBody().toString());
		var echoed:Bytes = all[1].stream.takeBody();
		var head:String = "POST /two one 300000";
		Assert.equals(head.length + big.length, echoed.length);
		Assert.equals(head, echoed.getString(0, head.length));
		Assert.equals(0, echoed.sub(head.length, big.length).compare(big));
		Assert.equals("POST /three one 0", all[2].stream.takeBody().toString());
		Assert.isTrue(session.connection.settingsReceived);
		Assert.equals(4096.0, session.connection.peerMaxFieldSectionSize);
		Assert.equals(0, session.active);
		Assert.isFalse(n.client.keepAlive);
	}

	public function testMoreRequestsThanStreamsAllowedAllGo():Void {
		if (!ready()) {
			return;
		}
		var config:QuicConnectionConfig = new QuicConnectionConfig();
		config.initialMaxStreamsBidi = 4.0;
		var n:QuicNetwork = serving(config);
		var session:H3ClientSession = new H3ClientSession(n.client);
		var answered:Int = 0;
		for (i in 0...50) {
			var r:H3ClientRequest = request('/$i', bytesOf(i * 10), "PUT");
			r.onDone = (r) -> {
				if (r.failure == null && r.stream.status == 200) {
					answered++;
				}
			};
			session.send(r);
		}
		Assert.isTrue(n.run(() -> answered == 50, 30.0), 'answered $answered');
	}

	public function testALossyNetworkCarriesIt():Void {
		if (!ready()) {
			return;
		}
		for (seed in [1, 2, 3]) {
			var n:QuicNetwork = serving();
			@:privateAccess n.__seed = seed;
			n.lossRate = 0.05;
			n.jitter = 0.01;
			var session:H3ClientSession = new H3ClientSession(n.client);
			var answered:Int = 0;
			for (i in 0...20) {
				var r:H3ClientRequest = request('/$i', bytesOf(5000), "POST");
				r.onDone = (r) -> {
					if (r.failure == null && r.stream.takeBody().length == ('POST /$i one 5000').length + 5000) {
						answered++;
					}
				};
				session.send(r);
			}
			Assert.isTrue(n.run(() -> answered == 20, 60.0), 'seed $seed: answered $answered');
		}
	}

	// ---------------------------------------------- a client's own bytes

	private static function frame(type:Int, payload:Bytes):Bytes {
		var out:BytesBuffer = new BytesBuffer();
		out.addByte(type);
		if (payload.length < 64) {
			out.addByte(payload.length);
		} else {
			out.addByte(0x40 | (payload.length >> 8));
			out.addByte(payload.length & 0xff);
		}
		out.add(payload);
		return out.getBytes();
	}

	private static function join(parts:Array<Bytes>):Bytes {
		var out:BytesBuffer = new BytesBuffer();
		for (p in parts) {
			out.add(p);
		}
		return out.getBytes();
	}

	/** What was read, as text: frame headers among it, so a byte at a time, for a NUL ends a string on some targets. **/
	private static function textOf(got:BytesBuffer):String {
		var bytes:Bytes = got.getBytes();
		var out:StringBuf = new StringBuf();
		for (i in 0...bytes.length) {
			var byte:Int = bytes.get(i);
			out.addChar(byte >= 0x20 && byte < 0x7f ? byte : ".".code);
		}
		return out.toString();
	}

	private static function section(fields:Array<HpackHeader>):Bytes {
		return new QpackEncoder().encode(fields);
	}

	private static function head(path:String = "/raw", method:String = "GET"):Bytes {
		return frame(1, section([
			new HpackHeader(":method", method),
			new HpackHeader(":scheme", "https"),
			new HpackHeader(":authority", "localhost"),
			new HpackHeader(":path", path)
		]));
	}

	/** A server, and a client that has done no more than shake hands. **/
	private function raw(work:(n:QuicNetwork) -> Void, ?onServer:H3Connection->Void):Void {
		var n:QuicNetwork = serving(null, onServer);
		Assert.isTrue(n.run(() -> n.client.handshakeConfirmed, 5.0));
		work(n);
	}

	private static function uni(n:QuicNetwork, hex:String, finish:Bool = false):QuicStream {
		var s:QuicStream = n.client.openStream(false);
		s.write(Bytes.ofHex(hex));
		if (finish) {
			s.finish();
		}
		return s;
	}

	private static function bidi(n:QuicNetwork, data:Bytes, finish:Bool = true):QuicStream {
		var s:QuicStream = n.client.openStream(true);
		s.write(data);
		if (finish) {
			s.finish();
		}
		return s;
	}

	/** The server ends the connection with `code` for what `work` sends. **/
	private function ends(code:H3ErrorCode, why:String, work:(n:QuicNetwork) -> Void):Void {
		raw((n) -> {
			work(n);
			n.run(() -> n.client.state >= QuicConnection.CLOSING, 5.0);
			Assert.isTrue(n.client.closedByPeer, '$why: the connection still stands');
			Assert.equals(H3ErrorCode.nameOf(code), H3ErrorCode.nameOf(n.client.closeCode), why);
			Assert.isTrue(n.client.closeApplication);
		});
	}

	public function testWhatBreaksTheConnectionEndsIt():Void {
		if (!ready()) {
			return;
		}
		ends(MISSING_SETTINGS, "a control stream that begins with GOAWAY", (n) -> uni(n, "00070100"));
		ends(STREAM_CREATION_ERROR, "a second control stream", (n) -> {
			uni(n, "000400");
			uni(n, "00");
		});
		ends(STREAM_CREATION_ERROR, "a push stream", (n) -> uni(n, "0100"));
		ends(FRAME_UNEXPECTED, "DATA on the control stream", (n) -> uni(n, "000400" + "0000"));
		ends(FRAME_UNEXPECTED, "SETTINGS twice", (n) -> uni(n, "000400" + "0400"));
		ends(FRAME_UNEXPECTED, "a frame of HTTP/2's", (n) -> uni(n, "000400" + "0600"));
		ends(SETTINGS_ERROR, "a setting twice", (n) -> uni(n, "000404" + "06010602"));
		ends(SETTINGS_ERROR, "a setting of HTTP/2's", (n) -> uni(n, "000402" + "0301"));
		ends(FRAME_ERROR, "a SETTINGS cut short", (n) -> uni(n, "000401" + "06"));
		ends(FRAME_ERROR, "a GOAWAY that says more than a number", (n) -> uni(n, "000400" + "07020000"));
		ends(ID_ERROR, "a CANCEL_PUSH of no push", (n) -> uni(n, "000400" + "030100"));
		ends(CLOSED_CRITICAL_STREAM, "a control stream that ends", (n) -> uni(n, "000400", true));
		ends(CLOSED_CRITICAL_STREAM, "a control stream that is reset", (n) -> {
			var control:QuicStream = uni(n, "000400");
			n.run(() -> false, 0.1);
			control.reset(0x100);
		});
		ends(QPACK_ENCODER_STREAM_ERROR, "a table larger than was offered", (n) -> uni(n, "02" + "3fffff01"));
		ends(QPACK_DECODER_STREAM_ERROR, "an acknowledgement of nothing", (n) -> uni(n, "03" + "80"));

		ends(FRAME_UNEXPECTED, "a request that begins with DATA", (n) -> bidi(n, frame(0, Bytes.ofString("x"))));
		ends(FRAME_UNEXPECTED, "DATA after the trailers", (n) -> bidi(n, join([head(), frame(1, section([])), frame(0, Bytes.ofString("x"))])));
		ends(FRAME_UNEXPECTED, "a third HEADERS", (n) -> bidi(n, join([head(), frame(1, section([])), frame(1, section([]))])));
		ends(FRAME_UNEXPECTED, "SETTINGS on a request", (n) -> bidi(n, join([head(), frame(4, Bytes.alloc(0))])));
		ends(FRAME_UNEXPECTED, "PUSH_PROMISE on a request", (n) -> bidi(n, join([head(), frame(5, Bytes.alloc(1))])));
		ends(FRAME_UNEXPECTED, "a frame of HTTP/2's on a request", (n) -> bidi(n, join([head(), frame(8, Bytes.alloc(4))])));
		ends(FRAME_ERROR, "a request that ends inside a frame", (n) -> {
			var whole:Bytes = join([head(), frame(0, Bytes.ofString("hello"))]);
			bidi(n, whole.sub(0, whole.length - 2));
		});
		ends(FRAME_ERROR, "a request that ends inside a frame's header", (n) -> bidi(n, join([head(), Bytes.ofHex("00")])));
		ends(QPACK_DECOMPRESSION_FAILED, "a head that is not QPACK", (n) -> bidi(n, frame(1, Bytes.ofHex("0000ffffff"))));
	}

	public function testWhatBreaksARequestEndsIt():Void {
		if (!ready()) {
			return;
		}
		raw((n) -> {
			var empty:QuicStream = bidi(n, Bytes.alloc(0));
			var pseudo:QuicStream = bidi(n, join([head(), frame(1, section([new HpackHeader(":path", "/two")]))]));
			Assert.isTrue(n.run(() -> empty.resetByPeer >= 0 && pseudo.resetByPeer >= 0, 5.0));
			Assert.equals("H3_REQUEST_INCOMPLETE", H3ErrorCode.nameOf(empty.resetByPeer));
			Assert.equals("H3_MESSAGE_ERROR", H3ErrorCode.nameOf(pseudo.resetByPeer));
			Assert.equals(QuicConnection.ESTABLISHED, n.client.state);
			// And those beside it go on.
			var good:QuicStream = bidi(n, head());
			Assert.isTrue(n.run(() -> good.readable > 0, 5.0));
		});
	}

	public function testWhatIsNotKnownIsPassedOver():Void {
		if (!ready()) {
			return;
		}
		raw((n) -> {
			// Settings, a stream and frames of no type there is (RFC 9114 §9).
			uni(n, "000405" + "21054a0a07" + "2103616263");
			var strange:QuicStream = uni(n, "2168656c6c6f");
			var s:QuicStream = bidi(n, join([
				frame(0x21, Bytes.ofString("nothing")),
				head("/grease", "POST"),
				frame(0x21, Bytes.alloc(0)),
				frame(0, Bytes.ofString("ab")),
				frame(0x21, Bytes.alloc(3000)),
				frame(0, Bytes.ofString("cd")),
				frame(1, section([new HpackHeader("x-trailer", "yes")])),
				frame(0x21, Bytes.ofString("after"))
			]));
			var got:BytesBuffer = new BytesBuffer();
			s.onReadable = (s) -> got.add(s.readAll());
			Assert.isTrue(n.run(() -> s.finished && strange.stopRequested >= 0, 5.0));
			Assert.equals("H3_STREAM_CREATION_ERROR", H3ErrorCode.nameOf(strange.stopRequested));
			Assert.isTrue(textOf(got).indexOf("POST /grease") > 0);
			Assert.equals(QuicConnection.ESTABLISHED, n.client.state);
		});
	}

	public function testARequestThatComesAByteAtATimeIsRead():Void {
		if (!ready()) {
			return;
		}
		raw((n) -> {
			var whole:Bytes = join([head("/slow", "POST"), frame(0, Bytes.ofString("hello")), frame(0x21, Bytes.ofString("xyz"))]);
			var s:QuicStream = n.client.openStream(true);
			var got:BytesBuffer = new BytesBuffer();
			s.onReadable = (s) -> got.add(s.readAll());
			for (i in 0...whole.length) {
				s.write(whole, i, 1);
				n.run(() -> false, 0.03);
			}
			s.finish();
			Assert.isTrue(n.run(() -> s.finished, 5.0));
			Assert.isTrue(textOf(got).indexOf("POST /slow none 5") > 0);
		});
	}

	public function testARequestWaitsForTheTableItNames():Void {
		if (!ready()) {
			return;
		}
		raw((n) -> {
			// The head names two entries of a table not yet filled: the
			// RFC's own, and the scheme and method beside them.
			var s:QuicStream = bidi(n, frame(1, Bytes.ofHex("0381" + "10" + "11" + "d1" + "d7")));
			var got:BytesBuffer = new BytesBuffer();
			s.onReadable = (s) -> got.add(s.readAll());
			Assert.isFalse(n.run(() -> s.readable > 0 || s.finished, 1.0), "answered before it could be read");
			uni(n, "02" + "3fbd01c00f7777772e6578616d706c652e636f6dc10c2f73616d706c652f70617468");
			// Capacity 220 makes six entries, where 4096 would make 128: the
			// wrapped count must be read by what was offered.
			Assert.isTrue(n.run(() -> s.finished, 5.0));
			var text:String = textOf(got);
			Assert.isTrue(text.indexOf("GET /sample/path") > 0);
		});
	}

	public function testALargeHeadIsSaidToBe():Void {
		if (!ready()) {
			return;
		}
		raw((n) -> {
			var fields:Array<HpackHeader> = [
				new HpackHeader(":method", "GET"),
				new HpackHeader(":scheme", "https"),
				new HpackHeader(":authority", "localhost"),
				new HpackHeader(":path", "/")
			];
			var over:Array<HpackHeader> = fields.concat([for (i in 0...100) new HpackHeader('x-$i', "some value or other")]);
			var s:QuicStream = bidi(n, frame(1, section(over)));
			var long:StringBuf = new StringBuf();
			for (_ in 0...6000) {
				long.addChar("~".code);
			}
			// More as coded than is kept.
			var t:QuicStream = bidi(n, frame(1, section(fields.concat([new HpackHeader("x-long", long.toString())]))));
			var got:BytesBuffer = new BytesBuffer();
			s.onReadable = (s) -> got.add(s.readAll());
			t.onReadable = (s) -> got.add(s.readAll());
			Assert.isTrue(n.run(() -> s.finished && t.finished, 5.0));
			var text:String = textOf(got);
			Assert.equals(2, text.split("truncated").length - 1);
		});
	}

	// ---------------------------------------------- a server's own bytes

	/** What a client makes of `response`, a server's bytes on the request's stream. **/
	private function answeredWith(response:Bytes, check:H3ClientRequest->Void, ?also:(quic:QuicConnection, stream:QuicStream) -> Void, finish:Bool = true,
			maxBody:Int = 0):Void {
		var n:QuicNetwork = network();
		n.onServer = (quic) -> {
			quic.onStream = (s) -> {
				if (s.isBidirectional) {
					s.write(response);
					if (finish) {
						s.finish();
					}
					if (also != null) {
						also(quic, s);
					}
				}
			};
		};
		var session:H3ClientSession = new H3ClientSession(n.client);
		var r:H3ClientRequest = request("/");
		r.maxBodySize = maxBody;
		var done:Int = 0;
		r.onDone = (_) -> done++;
		session.send(r);
		Assert.isTrue(n.run(() -> done > 0, 5.0), "the request never ended");
		n.run(() -> false, 0.5);
		Assert.equals(1, done, "ended more than once");
		check(r);
	}

	private static function answer(status:String, ?fields:Array<HpackHeader>):Bytes {
		return frame(1, section([new HpackHeader(":status", status)].concat(fields == null ? [] : fields)));
	}

	public function testAResponseIsTakenWhole():Void {
		if (!ready()) {
			return;
		}
		answeredWith(join([
			answer("103", [new HpackHeader("link", "</a.css>")]),
			answer("200", [new HpackHeader("content-length", "4"), new HpackHeader("x-a", "1")]),
			frame(0, Bytes.ofString("ab")),
			frame(0, Bytes.ofString("cd")),
			frame(1, section([new HpackHeader("x-trailer", "late")]))
		]), (r) -> {
			Assert.isNull(r.failure);
			Assert.equals(200, r.stream.status);
			Assert.equals("abcd", r.stream.takeBody().toString());
			Assert.equals("content-length,x-a", [for (f in r.stream.headers) f.name].join(","));
		});
	}

	public function testAMalformedResponseIsRefused():Void {
		if (!ready()) {
			return;
		}
		inline function malformed(response:Bytes, why:String) {
			answeredWith(response, (r) -> {
				Assert.notNull(r.failure, why);
				Assert.isTrue(r.failure != null && r.failure.indexOf("Malformed response") == 0, '$why: ${r.failure}');
				Assert.isFalse(r.retryable);
			});
		}
		malformed(frame(1, section([new HpackHeader("x-a", "1")])), "no status");
		malformed(answer("20"), "a status of two digits");
		malformed(answer("101"), "101");
		malformed(frame(1, section([new HpackHeader("x-a", "1"), new HpackHeader(":status", "200")])), "a status after a field");
		malformed(answer("200", [new HpackHeader("Upper", "1")]), "a name with a capital");
		malformed(answer("200", [new HpackHeader("x-a", "1\r\nx-b: 2")]), "a line break in a value");
		malformed(answer("200", [new HpackHeader("connection", "close")]), "connection");
		malformed(join([answer("200", [new HpackHeader("content-length", "3")]), frame(0, Bytes.ofString("ab"))]), "a body shorter than it said");
		malformed(answer("103"), "an interim response and nothing after");
	}

	public function testAResponseThatStopsSaysWhy():Void {
		if (!ready()) {
			return;
		}
		answeredWith(answer("200"), (r) -> {
			Assert.equals("Stream reset by peer: H3_INTERNAL_ERROR", r.failure);
			Assert.isFalse(r.retryable);
		}, (_, s) -> s.reset(0x102), false);
		answeredWith(Bytes.alloc(0), (r) -> {
			Assert.equals("Stream reset by peer: H3_REQUEST_REJECTED", r.failure);
			Assert.isTrue(r.retryable);
		}, (_, s) -> s.reset(0x10b), false);
		answeredWith(join([answer("200"), frame(0, bytesOf(5000))]), (r) -> {
			Assert.equals("Response body exceeded 4999 bytes", r.failure);
		}, null, false, 4999);
		answeredWith(answer("200"), (r) -> {
			Assert.equals("Connection closed before the response headers arrived (H3_EXCESSIVE_LOAD: busy)", r.failure);
		}, (quic, _) -> quic.close(0x107, "busy"), false);
	}

	public function testAServerGoingAwayHandsBackWhatItWillNotDo():Void {
		if (!ready()) {
			return;
		}
		// Its GOAWAY names the second request: the first is answered, the
		// rest may go elsewhere.
		var n:QuicNetwork = serving(null, (h3) -> h3.goAway(4));
		var session:H3ClientSession = new H3ClientSession(n.client);
		var done:Array<H3ClientRequest> = [];
		var all:Array<H3ClientRequest> = [for (i in 0...3) request('/$i')];
		for (r in all) {
			r.onDone = (r) -> done.push(r);
			session.send(r);
		}
		Assert.isTrue(n.run(() -> done.length == 3, 5.0));
		Assert.isNull(all[0].failure);
		Assert.isFalse(all[0].retryable);
		Assert.isTrue(all[1].retryable && all[2].retryable);
		Assert.isTrue(session.retired);
		Assert.isTrue(n.run(() -> n.server.state >= QuicConnection.CLOSING, 5.0), "the client closes it");
	}
	#else
	public function testNothingToTest():Void {
		Assert.pass();
	}
	#end
}

#if !(js && !nodejs)
/** Answers a request with its method, path, `x-test` field, and its body's length and bytes. **/
private class EchoStream extends H3Stream {
	private var __fields:Array<HpackHeader>;
	private var __truncated:Bool;
	private final __body:BytesBuffer = new BytesBuffer();

	private function onHead(fields:Array<HpackHeader>, truncated:Bool):Bool {
		__fields = fields;
		__truncated = truncated;
		return true;
	}

	private function dataRoom(want:Int):Int {
		return want;
	}

	private function onData(bytes:Bytes, offset:Int, length:Int):Void {
		__body.addBytes(bytes, offset, length);
	}

	private function field(name:String):String {
		for (f in __fields) {
			if (f.name == name) {
				return f.value;
			}
		}
		return "none";
	}

	private function onEnd():Void {
		var body:Bytes = __body.getBytes();
		var line:Bytes = Bytes.ofString(__truncated ? "truncated" : '${field(":method")} ${field(":path")} ${field("x-test")} ${body.length}');
		connection.encoder.begin();
		connection.encoder.status(200);
		connection.writeHeaders(quic);
		connection.writeData(quic, line, 0, line.length);
		if (body.length > 0) {
			connection.writeData(quic, body, 0, body.length);
		}
		quic.finish();
		connection.release(this);
	}

	private function onReset(code:Float):Void {
		quic.reset(code);
	}

	private function onRefused(code:H3ErrorCode, reason:String):Void {}

	public function onConnectionClosed():Void {}
}
#end
