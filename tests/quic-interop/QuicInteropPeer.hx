import crossbyte._internal.net.CertificateDer;
import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicConnectionConfig;
import crossbyte._internal.quic.QuicEndpoint;
import crossbyte._internal.quic.QuicStream;
import crossbyte._internal.quic.QuicVersion;
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import crossbyte._internal.quic.tls.TlsSigner;
import crossbyte.core.HostApplication;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;

/**
	The CrossByte end of the QUIC interoperability check: the same program
	built natively, for the jvm and for Node, and run by
	`ci/quic-interop/run.js` against another QUIC implementation's peer, in
	both directions.

	```
	QuicInteropPeer server -cert <pem> -key <pem> [-retry] [-v2] [-alpn <name>] [-suite <hex>] [-port <n>] [-reset-key <hex>]
	QuicInteropPeer client -addr <host:port> -ca <pem> -case <name> [-v2] [-alpn <name>] [-name <host>] [-suite <hex>]
	```

	Both ends speak the protocol ci/quic-interop/quic-go/main.go describes: a
	bidirectional stream starts with a command byte, `E` to have the rest
	sent back, `B` and eight digits for that many bytes, `R` for a reset with
	99, `S` to be asked to stop with 88; a unidirectional stream is answered
	with one carrying the same, and a datagram with the same datagram.

	Its HTTP/3 half is `H3Interop`.

	The server prints `PORT <n>`, and `CLOSED` with the reason as each
	connection ends. A client prints `OK` and exits 0 when its case worked.
**/
class QuicInteropPeer extends HostApplication {
	static var app:QuicInteropPeer;
	static var done:Bool = false;
	static var code:Int = 2;
	static var endpoint:QuicEndpoint;
	static var announced:Bool = true;
	static var portOf:Void->Int = () -> endpoint.localPort;

	function new() {
		super();
	}

	public static function main():Void {
		app = new QuicInteropPeer();
		var args:Array<String> = Sys.args();
		if (args.length == 0) {
			say("usage: QuicInteropPeer server|client ...");
			exit(64);
			return;
		}
		var flags:Map<String, String> = new Map();
		var i:Int = 1;
		while (i < args.length) {
			var name:String = args[i].substr(1);
			if (i + 1 < args.length && args[i + 1].charAt(0) != "-") {
				flags.set(name, args[i + 1]);
				i += 2;
			} else {
				flags.set(name, "");
				i++;
			}
		}
		var config:QuicConnectionConfig = new QuicConnectionConfig();
		config.maxIdleTimeout = 20000.0;
		config.maxDatagramFrameSize = 1200.0;
		config.versions = flags.exists("v2") ? [QuicVersion.V2] : [QuicVersion.V1, QuicVersion.V2];
		var alpn:String = flags.exists("alpn") ? flags.get("alpn") : "cb-interop";
		try {
			if (args[0] == "server") {
				server(flags, alpn, config);
				run(300.0);
			} else if (args[0] == "h3server") {
				H3Interop.server(flags);
				announced = false;
				run(300.0);
			} else if (args[0] == "h3client") {
				H3Interop.client(flags);
				run(40.0);
			} else {
				client(flags, alpn, config);
				run(40.0);
			}
		} catch (e:Dynamic) {
			say('FAILED $e');
			exit(1);
		}
	}

	// -------------------------------------------------------------- server

	static function server(flags:Map<String, String>, alpn:String, config:QuicConnectionConfig):Void {
		var leaf:Bytes = CertificateDer.firstOf(sys.io.File.getBytes(flags.get("cert")));
		var tls:QuicTlsServerConfig = new QuicTlsServerConfig([leaf], new TlsSigner(crossbyte.net.Key.fromFile(flags.get("key"))));
		tls.alpn = [alpn];
		if (flags.exists("suite")) {
			tls.cipherSuites = [cast Std.parseInt("0x" + flags.get("suite"))];
		}
		endpoint = new QuicEndpoint(config, flags.exists("reset-key") ? Bytes.ofHex(flags.get("reset-key")) : null);
		endpoint.alwaysRetry = flags.exists("retry");
		endpoint.onConnection = serve;
		endpoint.listen(flags.exists("port") ? Std.parseInt(flags.get("port")) : 0, "127.0.0.1", tls);
		announced = false;
	}

	static function serve(c:QuicConnection):Void {
		say('ACCEPTED version ${StringTools.hex(c.version, 8)} suite ${StringTools.hex((c.tls.cipherSuite : Int), 4)} group ${StringTools.hex(c.tls.group, 4)}');
		c.onDatagram = (d) -> c.sendDatagram(d);
		c.onStream = (s) -> s.isBidirectional ? serveStream(s) : serveUni(c, s);
		c.onClosed = () -> say('CLOSED ${describe(c)} phase=${c.keyPhase}');
	}

	static function serveStream(s:QuicStream):Void {
		var command:Int = -1;
		var head:BytesBuffer = new BytesBuffer();
		s.onReadable = (_) -> {
			if (s.resetByPeer >= 0) {
				say('STREAM reset ${s.resetByPeer}');
				return;
			}
			var got:Bytes = s.readAll();
			if (command < 0 && got.length > 0) {
				command = got.get(0);
				got = got.sub(1, got.length - 1);
				if (command == "R".code) {
					s.reset(99);
					return;
				}
				if (command == "S".code) {
					s.stopSending(88);
					s.finish();
					return;
				}
			}
			switch (command) {
				case 69: // E
					s.write(got);
					if (s.finished) {
						s.finish();
					}
				case 66: // B
					head.addBytes(got, 0, got.length);
					if (s.finished) {
						s.write(pattern(Std.parseInt(head.getBytes().toString()), 5));
						s.finish();
					}
				default:
			}
		};
	}

	static function serveUni(c:QuicConnection, s:QuicStream):Void {
		collect(s, (data) -> {
			var out:Null<QuicStream> = c.openStream(false);
			if (out == null) {
				say("FAILED no unidirectional stream to answer on");
				return;
			}
			out.write(data);
			out.finish();
		});
	}

	// -------------------------------------------------------------- client

	static function client(flags:Map<String, String>, alpn:String, config:QuicConnectionConfig):Void {
		var where:Array<String> = flags.get("addr").split(":");
		var name:String = flags.get("case");
		var tls:QuicTlsClientConfig = new QuicTlsClientConfig();
		tls.serverName = flags.exists("name") ? flags.get("name") : "localhost";
		tls.alpn = [alpn];
		if (flags.exists("suite")) {
			tls.cipherSuites = [cast Std.parseInt("0x" + flags.get("suite"))];
		}
		tls.trustedRoots = [CertificateDer.firstOf(sys.io.File.getBytes(flags.get("ca")))];
		endpoint = new QuicEndpoint(config);
		var c:QuicConnection = endpoint.connect(where[0], Std.parseInt(where[1]), tls);
		c.onHandshake = () -> {
			if (name == "refused") {
				finish(1, "FAILED the connection was accepted");
				return;
			}
			say('CONNECTED version ${StringTools.hex(c.version, 8)} suite ${StringTools.hex((c.tls.cipherSuite : Int), 4)} group ${StringTools.hex(c.tls.group, 4)}');
			start(c, name);
		};
		c.onClosed = () -> {
			if (name == "await reset") {
				c.closeReason == "stateless reset" ? finish(0, "OK") : wrong(describe(c));
			} else if (name == "refused") {
				finish(0, "REFUSED " + describe(c));
			} else {
				finish(1, 'FAILED $name: closed, ${describe(c)}');
			}
		};
	}

	static function start(c:QuicConnection, name:String):Void {
		function ok():Void {
			c.onClosed = null;
			c.close(42, "done");
			finish(0, "OK");
		}
		switch (name) {
			case "echo":
				echo(c, 1000, ok);
			case "upload":
				echo(c, 3000000, ok);
			case "download":
				var s:QuicStream = c.openStream(true);
				collect(s, (data) -> data.compare(pattern(5000000, 5)) == 0 ? ok() : wrong('${data.length} bytes, not the ones sent'));
				s.write(Bytes.ofString("B05000000"));
				s.finish();
			case "streams":
				var left:Int = 50;
				for (_ in 0...50) {
					echo(c, 20000, () -> if (--left == 0) ok());
				}
			case "uni":
				c.onStream = (s) -> collect(s, (data) -> data.compare(pattern(30000, 2)) == 0 ? ok() : wrong('${data.length} bytes back'));
				var s:QuicStream = c.openStream(false);
				s.write(pattern(30000, 2));
				s.finish();
			case "datagram":
				var next:Int = 0;
				c.onDatagram = (d) -> {
					if (d.toString() != 'datagram $next') {
						wrong('got ${d.toString()}');
					} else if (++next == 20) {
						ok();
					} else {
						c.sendDatagram(Bytes.ofString('datagram $next'));
					}
				};
				if (!c.sendDatagram(Bytes.ofString("datagram 0"))) {
					wrong("the peer accepts no datagrams");
				}
			case "reset":
				var s:QuicStream = c.openStream(true);
				s.onReadable = (_) -> {
					if (s.resetByPeer != 99) {
						wrong('reset with ${s.resetByPeer}');
						return;
					}
					var t:QuicStream = c.openStream(true);
					t.write(Bytes.ofString("S"));
					t.write(pattern(20000, 1));
					waitFor(() -> t.stopRequested >= 0, () -> t.stopRequested == 88 ? ok() : wrong('stopped with ${t.stopRequested}'));
				};
				s.write(Bytes.ofString("R"));
			case "await reset":
				// The runner restarts the server; this keeps talking until told.
				// In packets large enough: quic-go answers none of 42 bytes or
				// less with a reset, as those could be resets themselves.
				var last:Float = 0.0;
				waitFor(() -> {
					if (haxe.Timer.stamp() - last > 0.1) {
						last = haxe.Timer.stamp();
						c.sendDatagram(Bytes.alloc(200));
					}
					return false;
				}, () -> {});
			case "key update":
				// Two, each begun by this end and followed by the other.
				echo(c, 50000, () -> {
					if (!c.initiateKeyUpdate()) {
						wrong("the first key update could not start");
						return;
					}
					echo(c, 50000, () -> {
						if (!c.initiateKeyUpdate()) {
							wrong("the second key update could not start");
							return;
						}
						echo(c, 50000, ok);
					});
				});
			case "migrate":
				echo(c, 1000, () -> {
					var before:Int = endpoint.localPort;
					endpoint.rebind("127.0.0.1");
					echo(c, 100000, () -> endpoint.localPort != before ? ok() : wrong("the port did not change"));
				});
			default:
				wrong("no such case");
		}
	}

	static function echo(c:QuicConnection, size:Int, then:Void->Void):Void {
		var s:Null<QuicStream> = c.openStream(true);
		if (s == null) {
			// The peer's stream limit: wait for more.
			waitFor(() -> {
				s = c.openStream(true);
				return s != null;
			}, () -> echoOn(s, size, then));
			return;
		}
		echoOn(s, size, then);
	}

	static function echoOn(s:QuicStream, size:Int, then:Void->Void):Void {
		var data:Bytes = pattern(size, 7);
		collect(s, (got) -> got.compare(data) == 0 ? then() : wrong('${got.length} bytes back of $size'));
		s.write(Bytes.ofString("E"));
		s.write(data);
		s.finish();
	}

	/** Reads a stream to its end. **/
	static function collect(s:QuicStream, then:Bytes->Void):Void {
		var all:BytesBuffer = new BytesBuffer();
		s.onReadable = (_) -> {
			if (s.resetByPeer >= 0) {
				wrong('stream ${s.id} reset with ${s.resetByPeer}');
				return;
			}
			var got:Bytes = s.readAll();
			all.addBytes(got, 0, got.length);
			if (s.finished) {
				then(all.getBytes());
			}
		};
	}

	static function wrong(what:String):Void {
		finish(1, "FAILED " + what);
	}

	static function pattern(n:Int, salt:Int):Bytes {
		var b:Bytes = Bytes.alloc(n);
		for (i in 0...n) {
			b.set(i, (i * 31 + salt + (i >> 8)) & 0xff);
		}
		return b;
	}

	static function describe(c:QuicConnection):String {
		return '${c.closeApplication ? "application" : "transport"} ${c.closeApplication ? Std.string(c.closeCode) : "0x" + StringTools.hex(Std.int(c.closeCode)).toLowerCase()} "${c.closeReason}" remote=${c.closedByPeer}';
	}

	// ---------------------------------------------------------------- loop

	static final waits:Array<{test:Void->Bool, then:Void->Void}> = [];

	static function waitFor(test:Void->Bool, then:Void->Void):Void {
		waits.push({test: test, then: then});
	}

	static function tick():Void {
		if (!announced && portOf() > 0) {
			announced = true;
			say("PORT " + portOf());
		}
		for (w in waits.copy()) {
			if (w.test()) {
				waits.remove(w);
				w.then();
			}
		}
	}

	static function say(line:String):Void {
		Sys.println(line);
		#if !nodejs
		// Piped, it would wait in a buffer; on Node a flush is an fsync.
		Sys.stdout().flush();
		#end
	}

	static function finish(exitCode:Int, line:String):Void {
		if (done) {
			return;
		}
		done = true;
		code = exitCode;
		say(line);
	}

	static function run(timeout:Float):Void {
		var deadline:Float = haxe.Timer.stamp() + timeout;
		var last:Float = haxe.Timer.stamp();
		var until:Float = 0.0;
		#if nodejs
		function turn():Void {
			var now = haxe.Timer.stamp();
			app.advance(now - last, 0);
			last = now;
			tick();
			if (done && until == 0) {
				// A moment for the close to leave.
				until = now + 0.1;
			}
			if ((until > 0 && now > until) || now > deadline) {
				exit(done ? code : 2);
				return;
			}
			js.Node.setTimeout(turn, 1);
		}
		turn();
		#else
		while (haxe.Timer.stamp() < deadline) {
			var now = haxe.Timer.stamp();
			app.advance(now - last, 0);
			last = now;
			tick();
			if (done && until == 0) {
				until = now + 0.1;
			}
			if (until > 0 && now > until) {
				break;
			}
			crossbyte.sys.System.sleep(0.001);
		}
		if (!done) {
			say("TIMEOUT");
		}
		exit(done ? code : 2);
		#end
	}

	static function exit(exitCode:Int):Void {
		#if nodejs
		js.Node.process.exit(exitCode);
		#else
		Sys.exit(exitCode);
		#end
	}
}
