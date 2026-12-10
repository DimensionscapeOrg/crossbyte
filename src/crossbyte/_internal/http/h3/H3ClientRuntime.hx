package crossbyte._internal.http.h3;

// Not built for JavaScript, whose one thread loads where it is.
#if (target.threaded && !js)
import crossbyte.core.CrossByte;
import crossbyte.events.Event;
import sys.thread.Mutex;

/**
	The runtime the HTTP/3 connections of this process's loads run on.

	A load waits on a thread of its own, and a QUIC connection has timers to
	keep and acknowledgements to send whether or not anyone waits on it: so
	the connections have a runtime, made for the first load and ended once
	there has been neither a load nor a connection for a while.
**/
final class H3ClientRuntime {
	/** Seconds it outlives its last connection. **/
	static inline var LINGER:Float = 10.0;

	private static var __current:Null<H3ClientRuntime> = null;

	private static final __lock:Mutex = new Mutex();

	private final __runtime:CrossByte;
	private var __pool:Null<H3ClientPool> = null;

	// Loads posted here and not yet done. Under the lock.
	private var __loads:Int = 0;

	// Those running, on the runtime's own thread.
	private final __running:Array<H3ClientLoad> = [];
	private var __timer:Int = -1;

	private function new() {
		__runtime = CrossByte.__makeService((child) -> child.addEventListener(Event.EXIT, _ -> __exited()));
	}

	/** Starts `load`, whose `onDone` is called on this runtime's thread. **/
	public static function start(load:H3ClientLoad):Void {
		while (true) {
			var here:Null<H3ClientRuntime> = __enter();
			if (here == null) {
				// Made outside the lock; one another thread made meanwhile wins.
				var made:H3ClientRuntime = new H3ClientRuntime();
				__acquire();
				var first:Bool = __current == null;
				if (first) {
					__current = made;
				}
				__release();
				if (!first) {
					made.__runtime.exit();
				}
				continue;
			}
			if (here.__runtime.post(() -> here.__run(load))) {
				return;
			}
			// Exited, from outside.
			__acquire();
			here.__loads--;
			if (__current == here) {
				__current = null;
			}
			__release();
		}
	}

	/** Gives `load` up, wherever it has got to. **/
	public static function cancel(load:H3ClientLoad, reason:String):Void {
		__acquire();
		var here:Null<H3ClientRuntime> = __current;
		__release();
		if (here != null) {
			here.__runtime.post(() -> load.cancel(reason));
		}
	}

	/** The runtime there is, a load counted on it, or null. **/
	private static function __enter():Null<H3ClientRuntime> {
		__acquire();
		var here:Null<H3ClientRuntime> = __current;
		if (here != null) {
			here.__loads++;
		}
		__release();
		return here;
	}

	private function __run(load:H3ClientLoad):Void {
		if (__pool == null) {
			__pool = new H3ClientPool();
			__pool.onEmpty = __settle;
		}
		__running.push(load);
		var done:Null<Void->Void> = load.onDone;
		load.onDone = () -> {
			__running.remove(load);
			__acquire();
			__loads--;
			__release();
			done();
			__settle();
		};
		load.start(__pool);
	}

	/** Ends this runtime a while after nothing is left on it. **/
	private function __settle():Void {
		if (__timer >= 0 || __running.length > 0 || !__pool.isEmpty) {
			return;
		}
		__timer = @:privateAccess __runtime.__timer.setTimeout(LINGER, () -> {
			__timer = -1;
			if (__running.length > 0 || !__pool.isEmpty) {
				return;
			}
			__acquire();
			var unused:Bool = __loads == 0;
			if (unused && __current == this) {
				__current = null;
			}
			__release();
			if (unused) {
				__runtime.exit();
			}
		});
	}

	/** The program is ending, or this has gone unused. **/
	private function __exited():Void {
		__acquire();
		if (__current == this) {
			__current = null;
		}
		__release();
		for (load in __running.copy()) {
			load.cancel("The application is exiting");
		}
		if (__pool != null) {
			__pool.close();
		}
	}

	private static inline function __acquire():Void {
		__lock.acquire();
	}

	private static inline function __release():Void {
		__lock.release();
	}
}
#end
