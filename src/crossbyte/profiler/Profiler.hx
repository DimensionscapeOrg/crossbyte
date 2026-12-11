package crossbyte.profiler;

import crossbyte.core.CrossByte;
import crossbyte.errors.ArgumentError;
import crossbyte.errors.IllegalOperationError;
import crossbyte.metrics.Counter;
import crossbyte.metrics.Gauge;
import crossbyte.metrics.Histogram;
import crossbyte.metrics.Metrics;
import haxe.Timer;
import haxe.ds.Vector;
#if target.threaded
import sys.thread.Mutex;
#end

/**
 * Records where a runtime's time goes, tick by tick.
 *
 * Attached to a runtime while it runs, with no build of its own to make:
 *
 * ```haxe
 * import crossbyte.profiler.Profiler;
 *
 * var profiler = Profiler.start();
 * ```
 *
 * From then on every tick is split into what the runtime did in it: fired
 * timers, ran posted callbacks, dispatched the tick, read its sockets, sent
 * what was held, collected garbage, and waited. Inside those, any one timer,
 * posted callback, socket handler, RPC method or HTTP request that took
 * `minimumZone` or longer is recorded by itself, and so is every
 * `ProfilerZone` of the application's own. The last `capacity` ticks are
 * kept.
 *
 * `ProfilerEndpoint` shows them in a browser as they happen, `ProfilerReport`
 * saves them as a page to open later, `trace` gives them as text, and
 * `publish` feeds the totals to `Metrics`.
 *
 * A runtime with no profiler pays a null check or two a tick and a callback.
 * On JavaScript the platform delivers sockets between ticks, so they are not
 * a part of a tick there.
 *
 * Everything here but `start`, `all` and `name` is for the profiled
 * runtime's own thread; `CrossByte.post` reaches it from another.
 */
final class Profiler {
	/** Ticks a profiler keeps unless told otherwise: ten seconds at sixty a second. **/
	public static inline final DEFAULT_CAPACITY:Int = 600;

	/** The most zones one tick records; further ones are counted as dropped. **/
	public static inline final MAX_ZONES:Int = 512;

	// The parts of a tick, as `__lap` names them. The trace says what each is
	// called, so the viewer knows nothing of them.
	@:noCompletion public static inline final TIMERS:Int = 0;
	@:noCompletion public static inline final POSTED:Int = 1;
	@:noCompletion public static inline final TICK:Int = 2;
	@:noCompletion public static inline final SOCKETS:Int = 3;
	@:noCompletion public static inline final FLUSH:Int = 4;
	@:noCompletion public static inline final GC:Int = 5;
	@:noCompletion private static inline final PHASES:Int = 6;

	// The callbacks counted in a tick, as `__enter` names them.
	@:noCompletion public static inline final COUNT_TIMER:Int = 0;
	@:noCompletion public static inline final COUNT_POSTED:Int = 1;
	@:noCompletion public static inline final COUNT_SOCKET:Int = 2;
	@:noCompletion public static inline final COUNT_RPC:Int = 3;
	@:noCompletion public static inline final COUNT_HTTP:Int = 4;
	@:noCompletion private static inline final COUNTS:Int = 5;

	// A callback's zone has no name of its own until it is found to be worth
	// recording.
	@:noCompletion private static inline final UNNAMED:Int = 0;
	@:noCompletion private static inline final MAX_DEPTH:Int = 64;

	// Names a program's zones can have between them. Some come from a peer (an
	// HTTP path), so there has to be an end to them.
	@:noCompletion private static inline final MAX_NAMES:Int = 2048;
	// The most text one `trace` writes before it leaves the rest for the next.
	@:noCompletion private static inline final TRACE_LIMIT:Int = 131072;
	// How often the heap is measured, in seconds.
	@:noCompletion private static inline final HEAP_EVERY:Float = 0.1;

	/**
	 * Whether any runtime in the process is being profiled: what a zone looks
	 * at first, so that one costs nothing to speak of while none is.
	 */
	@:noCompletion public static var __active(default, null):Bool = false;

	// Left unset rather than given values here: a zone in another class's
	// static field can be made before this class is initialized, and an
	// initializer running after that would lose its name.
	@:noCompletion private static var __names:Null<Array<String>>;
	@:noCompletion private static var __ids:Null<Map<String, Int>>;
	@:noCompletion private static var __profilers:Array<Profiler> = [];
	@:noCompletion private static var __made:Int = 0;
	#if target.threaded
	@:noCompletion private static var __lock:Null<Mutex>;
	#end

	/** The runtime this profiles. **/
	public final runtime:CrossByte;

	/**
	 * What this profiler's runtime is called in traces and metrics. No two
	 * profilers running at once have the same.
	 */
	public final name:String;

	/** How many ticks are kept. **/
	public final capacity:Int;

	/** Whether it is recording: from `start` until `stop`, or the runtime's exit. **/
	public var recording(get, never):Bool;

	/**
	 * The shortest callback recorded as a zone of its own, in seconds. A
	 * busy server runs far too many short ones to keep; what makes a tick
	 * long is the long ones. Zones made with `ProfilerZone` are kept however
	 * short.
	 */
	public var minimumZone:Float = 0.0001;

	/**
	 * Whether callbacks are timed one by one. Off, a tick's parts and the
	 * application's own zones are still recorded, at a few readings of the
	 * clock a tick and none a callback: cheap enough to leave on for good.
	 */
	public var callbacks(get, set):Bool;

	/**
	 * Called when a tick's work took longer than `slowTick`, with how long it
	 * took in seconds, as the next one begins. At most once every `capacity`
	 * ticks, so a listener that saves what is kept saves each tick once, and
	 * a server already behind is not buried in reports.
	 *
	 * ```haxe
	 * import crossbyte.profiler.Profiler;
	 * import crossbyte.profiler.ProfilerReport;
	 *
	 * var profiler = Profiler.start();
	 * profiler.slowTick = 0.05;
	 * profiler.onSlowTick = seconds -> ProfilerReport.save(profiler, "slow-tick.html");
	 * ```
	 */
	public var onSlowTick:Null<(seconds:Float) -> Void> = null;

	/** Seconds of work in one tick past which `onSlowTick` is called. **/
	public var slowTick:Float = 0.1;

	/** When it started, in milliseconds since 1970. **/
	@:noCompletion public final __startedAt:Float;

	@:noCompletion private var __callbacks:Bool = true;
	@:noCompletion private var __stopped:Bool = false;

	// The ticks kept, the one being recorded among them, by index modulo how
	// many there are. Made as they are first needed and written over after.
	@:noCompletion private final __ticks:Array<ProfilerTick> = [];
	@:noCompletion private var __tick:Null<ProfilerTick> = null;
	// The next tick's index. A Float, as the runtime's own counts are.
	@:noCompletion private var __next:Float = 0.0;
	@:noCompletion private var __nextSlow:Float = 0.0;
	// Where the part of the tick being recorded began.
	@:noCompletion private var __lapStart:Float = 0.0;

	// The zones open now, outermost first. In vectors, here and in a tick, for
	// the jvm, where an Array's numbers are objects.
	@:noCompletion private var __depth:Int = 0;
	@:noCompletion private final __openId:Vector<Int> = new Vector(MAX_DEPTH);
	@:noCompletion private final __openStart:Vector<Float> = new Vector(MAX_DEPTH);
	// The callback `__left` has just closed, for `__record` to name.
	@:noCompletion private var __leftStart:Float = 0.0;
	@:noCompletion private var __leftEnd:Float = 0.0;

	@:noCompletion private var __heap:Float = -1.0;
	@:noCompletion private var __nextHeap:Float = 0.0;

	@:noCompletion private var __tickSeconds:Null<Histogram> = null;
	@:noCompletion private var __phaseSeconds:Null<Array<Counter>> = null;
	@:noCompletion private var __backlog:Null<Gauge> = null;

	/**
	 * Starts recording a runtime, or answers the profiler already recording
	 * it.
	 *
	 * @param runtime The runtime to profile; the caller's own by default.
	 *        Another's begins as that runtime next runs what is posted to it.
	 * @param name What to call it; `"main"` for the application's runtime and
	 *        `"runtime 2"` and so on for others.
	 * @param capacity How many ticks to keep. Each holds about a kilobyte, and
	 *        up to eight once it has held many zones.
	 * @throws ArgumentError If `capacity` is less than two.
	 * @throws IllegalOperationError If the runtime has exited.
	 */
	public static function start(?runtime:CrossByte, ?name:String, capacity:Int = DEFAULT_CAPACITY):Profiler {
		if (capacity < 2) {
			throw new ArgumentError("A profiler keeps two ticks at least.");
		}
		var target:CrossByte = runtime != null ? runtime : CrossByte.current();

		__acquire();
		var existing:Null<Profiler> = null;
		for (profiler in __profilers) {
			if (profiler.runtime == target) {
				existing = profiler;
				break;
			}
		}
		var made:Null<Profiler> = null;
		if (existing == null) {
			made = new Profiler(target, __uniqueName(target, name), capacity);
			__profilers.push(made);
			__active = true;
		}
		__release();

		if (made == null) {
			return existing;
		}
		if (target.__isOwnThread()) {
			made.__attach();
		} else if (!target.post(made.__attach)) {
			made.__forget();
			throw new IllegalOperationError("This runtime has exited, and has nothing more to profile.");
		}
		return made;
	}

	/** The profilers recording now, in the order they started. From any thread. **/
	public static function all():Array<Profiler> {
		__acquire();
		var copy:Array<Profiler> = __profilers.copy();
		__release();
		return copy;
	}

	private function new(runtime:CrossByte, name:String, capacity:Int) {
		this.runtime = runtime;
		this.name = name;
		this.capacity = capacity;
		// time of day: for people, and to tell one run from another.
		__startedAt = Math.ffloor(Date.now().getTime());
	}

	/**
	 * Stops recording. What was recorded can still be read; `start` makes a
	 * new profiler.
	 */
	public function stop():Void {
		if (__stopped) {
			return;
		}
		__stopped = true;
		__forget();
		runtime.__setProfiler(null, false);
	}

	/**
	 * The ticks recorded, as text: one JSON record a line, which
	 * `ProfilerReport` and the viewer read. At most 128 KB or so, so reading
	 * never holds the runtime up for long; pass the last tick it gave to have
	 * what follows.
	 *
	 * @param after The index of the last tick already read, or -1 for all
	 *        that are kept.
	 */
	public function trace(after:Float = -1.0):String {
		return __trace(after, TRACE_LIMIT);
	}

	/**
	 * Publishes what each tick took from now on, labelled with this
	 * profiler's `name`:
	 *
	 * - `runtime_tick_seconds`, a histogram of the work in each tick;
	 * - `runtime_phase_seconds_total`, counters of the time spent in each
	 *   part of a tick;
	 * - `runtime_timer_backlog`, `runtime_loop_lag_seconds` and
	 *   `runtime_frame_overruns`, gauges of the runtime's own figures.
	 *
	 * @param registry Where to; `Metrics.shared` by default.
	 */
	public function publish(?registry:Metrics):Void {
		var into:Metrics = registry != null ? registry : Metrics.shared;
		var labels:Map<String, String> = ["runtime" => name];
		var profiled:CrossByte = runtime;

		__phaseSeconds = [
			for (phase in 0...PHASES)
				into.counter("runtime_phase_seconds_total", ["runtime" => name, "phase" => __phaseKey(phase)], "Time spent in each part of a tick.")
		];
		__backlog = into.gauge("runtime_timer_backlog", labels, "Timers due and waiting when the last tick ended.");
		into.gaugeFn("runtime_loop_lag_seconds", () -> profiled.loopLag, labels, "How far past its deadline the last tick ended.");
		into.gaugeFn("runtime_frame_overruns", () -> profiled.frameOverruns, labels, "Ticks whose work took all the time they had.");
		__tickSeconds = into.histogram("runtime_tick_seconds", [0.0005, 0.001, 0.0025, 0.005, 0.01, 0.0166, 0.025, 0.05, 0.1, 0.25, 1.0], labels,
			"Work done in a tick, its waiting left out.");
	}

	// ==== What the runtime calls ====

	/**
	 * Begins a tick, ending the one before it.
	 *
	 * @param now When it began.
	 * @param budget How long it has, in seconds; zero where a host decides.
	 */
	@:noCompletion public function __beginTick(now:Float, budget:Float):Void {
		var ended:Null<ProfilerTick> = __tick;
		if (ended != null) {
			__closeTo(0, now);
			ended.end = now;
			__endTick(ended);
			if (__stopped) {
				// By onSlowTick's listener.
				__tick = null;
				return;
			}
			if (onSlowTick != null) {
				// What its listener took is not the next tick's work.
				now = Timer.stamp();
			}
		}

		var slot:Int = Std.int(__next % capacity);
		var tick:Null<ProfilerTick> = slot < __ticks.length ? __ticks[slot] : null;
		if (tick == null) {
			tick = new ProfilerTick(PHASES, COUNTS);
			__ticks.push(tick);
		}
		tick.begin(__next, now, budget);
		__next++;

		if (now >= __nextHeap) {
			__nextHeap = now + HEAP_EVERY;
			__heap = HeapSize.used();
		}
		tick.heap = __heap;

		__depth = 0;
		__lapStart = now;
		__tick = tick;
	}

	/** Ends a part of the tick: what ran since the last one ended. **/
	@:noCompletion public function __lap(phase:Int):Void {
		__lapAfter(phase, 0.0);
	}

	/**
	 * The same, for a part that began with a wait of `waited` seconds, which
	 * is left out.
	 */
	@:noCompletion public function __lapAfter(phase:Int, waited:Float):Void {
		var now:Float = Timer.stamp();
		var tick:Null<ProfilerTick> = __tick;
		if (tick != null) {
			// Nothing of the application's is running: a zone left open was
			// begun by code that threw before it could end it.
			if (__depth > 0) {
				__closeTo(0, now);
			}
			var began:Float = __lapStart + waited;
			var spent:Float = now - began;
			if (spent > 0) {
				tick.phases[phase] += spent;
				if (spent >= 0.000001) {
					tick.zone(__phaseId(phase), 0, began, spent);
				}
			}
		}
		__lapStart = now;
	}

	/** What ran since the last part ended was a wait, and no part of the tick. **/
	@:noCompletion public function __skip():Void {
		__lapStart = Timer.stamp();
	}

	/**
	 * A callback begins. Answers what `__left` takes when it has ended.
	 */
	@:noCompletion public function __enter(kind:Int):Int {
		var tick:Null<ProfilerTick> = __tick;
		if (tick != null) {
			tick.counts[kind]++;
		}
		var mark:Int = __depth;
		__open(UNNAMED);
		return mark;
	}

	/**
	 * A callback has ended. Answers whether it took long enough to keep, in
	 * which case `__record` is to be told what it was: a name is only worth
	 * working out for one that is kept.
	 */
	@:noCompletion public function __left(mark:Int):Bool {
		if (__depth <= mark) {
			// The tick ended inside it: something in it pumped the runtime.
			return false;
		}
		var now:Float = Timer.stamp();
		__closeTo(mark + 1, now);
		__depth = mark;
		if (mark >= MAX_DEPTH) {
			return false;
		}
		__leftStart = __openStart[mark];
		__leftEnd = now;
		return now - __leftStart >= minimumZone;
	}

	/** Records the callback `__left` has just closed. **/
	@:noCompletion public function __record(name:String):Void {
		var tick:Null<ProfilerTick> = __tick;
		if (tick != null) {
			tick.zone(__nameId(name), __depth + 1, __leftStart, __leftEnd - __leftStart);
		}
	}

	/** The profiler of the runtime this thread is running, where it has one that times callbacks. **/
	@:noCompletion public static inline function __here():Null<Profiler> {
		return __active ? __timing() : null;
	}

	@:noCompletion private static function __timing():Null<Profiler> {
		var runtime:Null<CrossByte> = CrossByte.__currentOrNull();
		if (runtime == null) {
			return null;
		}
		var profiler:Null<Profiler> = runtime.__profiler;
		return profiler != null && profiler.__callbacks ? profiler : null;
	}

	/** The runtime has exited. **/
	@:noCompletion public function __exited():Void {
		stop();
	}

	// ==== What a ProfilerZone calls ====

	@:noCompletion public static function __begin(id:Int):Void {
		var runtime:Null<CrossByte> = CrossByte.__currentOrNull();
		var profiler:Null<Profiler> = runtime == null ? null : runtime.__profiler;
		if (profiler != null) {
			profiler.__open(id);
		}
	}

	@:noCompletion public static function __end(id:Int):Void {
		var runtime:Null<CrossByte> = CrossByte.__currentOrNull();
		var profiler:Null<Profiler> = runtime == null ? null : runtime.__profiler;
		if (profiler != null) {
			profiler.__close(id);
		}
	}

	/** The number a zone's name goes by: the same one for the same name. From any thread. **/
	@:noCompletion public static function __nameId(name:String):Int {
		__acquire();
		var names:Null<Array<String>> = __names;
		var ids:Null<Map<String, Int>> = __ids;
		if (names == null || ids == null) {
			// The parts of a tick come first, so each one's number is known.
			__names = names = [for (phase in 0...PHASES) __phaseLabel(phase)];
			__ids = ids = new Map();
			for (i in 0...names.length) {
				ids.set(names[i], i + 1);
			}
		}
		var id:Null<Int> = ids.get(name);
		if (id == null) {
			if (names.length >= MAX_NAMES) {
				name = "other";
				id = ids.get(name);
			}
			if (id == null) {
				names.push(name);
				id = names.length;
				ids.set(name, id);
			}
		}
		__release();
		return id;
	}

	// ==== Zones ====

	@:noCompletion private function __open(id:Int):Void {
		if (__depth < MAX_DEPTH) {
			__openId[__depth] = id;
			__openStart[__depth] = Timer.stamp();
		}
		__depth++;
	}

	@:noCompletion private function __close(id:Int):Void {
		var at:Int = __depth - 1;
		if (at >= MAX_DEPTH) {
			// Too deep to have been kept.
			__depth = at;
			return;
		}
		// The innermost open zone by that name, and with it any inside it
		// whose end was missed. Never past the callback it is in.
		while (at >= 0 && __openId[at] != id) {
			if (__openId[at] == UNNAMED) {
				return;
			}
			at--;
		}
		if (at < 0) {
			return;
		}
		__closeTo(at, Timer.stamp());
	}

	// Ends every zone from `depth` in, innermost first.
	@:noCompletion private function __closeTo(depth:Int, now:Float):Void {
		var tick:Null<ProfilerTick> = __tick;
		while (__depth > depth) {
			__depth--;
			if (__depth < MAX_DEPTH && __openId[__depth] != UNNAMED && tick != null) {
				tick.zone(__openId[__depth], __depth + 1, __openStart[__depth], now - __openStart[__depth]);
			}
		}
	}

	// ==== Ticks ====

	@:noCompletion private function __endTick(tick:ProfilerTick):Void {
		var work:Float = tick.work();

		if (__tickSeconds != null) {
			__tickSeconds.observe(work);
			__backlog.set(runtime.timerBacklog);
			for (phase in 0...PHASES) {
				var spent:Float = tick.phases[phase];
				if (spent > 0) {
					__phaseSeconds[phase].inc(spent);
				}
			}
		}

		if (onSlowTick != null && work > slowTick && tick.index >= __nextSlow) {
			__nextSlow = tick.index + capacity;
			try {
				onSlowTick(work);
			} catch (error:Dynamic) {
				runtime.__uncaught(error, crossbyte.events.UncaughtErrorEvent.LOOP);
			}
		}
	}

	@:noCompletion private function __attach():Void {
		if (!__stopped) {
			runtime.__setProfiler(this, __callbacks);
		}
	}

	@:noCompletion private function __forget():Void {
		__acquire();
		__profilers.remove(this);
		__active = __profilers.length > 0;
		__release();
	}

	private function get_recording():Bool {
		return !__stopped;
	}

	private function get_callbacks():Bool {
		return __callbacks;
	}

	private function set_callbacks(value:Bool):Bool {
		__callbacks = value;
		if (!__stopped && runtime.__profiler == this) {
			runtime.__setProfiler(this, value);
		}
		return value;
	}

	// ==== The trace ====

	@:noCompletion public function __trace(after:Float, limit:Int):String {
		var out:StringBuf = new StringBuf();
		out.add('{"v":1,"stream":"runtime","kind":"session_start","tsUs":0,"runtimeId":');
		__string(out, name);
		out.add(',"payload":{"startedAtMs":');
		__number(out, __startedAt);
		out.add(',"target":"');
		out.add(__target());
		out.add('","phases":[');
		for (phase in 0...PHASES) {
			out.add(phase == 0 ? "[" : ",[");
			__string(out, __phaseKey(phase));
			out.add(",");
			__string(out, __phaseLabel(phase));
			out.add(",");
			out.add(phase + 1);
			out.add("]");
		}
		out.add('],"counters":["Timers","Posted","Socket events","RPC calls","HTTP requests"],"names":');
		out.add(haxe.Json.stringify(__allNames()));
		out.add("}}\n");

		for (tick in __kept()) {
			if (tick.index <= after) {
				continue;
			}
			if (limit > 0 && out.length > limit) {
				break;
			}
			__write(out, tick);
		}
		return out.toString();
	}

	/**
	 * The ticks kept that have ended, oldest first: a tick's length is only
	 * known once the next begins, so there is usually one still being
	 * recorded. They are the profiler's own, and will be written over.
	 */
	@:noCompletion public function __kept():Array<ProfilerTick> {
		var last:Float = __tick == null ? __next : __next - 1;
		var index:Float = Math.max(0.0, __next - capacity);
		var kept:Array<ProfilerTick> = [];
		while (index < last) {
			kept.push(__ticks[Std.int(index % capacity)]);
			index++;
		}
		return kept;
	}

	/** Every zone's name, the one numbered 1 first. From any thread. **/
	@:noCompletion public static function __allNames():Array<String> {
		__acquire();
		var names:Array<String> = __names == null ? [] : __names.copy();
		__release();
		return names;
	}

	@:noCompletion private function __write(out:StringBuf, tick:ProfilerTick):Void {
		out.add('{"v":1,"stream":"tick","kind":"frame","tsUs":');
		__number(out, Math.ffloor(tick.end * 1000000));
		out.add(',"runtimeId":');
		__string(out, name);
		out.add(',"frame":');
		__number(out, tick.index);
		out.add(',"payload":{"durUs":');
		__micros(out, tick.end - tick.start);
		out.add(',"budgetUs":');
		__micros(out, tick.budget);
		out.add(',"phases":[');
		for (phase in 0...PHASES) {
			if (phase > 0) {
				out.add(",");
			}
			__micros(out, tick.phases[phase]);
		}
		out.add('],"counts":[');
		for (kind in 0...COUNTS) {
			if (kind > 0) {
				out.add(",");
			}
			out.add(tick.counts[kind]);
		}
		out.add("]");
		if (tick.heap >= 0) {
			out.add(',"heap":');
			__number(out, tick.heap);
		}
		if (tick.dropped > 0) {
			out.add(',"dropped":');
			out.add(tick.dropped);
		}
		out.add(',"zones":[');
		for (i in 0...tick.zones) {
			out.add(i > 0 ? ",[" : "[");
			for (part in 0...ProfilerTick.STRIDE) {
				if (part > 0) {
					out.add(",");
				}
				out.add(tick.events[i * ProfilerTick.STRIDE + part]);
			}
			out.add("]");
		}
		out.add("]}}\n");
	}

	@:noCompletion private static inline function __string(out:StringBuf, value:String):Void {
		out.add(haxe.Json.stringify(value));
	}

	@:noCompletion private static function __micros(out:StringBuf, seconds:Float):Void {
		__number(out, Math.ffloor(seconds * 1000000 + 0.5));
	}

	// A whole number past what an Int holds, in digits: Std.string gives one
	// an exponent on some targets.
	@:noCompletion private static function __number(out:StringBuf, value:Float):Void {
		if (value < 0) {
			out.add("-");
			value = -value;
		}
		var low:Float = value % 1000000000.0;
		var high:Float = (value - low) / 1000000000.0;
		if (high >= 1) {
			out.add(Std.int(high));
			out.add(StringTools.lpad(Std.string(Std.int(low)), "0", 9));
		} else {
			out.add(Std.int(low));
		}
	}

	// ==== Names ====

	@:noCompletion private static inline function __phaseId(phase:Int):Int {
		return phase + 1;
	}

	@:noCompletion private static function __phaseKey(phase:Int):String {
		return switch (phase) {
			case TIMERS: "timers";
			case POSTED: "posted";
			case TICK: "tick";
			case SOCKETS: "sockets";
			case FLUSH: "flush";
			default: "gc";
		}
	}

	@:noCompletion private static function __phaseLabel(phase:Int):String {
		return switch (phase) {
			case TIMERS: "Timers";
			case POSTED: "Posted callbacks";
			case TICK: "Tick listeners";
			case SOCKETS: "Sockets";
			case FLUSH: "Sending";
			default: "Idle collection";
		}
	}

	@:noCompletion private static function __target():String {
		return #if cpp "native" #elseif jvm "jvm" #elseif nodejs "node" #elseif js "browser" #elseif hl "hashlink" #elseif neko "neko" #elseif eval "interpreter" #elseif php "php" #else "other" #end;
	}

	// Under __lock.
	@:noCompletion private static function __uniqueName(runtime:CrossByte, asked:Null<String>):String {
		__made++;
		var base:String = asked;
		if (base == null || base == "") {
			base = @:privateAccess runtime.__isPrimordial ? "main" : "runtime " + __made;
		}
		var name:String = base;
		var n:Int = 2;
		while (Lambda.exists(__profilers, profiler -> profiler.name == name)) {
			name = base + " (" + n++ + ")";
		}
		return name;
	}

	@:noCompletion private static function __acquire():Void {
		#if target.threaded
		var lock:Null<Mutex> = __lock;
		if (lock == null) {
			// Asked for first by a static initializer or by start(), before
			// there is another thread to race.
			__lock = lock = new Mutex();
		}
		lock.acquire();
		#end
	}

	@:noCompletion private static function __release():Void {
		#if target.threaded
		__lock.release();
		#end
	}
}

/** One tick: how long each part of it took, and the zones inside it. **/
@:noCompletion @:dox(hide)
class ProfilerTick {
	/** A zone's place in `events`: name, depth, start and length, the last two in microseconds. **/
	public static inline final STRIDE:Int = 4;

	public var index:Float = 0.0;
	public var start:Float = 0.0;
	public var end:Float = 0.0;
	public var budget:Float = 0.0;
	public var heap:Float = -1.0;
	public final phases:Vector<Float>;
	public final counts:Vector<Int>;
	public var events:Vector<Int> = new Vector(16 * STRIDE);
	public var zones:Int = 0;
	public var dropped:Int = 0;

	public function new(phases:Int, counts:Int) {
		this.phases = new Vector(phases);
		this.counts = new Vector(counts);
	}

	public function begin(index:Float, start:Float, budget:Float):Void {
		this.index = index;
		this.start = start;
		this.end = start;
		this.budget = budget;
		zones = 0;
		dropped = 0;
		for (i in 0...phases.length) {
			phases[i] = 0.0;
		}
		for (i in 0...counts.length) {
			counts[i] = 0;
		}
	}

	public function work():Float {
		var total:Float = 0.0;
		for (i in 0...phases.length) {
			total += phases[i];
		}
		return total;
	}

	public function zone(id:Int, depth:Int, start:Float, length:Float):Void {
		if (zones >= Profiler.MAX_ZONES) {
			dropped++;
			return;
		}
		var at:Int = zones * STRIDE;
		if (at == events.length) {
			var larger:Vector<Int> = new Vector(at * 2);
			Vector.blit(events, 0, larger, 0, at);
			events = larger;
		}
		// Rounded down at both ends, so that one zone inside another stays
		// inside it.
		var from:Int = Std.int((start - this.start) * 1000000);
		var to:Int = Std.int((start + length - this.start) * 1000000);
		events[at] = id;
		events[at + 1] = depth;
		events[at + 2] = from;
		events[at + 3] = to - from;
		zones++;
	}
}

/** How much of the heap is in use, where the target can say. **/
@:noCompletion @:dox(hide)
private class HeapSize {
	public static function used():Float {
		#if cpp
		return cpp.vm.Gc.memInfo64(cpp.vm.Gc.MEM_INFO_CURRENT);
		#elseif jvm
		var machine:java.lang.Runtime = java.lang.Runtime.getRuntime();
		return haxe.Int64.toInt(haxe.Int64.shr(machine.totalMemory() - machine.freeMemory(), 10)) * 1024.0;
		#elseif nodejs
		return js.Node.process.memoryUsage().heapUsed;
		#elseif hl
		return hl.Gc.stats().currentMemory;
		#else
		return -1.0;
		#end
	}
}
