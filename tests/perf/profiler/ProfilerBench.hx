import crossbyte.core.CrossByte;
import crossbyte.events.TickEvent;
import crossbyte.profiler.Profiler;
import crossbyte.profiler.ProfilerZone;
import crossbyte.rpc.LinkedConnection;
import crossbyte.rpc.RPCCommands;
import crossbyte.rpc.RPCHandler;
import crossbyte.rpc.RPCSession;

/**
	What a profiler costs the runtime it is attached to: nothing attached, one
	that leaves callbacks untimed, and one that times them all. Nanoseconds,
	the best of five.

	haxe tests/perf/profiler/bench.hxml
**/
@:access(crossbyte.core.CrossByte)
class ProfilerBench {
	static final ZONE = new ProfilerZone("bench");

	static function main():Void {
		var runtime:CrossByte = new CrossByte(false, DEFAULT, true);
		var ticks:Int = 0;
		runtime.addEventListener(TickEvent.TICK, (_:TickEvent) -> ticks++);
		var link = LinkedConnection.pair();
		var commands = new BenchCommands();
		new RPCSession<BenchCommands, RPCHandler>(link.client, commands);
		new RPCSession<RPCCommands, BenchHandler>(link.server, null, new BenchHandler());

		// One of each kind of case a round, so what else the machine is doing
		// falls on them alike.
		var names:Array<String> = ["no profiler", "parts of a tick only", "callbacks too"];
		var best:Array<Array<Float>> = [for (_ in names) [1e9, 1e9, 1e9, 1e9]];
		for (_ in 0...5) {
			for (mode in 0...names.length) {
				var profiler:Null<Profiler> = null;
				if (mode > 0) {
					profiler = Profiler.start(runtime);
					profiler.callbacks = mode == 2;
				}
				var posted:Void->Void = () -> {};
				best[mode][0] = Math.min(best[mode][0], time(200000, () -> runtime.__pump(0.001, 0.0)));
				best[mode][1] = Math.min(best[mode][1], time(200000, () -> {
					runtime.post(posted);
					runtime.__pump(0.001, 0.0);
				}));
				best[mode][2] = Math.min(best[mode][2], time(1000000, () -> commands.call(1)));
				best[mode][3] = Math.min(best[mode][3], time(1000000, () -> {
					ZONE.begin();
					ZONE.end();
				}));
				if (profiler != null) {
					profiler.stop();
				}
			}
		}
		for (mode in 0...names.length) {
			var row:Array<Int> = [for (value in best[mode]) Math.round(value)];
			Sys.println('${names[mode]}: a frame ${row[0]} ns, with a posted callback ${row[1]} ns, a one-way RPC call ${row[2]} ns, a zone ${row[3]} ns');
		}
		runtime.exit();
	}

	static function time(count:Int, body:Void->Void):Float {
		var start:Float = haxe.Timer.stamp();
		for (_ in 0...count) {
			body();
		}
		return (haxe.Timer.stamp() - start) / count * 1e9;
	}
}

private class BenchCommands extends RPCCommands {
	public function new() {}

	@:rpc public function call(value:Int):Void {}
}

private class BenchHandler extends RPCHandler {
	public function new() {}

	@:rpc public function call(value:Int):Void {}
}
