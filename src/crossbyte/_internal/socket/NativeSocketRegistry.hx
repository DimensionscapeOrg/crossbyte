package crossbyte._internal.socket;

// Not built for the browser: it polls OS socket descriptors, which a page does not have. The browser socket is driven by the runtime tick instead.
#if !js

import crossbyte.ds.Stack;
import crossbyte._internal.socket.poll.PollBackend;
import crossbyte._internal.socket.poll.PollBackendRegistry;
import sys.net.Socket;
import crossbyte.ds.DenseSet;

@:access(crossbyte.ds.DenseSet)
@:access(crossbyte.ds.Stack)
final class NativeSocketRegistry {
	@:noCompletion private var __set:DenseSet<Socket>;
	@:noCompletion private var __poll:PollBackend;
	// The factory this registry makes its backends with, taken once, so
	// growing makes more of the same backend rather than whatever was
	// installed since.
	@:noCompletion private var __factory:Null<Int->PollBackend>;
	@:noCompletion private var __isDirty:Bool = true;
	@:noCompletion private var __capacity:Int;
	@:noCompletion private var __deregisterQueue:Stack<Socket>;
	@:noCompletion private var __deregisterPending:DenseSet<Socket>;
	// Set while the poll's writable sockets are told, which the writable queue's
	// are told by the same call: see Socket.registryOnWritable.
	@:noCompletion public var __reportingWritable:Bool = false;
	@:noCompletion private var __writableQueue:Stack<Socket>;
	@:noCompletion private var __writableSwap:Stack<Socket>;
	@:noCompletion private var __readSnapshot:Array<Socket>;

	// Sockets watched for becoming writable: a connect in flight, finished
	// the moment the system says so rather than at the next tick. Polled from
	// a copy, since a connect that finishes leaves the set from inside the
	// dispatch that reports it.
	@:noCompletion private var __writeSet:DenseSet<Socket>;
	@:noCompletion private var __writeSnapshot:Array<Socket>;

	public var capacity(get, null):Int;
	public var size(get, null):Int;
	public var isEmpty(get, null):Bool;

	/**
		Given what a socket's handler threw, and that socket. Each handler is
		contained on its own, so one connection's bug is not the rest's:
		letting it propagate from inside the dispatch would skip every other
		ready socket this pass and take the runtime's loop down with it. Null
		rethrows instead, for a registry nothing is driving; a runtime sets
		this, and decides what becomes of the socket.
	**/
	public var onHandlerError:(error:Dynamic, socket:IPollableSocket) -> Void = null;

	/** What times each handler, where this registry's runtime is being profiled. **/
	@:noCompletion public var profiler:Null<crossbyte.profiler.Profiler> = null;

	/**
		Seconds spent blocked inside poll since the runtime last took it, so
		the POLL loop can tell the time it waited from the time it worked.
	**/
	@:noCompletion public var __waited:Float = 0.0;

	/**
		Whether a socket stopped reading in this update with its share of
		the pass taken and more likely waiting (see `Socket.READ_BUDGET`).
		The loops poll again at once while it is set, rather than wait the
		frame out with data in hand. Cleared as each update begins.
	**/
	@:noCompletion public var __moreToRead:Bool = false;

	// Sockets that stopped reading at their input limit, asked once a pass
	// whether to read again; null until one does. See InputPauseCheck.
	@:noCompletion private var __pausedInput:Array<InputPauseCheck> = null;

	// Sockets holding buffer storage from their traffic, asked every
	// QUIET_SWEEP seconds whether they have been quiet; see QuietRelease.
	@:noCompletion private var __holders:DenseSet<QuietRelease> = null;
	@:noCompletion private var __quietLeaving:Array<QuietRelease> = null;
	@:noCompletion private var __nextQuietSweep:Float = 0;

	/**
		How often the sockets holding storage are asked whether they have
		been quiet: one that read and wrote nothing for a whole interval lets
		go, five to ten seconds after it went quiet.
	**/
	@:noCompletion public static inline var QUIET_SWEEP:Float = 5.0;

	private inline function get_capacity():Int {
		return __capacity;
	}

	public inline function get_isEmpty():Bool {
		return __set.isEmpty && __writeSet.isEmpty;
	}

	private inline function get_size():Int {
		return __set.length;
	}

	#if (cpp && !crossbyte_keep_nofile)
	/**
		As the process starts, its soft limit on open descriptors is raised
		to the hard one, natively on Linux and macOS, as Go and the JVM do,
		so a shell's soft limit of 1,024 does not stop a server near a
		thousand connections whatever its hard limit allows. Nothing on
		Windows, which has no such limit. `-D crossbyte_keep_nofile` keeps the limit
		the process started with; see `ServerSocket.acceptFailures`.
	**/
	static function __init__():Void {
		crossbyte._internal.socket.NativeSocketOptions.raiseDescriptorLimit();
	}
	#end

	public inline function new(capacity:Int) {
		__capacity = capacity;
		__set = new DenseSet();
		__factory = PollBackendRegistry.current();
		__poll = PollBackendRegistry.createWith(__factory, __capacity);
		__deregisterQueue = new Stack();
		__deregisterPending = new DenseSet();
		__writableQueue = new Stack();
		__writableSwap = new Stack();
		__readSnapshot = [];
		__writeSet = new DenseSet();
		__writeSnapshot = null;
	}

	public inline function clear():Void {
		__set.clear();
		__pausedInput = null;
		__holders = null;
		__poll.dispose();
		__deregisterQueue.clear(true);
		__deregisterPending.clear();
		__writableQueue.clear();
		__writableSwap.clear();
		__readSnapshot.resize(0);
		__writeSet.clear();
		__writeSnapshot = null;
		__isDirty = true;
	}

	public inline function register(socket:Socket):Void {
		if (__deregisterPending.remove(socket)) {
			// Still in the set, but the backend was told it had gone: it
			// learns of it again from the next prepare.
			__isDirty = true;
			return;
		}

		if (__set.add(socket)) {
			__isDirty = true;
			__ensureCapacity();
		}
	}

	/**
		Stops watching `socket`. Every owner calls this before it closes the
		socket, and the backend is told at once, while the descriptor is still
		open; the set itself changes at the start of the next pass, since this
		may be called from inside the dispatch that walks it.
	**/
	public inline function deregister(socket:Socket):Void {
		var watched:Bool = false;
		if (__set.contains(socket) && __deregisterPending.add(socket)) {
			__deregisterQueue.push(socket);
			watched = true;
		}
		if (__writeSet.remove(socket)) {
			__isDirty = true;
			watched = true;
		}
		if (watched) {
			__poll.remove(socket);
		}
	}

	/**
		Reports `socket` to its `registryOnWritable` once it can be written
		to, until `unwatchWritable`: how a connect in flight is finished as
		soon as the system finishes it.
	**/
	public inline function watchWritable(socket:Socket):Void {
		if (__writeSet.add(socket)) {
			__isDirty = true;
			__ensureCapacity();
		}
	}

	public inline function unwatchWritable(socket:Socket):Void {
		if (__writeSet.remove(socket)) {
			__isDirty = true;
			// Watched for nothing now, rather than for reading alone.
			if (!__set.contains(socket) || __deregisterPending.contains(socket)) {
				__poll.remove(socket);
			}
		}
	}

	public inline function queueWritable(socket:Socket):Void {
		__writableQueue.push(socket);
	}

	@:noCompletion private inline function __onDeregisterSocket(s:Socket):Void {
		if (__deregisterPending.remove(s)) {
			__set.remove(s);
		}
	}
	/**
		`socket` has stopped reading at its input limit, and left the poll
		set's reads: from the next pass it is asked, once a pass, whether to
		read again, until it says no.
	**/
	/** `socket` holds buffer storage: asked from the next sweep whether it has been quiet. **/
	public function watchQuiet(socket:QuietRelease):Void {
		if (__holders == null) {
			__holders = new DenseSet();
			__quietLeaving = [];
			__nextQuietSweep = haxe.Timer.stamp() + QUIET_SWEEP;
		}
		__holders.add(socket);
	}

	/**
		`socket` is closing: no longer asked, nor held here, since a closed
		connection kept in the list until the next sweep would be kept from
		the collector with all it carried.
	**/
	public function unwatchQuiet(socket:QuietRelease):Void {
		if (__holders != null) {
			__holders.remove(socket);
		}
	}

	@:noCompletion private function __sweepQuiet():Void {
		var leaving:Array<QuietRelease> = __quietLeaving;
		for (socket in __holders) {
			if (!socket.__releaseIfQuiet()) {
				leaving.push(socket);
			}
		}
		for (socket in leaving) {
			__holders.remove(socket);
		}
		leaving.resize(0);
	}

	public function watchInputPause(socket:InputPauseCheck):Void {
		if (__pausedInput == null) {
			__pausedInput = [];
		}
		__pausedInput.push(socket);
	}

	@:noCompletion private function __checkPausedInput():Void {
		var paused:Array<InputPauseCheck> = __pausedInput;
		var kept:Int = 0;
		for (i in 0...paused.length) {
			var socket:InputPauseCheck = paused[i];
			if (socket.__inputStillPaused()) {
				paused[kept++] = socket;
			}
		}
		paused.resize(kept);
	}

	// No default for `timeout`: on the jvm an argument with one is an
	// object, boxed by every call, and this is called every frame.
	public #if final inline #end function update(timeout:Float):Void {
		__moreToRead = false;
		if (__holders != null && __holders.length > 0) {
			// The clock read only while a socket holds storage.
			var now:Float = haxe.Timer.stamp();
			if (now >= __nextQuietSweep) {
				__nextQuietSweep = now + QUIET_SWEEP;
				__sweepQuiet();
			}
		}
		if (__pausedInput != null && __pausedInput.length > 0) {
			// Before the poll: one that reads again is in this pass's set.
			__checkPausedInput();
		}
		if (!__writableQueue.isEmpty) {
			// Drained through a swap buffer, because a socket that is still
			// blocked re-queues itself from inside this dispatch. Iterating
			// the live queue and clearing it afterwards would throw those
			// away, and whatever they still held would be stranded with no
			// error and no close, indistinguishable from data never sent.
			var draining:Stack<Socket> = __writableQueue;
			__writableQueue = __writableSwap;
			__writableSwap = draining;

			// Walked here, not handed to forEach, which would make a closure for
			// every pass that had something to flush.
			var flushing:Array<Null<Socket>> = draining.__items;
			for (i in 0...draining.__top) {
				__onFlushSocket((flushing[i] : Socket));
			}
			draining.clear();
		}
		if (!__deregisterQueue.isEmpty) {
			var leaving:Array<Null<Socket>> = __deregisterQueue.__items;
			for (i in 0...__deregisterQueue.__top) {
				__onDeregisterSocket((leaving[i] : Socket));
			}
			__deregisterQueue.clear(true);
			__isDirty = true;
		}

		// Nothing watched, nothing to poll. The poll is a function of its own,
		// not returns from this one: `-D final` inlines update(), and Haxe
		// cannot inline a return from the middle of it.
		if (!__set.isEmpty || !__writeSet.isEmpty) {
			__pollAndDispatch(timeout);
		}
	}

	@:noCompletion private function __pollAndDispatch(timeout:Float):Void {
		if (__isDirty) {
			// Cleared first: a backend that throws here is replaced below, and
			// the replacement is prepared from these same lists.
			__isDirty = false;
			__readSnapshot = __set.keys;
			__writeSnapshot = __writeSet.isEmpty ? null : __writeSet.toArray();
			try {
				__poll.prepare(__readSnapshot, __writeSnapshot);
			} catch (error:Dynamic) {
				__fallBack(error);
			}
		}

		try {
			if (timeout > 0) {
				// Timed only when it can block, which is the POLL loop's case;
				// the DEFAULT loop's per-frame poll pays nothing for it.
				var waitStart:Float = haxe.Timer.stamp();
				__poll.events(timeout);
				__waited += haxe.Timer.stamp() - waitStart;
			} else {
				__poll.events(timeout);
			}
		} catch (error:Dynamic) {
			// Nothing is dispatched from a poll that failed; the next pass
			// polls with the replacement.
			__fallBack(error);
			return;
		}

		for (i in __poll.readIndexes) {
			if (i == -1) {
				break;
			}
			__dispatchReadable(__readSnapshot[i]);
		}

		var watched:Array<Socket> = __writeSnapshot;
		if (watched != null) {
			__reportingWritable = true;
			for (i in __poll.writeIndexes) {
				if (i == -1) {
					break;
				}
				__dispatchWritable(watched[i]);
			}
			__reportingWritable = false;
		}
	}

	/**
		A backend that failed to prepare or to poll is replaced by the built-in
		one, prepared from the lists it was given, and the failure logged: left
		in place, it would fail the same way every pass and nothing would be
		polled again. The registry keeps the built-in one from then on,
		growing included.
	**/
	@:noCompletion private function __fallBack(error:Dynamic):Void {
		crossbyte.utils.Logger.warn("The poll backend failed and was replaced by the built-in one: " + Std.string(error));
		var failed:PollBackend = __poll;
		__poll = new HaxePollBackend(__capacity);
		__factory = null;
		try {
			failed.dispose();
		} catch (_:Dynamic) {}
		__poll.prepare(__readSnapshot, __writeSnapshot);
	}

	@:noCompletion private inline function __ensureCapacity():Void {
		// Both lists count: a backend is prepared with the two together, and
		// refuses more than it was made for.
		if (__set.length + __writeSet.length > __capacity) {
			__grow();
		}
	}

	@:noCompletion private function __grow():Void {
		__capacity = Math.ceil(__capacity * 1.5);
		__isDirty = true;

		// A backend that can grow in place keeps what it holds per descriptor.
		if (Std.isOfType(__poll, PollBackendGrowable)) {
			var growable:PollBackendGrowable = cast __poll;
			if (growable.grow(__capacity)) {
				return;
			}
		}

		// The new one made before the old one goes, and by the factory this
		// registry was made with, so a runtime is never left without a
		// backend, nor moved onto another partway through its run.
		var next:PollBackend = PollBackendRegistry.createWith(__factory, __capacity);
		var old:PollBackend = __poll;
		__poll = next;
		old.dispose();
	}

	/**
		Runs a socket's handler timed, for the profiler: the name is that of
		the class that owns the socket, found only for one worth recording.
	**/
	@:noCompletion private function __callProfiled(timing:crossbyte.profiler.Profiler, cb:IPollableSocket, writable:Bool):Void {
		var mark:Int = timing.__enter(crossbyte.profiler.Profiler.COUNT_SOCKET);
		try {
			if (writable) {
				cb.registryOnWritable();
			} else {
				cb.registryOnReadable();
			}
		} catch (error:Dynamic) {
			__handlerThrew(error, cb);
		}
		if (timing.__left(mark)) {
			var type:Null<Class<Dynamic>> = Type.getClass(cb);
			var name:Null<String> = type == null ? null : Type.getClassName(type);
			timing.__record((name == null ? "Socket" : name.substr(name.lastIndexOf(".") + 1)) + (writable ? " writable" : " readable"));
		}
	}

	@:noCompletion private inline function __dispatchReadable(socket:Socket):Void {
		var cb:IPollableSocket = cast socket.custom;
		if (cb != null && !cb.registryClosed) {
			var timing:Null<crossbyte.profiler.Profiler> = profiler;
			if (timing != null) {
				__callProfiled(timing, cb, false);
			} else {
				try {
					cb.registryOnReadable();
				} catch (error:Dynamic) {
					__handlerThrew(error, cb);
				}
			}
		}
	}

	@:noCompletion private inline function __dispatchWritable(socket:Socket):Void {
		// Only while it is still watched: a connect finished by the readable
		// dispatch above has already been announced.
		if (__writeSet.contains(socket)) {
			var cb:IPollableSocket = cast socket.custom;
			if (cb != null && !cb.registryClosed) {
				var timing:Null<crossbyte.profiler.Profiler> = profiler;
				if (timing != null) {
					__callProfiled(timing, cb, true);
				} else {
					try {
						cb.registryOnWritable();
					} catch (error:Dynamic) {
						__handlerThrew(error, cb);
					}
				}
			}
		}
	}

	@:noCompletion private inline function __onFlushSocket(socket:Socket):Void {
		var cb:IPollableSocket = cast socket.custom;
		if (cb != null && !cb.registryClosed) {
			var timing:Null<crossbyte.profiler.Profiler> = profiler;
			if (timing != null) {
				__callProfiled(timing, cb, true);
			} else {
				try {
					cb.registryOnWritable();
				} catch (error:Dynamic) {
					__handlerThrew(error, cb);
				}
			}
		}
	}

	@:noCompletion private function __handlerThrew(error:Dynamic, socket:IPollableSocket):Void {
		if (onHandlerError != null) {
			onHandlerError(error, socket);
			return;
		}

		#if cpp
		cpp.Lib.rethrow(error);
		#else
		throw error;
		#end
	}
}
#end
