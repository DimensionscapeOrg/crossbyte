package crossbyte.profiler;

/**
 * A named piece of the application's own work, timed by a `Profiler`.
 *
 * ```haxe
 * import crossbyte.profiler.ProfilerZone;
 *
 * class Simulation {
 * 	static final STEP = new ProfilerZone("world.step");
 *
 * 	public function new() {}
 *
 * 	public function step():Void {
 * 		STEP.begin();
 * 		// ...
 * 		STEP.end();
 * 	}
 * }
 * ```
 *
 * Make one once and keep it. Zones nest, and one whose end is missed, by an
 * exception, ends with the callback it was in. On a thread whose runtime is
 * not being profiled, or on none at all, `begin` and `end` do nothing; while
 * nothing in the process is, they cost a read of a flag.
 *
 * A name says what kind of work it is, not whose: no player's name or
 * session's id.
 */
final class ProfilerZone {
	public final name:String;

	@:noCompletion private final __id:Int;

	public function new(name:String) {
		this.name = name;
		__id = Profiler.__nameId(name);
	}

	/** Begins it. **/
	public inline function begin():Void {
		if (Profiler.__active) {
			Profiler.__begin(__id);
		}
	}

	/** Ends it. **/
	public inline function end():Void {
		if (Profiler.__active) {
			Profiler.__end(__id);
		}
	}

	/** Runs `body` inside it, ending it whether or not that throws. **/
	public function time<T>(body:Void->T):T {
		begin();
		var result:T;
		try {
			result = body();
		} catch (error:Dynamic) {
			end();
			#if cpp
			cpp.Lib.rethrow(error);
			#else
			throw error;
			#end
			return null;
		}
		end();
		return result;
	}
}
