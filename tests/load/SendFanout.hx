import LoadMain.Args;
import LoadStats.Histogram;
import LoadStats.ProcessStats;
import LoadStats.Report;
import crossbyte.core.CrossByte;
import crossbyte.events.Event;
import crossbyte.events.ProgressEvent;
import crossbyte.events.ServerSocketConnectEvent;
import crossbyte.events.TickEvent;
import crossbyte.io.ByteArray;
import crossbyte.net.NetConnection;
import crossbyte.net.ServerSocket;
import crossbyte.net.Socket;
import haxe.Timer;

/**
	Scenario F: one runtime sending a little to many TCP connections every
	tick, as a game server sends each player what it sees: a `NetConnection`
	send apiece, flushed by the runtime as its pass ends, one write to the
	system for each connection.

	The sink closes each connection a second after it last heard from it,
	so the run's TIME_WAITs are the sink's, on its one port: closed from this
	side, each run would leave 1,600 of the machine's ephemeral ports waiting
	for minutes. `--bytes 0` is best run with few clients for that reason.

	It dials out rather than listens, so the peers can be anywhere the
	machine can reach: `sends-sink` here, or `tests/load/sends-sink.c` on
	another machine, or in a Linux VM on this one. Which matters on Windows,
	whose loopback does the receiver's work inside the sender's call: there
	a send costs the sender more than one that leaves through a network
	adapter.

	```
	LoadMain sends-sink [--host 127.0.0.1] [--port 7400]
	LoadMain sends --host H --port P --clients 1600 --hz 25 --bytes 150
	               [--seconds 20] [--warmup 3] [--report 5] [--threads N]
	```

	`--threads` sets the runtime's `sendThreads`, the threads a pass's
	writes are shared out among besides its own; its default otherwise.

	Each window says, per tick, what the runtime's thread did: the sends
	themselves (`writeMs`, the bytes put in each connection's buffer) and
	the whole frame (`frameMs`, the runtime's own count: timers, the tick,
	the flush and the poll); and `flushUs`, a frame less its writes, for each
	send. `--bytes 0` holds the connections and sends nothing: the frame a
	pass costs without any flush. `cpuPercent` is the process's processor
	time, all its threads.
**/
@:access(crossbyte.core.CrossByte)
class SendFanout {
	var runtime:CrossByte;
	var args:Args;
	var host:String;
	var port:Int;
	var clients:Int;
	var hz:Int;
	var bytes:Int;
	var seconds:Float;
	var warmup:Float;
	var reportEvery:Float;

	var connections:Array<NetConnection> = [];
	var payload:ByteArray = new ByteArray();
	var ready:Int = 0;
	var closed:Int = 0;
	var errors:Int = 0;

	var phase:String = "connecting";
	var started:Float;
	var phaseEnds:Float = 0;
	var windowFrom:Float = 0;
	var windowSample:ProcessStats;
	var runFrom:Float = 0;
	var runSample:ProcessStats;

	// The writes of the tick before, whose flush the frame that follows
	// counts: the runtime's frame time is read at the next tick.
	var lastWrite:Float = -1;
	var frames:Histogram = new Histogram();
	var runFrames:Histogram = new Histogram();
	var frameSum:Float = 0;
	var writeSum:Float = 0;
	var runFrameSum:Float = 0;
	var runWriteSum:Float = 0;
	var windowTicks:Int = 0;
	var runTicks:Int = 0;
	var windows:Array<Dynamic> = [];

	public function new(runtime:CrossByte, args:Args) {
		this.runtime = runtime;
		this.args = args;
		host = args.string("host", "127.0.0.1");
		port = args.int("port", 7400);
		clients = args.int("clients", 1600);
		hz = args.int("hz", 25);
		bytes = args.int("bytes", 150);
		seconds = args.float("seconds", 20);
		warmup = args.float("warmup", 3);
		reportEvery = args.float("report", 5);
	}

	/** The runtime's `sendThreads` as the run had it. **/
	function __threads():Int {
		#if cpp
		return runtime.sendThreads;
		#else
		return 0;
		#end
	}

	public function start():Void {
		started = Timer.stamp();
		runtime.tps = hz;
		#if cpp
		runtime.sendThreads = args.int("threads", runtime.sendThreads);
		#end
		for (i in 0...bytes) {
			payload.writeByte(i & 0xFF);
		}
		payload.position = 0;

		Report.emit({kind: "sends-start", host: host, port: port, clients: clients, hz: hz, bytes: bytes, threads: __threads()});
		for (i in 0...clients) {
			var connection = new NetConnection('tcp://$host:$port');
			connection.onReady = () -> ready++;
			connection.onClose = _ -> closed++;
			connection.onError = _ -> errors++;
			connections.push(connection);
		}
		runtime.addEventListener(TickEvent.TICK, __tick);
	}

	function __tick(_:TickEvent):Void {
		var now:Float = Timer.stamp();
		switch (phase) {
			case "connecting":
				if (ready + errors + closed >= clients) {
					if (ready < clients) {
						__fail('only $ready of $clients connected ($errors failed, $closed closed)');
						return;
					}
					Report.say('sends: $clients connected in ${Math.round((now - started) * 10) / 10} s');
					phase = "warmup";
					phaseEnds = now + warmup;
				} else if (now - started > 60) {
					__fail('only $ready of $clients connected after 60 s');
					return;
				}
				return;
			case "warmup":
				if (now >= phaseEnds) {
					phase = "measuring";
					phaseEnds = now + seconds;
					windowFrom = runFrom = now;
					windowSample = runSample = ProcessStats.sample();
					lastWrite = -1;
				}
			case "measuring":
				// The frame before: this tick's sends and their flush, with the poll.
				if (lastWrite >= 0) {
					var frame:Float = runtime.__cpuTime;
					frames.add(frame * 1000);
					runFrames.add(frame * 1000);
					frameSum += frame * 1000;
					runFrameSum += frame * 1000;
					writeSum += lastWrite * 1000;
					runWriteSum += lastWrite * 1000;
					windowTicks++;
					runTicks++;
				}
				if (now - windowFrom >= reportEvery) {
					__window(now);
				}
				if (now >= phaseEnds) {
					__finish(now);
					return;
				}
			default:
				return;
		}

		if (bytes > 0) {
			var t0:Float = Timer.stamp();
			for (connection in connections) {
				connection.send(payload);
			}
			lastWrite = Timer.stamp() - t0;
		} else {
			lastWrite = 0;
		}
	}

	function __record(kind:String, from:Float, now:Float, sample:ProcessStats, frames:Histogram, frameSum:Float, writeSum:Float, ticks:Int):Dynamic {
		var after = ProcessStats.sample();
		var frameMs:Float = ticks == 0 ? 0 : frameSum / ticks;
		var writeMs:Float = ticks == 0 ? 0 : writeSum / ticks;
		var pending:Float = 0;
		for (connection in connections) {
			pending += @:privateAccess (cast connection : crossbyte.net.NetConnectionBase).__bytesPending();
		}
		return {
			kind: kind,
			seconds: Math.round((now - from) * 100) / 100,
			ticks: ticks,
			sendsPerSec: bytes > 0 ? Math.round(ticks * clients / (now - from)) : 0,
			frameMs: __round(frameMs),
			frame99Ms: __round(frames.percentile(0.99)),
			writeMs: __round(writeMs),
			flushUs: bytes > 0 ? __round((frameMs - writeMs) * 1000 / clients) : 0,
			cpuPercent: __round((after.cpu - sample.cpu) / (now - from) * 100),
			pendingBytes: pending,
			open: ready - closed
		};
	}

	function __window(now:Float):Void {
		var record = __record("sends-window", windowFrom, now, windowSample, frames, frameSum, writeSum, windowTicks);
		windows.push(record);
		Report.emit(record);
		frames = new Histogram();
		frameSum = writeSum = 0;
		windowTicks = 0;
		windowFrom = now;
		windowSample = ProcessStats.sample();
	}

	function __finish(now:Float):Void {
		phase = "done";
		var record = __record("sends-summary", runFrom, now, runSample, runFrames, runFrameSum, runWriteSum, runTicks);
		Reflect.setField(record, "clients", clients);
		Reflect.setField(record, "hz", hz);
		Reflect.setField(record, "bytes", bytes);
		Reflect.setField(record, "host", host);
		Reflect.setField(record, "threads", __threads());
		Report.emit(record);
		Report.say('sends: ${clients} connections to $host, ${bytes} B at ${hz} Hz, ${__threads()} sending threads: frame ${record.frameMs} ms (99th ${record.frame99Ms}), writes ${record.writeMs} ms, '
			+ '${record.flushUs} us a send, process ${record.cpuPercent}% of a processor');
		// The sink closes each connection once it has gone quiet, so the
		// TIME_WAIT is its, on its one port, not this side's on 1,600 of the
		// machine's ephemeral ports. Closed here after a while if it has not.
		var giveUp:Float = Timer.stamp() + 5;
		runtime.addEventListener(TickEvent.TICK, _ -> {
			if (closed + errors >= ready || Timer.stamp() > giveUp) {
				Sys.exit(0);
			}
		});
	}

	function __fail(why:String):Void {
		phase = "done";
		Report.emit({kind: "sends-failed", why: why});
		Report.say("sends: " + why);
		Sys.exit(1);
	}

	static inline function __round(x:Float):Float {
		return Math.round(x * 1000) / 1000;
	}
}

/**
	The other end of scenario F on this machine: accepts every connection
	and reads what arrives, as fast as it comes, and keeps none of it.
	`tests/load/sends-sink.c` is the same for Linux.
**/
class SendSink {
	var runtime:CrossByte;
	var args:Args;
	var server:ServerSocket;
	var scratch:ByteArray = new ByteArray();
	var open:Int = 0;
	var received:Float = 0;
	var heard:Map<Socket, Float> = new Map();

	public function new(runtime:CrossByte, args:Args) {
		this.runtime = runtime;
		this.args = args;
	}

	public function start():Void {
		runtime.tps = args.int("tps", 100);
		server = new ServerSocket();
		server.addEventListener(ServerSocketConnectEvent.CONNECT, event -> {
			var socket:Socket = event.socket;
			open++;
			socket.addEventListener(ProgressEvent.SOCKET_DATA, _ -> {
				var available:Int = socket.bytesAvailable;
				if (available > 0) {
					socket.readBytes(scratch, 0, available);
					received += available;
					scratch.clear();
					heard.set(socket, Timer.stamp());
				}
			});
			socket.addEventListener(Event.CLOSE, _ -> {
				open--;
				heard.remove(socket);
			});
		});
		server.bind(args.int("port", 7400), args.string("host", "127.0.0.1"));
		server.listen(4096);
		Report.say('sends-sink: listening on ${args.string("host", "127.0.0.1")}:${server.localPort}');
		crossbyte.Timer.setInterval(5, 5, () -> {
			Report.say('sends-sink: $open open, ${Math.round(received / 5 / 1000)} KB/s');
			received = 0;
		});
		// A connection quiet for a second after it has sent is closed from
		// here; see SendFanout.
		crossbyte.Timer.setInterval(0.5, 0.5, () -> {
			var now:Float = Timer.stamp();
			var quiet:Array<Socket> = [for (socket => at in heard) if (now - at > 1) socket];
			for (socket in quiet) {
				heard.remove(socket);
				open--;
				socket.close();
			}
		});
	}
}
