package crossbyte.http;

#if target.threaded
import sys.thread.Mutex;
#end

/**
 * Registry for optional HTTP client backends such as HTTP/2 or HTTP/3.
 *
 * Backends are normally registered once during startup, but `resolve()`
 * runs on whichever thread is making a request, so mutation and lookup are
 * synchronized: an unguarded array can be reallocated mid-read by a
 * concurrent `register()`, which on a native target is a use-after-free
 * rather than a merely stale result.
 */
class HTTPBackendRegistry {
	private static var __backends:Array<HTTPBackend> = [];

	#if target.threaded
	private static final __lock:Mutex = new Mutex();
	#end

	public static function register(backend:HTTPBackend):Void {
		if (backend == null) {
			return;
		}

		__acquire();
		__add(backend);
		__release();
	}

	/** Adds `backend` unless it is there already. Under the lock. */
	private static function __add(backend:HTTPBackend):Void {
		if (__backends.indexOf(backend) < 0) {
			// Replace rather than push so a concurrent resolve() keeps
			// iterating the snapshot it already holds.
			var updated:Array<HTTPBackend> = __backends.copy();
			updated.push(backend);
			__backends = updated;
		}
	}

	public static function unregister(backend:HTTPBackend):Bool {
		if (backend == null) {
			return false;
		}

		__acquire();
		var updated:Array<HTTPBackend> = __backends.copy();
		var removed:Bool = updated.remove(backend);
		if (removed) {
			__backends = updated;
		}
		__release();

		return removed;
	}

	/**
	 * Whether an unresolved HTTP/2 or HTTP/3 request may fall back to the
	 * bundled backend for it.
	 *
	 * On by default, because a program that asked for HTTP/2 and got told to
	 * register a class shipped in the same library has been given a chore, not
	 * a choice. Set it to `false` before the first request to guarantee that
	 * only backends you registered are ever used.
	 *
	 * The cost is that `crossbyte.http.HTTP2Backend` and `HTTP3Backend`, and
	 * the protocols behind them, are reachable from here, so they link into
	 * any build that makes HTTP requests at all rather than only into ones
	 * that ask for them. Measured natively at roughly 170 KB for HTTP/2, and
	 * 0.9 MB for HTTP/3 and the QUIC and TLS under it.
	 *
	 * Setting this to `false` stops the registration but not the linkage: the
	 * reference still exists, so the code is still reachable. Compile with
	 * `-D crossbyte_no_http2` or `-D crossbyte_no_http3` to remove the
	 * reference entirely and let dead code elimination take the subsystem
	 * with it. Explicit registration keeps working either way, because the
	 * reference is then the caller's own.
	 */
	public static var autoRegisterBundled:Bool = true;

	// The versions whose bundled backend has been registered.
	private static var __bundled:Array<HTTPVersion> = [];

	public static function resolve(version:HTTPVersion):Null<HTTPBackend> {
		var found:Null<HTTPBackend> = __search(version);
		if (found != null) {
			return found;
		}

		if (!__registerBundled(version)) {
			return null;
		}

		return __search(version);
	}

	/**
	 * Registers the bundled backend for `version`, once, if there is one.
	 * Returns whether it has been registered (by this call or by any other),
	 * so the caller searches again.
	 *
	 * Registered rather than returned directly so an explicitly registered
	 * backend still wins: `__search` walks newest first, so anything the
	 * caller adds afterwards takes precedence over this.
	 *
	 * The flag and the backend change under one hold of the lock, so a
	 * thread arriving in between cannot find the flag set and no backend.
	 * It answers true when another thread did the registering too, since
	 * this caller's search ran before it.
	 */
	private static function __registerBundled(version:HTTPVersion):Bool {
		#if !js
		if (!autoRegisterBundled || __bundledFor(version) == null) {
			return false;
		}

		__acquire();
		if (__bundled.indexOf(version) < 0) {
			__bundled.push(version);
			__add(__bundledFor(version));
		}
		__release();
		return true;
		#else
		return false;
		#end
	}

	/** A bundled backend for `version`, or null when there is none here. **/
	private static function __bundledFor(version:HTTPVersion):Null<HTTPBackend> {
		#if (!js && !crossbyte_no_http2)
		if (version == HTTPVersion.HTTP_2) {
			return new HTTP2Backend();
		}
		#end
		#if (!js && !crossbyte_no_http3)
		if (version == HTTPVersion.HTTP_3 && HTTP3Backend.isSupported) {
			return new HTTP3Backend();
		}
		#end
		return null;
	}

	private static function __search(version:HTTPVersion):Null<HTTPBackend> {
		__acquire();
		var snapshot:Array<HTTPBackend> = __backends;
		__release();

		var index:Int = snapshot.length - 1;
		while (index >= 0) {
			var backend = snapshot[index];
			if (backend.supports(version)) {
				return backend;
			}
			index--;
		}

		return null;
	}

	public static function isRegistered(version:HTTPVersion):Bool {
		return resolve(version) != null;
	}

	@:noCompletion public static function clear():Void {
		__acquire();
		__backends = [];
		// Cleared too, or a test that empties the registry would find the
		// bundled backend permanently absent rather than re-registered on
		// demand like it is in a fresh process.
		__bundled = [];
		__release();
	}

	@:noCompletion private static inline function __acquire():Void {
		#if target.threaded
		__lock.acquire();
		#end
	}

	@:noCompletion private static inline function __release():Void {
		#if target.threaded
		__lock.release();
		#end
	}
}
