package crossbyte.profiler;

import crossbyte.core.CrossByte;
import crossbyte.errors.ArgumentError;
import crossbyte.events.TickEvent;
import crossbyte.metrics.Metrics;
#if !(js && !nodejs)
import crossbyte.profiler._internal.ProfilerTools;
#end
import crossbyte.rpc.LinkedConnection;
import crossbyte.rpc.RPCCommands;
import crossbyte.rpc.RPCHandler;
import crossbyte.rpc.RPCSession;
import haxe.Json;
import haxe.Timer;
import utest.Assert;

/**
	What a profiler records of the runtime it is attached to: the parts of a
	tick, the zones inside them, and how both are read back.

	The ticks are run one at a time on a host-driven runtime, and the work in
	them is a wait for the clock, so what each should have taken is known.
**/
@:access(crossbyte.core.CrossByte)
class ProfilerTest extends utest.Test {
	private static final OUTER:ProfilerZone = new ProfilerZone("test.outer");
	private static final INNER:ProfilerZone = new ProfilerZone("test.inner");

	// The parts of a tick, by their place in a record.
	private static inline final TIMERS:Int = 0;
	private static inline final TICK:Int = 2;

	private var runtime:CrossByte;

	public function setup():Void {
		runtime = new CrossByte(false, DEFAULT, true);
	}

	public function teardown():Void {
		runtime.exit();
	}

	public function testATickIsSplitIntoItsParts():Void {
		var profiler:Profiler = Profiler.start(runtime, "parts");
		onTick(() -> spin(0.004));
		ticks(3);

		var read:Array<Record> = frames(profiler.trace());
		// The third is still being recorded: how long it was is known when
		// the next begins.
		Assert.equals(2, read.length);
		for (record in read) {
			var tick:Tick = record.payload;
			Assert.isTrue(tick.phases[TICK] >= 3900, 'the tick listener took ${tick.phases[TICK]} us');
			Assert.isTrue(tick.durUs >= tick.phases[TICK], 'a tick of ${tick.durUs} us did ${tick.phases[TICK]} us of one part');
			Assert.equals(0, tick.counts[TIMERS]);
			// A host's tick has no length of its own to run past.
			Assert.equals(0, tick.budgetUs);
			Assert.equals(1, named(profiler, tick, "Tick listeners").length);
			Assert.equals(0, named(profiler, tick, "Tick listeners")[0][1]);
		}
	}

	public function testZonesNestInsideThePartTheyRanIn():Void {
		var profiler:Profiler = Profiler.start(runtime, "zones");
		onTick(() -> {
			OUTER.begin();
			spin(0.002);
			INNER.begin();
			spin(0.002);
			INNER.end();
			OUTER.end();
		});
		ticks(2);

		var tick:Tick = frames(profiler.trace())[0].payload;
		var part:Array<Int> = named(profiler, tick, "Tick listeners")[0];
		var outer:Array<Int> = named(profiler, tick, "test.outer")[0];
		var inner:Array<Int> = named(profiler, tick, "test.inner")[0];
		Assert.same([0, 1, 2], [part[1], outer[1], inner[1]]);
		Assert.isTrue(outer[2] >= part[2] && ends(outer) <= ends(part), "the outer zone ran past the part it was in");
		Assert.isTrue(inner[2] >= outer[2] && ends(inner) <= ends(outer), "the inner zone ran past the outer one");
		Assert.isTrue(outer[3] >= 3900 && inner[3] >= 1900 && inner[3] < outer[3]);
	}

	/** One an exception skipped the end of does not swallow what comes after. **/
	public function testAZoneWhoseEndIsMissedEndsWithItsCallback():Void {
		var profiler:Profiler = Profiler.start(runtime, "missed");
		var ran:Int = 0;
		onTick(() -> {
			if (ran++ == 0) {
				OUTER.begin();
				throw "skips the end";
			}
			INNER.begin();
			spin(0.001);
			INNER.end();
		});
		ticks(3);

		var read:Array<Record> = frames(profiler.trace());
		Assert.equals(1, named(profiler, read[0].payload, "test.outer").length);
		Assert.equals(0, named(profiler, read[1].payload, "test.outer").length);
		Assert.equals(1, named(profiler, read[1].payload, "test.inner")[0][1]);
	}

	/** An end with no beginning, as the callback profiling began in has. **/
	public function testAnEndWithNoBeginningIsNothing():Void {
		var profiler:Profiler = Profiler.start(runtime, "unbegun");
		onTick(() -> {
			OUTER.end();
			INNER.begin();
			OUTER.end();
			INNER.end();
		});
		ticks(2);
		var tick:Tick = frames(profiler.trace())[0].payload;
		Assert.equals(0, named(profiler, tick, "test.outer").length);
		Assert.equals(1, named(profiler, tick, "test.inner").length);
	}

	public function testATimedZoneEndsWhenItsBodyThrows():Void {
		var profiler:Profiler = Profiler.start(runtime, "timed");
		var answered:Int = 0;
		onTick(() -> {
			try {
				OUTER.time(() -> {
					throw "stops";
				});
			} catch (_:Dynamic) {}
			answered = INNER.time(() -> 7);
		});
		ticks(2);
		Assert.equals(7, answered);
		var tick:Tick = frames(profiler.trace())[0].payload;
		Assert.equals(1, named(profiler, tick, "test.outer")[0][1]);
		// Beside it rather than inside it.
		Assert.equals(1, named(profiler, tick, "test.inner")[0][1]);
	}

	/** Every callback is counted, and the long ones are recorded by themselves. **/
	public function testOnlyCallbacksThatTookLongAreZones():Void {
		var profiler:Profiler = Profiler.start(runtime, "callbacks");
		profiler.minimumZone = 0.02;
		runtime.__timer.setTimeout(0.0, () -> {});
		runtime.__timer.setTimeout(0.0, () -> {});
		runtime.__timer.setTimeout(0.0, () -> spin(0.03));
		ticks(2);

		var tick:Tick = frames(profiler.trace())[0].payload;
		Assert.equals(3, tick.counts[0]);
		Assert.equals(1, named(profiler, tick, "Timer").length);
		Assert.isTrue(named(profiler, tick, "Timer")[0][3] >= 29900);

		profiler.callbacks = false;
		runtime.__timer.setTimeout(0.0, () -> spin(0.03));
		ticks(2);
		tick = frames(profiler.trace())[2].payload;
		Assert.equals(0, tick.counts[0]);
		Assert.equals(0, named(profiler, tick, "Timer").length);
		// Its part of the tick is still timed.
		Assert.isTrue(tick.phases[TIMERS] >= 29900);
	}

	public function testPostedCallbacksAreAPartOfTheirOwn():Void {
		var profiler:Profiler = Profiler.start(runtime, "posted");
		runtime.post(() -> spin(0.003));
		ticks(2);
		var tick:Tick = frames(profiler.trace())[0].payload;
		Assert.equals(1, tick.counts[1]);
		Assert.isTrue(tick.phases[1] >= 2900);
		Assert.equals(1, named(profiler, tick, "Posted callback").length);
	}

	/** A slow call says which method it was, on both of RPC's lanes. **/
	public function testASlowRPCCallIsNamed():Void {
		var profiler:Profiler = Profiler.start(runtime, "rpc");
		profiler.minimumZone = 0.02;
		var link = LinkedConnection.pair();
		var commands:SlowCommands = new SlowCommands();
		var client = new RPCSession<SlowCommands, RPCHandler>(link.client, commands);
		var server = new RPCSession<RPCCommands, SlowHandler>(link.server, null, new SlowHandler());
		server.registerArgs(400, _ -> {
			spin(0.03);
			return null;
		});
		onTick(() -> {
			commands.slowly(1);
			commands.quickly(1);
			client.call(400, []);
		});
		ticks(2);

		var tick:Tick = frames(profiler.trace())[0].payload;
		Assert.equals(3, tick.counts[3]);
		Assert.equals(1, named(profiler, tick, "RPC slowly").length);
		Assert.equals(0, named(profiler, tick, "RPC quickly").length);
		Assert.equals(1, named(profiler, tick, "RPC op 400").length);
	}

	public function testTheLastTicksAreKept():Void {
		var profiler:Profiler = Profiler.start(runtime, "kept", 4);
		ticks(10);
		Assert.same([6, 7, 8], [for (record in frames(profiler.trace())) record.frame]);
		// What follows the last one read.
		Assert.same([8], [for (record in frames(profiler.trace(7))) record.frame]);
		Assert.equals(0, frames(profiler.trace(8)).length);
		Assert.raises(() -> Profiler.start(runtime, "too few", 1), ArgumentError);
	}

	public function testATraceIsCutShortRatherThanLong():Void {
		var profiler:Profiler = Profiler.start(runtime, "long");
		ticks(40);
		var all:Array<Record> = frames(profiler.__trace(-1.0, 0));
		Assert.equals(39, all.length);
		var read:Int = 0;
		var after:Float = -1.0;
		var asks:Int = 0;
		while (read < all.length && asks++ < 100) {
			var some:Array<Record> = frames(profiler.__trace(after, 2000));
			Assert.isTrue(some.length > 0 && some.length < all.length);
			read += some.length;
			after = some[some.length - 1].frame;
		}
		Assert.equals(39, read);
	}

	public function testStoppingLeavesWhatWasRecorded():Void {
		var profiler:Profiler = Profiler.start(runtime, "stopped");
		Assert.equals(profiler, Profiler.start(runtime));
		Assert.isTrue(profiler.recording);
		Assert.isTrue(Profiler.all().indexOf(profiler) >= 0);
		ticks(3);
		profiler.stop();
		ticks(3);
		Assert.isFalse(profiler.recording);
		Assert.equals(2, frames(profiler.trace()).length);
		Assert.isTrue(Profiler.all().indexOf(profiler) < 0);

		// And one that runs until its runtime exits stops then.
		var second:Profiler = Profiler.start(runtime, "until exit");
		Assert.notEquals(profiler, second);
		runtime.exit();
		Assert.isFalse(second.recording);
		Assert.isTrue(Profiler.all().indexOf(second) < 0);
	}

	public function testNoTwoHaveOneName():Void {
		var other:CrossByte = new CrossByte(false, DEFAULT, true);
		var first:Profiler = Profiler.start(runtime, "same");
		var second:Profiler = Profiler.start(other, "same");
		Assert.equals("same", first.name);
		Assert.equals("same (2)", second.name);
		other.exit();
	}

	/** At most one call for every `capacity` ticks, however many are slow. **/
	public function testASlowTickIsReported():Void {
		var profiler:Profiler = Profiler.start(runtime, "slow", 3);
		var reported:Array<Float> = [];
		profiler.slowTick = 1000.0;
		profiler.onSlowTick = seconds -> {
			reported.push(seconds);
			if (reported.length == 1) {
				throw "a listener that fails";
			}
		};
		ticks(2);
		Assert.equals(0, reported.length);
		profiler.slowTick = 0.002;
		onTick(() -> spin(0.004));
		// Seven that end, each of them slow.
		ticks(8);
		Assert.equals(3, reported.length);
		for (seconds in reported) {
			Assert.isTrue(seconds >= 0.0039, 'reported $seconds seconds');
		}
	}

	/** A listener for a slow tick can stop the profiler. **/
	public function testASlowTickCanStopIt():Void {
		var profiler:Profiler = Profiler.start(runtime, "stops");
		profiler.slowTick = 0.0;
		profiler.onSlowTick = _ -> profiler.stop();
		onTick(() -> spin(0.001));
		ticks(4);
		Assert.isFalse(profiler.recording);
		Assert.equals(1, frames(profiler.trace()).length);
	}

	public function testTicksArePublished():Void {
		var registry:Metrics = new Metrics();
		var profiler:Profiler = Profiler.start(runtime, "published");
		profiler.publish(registry);
		onTick(() -> spin(0.002));
		ticks(4);
		var text:String = registry.toPrometheus();
		Assert.isTrue(text.indexOf('runtime_tick_seconds_count{runtime="published"} 3') >= 0, text);
		// Three ticks have ended, with two milliseconds in each.
		var spent:Float = registry.counter("runtime_phase_seconds_total", ["runtime" => "published", "phase" => "tick"]).value();
		Assert.isTrue(spent >= 0.0059, 'published $spent seconds');
		Assert.isTrue(text.indexOf('runtime_timer_backlog{runtime="published"} 0') >= 0, text);
	}

	/** The page carries the ticks, and no name in them can end its script. **/
	public function testAReportHoldsItsTicks():Void {
		var hostile:ProfilerZone = new ProfilerZone("</script><script>alert(1)</script>");
		var profiler:Profiler = Profiler.start(runtime, "report");
		onTick(() -> {
			hostile.begin();
			hostile.end();
		});
		ticks(3);
		var page:String = ProfilerReport.html(profiler);
		Assert.isTrue(page.indexOf('id="trace"') > 0);
		Assert.isTrue(page.indexOf("alert(1)") > 0);
		Assert.isTrue(page.indexOf("<script>alert") < 0);
		// Nothing of the sources' own is left to be loaded.
		Assert.isTrue(page.indexOf("from \"./") < 0);
		Assert.isTrue(page.indexOf("/*viewer.js*/") < 0 && page.indexOf("/*viewer.css*/") < 0);

		var from:Int = page.indexOf('id="trace">') + 11;
		var held:String = page.substring(from, page.indexOf("</script>", from));
		Assert.equals(2, frames(held).length);
	}

	#if !(js && !nodejs)
	/** A zone's own time, which the zones inside it are no part of. **/
	public function testHotspotsTellAZonesOwnTimeFromItsZones():Void {
		var profiler:Profiler = Profiler.start(runtime, "hotspots");
		var hostile:ProfilerZone = new ProfilerZone("a\nb <c>");
		onTick(() -> {
			OUTER.begin();
			spin(0.002);
			for (_ in 0...2) {
				INNER.begin();
				spin(0.003);
				hostile.begin();
				spin(0.001);
				hostile.end();
				INNER.end();
			}
			OUTER.end();
		});
		ticks(3);

		var found:Dynamic = asked("hotspots", {runtime: "hotspots"});
		var zones:Array<Dynamic> = found.zones;
		var of = (name:String) -> {
			for (zone in zones) {
				if (zone.zone == name) {
					return zone;
				}
			}
			return null;
		};
		Assert.equals(2, found.ticksLookedAt);
		var outer:Dynamic = of("test.outer");
		var inner:Dynamic = of("test.inner");
		var deepest:Dynamic = of("a?b ?c?");
		var part:Dynamic = of("Tick listeners");
		Assert.same([2, 4, 4], [outer.calls, inner.calls, deepest.calls]);
		// Each one's own is its whole less those directly inside it.
		Assert.isTrue(near(outer.selfMs, outer.totalMs - inner.totalMs), 'outer: ${Json.stringify(outer)}, inner: ${Json.stringify(inner)}');
		Assert.isTrue(near(inner.selfMs, inner.totalMs - deepest.totalMs), 'inner: ${Json.stringify(inner)}, deepest: ${Json.stringify(deepest)}');
		Assert.isTrue(near(deepest.selfMs, deepest.totalMs), Json.stringify(deepest));
		Assert.isTrue(near(part.selfMs, part.totalMs - outer.totalMs), Json.stringify(part));
		Assert.isTrue(part.part);
	}

	public function testTheSlowestTicksComeFirst():Void {
		var profiler:Profiler = Profiler.start(runtime, "slowest");
		var ran:Int = 0;
		onTick(() -> {
			OUTER.begin();
			spin(++ran == 3 ? 0.12 : 0.002);
			OUTER.end();
		});
		ticks(6);

		var found:Dynamic = asked("slow_ticks", {runtime: "slowest", limit: 2});
		Assert.equals(2, found.slowest.length);
		Assert.equals(2, found.slowest[0].tick);
		Assert.isTrue(found.slowest[0].workMs >= 119);
		Assert.equals("test.outer", found.slowest[0].longestZones[0].zone);

		var tick:Dynamic = asked("get_tick", {runtime: "slowest", tick: 2});
		// In the order they ran, the outer of two first.
		var zones:Array<Dynamic> = tick.zones;
		var order:Array<String> = [for (zone in zones) if (zone.zone == "Tick listeners" || zone.zone == "test.outer") zone.zone + " " + zone.depth];
		Assert.same(["Tick listeners 0", "test.outer 1"], order);
		Assert.isTrue(tick.phasesMs.tick >= 119);
	}

	public function testAToolSaysWhatItWasAskedWrong():Void {
		Profiler.start(runtime, "wrong");
		ticks(2);
		Assert.isTrue(refused("get_tick", {runtime: "wrong", tick: 900}).indexOf("It keeps 0 to 0.") > 0);
		Assert.isTrue(refused("get_tick", {runtime: "wrong"}).indexOf("Which tick?") == 0);
		Assert.isTrue(refused("slow_ticks", {runtime: "nobody"}).indexOf('"wrong"') > 0);
		Assert.isFalse(ProfilerTools.call("stop", {}, (_, _) -> Assert.fail("it was called")));
	}

	private static function asked(tool:String, args:Dynamic):Dynamic {
		var answer:Dynamic = null;
		ProfilerTools.call(tool, args, (found, failed) -> {
			Assert.isFalse(failed, Std.string(found));
			// As it is sent.
			answer = failed ? {} : Json.parse(Json.stringify(found));
		});
		return answer;
	}

	private static function refused(tool:String, args:Dynamic):String {
		var answer:String = "";
		ProfilerTools.call(tool, args, (found, failed) -> {
			Assert.isTrue(failed, "it was not refused");
			answer = found;
		});
		return answer;
	}

	// Times are rounded to the microsecond, each zone's by itself.
	private static function near(a:Float, b:Float):Bool {
		return Math.abs(a - b) < 0.05;
	}
	#end

	private function onTick(body:Void->Void):Void {
		runtime.addEventListener(TickEvent.TICK, (_:TickEvent) -> body());
	}

	private function ticks(count:Int):Void {
		#if js
		// There is one thread, and whose work is running on it has to be said.
		runtime.__enterJs();
		#end
		for (_ in 0...count) {
			runtime.__pump(1 / 60, 0.0);
		}
		#if js
		runtime.__leaveJs();
		#end
	}

	private static function spin(seconds:Float):Void {
		var end:Float = Timer.stamp() + seconds;
		while (Timer.stamp() < end) {}
	}

	private static function records(trace:String):Array<Record> {
		return [for (line in trace.split("\n")) if (StringTools.trim(line) != "") record(Json.parse(line))];
	}

	// Into arrays of their own kinds: HashLink's parser makes none of them an
	// Array<Float>.
	private static function record(line:Dynamic):Record {
		var payload:Dynamic = line.payload;
		var tick:Bool = line.stream == "tick";
		return {
			stream: line.stream,
			frame: tick ? line.frame : -1.0,
			payload: {
				durUs: tick ? payload.durUs : 0.0,
				budgetUs: tick ? payload.budgetUs : 0.0,
				phases: tick ? [for (value in (payload.phases : Array<Dynamic>)) (value : Float)] : [],
				counts: tick ? [for (value in (payload.counts : Array<Dynamic>)) (value : Int)] : [],
				zones: tick ? [for (zone in (payload.zones : Array<Dynamic>)) [for (value in (zone : Array<Dynamic>)) (value : Int)]] : [],
				names: tick ? [] : [for (value in (payload.names : Array<Dynamic>)) (value : String)]
			}
		};
	}

	private static function frames(trace:String):Array<Record> {
		return records(trace).filter(record -> record.stream == "tick");
	}

	// A tick's zones of one name, as [name, depth, start, length].
	private static function named(profiler:Profiler, tick:Tick, name:String):Array<Array<Int>> {
		var names:Array<String> = records(profiler.trace())[0].payload.names;
		return tick.zones.filter(zone -> names[zone[0] - 1] == name);
	}

	private static inline function ends(zone:Array<Int>):Int {
		return zone[2] + zone[3];
	}
}

private typedef Record = {
	var stream:String;
	var frame:Float;
	var payload:Tick;
}

// What a tick's record holds, and the names the first record does.
private typedef Tick = {
	var durUs:Float;
	var budgetUs:Float;
	var phases:Array<Float>;
	var counts:Array<Int>;
	var zones:Array<Array<Int>>;
	var names:Array<String>;
}

private class SlowCommands extends RPCCommands {
	public function new() {}

	@:rpc public function slowly(value:Int):Void {}

	@:rpc public function quickly(value:Int):Void {}
}

private class SlowHandler extends RPCHandler {
	public function new() {}

	@:rpc public function slowly(value:Int):Void {
		var end:Float = Timer.stamp() + 0.03;
		while (Timer.stamp() < end) {}
	}

	@:rpc public function quickly(value:Int):Void {}
}
