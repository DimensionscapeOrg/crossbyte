import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicConnectionConfig;
import crossbyte._internal.quic.QuicNetwork;
import crossbyte._internal.quic.QuicStream;
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.QuicTlsFixture;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import crossbyte._internal.quic.tls.TlsSigner;
import haxe.io.Bytes;

/**
	What a QUIC connection costs and how it fares, with no socket: two
	connections in one process.

	```
	QuicBench cpu             a packet's cost, the datagrams handed straight across
	QuicBench profile [file]  where it goes, built with -D HXCPP_PROFILER
	QuicBench soak [MB] [%]   2 GB with 1% of packets lost both ways: what is held stays flat
	QuicBench loss            5 MB over a simulated network, at several loss rates
	QuicBench link            and over one with a bottleneck and its queue
	```

	`cpu` is timed on the machine's clock. The others run on the simulated
	network's own, so they say how the congestion controller does and are
	the same on every machine.
**/
class QuicBench {
	static function config(window:Float):QuicConnectionConfig {
		var c:QuicConnectionConfig = new QuicConnectionConfig();
		c.initialMaxData = window;
		c.initialMaxStreamDataBidiLocal = window;
		c.initialMaxStreamDataBidiRemote = window;
		return c;
	}

	static function network(window:Float, seed:Int):QuicNetwork {
		var fixture:QuicTlsFixture = QuicTlsFixture.get();
		var tls:QuicTlsClientConfig = new QuicTlsClientConfig();
		tls.serverName = "localhost";
		tls.alpn = ["bench"];
		tls.trustedRoots = [fixture.root];
		var serverTls:QuicTlsServerConfig = new QuicTlsServerConfig([fixture.ecLeaf], new TlsSigner(fixture.ecKey));
		serverTls.alpn = ["bench"];
		return new QuicNetwork(config(window), tls, config(window), serverTls, seed);
	}

	static function say(line:String):Void {
		Sys.println(line);
	}

	public static function main():Void {
		var what:String = Sys.args().length > 0 ? Sys.args()[0] : "cpu";
		switch (what) {
			case "cpu":
				for (_ in 0...3) {
					cpu(200);
				}
			case "profile":
				// Built with -D HXCPP_PROFILER: where a packet's time goes, by function.
				#if HXCPP_PROFILER
				cpp.vm.Profiler.start(Sys.args().length > 1 ? Sys.args()[1] : "quic-profile.txt");
				cpu(200);
				cpp.vm.Profiler.stop();
				#else
				say("build with -D HXCPP_PROFILER");
				#end
			case "soak":
				soak(Sys.args().length > 1 ? Std.parseInt(Sys.args()[1]) : 2000, Sys.args().length > 2 ? Std.parseInt(Sys.args()[2]) : 1);
			case "loss":
				loss();
			case "link":
				link();
			default:
				say("QuicBench cpu|loss|link");
		}
		Sys.exit(0);
	}

	/** `megabytes` from the client to the server, as fast as the two can go. **/
	static function cpu(megabytes:Int):Void {
		var n:QuicNetwork = network(16777216.0, 1);
		n.delay = 0.0;
		if (!n.run(() -> n.client.handshakeConfirmed && n.server != null && n.server.handshakeConfirmed, 5.0)) {
			say("no handshake");
			return;
		}
		var total:Float = megabytes * 1048576.0;
		var got:Float = 0.0;
		var sink:Bytes = Bytes.alloc(65536);
		n.server.onStream = (s) -> s.onReadable = (s) -> {
			while (true) {
				var read:Int = s.read(sink, 0, sink.length);
				if (read == 0) {
					break;
				}
				got += read;
			}
		};
		var block:Bytes = Bytes.alloc(65536);
		var s:QuicStream = n.client.openStream(true);
		var left:Float = total;
		var out:Bytes = Bytes.alloc(1500);
		var packets:Int = 0;
		var acks:Int = 0;
		var clock:Float = n.now;
		var started:Float = haxe.Timer.stamp();
		while (got < total) {
			while (left > 0 && s.unsent < 262144) {
				s.write(block, 0, block.length);
				left -= block.length;
			}
			// A round of a millisecond: what the client sends, then what the
			// server answers, with no round trip between.
			clock += 0.001;
			var round:Int = 0;
			while (round < 1000) {
				var length:Int = n.client.send(out, clock);
				if (length <= 0) {
					break;
				}
				round++;
				packets++;
				n.server.receive(out, 0, length, clock);
				if (round % 2 == 0) {
					length = n.server.send(out, clock);
					if (length > 0) {
						acks++;
						n.client.receive(out, 0, length, clock);
					}
				}
			}
			while (true) {
				var length:Int = n.server.send(out, clock);
				if (length <= 0) {
					break;
				}
				acks++;
				n.client.receive(out, 0, length, clock);
			}
			if (n.client.timeout() > 0 && clock >= n.client.timeout()) {
				n.client.onTimeout(clock);
			}
			if (n.server.timeout() > 0 && clock >= n.server.timeout()) {
				n.server.onTimeout(clock);
			}
		}
		var took:Float = haxe.Timer.stamp() - started;
		say('cpu: $megabytes MB in ${round(took, 2)} s, ${Math.round(megabytes / took)} MB/s, $packets packets and $acks acks: '
			+ '${round(took * 1e6 / packets, 2)} us a packet, sealed, opened and acknowledged; window ${n.client.recovery.congestionWindow}');
	}

	/**
		`megabytes` from the client to the server as in `cpu`, with 1% of the
		datagrams either way dropped, reporting every 200 MB what each side
		holds: the heap after a full collection, the client's sent packets not
		yet settled, the server's received packet number ranges and the bytes
		its stream holds unread.
	**/
	static function soak(megabytes:Int, lossPercent:Int):Void {
		var n:QuicNetwork = network(16777216.0, 1);
		n.delay = 0.0;
		if (!n.run(() -> n.client.handshakeConfirmed && n.server != null && n.server.handshakeConfirmed, 5.0)) {
			say("no handshake");
			return;
		}
		var total:Float = megabytes * 1048576.0;
		var got:Float = 0.0;
		var sink:Bytes = Bytes.alloc(65536);
		var reading:Null<QuicStream> = null;
		n.server.onStream = (s) -> {
			reading = s;
			s.onReadable = (s) -> {
				while (true) {
					var read:Int = s.read(sink, 0, sink.length);
					if (read == 0) {
						break;
					}
					got += read;
				}
			};
		};
		var block:Bytes = Bytes.alloc(65536);
		var s:QuicStream = n.client.openStream(true);
		var left:Float = total;
		var out:Bytes = Bytes.alloc(1500);
		var clock:Float = n.now;
		var seed:Int = 7;
		var lose:Void->Bool = () -> {
			seed = (seed * 1103515245 + 12345) & 0x7fffffff;
			return (seed >>> 8) % 100 < lossPercent;
		};
		var next:Float = 0.0;
		var started:Float = haxe.Timer.stamp();
		while (got < total) {
			while (left > 0 && s.unsent < 262144) {
				s.write(block, 0, block.length);
				left -= block.length;
			}
			clock += 0.001;
			for (_ in 0...1000) {
				var length:Int = n.client.send(out, clock);
				if (length <= 0) {
					break;
				}
				if (!lose()) {
					n.server.receive(out, 0, length, clock);
				}
			}
			while (true) {
				var length:Int = n.server.send(out, clock);
				if (length <= 0) {
					break;
				}
				if (!lose()) {
					n.client.receive(out, 0, length, clock);
				}
			}
			if (n.client.timeout() > 0 && clock >= n.client.timeout()) {
				n.client.onTimeout(clock);
			}
			if (n.server.timeout() > 0 && clock >= n.server.timeout()) {
				n.server.onTimeout(clock);
			}
			if (got >= next) {
				next += 200 * 1048576.0;
				var heap:Float = 0.0;
				#if cpp
				cpp.vm.Gc.run(true);
				heap = cpp.vm.Gc.memInfo64(cpp.vm.Gc.MEM_INFO_USAGE);
				#end
				var unread:Int = reading == null ? 0 : @:privateAccess reading.__recv.buffered;
				say('soak: ${Math.round(got / 1048576)} MB, heap ${round(heap / 1048576, 1)} MB, unsettled ${n.client.recovery.sent[2].count}, '
					+ 'ranges ${@:privateAccess n.server.__received[2].count}, unread $unread, held to send ${@:privateAccess s.__send.buffered}, '
					+ 'window ${n.client.recovery.congestionWindow}');
			}
			if (clock - n.now > 3600) {
				say("soak: stalled");
				return;
			}
		}
		say('soak: ${megabytes} MB in ${round(haxe.Timer.stamp() - started, 1)} s');
	}

	/** 5 MB to the server over 10 ms each way, as `ci/quic-interop` runs it. **/
	static function loss():Void {
		for (rate in [0.0, 0.005, 0.01, 0.03, 0.05]) {
			var times:Array<Float> = [];
			for (seed in 1...8) {
				var n:QuicNetwork = network(16777216.0, seed);
				n.delay = 0.010;
				times.push(transfer(n, 5000000, () -> n.lossRate = rate));
			}
			report('loss ${rate * 100}%, 20 ms', 5000000, times);
		}
	}

	/** 10 MB over a link of so many megabits, with a queue of so many milliseconds in front of it. **/
	static function link():Void {
		for (l in [
			{mbit: 10.0, rtt: 0.040, queue: 0.040, loss: 0.0},
			{mbit: 100.0, rtt: 0.020, queue: 0.020, loss: 0.0},
			{mbit: 100.0, rtt: 0.100, queue: 0.025, loss: 0.0},
			{mbit: 100.0, rtt: 0.100, queue: 0.100, loss: 0.0},
			{mbit: 100.0, rtt: 0.050, queue: 0.050, loss: 0.001},
			{mbit: 500.0, rtt: 0.030, queue: 0.010, loss: 0.0}
		]) {
			var size:Int = l.mbit <= 10 ? 5000000 : 40000000;
			var times:Array<Float> = [];
			var lost:Int = 0;
			for (seed in 1...4) {
				var n:QuicNetwork = network(33554432.0, seed);
				n.delay = l.rtt / 2;
				n.bandwidth = l.mbit * 125000;
				n.queueLimit = Std.int(l.mbit * 125000 * l.queue);
				times.push(transfer(n, size, () -> n.lossRate = l.loss));
				lost += n.droppedCount;
			}
			report('${l.mbit} Mbit/s, ${l.rtt * 1000} ms, a queue of ${l.queue * 1000} ms, loss ${l.loss * 100}%, ${Math.round(lost / 3)} dropped', size, times);
		}
	}

	static function transfer(n:QuicNetwork, size:Int, begin:Void->Void):Float {
		if (!n.run(() -> n.client.handshakeConfirmed && n.server != null && n.server.handshakeConfirmed, 5.0)) {
			return Math.NaN;
		}
		begin();
		var got:Int = 0;
		var ended:Bool = false;
		var sink:Bytes = Bytes.alloc(65536);
		n.server.onStream = (s) -> s.onReadable = (s) -> {
			while (true) {
				var read:Int = s.read(sink, 0, sink.length);
				if (read == 0) {
					break;
				}
				got += read;
			}
			ended = s.finished;
		};
		var started:Float = n.now;
		var s:QuicStream = n.client.openStream(true);
		s.write(Bytes.alloc(size));
		s.finish();
		return n.run(() -> ended, 600.0) ? n.now - started : Math.NaN;
	}

	static function report(what:String, size:Int, times:Array<Float>):Void {
		times.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
		var middle:Float = times[times.length >> 1];
		say('$what: ${round(middle, 2)} s (${round(times[0], 2)} to ${round(times[times.length - 1], 2)}), ${round(size * 8 / middle / 1e6, 1)} Mbit/s');
	}

	static function round(value:Float, places:Int):Float {
		var by:Float = Math.pow(10, places);
		return Math.fround(value * by) / by;
	}
}
