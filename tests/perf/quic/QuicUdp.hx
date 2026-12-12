import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicConnectionConfig;
import crossbyte._internal.quic.QuicEndpoint;
import crossbyte._internal.quic.QuicStream;
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.QuicTlsFixture;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import crossbyte._internal.quic.tls.TlsSigner;
import crossbyte.core.HostApplication;
import haxe.Timer;
import haxe.io.Bytes;

/**
	A QUIC stream over real UDP on loopback, both endpoints in one process
	on one runtime: the client writes `mb` megabytes, the server reads them.
	Wall time, process CPU (user and kernel) and datagrams for the transfer,
	best of `samples`; the connection's handshake is not counted.

	Arguments: mb (100), samples (3), label. Pinned to CPUs 24-27.
	Build: haxe tests/perf/quic/udp.hxml
	Run:   export/perf-quic-udp/QuicUdp.exe mb=100
**/
class QuicUdp extends HostApplication {
	static var opts:Map<String, String> = new Map();

	static function optInt(name:String, value:Int):Int {
		return opts.exists(name) ? Std.parseInt(opts.get(name)) : value;
	}

	static function main():Void {
		for (arg in Sys.args()) {
			var at:Int = arg.indexOf("=");
			if (at > 0) {
				opts.set(arg.substr(0, at), arg.substr(at + 1));
			}
		}
		PerfCpu.pin(0x0F000000);
		new QuicUdp().run();
	}

	var last:Float = 0;

	function new() {
		super();
	}

	function pump():Void {
		var now:Float = Timer.stamp();
		advance(now - last, 0.001);
		last = now;
	}

	function run():Void {
		var bytes:Float = optInt("mb", 100) * 1048576.0;
		var samples:Int = optInt("samples", 3);
		var label:String = opts.exists("label") ? opts.get("label") : "";
		var fixture:QuicTlsFixture = QuicTlsFixture.get();
		var best:Float = Math.POSITIVE_INFINITY;
		var line:String = "";
		for (_ in 0...samples) {
			var serverTls:QuicTlsServerConfig = new QuicTlsServerConfig([fixture.ecLeaf], new TlsSigner(fixture.ecKey));
			serverTls.alpn = ["bench"];
			var config:QuicConnectionConfig = new QuicConnectionConfig();
			config.initialMaxData = 16777216.0;
			config.initialMaxStreamDataBidiLocal = 16777216.0;
			config.initialMaxStreamDataBidiRemote = 16777216.0;
			var server:QuicEndpoint = new QuicEndpoint(config);
			var got:Float = 0.0;
			var sink:Bytes = Bytes.alloc(65536);
			server.onConnection = (c) -> c.onStream = (s) -> s.onReadable = (s) -> {
				while (true) {
					var read:Int = s.read(sink, 0, sink.length);
					if (read == 0) {
						break;
					}
					got += read;
				}
			};
			last = Timer.stamp();
			server.listen(0, "127.0.0.1", serverTls);
			var client:QuicEndpoint = new QuicEndpoint(config);
			var tls:QuicTlsClientConfig = new QuicTlsClientConfig();
			tls.serverName = "localhost";
			tls.alpn = ["bench"];
			tls.trustedRoots = [fixture.root];
			var c:QuicConnection = client.connect("127.0.0.1", server.localPort, tls);
			var deadline:Float = Timer.stamp() + 10;
			while (!(c.handshakeConfirmed && c.pathMtu.size > 1200 || !c.pathMtuDiscovery) && Timer.stamp() < deadline) {
				pump();
			}
			if (!c.handshakeConfirmed) {
				Sys.println("no handshake");
				return;
			}
			var block:Bytes = Bytes.alloc(65536);
			var s:QuicStream = c.openStream(true);
			var left:Float = bytes;
			var u0:Float = PerfCpu.user();
			var k0:Float = PerfCpu.kernel();
			var w0:Float = Timer.stamp();
			var sent0:Float = c.recovery.sent[2].first;
			deadline = w0 + 120;
			while (got < bytes && Timer.stamp() < deadline) {
				while (left > 0 && s.unsent < 1048576) {
					s.write(block, 0, block.length);
					left -= block.length;
				}
				client.flush(c);
				pump();
			}
			var wall:Float = Timer.stamp() - w0;
			var user:Float = PerfCpu.user() - u0;
			var kernel:Float = PerfCpu.kernel() - k0;
			var packets:Float = c.recovery.sent[2].first + c.recovery.sent[2].count - sent0;
			if (got < bytes) {
				Sys.println('stalled at ${got} of ${bytes}');
			}
			var cpu:Float = user + kernel;
			if (cpu < best) {
				best = cpu;
				line = '$label udp: ${Std.int(bytes / 1048576)} MB in ${round(wall, 2)} s, ${Math.round(bytes / 1048576 / wall)} MB/s; CPU ${round(user, 2)} user + ${round(kernel, 2)} kernel s, '
					+ '${round(cpu * 1e6 / packets, 2)} us a packet (both ends, ${Std.int(packets)} packets of ${c.pathMtu.size}), window ${c.recovery.congestionWindow}';
			}
			client.close();
			server.close();
			for (_ in 0...20) {
				pump();
			}
		}
		Sys.println(line);
		Sys.exit(0);
	}

	static function round(value:Float, places:Int):Float {
		var by:Float = Math.pow(10, places);
		return Math.fround(value * by) / by;
	}
}
