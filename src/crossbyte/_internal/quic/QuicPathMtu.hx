package crossbyte._internal.quic;

/**
	Path MTU discovery as RFC 8899 gives it for QUIC (RFC 9000 §14.3): the
	largest datagram a path carries is found by sending probes, packets of
	PING and PADDING larger than the size in use, and seeing which are
	acknowledged; not from ICMP, which is often dropped and can be forged.

	A search tries the ceiling first, since most paths carry what a 1500-byte
	Ethernet frame does, and halves the gap from there. A size failed once
	three probes of it were lost. Ten minutes after a search ends the next
	starts, as the path may carry more by then.

	A path can stop carrying the size in use (a route change, a tunnel): a
	black hole. That shows as runs of lost packets larger than the base with
	none as large acknowledged after them, or as probe timeouts with nothing
	acknowledged (the connection's to tell). Either way the size goes back to
	the base and the search starts again below the size that failed.

	Sizes are UDP payloads in bytes; times are seconds.
**/
final class QuicPathMtu {
	/** The size every QUIC path carries (RFC 9000 §14). **/
	public static inline var MIN:Int = 1200;

	/** A search ends once the gap is narrower than this. **/
	static inline var STEP:Int = 20;

	/** Probes of one size lost before it is taken as too large (RFC 8899 MAX_PROBES). **/
	static inline var MAX_PROBES:Int = 3;

	/** Seconds from a search's end to the next (RFC 8899 PMTU_RAISE_TIMER). **/
	static inline var RAISE_AFTER:Float = 600.0;

	/** Runs of lost large packets past which the size in use is a black hole. **/
	static inline var BLACK_HOLE_RUNS:Int = 3;

	/** Where every path starts, and what a black hole falls back to. **/
	public final base:Int;

	/** The size in use: the largest known to get through. **/
	public var size(default, null):Int;

	/** Whether a search has been started on this path. **/
	public var started(default, null):Bool = false;

	/** Whether the size in use has stopped getting through. **/
	public var blackHole(get, never):Bool;

	/** Whether a search is under way. **/
	public var searching(get, never):Bool;

	// The search: `size` gets through, nothing above `__high` is tried, and
	// `__probe` is in flight (0 for none) with `__failures` lost before it.
	@:noCompletion private var __ceiling:Int = 0;
	@:noCompletion private var __high:Int = 0;
	@:noCompletion private var __searching:Bool = false;
	@:noCompletion private var __tryCeiling:Bool = false;
	@:noCompletion private var __probe:Int = 0;
	@:noCompletion private var __failures:Int = 0;
	@:noCompletion private var __nextSearch:Float = 0.0;

	// Runs of consecutive lost packets larger than the base, by their first
	// packet number and their smallest size, with none at least that large
	// acknowledged since.
	@:noCompletion private final __runStart:Array<Float> = [];
	@:noCompletion private final __runSmallest:Array<Int> = [];
	@:noCompletion private var __lastLost:Float = -2.0;
	@:noCompletion private var __runOpen:Bool = false;

	public function new(base:Int = MIN) {
		this.base = base < MIN ? MIN : base;
		size = this.base;
	}

	/** Starts searching up to `ceiling`, the most the path is to be tried with. **/
	public function start(ceiling:Int, now:Float):Void {
		started = true;
		__ceiling = ceiling;
		__search();
	}

	/** The size to probe now, or 0. One probe is in flight at a time. **/
	public function probeSize(now:Float):Int {
		if (!started || __probe > 0) {
			return 0;
		}
		if (!__searching) {
			if (__nextSearch <= 0 || now < __nextSearch) {
				return 0;
			}
			__search();
			if (!__searching) {
				return 0;
			}
		}
		__probe = __tryCeiling ? __high : (size + __high + 1) >> 1;
		return __probe;
	}

	/** The probe `probeSize` gave could not go after all: it is asked for again. **/
	public inline function onProbeNotSent(bytes:Int):Void {
		if (bytes == __probe) {
			__probe = 0;
		}
	}

	/** A probe of `bytes` was acknowledged: the path carries that. **/
	public function onProbeAcked(bytes:Int, now:Float):Void {
		if (bytes == __probe) {
			__probe = 0;
			__failures = 0;
		}
		if (bytes > size) {
			size = bytes;
		}
		__runStart.resize(0);
		__runSmallest.resize(0);
		__settle(now);
	}

	/** A probe of `bytes` was lost. Lost again and again, that size is too large. **/
	public function onProbeLost(bytes:Int, now:Float):Void {
		if (bytes != __probe) {
			return;
		}
		__probe = 0;
		if (++__failures >= MAX_PROBES) {
			__failures = 0;
			__tryCeiling = false;
			if (bytes - 1 < __high) {
				__high = bytes - 1;
			}
			__settle(now);
		}
	}

	/** A packet other than a probe was acknowledged. **/
	public function onAcked(packetNumber:Float, bytes:Int):Void {
		if (bytes <= base) {
			return;
		}
		// What was lost before it, and no larger, was lost for something else.
		var i:Int = 0;
		while (i < __runStart.length) {
			if (__runStart[i] < packetNumber && __runSmallest[i] <= bytes) {
				__runStart.splice(i, 1);
				__runSmallest.splice(i, 1);
			} else {
				i++;
			}
		}
	}

	/** A packet other than a probe was lost. **/
	public function onLost(packetNumber:Float, bytes:Int):Void {
		var last:Int = __runStart.length - 1;
		if (packetNumber == __lastLost + 1) {
			if (__runOpen) {
				if (bytes <= base) {
					// A small one lost with them: congestion, not their size.
					__runStart.pop();
					__runSmallest.pop();
					__runOpen = false;
				} else if (bytes < __runSmallest[last]) {
					__runSmallest[last] = bytes;
				}
			}
		} else if (bytes > base) {
			__runStart.push(packetNumber);
			__runSmallest.push(bytes);
			__runOpen = true;
		} else {
			__runOpen = false;
		}
		__lastLost = packetNumber;
	}

	private inline function get_searching():Bool {
		return __searching;
	}

	private inline function get_blackHole():Bool {
		return size > base && __runStart.length > BLACK_HOLE_RUNS;
	}

	/** The size in use stopped getting through: back to the base, and a search below it. **/
	public function onBlackHole(now:Float):Void {
		var failed:Int = size;
		size = base;
		__runStart.resize(0);
		__runSmallest.resize(0);
		__runOpen = false;
		__probe = 0;
		__failures = 0;
		__high = failed - 1;
		__tryCeiling = false;
		__searching = started && __high - size >= STEP;
		if (!__searching) {
			__nextSearch = now + RAISE_AFTER;
		}
	}

	/** Another path: what this one carried says nothing of that one. **/
	public function reset():Void {
		size = base;
		started = false;
		__searching = false;
		__probe = 0;
		__failures = 0;
		__nextSearch = 0.0;
		__runStart.resize(0);
		__runSmallest.resize(0);
		__runOpen = false;
		__lastLost = -2.0;
	}

	@:noCompletion private function __search():Void {
		__high = __ceiling;
		__tryCeiling = true;
		__failures = 0;
		__searching = __high - size >= STEP;
	}

	@:noCompletion private function __settle(now:Float):Void {
		if (__searching && (size >= __high || __high - size < STEP)) {
			__searching = false;
			__nextSearch = now + RAISE_AFTER;
		}
	}
}
