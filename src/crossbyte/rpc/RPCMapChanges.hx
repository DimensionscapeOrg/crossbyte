package crossbyte.rpc;

import crossbyte.errors.ArgumentError;
import crossbyte.utils.Hash;
import haxe.ds.IntMap;
import haxe.ds.Vector;

/**
	Which entries changed from one frame of values to the next, and in which
	fields: worked out once, for every `RPCMapPatch.diffKeys` between the two.

	A server that keeps a frame of the world's values per tick sends each
	observer the difference from the frame it holds, and nearly every
	observer holds the frame before. So in a crowd, without this, `diffKeys`
	compares the same two values once for every observer who sees them.
	Given the changes, it compares nothing and looks nothing up for an entry
	both frames hold: one they name changed in the fields they name, and any
	other did not.

	```haxe
	import crossbyte.ds.IdList;
	import crossbyte.rpc.Float32;
	import crossbyte.rpc.RPCCodecs;
	import crossbyte.rpc.RPCMapChanges;
	import crossbyte.rpc.RPCMapPatch;
	import crossbyte.rpc.RPCStruct;
	import haxe.ds.IntMap;

	class NearbyShip implements RPCStruct {
		public var x:Float32 = 0;
		public var y:Float32 = 0;

		public function new() {}
	}
	```

	```haxe
	// Given before:IntMap<NearbyShip>, world:IntMap<NearbyShip>, patch:RPCMapPatch<NearbyShip>, seen:IdList, seeing:IdList.
	final changes = new RPCMapChanges(RPCCodecs.of(NearbyShip));
	changes.between(before, world);
	patch.diffKeys(before, seen, world, seeing, changes);
	```

	`between` compares each entry of the second frame with the first's. A
	server that makes each frame by copying the world's values can compare
	as it copies instead: `begin`, then `compare` for every key the two
	frames both hold. A value that has not changed can then go into the new
	frame as it is, the same object the frame before holds, rather than be
	copied.

	They hold for the two frames as they were: change either frame, and
	`begin` or `between` again. `diffKeys` uses them only when its base and
	current values are those two maps, and compares as it always does for
	any other pair: an observer further behind, or sent nothing yet.

	Allocates nothing once its table has grown to the most entries that
	changed in a tick.

	**Threading.** None: used by one thread at a time. Patches diffed from it
	on several threads need it not to change meanwhile.
**/
final class RPCMapChanges<V> {
	/** The values' codec, as the patches' own. **/
	public final codec:RPCCodec<V>;

	/** The frame they are from, or `null` before the first `begin`, and after `clear`. **/
	public var from(default, null):Null<IntMap<V>> = null;

	/** The frame they are to, or `null`. **/
	public var to(default, null):Null<IntMap<V>> = null;

	/** How many entries changed. **/
	public var count(default, null):Int = 0;

	// Open addressing: a key is at its slot or after it. A slot is in use
	// when its mark is the table's, so `begin` empties it by moving the mark.
	@:noCompletion private var __keys:Vector<Int>;
	@:noCompletion private var __masks:Vector<Int>;
	@:noCompletion private var __masksHigh:Vector<Int>;
	@:noCompletion private var __marks:Vector<Int>;
	@:noCompletion private var __mark:Int = 1;
	@:noCompletion private var __shift:Int = 26;
	@:noCompletion private final __wide:Bool;

	/**
		@param codec The values' codec: `RPCCodecs.of(NearbyShip)`.
		@throws ArgumentError For a `null` codec.
	**/
	public function new(codec:RPCCodec<V>) {
		if (codec == null) {
			throw new ArgumentError("An RPCMapChanges needs its values' codec: RPCCodecs.of(Type).");
		}
		this.codec = codec;
		__wide = codec.fieldCount > 32;
		__allocate(64);
	}

	/**
		Works out the changes from `from` to `to`: each entry of `to` that
		`from` holds too, compared.

		@throws ArgumentError For a `null` map.
	**/
	public function between(from:IntMap<V>, to:IntMap<V>):Void {
		begin(from, to);
		for (key => value in to) {
			final was:Null<V> = from.get(key);
			if (was != null) {
				compare(key, was, value);
			}
		}
	}

	/**
		Begins on the changes from `from` to `to`, with none yet: `compare`
		each key the two both hold, before any patch is diffed from them.

		@throws ArgumentError For a `null` map.
	**/
	public function begin(from:IntMap<V>, to:IntMap<V>):Void {
		if (from == null || to == null) {
			throw new ArgumentError("RPCMapChanges.begin needs the two frames.");
		}
		this.from = from;
		this.to = to;
		__empty();
	}

	/**
		Compares `was`, the value `from` holds under `key`, with `value`, the
		one `to` holds or is about to: notes which fields differ, and answers
		whether any do.

		@throws ArgumentError Before a `begin`, or for a `null` value.
	**/
	public function compare(key:Int, was:V, value:V):Bool {
		if (from == null) {
			throw new ArgumentError("RPCMapChanges.compare comes after begin, which names the two frames.");
		}
		if (was == null || value == null) {
			throw new ArgumentError('RPCMapChanges.compare needs both values of key $key.');
		}
		final mask:Int = codec.__mask(was, value);
		final high:Int = __wide ? codec.__maskHigh(was, value) : 0;
		if (mask == 0 && high == 0) {
			return false;
		}
		__put(key, mask, high);
		return true;
	}

	/** Whether the entry under `key` changed, as compared. **/
	public function changed(key:Int):Bool {
		return __find(key) >= 0;
	}

	/** Forgets the frames and their changes, so no patch takes them for any. **/
	public function clear():Void {
		from = null;
		to = null;
		__empty();
	}

	// ---------------------------------------------------------------- table

	/** The slot of `key`, or -1 when it did not change. **/
	@:noCompletion private function __find(key:Int):Int {
		final last:Int = __keys.length - 1;
		var at:Int = __slot(key);
		while (__marks[at] == __mark) {
			if (__keys[at] == key) {
				return at;
			}
			at = (at + 1) & last;
		}
		return -1;
	}

	private function __put(key:Int, mask:Int, high:Int):Void {
		if ((count + 1) * 2 > __keys.length) {
			__grow();
		}
		final last:Int = __keys.length - 1;
		var at:Int = __slot(key);
		while (__marks[at] == __mark && __keys[at] != key) {
			at = (at + 1) & last;
		}
		if (__marks[at] != __mark) {
			__marks[at] = __mark;
			__keys[at] = key;
			count++;
		}
		__masks[at] = mask;
		__masksHigh[at] = high;
	}

	private function __grow():Void {
		final keys:Vector<Int> = __keys, masks:Vector<Int> = __masks, highs:Vector<Int> = __masksHigh, marks:Vector<Int> = __marks, mark:Int = __mark;
		__allocate(keys.length * 2);
		count = 0;
		for (i in 0...keys.length) {
			if (marks[i] == mark) {
				__put(keys[i], masks[i], highs[i]);
			}
		}
	}

	private function __empty():Void {
		count = 0;
		__mark++;
		if (__mark == 0) {
			// Round the marks have come: none may still match.
			for (i in 0...__marks.length) {
				__marks[i] = 0;
			}
			__mark = 1;
		}
	}

	private function __allocate(capacity:Int):Void {
		__keys = new Vector(capacity);
		__masks = new Vector(capacity);
		__masksHigh = new Vector(capacity);
		__marks = new Vector(capacity);
		__shift = 32;
		while (1 << (32 - __shift) < capacity) {
			__shift--;
		}
		for (i in 0...capacity) {
			__keys[i] = 0;
			__masks[i] = 0;
			__masksHigh[i] = 0;
			__marks[i] = 0;
		}
		__mark = 1;
	}

	private inline function __slot(key:Int):Int {
		// Fibonacci hashing: the product's top bits.
		return Hash.mul32(key, 0x9E3779B1) >>> __shift;
	}
}
