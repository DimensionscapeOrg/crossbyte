package crossbyte.profiler._internal;

#if !(js && !nodejs)
import crossbyte.core.CrossByte;
import crossbyte.profiler.Profiler;
import crossbyte.profiler.Profiler.ProfilerTick;
import haxe.Timer;

/**
	What an agent can ask the profilers, over MCP: answers worked out from the
	ticks they keep, short enough to read, where a trace is not.

	All of them only read.
**/
@:access(crossbyte.core.CrossByte)
@:access(crossbyte.profiler.Profiler)
class ProfilerTools {
	/** How long a runtime has to answer, in seconds, before it is said to be stuck. **/
	@:noCompletion public static var patience:Float = 5.0;

	private static inline final MOST_SLOW_TICKS:Int = 50;
	private static inline final MOST_ZONES:Int = 60;
	private static inline final LONGEST_NAME:Int = 80;

	private static final RUNTIME:Dynamic = {
		type: "string",
		description: "Which runtime, by a name list_runtimes gives. May be left out when only one is profiled."
	};

	/** What tools/list answers. **/
	public static function list():Array<Dynamic> {
		return [
			tool("list_runtimes", "The runtimes being profiled", "Which runtimes of this program are being profiled, and whether each is keeping up: its tick length, how late it is running, "
				+ "how many ticks overran, and how long ago it last did anything. Start here. Answers even when a runtime is stuck.", {}),
			tool("slow_ticks", "The slowest ticks", "The ticks that did the most work, of those still kept, slowest first: how long each took, what part of the tick the time went to, "
				+ "and the longest zones in it. Use it to find out why a server stuttered.", {
					runtime: RUNTIME,
					limit: {type: "integer", minimum: 1, maximum: MOST_SLOW_TICKS, description: "How many. Five unless given."}
				}),
			tool("get_tick", "One tick in full", "Everything recorded of one tick: the time in each part of it, what ran, and its zones in order, with how deep each is nested.", {
				runtime: RUNTIME,
				tick: {type: "integer", minimum: 0, description: "The tick's number, as slow_ticks gives it."}
			}, ["tick"]),
			tool("hotspots", "Where the time goes", "The zones that took the most time over the ticks kept, with how often each ran, its average and longest, and the tick it was longest in. "
				+ "selfMs leaves out the zones inside a zone, so it is the one to rank by. Use it for what a server spends its time on overall.", {
					runtime: RUNTIME,
					ticks: {type: "integer", minimum: 1, description: "Only the newest this many ticks. All that are kept unless given."}
				})
		];
	}

	/**
		Runs a tool, giving `answer` what it found, or what was wrong and
		`true`. On this thread, at once or later. False for a tool there is
		none of, when `answer` is not called.
	**/
	public static function call(name:String, args:Dynamic, answer:(found:Dynamic, failed:Bool) -> Void):Bool {
		switch (name) {
			case "list_runtimes":
				answer(present(listRuntimes()), false);
			case "slow_ticks":
				var limit:Null<Int> = whole(args, "limit");
				on(args, answer, profiler -> slowTicks(profiler, limit == null ? 5 : limit < 1 ? 1 : limit > MOST_SLOW_TICKS ? MOST_SLOW_TICKS : limit));
			case "get_tick":
				var index:Null<Int> = whole(args, "tick");
				if (index == null) {
					answer("Which tick? Give its number as \"tick\".", true);
				} else {
					on(args, answer, profiler -> oneTick(profiler, index));
				}
			case "hotspots":
				var last:Null<Int> = whole(args, "ticks");
				on(args, answer, profiler -> hotspots(profiler, last));
			default:
				return false;
		}
		return true;
	}

	// ==== The tools ====

	// From whichever thread asks: only what can be read from any.
	private static function listRuntimes():Dynamic {
		var now:Float = Timer.stamp();
		return {
			runtimes: [
				for (profiler in Profiler.all()) {
					var runtime:CrossByte = profiler.runtime;
					var idle:Float = now - profiler.__lapStart;
					var budget:Float = runtime.__usesHostLoop ? 0.0 : 1 / (runtime.tps : Int);
					{
						runtime: name(profiler.name),
						tickBudgetMs: budget > 0 ? ms(budget) : null,
						lastActiveMsAgo: profiler.__lapStart > 0 ? ms(idle) : null,
						stuck: profiler.__lapStart > 0 && idle > Math.max(1.0, budget * 5),
						ticksLateMs: ms(runtime.loopLag),
						ticksOverrun: runtime.frameOverruns,
						postedCallbacksWaiting: runtime.postQueueDepth,
						ticksRecorded: profiler.__next,
						ticksKept: profiler.capacity
					}
				}
			],
			note: Profiler.all().length == 0 ? "Nothing is being profiled: the program has to call Profiler.start()." : null
		};
	}

	private static function slowTicks(profiler:Profiler, limit:Int):Dynamic {
		var kept:Array<ProfilerTick> = profiler.__kept();
		var now:Float = Timer.stamp();
		var names:Array<String> = Profiler.__allNames();
		var over:Int = 0;
		var total:Float = 0.0;
		for (tick in kept) {
			total += tick.work();
			if (tick.budget > 0 && tick.work() > tick.budget) {
				over++;
			}
		}
		var slowest:Array<ProfilerTick> = kept.copy();
		slowest.sort((a, b) -> Reflect.compare(b.work(), a.work()));
		if (slowest.length > limit) {
			slowest.resize(limit);
		}
		return {
			runtime: name(profiler.name),
			ticksLookedAt: kept.length,
			averageWorkMs: kept.length > 0 ? ms(total / kept.length) : 0,
			ticksOverBudget: over,
			slowest: [
				for (tick in slowest) {
					tick: tick.index,
					secondsAgo: round(now - tick.end, 10),
					workMs: ms(tick.work()),
					budgetMs: tick.budget > 0 ? ms(tick.budget) : null,
					phasesMs: phases(tick),
					longestZones: [for (zone in longest(tick, 4)) {zone: zoneName(names, tick, zone), ms: zoneMs(tick, zone), fromClient: fromClient(names, tick, zone)}]
				}
			]
		};
	}

	private static function oneTick(profiler:Profiler, index:Int):Dynamic {
		var kept:Array<ProfilerTick> = profiler.__kept();
		for (tick in kept) {
			if (tick.index != index) {
				continue;
			}
			var names:Array<String> = Profiler.__allNames();
			var shown:Array<Int> = longest(tick, MOST_ZONES, true);
			// As they ran: outer before inner.
			shown.sort((a, b) -> {
				var byStart:Int = tick.events[a * ProfilerTick.STRIDE + 2] - tick.events[b * ProfilerTick.STRIDE + 2];
				return byStart != 0 ? byStart : tick.events[a * ProfilerTick.STRIDE + 1] - tick.events[b * ProfilerTick.STRIDE + 1];
			});
			return {
				runtime: name(profiler.name),
				tick: tick.index,
				lengthMs: ms(tick.end - tick.start),
				workMs: ms(tick.work()),
				budgetMs: tick.budget > 0 ? ms(tick.budget) : null,
				phasesMs: phases(tick),
				ran: {
					timers: tick.counts[Profiler.COUNT_TIMER],
					postedCallbacks: tick.counts[Profiler.COUNT_POSTED],
					socketEvents: tick.counts[Profiler.COUNT_SOCKET],
					rpcCalls: tick.counts[Profiler.COUNT_RPC],
					httpRequests: tick.counts[Profiler.COUNT_HTTP]
				},
				heapBytes: tick.heap >= 0 ? tick.heap : null,
				zones: [
					for (zone in shown) {
						zone: zoneName(names, tick, zone),
						depth: tick.events[zone * ProfilerTick.STRIDE + 1],
						startMs: tick.events[zone * ProfilerTick.STRIDE + 2] / 1000,
						ms: zoneMs(tick, zone),
						fromClient: fromClient(names, tick, zone)
					}
				],
				shorterZonesLeftOut: tick.zones - shown.length + tick.dropped
			};
		}
		var range:String = kept.length == 0 ? "None has ended yet." : 'It keeps ${kept[0].index} to ${kept[kept.length - 1].index}.';
		throw new ToolError('Tick $index is not kept. $range');
	}

	private static function hotspots(profiler:Profiler, last:Null<Int>):Dynamic {
		var kept:Array<ProfilerTick> = profiler.__kept();
		if (last != null && last > 0 && kept.length > last) {
			kept = kept.slice(kept.length - last);
		}
		var names:Array<String> = Profiler.__allNames();
		var found:Map<Int, Hotspot> = new Map();
		var work:Float = 0.0;
		var wall:Float = 0.0;
		// The zones inside the one being looked at have just been passed, each
		// being recorded as it ends: how long those at each depth came to, and
		// where the first began.
		var inside:Array<Float> = [];
		var began:Array<Int> = [];
		for (tick in kept) {
			work += tick.work();
			wall += tick.end - tick.start;
			inside.resize(0);
			began.resize(0);
			for (i in 0...tick.zones) {
				var at:Int = i * ProfilerTick.STRIDE;
				var id:Int = tick.events[at];
				var depth:Int = tick.events[at + 1];
				var start:Int = tick.events[at + 2];
				var length:Int = tick.events[at + 3];
				var self:Float = length;
				var deeper:Int = inside.length - 1;
				// The nearest depth below this one that has any is all of them:
				// what is deeper still is inside those.
				var nearest:Int = depth + 1;
				while (nearest <= deeper && inside[nearest] == 0) {
					nearest++;
				}
				if (nearest <= deeper && began[nearest] >= start) {
					self -= inside[nearest];
				}
				while (inside.length > depth + 1) {
					inside.pop();
					began.pop();
				}
				while (inside.length <= depth) {
					inside.push(0.0);
					began.push(start);
				}
				if (inside[depth] == 0) {
					began[depth] = start;
				}
				inside[depth] += length;

				var spot:Null<Hotspot> = found.get(id);
				if (spot == null) {
					found.set(id, spot = {id: id, calls: 0, total: 0.0, self: 0.0, longest: 0, tick: tick.index});
				}
				spot.calls++;
				spot.total += length;
				spot.self += self > 0 ? self : 0;
				if (length > spot.longest) {
					spot.longest = length;
					spot.tick = tick.index;
				}
			}
		}
		var spots:Array<Hotspot> = [for (spot in found) spot];
		spots.sort((a, b) -> Reflect.compare(b.self, a.self));
		if (spots.length > MOST_ZONES) {
			spots.resize(MOST_ZONES);
		}
		return {
			runtime: name(profiler.name),
			ticksLookedAt: kept.length,
			seconds: round(wall, 10),
			busyPercent: wall > 0 ? round(work / wall * 100, 10) : 0,
			zones: [
				for (spot in spots) {
					zone: name(names[spot.id - 1]),
					part: spot.id <= Profiler.PHASES ? true : null,
					calls: spot.calls,
					selfMs: round(spot.self / 1000, 1000),
					totalMs: round(spot.total / 1000, 1000),
					averageMs: round(spot.total / spot.calls / 1000, 1000),
					longestMs: spot.longest / 1000,
					longestInTick: spot.tick,
					fromClient: isFromClient(names[spot.id - 1]) ? true : null
				}
			],
			note: "Zones with part: true are the parts of every tick, not callbacks or the program's own zones. Zones nest, so totalMs counts some time more than once; selfMs does not."
		};
	}

	// ==== Getting to the runtime ====

	/**
		Runs `read` on the thread of the runtime `args` names, and gives
		`answer` what it returns, on this one. A runtime that does not get to
		it is the very thing being looked for, so after a while that is the
		answer.
	**/
	private static function on(args:Dynamic, answer:(found:Dynamic, failed:Bool) -> Void, read:Profiler->Dynamic):Void {
		var profiler:Null<Profiler> = null;
		var asked:Dynamic = args == null ? null : Reflect.field(args, "runtime");
		var all:Array<Profiler> = Profiler.all();
		if (all.length == 0) {
			answer("Nothing is being profiled: the program has to call Profiler.start().", true);
			return;
		}
		if (asked == null && all.length == 1) {
			profiler = all[0];
		}
		for (one in all) {
			if (asked != null && one.name == Std.string(asked)) {
				profiler = one;
			}
		}
		if (profiler == null) {
			var named:String = [for (one in all) '"' + name(one.name) + '"'].join(", ");
			answer((asked == null ? "Several runtimes are profiled, so name one." : "No runtime of that name is profiled.") + " There are: " + named + ".", true);
			return;
		}

		var run = function():Void->Void {
			try {
				var found:Dynamic = present(read(profiler));
				return () -> answer(found, false);
			} catch (error:ToolError) {
				var message:String = error.message;
				return () -> answer(message, true);
			}
		};
		if (profiler.runtime.__isOwnThread()) {
			run()();
			return;
		}

		var home:CrossByte = CrossByte.current();
		// Looked at and set on this thread alone.
		var settled:Bool = false;
		var began:Float = profiler.__lapStart;
		var timer:Int = crossbyte.Timer.setTimeout(patience, () -> {
			if (!settled) {
				settled = true;
				answer('This runtime has not answered in ${round(patience, 10)} seconds: it is stuck in one callback, and has been for '
					+ '${round(Timer.stamp() - began, 10)} seconds. What it is doing cannot be read until it is done; ask again then, with slow_ticks.', true);
			}
		});
		var taken:Bool = profiler.runtime.post(() -> {
			var give:Void->Void = run();
			home.post(() -> {
				if (!settled) {
					settled = true;
					crossbyte.Timer.clear(timer);
					give();
				}
			});
		});
		if (!taken) {
			settled = true;
			crossbyte.Timer.clear(timer);
			answer("That runtime has exited.", true);
		}
	}

	// ==== Small things ====

	private static function tool(id:String, title:String, description:String, properties:Dynamic, ?required:Array<String>):Dynamic {
		var schema:Dynamic = {type: "object", properties: properties, additionalProperties: false};
		if (required != null) {
			schema.required = required;
		}
		return {
			name: id,
			title: title,
			description: description,
			inputSchema: schema,
			annotations: {readOnlyHint: true, idempotentHint: true, destructiveHint: false, openWorldHint: false}
		};
	}

	private static function whole(args:Dynamic, field:String):Null<Int> {
		var value:Dynamic = args == null ? null : Reflect.field(args, field);
		if (value == null || !Std.isOfType(value, Float)) {
			return null;
		}
		var number:Float = value;
		// What an Int holds: past it they differ by target.
		return number >= -2147483648.0 && number <= 2147483647.0 ? Std.int(number) : null;
	}

	private static function phases(tick:ProfilerTick):Dynamic {
		var spent:Dynamic = {};
		for (phase in 0...Profiler.PHASES) {
			if (tick.phases[phase] > 0) {
				Reflect.setField(spent, Profiler.__phaseKey(phase), ms(tick.phases[phase]));
			}
		}
		return spent;
	}

	// The longest zones of a tick, by their place in it, longest first. The
	// parts of the tick are left out unless asked for: phases() has them.
	private static function longest(tick:ProfilerTick, count:Int, parts:Bool = false):Array<Int> {
		var places:Array<Int> = [for (i in 0...tick.zones) if (parts || tick.events[i * ProfilerTick.STRIDE + 1] > 0) i];
		places.sort((a, b) -> tick.events[b * ProfilerTick.STRIDE + 3] - tick.events[a * ProfilerTick.STRIDE + 3]);
		if (places.length > count) {
			places.resize(count);
		}
		return places;
	}

	private static function zoneName(names:Array<String>, tick:ProfilerTick, zone:Int):String {
		return name(names[tick.events[zone * ProfilerTick.STRIDE] - 1]);
	}

	private static function zoneMs(tick:ProfilerTick, zone:Int):Float {
		return tick.events[zone * ProfilerTick.STRIDE + 3] / 1000;
	}

	private static function fromClient(names:Array<String>, tick:ProfilerTick, zone:Int):Null<Bool> {
		return isFromClient(names[tick.events[zone * ProfilerTick.STRIDE] - 1]) ? true : null;
	}

	// Whether whoever made the request had a hand in the name.
	private static function isFromClient(zone:Null<String>):Bool {
		return zone != null && StringTools.startsWith(zone, "HTTP ");
	}

	/**
		A name as an agent may read it: short, on one line, and of the
		characters names are made of. An HTTP request's has a part of its path
		in it, which is whatever the client wrote.
	**/
	private static function name(value:Null<String>):String {
		if (value == null) {
			return "?";
		}
		var clean:StringBuf = new StringBuf();
		for (i in 0...(value.length < LONGEST_NAME ? value.length : LONGEST_NAME)) {
			var code:Int = StringTools.fastCodeAt(value, i);
			var plain:Bool = (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code) || (code >= "0".code && code <= "9".code)
				|| " ._-/:$()".indexOf(value.charAt(i)) >= 0;
			clean.add(plain ? value.charAt(i) : "?");
		}
		if (value.length > LONGEST_NAME) {
			clean.add("...");
		}
		return clean.toString();
	}

	// What was found with the fields that have nothing in them left out.
	private static function present(value:Dynamic):Dynamic {
		if (Std.isOfType(value, Array)) {
			return [for (one in (value : Array<Dynamic>)) present(one)];
		}
		if (value == null || !Reflect.isObject(value) || Std.isOfType(value, String)) {
			return value;
		}
		var kept:Dynamic = {};
		for (field in Reflect.fields(value)) {
			var held:Dynamic = Reflect.field(value, field);
			if (held != null) {
				Reflect.setField(kept, field, present(held));
			}
		}
		return kept;
	}

	private static inline function ms(seconds:Float):Float {
		return round(seconds * 1000, 1000);
	}

	private static inline function round(value:Float, parts:Float):Float {
		return Math.ffloor(value * parts + 0.5) / parts;
	}
}

private typedef Hotspot = {
	var id:Int;
	var calls:Int;
	var total:Float;
	var self:Float;
	var longest:Int;
	var tick:Float;
}

/** Something the agent asked for that cannot be had: its answer, not a fault. **/
private class ToolError extends haxe.Exception {}
#end
