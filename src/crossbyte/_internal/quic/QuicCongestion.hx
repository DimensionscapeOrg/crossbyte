package crossbyte._internal.quic;

/**
	How much a connection may have in flight, and how fast it sends it:
	CUBIC (RFC 9438), which TCP and most QUIC stacks use, leaving slow start
	by HyStart++ (RFC 9406) where it can rather than by overflowing the
	path's queue, and paced (RFC 9002 §7.7) so a window goes out across the
	round trip instead of in one burst that a short queue would drop.

	A window grows only while it is what holds the sender back (RFC 9002
	§7.8): one that a slow writer or the peer's flow control keeps half
	empty says nothing about the path.

	Windows are bytes, times seconds.
**/
final class QuicCongestion {
	/** What a loss leaves of the window (RFC 9438 §4.6). **/
	public static inline var BETA:Float = 0.7;

	/** How fast the window grows back, in packets per second cubed (RFC 9438 §5.1). **/
	public static inline var C:Float = 0.4;

	/** What the window grows by each round trip to match Reno's share at `BETA` (RFC 9438 §4.3). **/
	static inline var ALPHA:Float = 3 * (1 - BETA) / (1 + BETA);

	/** The most packets sent back to back on a path with none in flight. **/
	public static inline var BURST:Int = 10;

	/** Least seconds between two bursts: finer timers cost more than they smooth. **/
	public static inline var PACING_INTERVAL:Float = 0.001;

	// HyStart++ (RFC 9406 §4.3).
	static inline var MIN_RTT_THRESHOLD:Float = 0.004;
	static inline var MAX_RTT_THRESHOLD:Float = 0.016;
	static inline var RTT_DIVISOR:Float = 8;
	static inline var RTT_SAMPLES:Int = 8;
	static inline var CSS_GROWTH_DIVISOR:Int = 4;
	static inline var CSS_ROUNDS:Int = 5;

	/** The size of a full packet, which the window's steps are counted in. **/
	public var maxDatagramSize(default, null):Int;

	/** What may be in flight, in bytes. **/
	public var window(default, null):Float;

	/** Below this the window is in slow start. **/
	public var slowStartThreshold(default, null):Float = Math.POSITIVE_INFINITY;

	// The last congestion event: what was sent by then is in recovery.
	@:noCompletion private var __recoveryStart:Float = -1.0;

	// CUBIC's plateau, where the last loss was; how long it takes to grow
	// back there; and when it began to, or -1 before it has.
	@:noCompletion private var __wMax:Float = 0.0;
	@:noCompletion private var __k:Float = 0.0;
	@:noCompletion private var __epoch:Float = -1.0;

	// What Reno's window would be, and where it was before the last loss.
	@:noCompletion private var __wReno:Float = 0.0;
	@:noCompletion private var __before:Float = 0.0;

	// When the window stopped being what held the sender back, or -1.
	@:noCompletion private var __idleSince:Float = -1.0;

	// HyStart++: the packet that ends the round, and the RTTs of it and the last.
	@:noCompletion private var __roundEnd:Float = -1.0;
	@:noCompletion private var __lastRoundRtt:Float = Math.POSITIVE_INFINITY;
	@:noCompletion private var __roundRtt:Float = Math.POSITIVE_INFINITY;
	@:noCompletion private var __roundSamples:Int = 0;
	@:noCompletion private var __cssBaseline:Float = Math.POSITIVE_INFINITY;
	@:noCompletion private var __cssRounds:Int = -1;

	// The pacer: bytes that may go now, as of `__budgetAt`.
	@:noCompletion private var __budget:Float = 0.0;
	@:noCompletion private var __budgetAt:Float = -1.0;
	@:noCompletion private var __rate:Float = 0.0;
	@:noCompletion private var __held:Bool = false;

	public function new(maxDatagramSize:Int) {
		this.maxDatagramSize = maxDatagramSize;
		window = initialWindow();
	}

	public inline function initialWindow():Float {
		var floor:Int = 2 * maxDatagramSize;
		var most:Int = floor > 14720 ? floor : 14720;
		return 10 * maxDatagramSize < most ? 10 * maxDatagramSize : most;
	}

	public inline function minimumWindow():Float {
		return 2 * maxDatagramSize;
	}

	public var inSlowStart(get, never):Bool;

	private inline function get_inSlowStart():Bool {
		return window < slowStartThreshold;
	}

	/** Whether a packet sent at `time` was sent before the last congestion event, and so says nothing new. **/
	public inline function inRecovery(time:Float):Bool {
		return time <= __recoveryStart;
	}

	// ------------------------------------------------------------- window

	/**
		`bytes` sent since the last congestion event are acknowledged;
		`inFlight` were in flight before that, `rtt` is the smoothed RTT.
	**/
	public function onAcked(bytes:Int, inFlight:Int, rtt:Float, now:Float):Void {
		if (bytes <= 0) {
			return;
		}
		if (!__windowLimited(inFlight)) {
			if (__idleSince < 0) {
				__idleSince = now;
			}
			return;
		}
		if (__idleSince >= 0) {
			// The time the window went unused is no time to have grown in.
			if (__epoch >= 0) {
				__epoch += now - __idleSince;
			}
			__idleSince = -1.0;
		}
		if (window < slowStartThreshold) {
			window += __cssRounds >= 0 ? bytes / CSS_GROWTH_DIVISOR : bytes;
			return;
		}
		__grow(bytes, rtt, now);
	}

	// Packets are cut to the datagram size and sent in bursts, so a window
	// a few short of full is full; and in slow start, where it doubles as
	// the acknowledgements come, one that is half full was.
	@:noCompletion private inline function __windowLimited(inFlight:Int):Bool {
		return inFlight + 3 * maxDatagramSize >= window || (window < slowStartThreshold && inFlight * 2 > window);
	}

	// Congestion avoidance (RFC 9438 §4).
	@:noCompletion private function __grow(bytes:Int, rtt:Float, now:Float):Void {
		var packet:Float = maxDatagramSize;
		if (__epoch < 0) {
			__epoch = now;
			__wReno = window;
			if (__wMax <= window) {
				// Past the last plateau, or slow start ended without a loss:
				// this is where the next one starts.
				__wMax = window;
				__k = 0.0;
			} else {
				__k = __cubeRoot((__wMax - window) / packet / C);
			}
		}
		__wReno += (__wReno < __before ? ALPHA : 1.0) * packet * bytes / window;
		var t:Float = now - __epoch;
		if (__cubic(t) < __wReno) {
			// Reno would be further: on a short path it is the faster.
			if (__wReno > window) {
				window = __wReno;
			}
			return;
		}
		var target:Float = __cubic(t + rtt);
		if (target > window * 1.5) {
			target = window * 1.5;
		}
		if (target > window) {
			window += (target - window) * bytes / window;
		}
	}

	@:noCompletion private inline function __cubic(t:Float):Float {
		var d:Float = t - __k;
		return C * d * d * d * maxDatagramSize + __wMax;
	}

	@:noCompletion private static inline function __cubeRoot(value:Float):Float {
		return Math.pow(value, 1 / 3);
	}

	/** A packet sent at `sentTime` was lost. Once a round trip at most, the window shrinks for it. **/
	public function onLost(sentTime:Float, now:Float):Void {
		if (inRecovery(sentTime)) {
			return;
		}
		__recoveryStart = now;
		__before = window;
		// Below the last plateau others are taking the room: give way faster (RFC 9438 §4.7).
		__wMax = window < __wMax ? window * (1 + BETA) / 2 : window;
		window = Math.max(window * BETA, minimumWindow());
		slowStartThreshold = window;
		__epoch = -1.0;
		__cssRounds = -1;
	}

	/** Everything sent for a while was lost (RFC 9002 §7.6): starts again from the least. **/
	public function onPersistentCongestion():Void {
		window = minimumWindow();
		__recoveryStart = -1.0;
		__epoch = -1.0;
	}

	// ---------------------------------------------------------- HyStart++

	/**
		An RTT sample, with the largest packet number it acknowledged and the
		next to be sent: while slow starting, a round trip that has grown
		says the path's queue is filling.
	**/
	public function onRtt(rtt:Float, acked:Float, nextPacketNumber:Float):Void {
		// Only the first slow start: after a loss the threshold is known.
		if (slowStartThreshold != Math.POSITIVE_INFINITY) {
			return;
		}
		if (__roundEnd < 0) {
			__roundEnd = nextPacketNumber;
		}
		if (rtt < __roundRtt) {
			__roundRtt = rtt;
		}
		__roundSamples++;
		if (__roundSamples >= RTT_SAMPLES) {
			if (__cssRounds >= 0) {
				if (__roundRtt < __cssBaseline) {
					// It came down again: the rise was no queue.
					__cssRounds = -1;
				}
			} else if (__lastRoundRtt != Math.POSITIVE_INFINITY) {
				var threshold:Float = __lastRoundRtt / RTT_DIVISOR;
				threshold = threshold < MIN_RTT_THRESHOLD ? MIN_RTT_THRESHOLD : threshold > MAX_RTT_THRESHOLD ? MAX_RTT_THRESHOLD : threshold;
				if (__roundRtt >= __lastRoundRtt + threshold) {
					__cssBaseline = __roundRtt;
					__cssRounds = 0;
				}
			}
		}
		if (acked + 1 >= __roundEnd) {
			__roundEnd = nextPacketNumber;
			__lastRoundRtt = __roundRtt;
			__roundRtt = Math.POSITIVE_INFINITY;
			__roundSamples = 0;
			if (__cssRounds >= 0 && ++__cssRounds > CSS_ROUNDS) {
				slowStartThreshold = window;
			}
		}
	}

	// ------------------------------------------------------------- pacing

	/** When `bytes` more may be sent: now, or a time to wait for. `rtt` is the smoothed RTT, or 0 before there is one. **/
	public function sendTime(bytes:Int, rtt:Float, now:Float):Float {
		if (rtt <= 0) {
			return now;
		}
		// A little faster than a window a round trip, or the pacer and not
		// the window would be the limit; twice in slow start, where the window doubles
		// in that time.
		__rate = (window < slowStartThreshold ? 2.0 : 1.25) * window / rtt;
		if (__budgetAt < 0) {
			__budget = BURST * maxDatagramSize;
		} else if (now > __budgetAt) {
			__budget += __rate * (now - __budgetAt);
			// What a quiet sender saves up is bounded. One this pacer held is
			// owed all of it: the timer that woke it may be late.
			var most:Float = BURST * maxDatagramSize;
			var tick:Float = 2 * PACING_INTERVAL * __rate;
			if (tick > most) {
				most = tick;
			}
			if (__held && most < window) {
				most = window;
			}
			if (__budget > most) {
				__budget = most;
			}
		}
		__budgetAt = now;
		if (__budget >= bytes) {
			__held = false;
			return now;
		}
		__held = true;
		var wait:Float = (bytes - __budget) / __rate;
		return now + (wait > PACING_INTERVAL ? wait : PACING_INTERVAL);
	}

	/** A packet of `bytes` the pacer paces has gone. **/
	public inline function onSent(bytes:Int):Void {
		__budget -= bytes;
	}

	// --------------------------------------------------------------- path

	/** Full packets are `size` bytes from here on. **/
	public function setMaxDatagramSize(size:Int):Void {
		maxDatagramSize = size;
		if (window < minimumWindow()) {
			window = minimumWindow();
		}
	}

	/** Another path: what this one knew says nothing of it. **/
	public function reset():Void {
		window = initialWindow();
		slowStartThreshold = Math.POSITIVE_INFINITY;
		__recoveryStart = -1.0;
		__wMax = 0.0;
		__before = 0.0;
		__epoch = -1.0;
		__idleSince = -1.0;
		__roundEnd = -1.0;
		__lastRoundRtt = Math.POSITIVE_INFINITY;
		__roundRtt = Math.POSITIVE_INFINITY;
		__roundSamples = 0;
		__cssRounds = -1;
		__budgetAt = -1.0;
		__held = false;
	}
}
