package crossbyte._internal.quic;

/**
	A set of whole numbers kept as ranges: the packet numbers received, the
	stream bytes acknowledged, the bytes to send again.

	Ranges are half-open, `[start, end)`, sorted, and never touch: adding one
	that meets or overlaps another merges them. Numbers are `Float`, as
	everywhere in this package.

	`maxRanges` bounds how many ranges are kept, dropping the lowest first. A
	peer that leaves a gap after every packet it sends would otherwise grow
	the set without end; the received packet numbers are the one set a peer
	can shape that way.
**/
final class QuicRangeSet {
	/** `[start0, end0, start1, end1, ...]`, ascending. **/
	public final ranges:Array<Float> = [];

	public var maxRanges:Int;

	/** Where the lowest range kept began when `maxRanges` last dropped any, or -1: what lay below is forgotten. **/
	public var droppedBelow(default, null):Float = -1.0;

	public function new(maxRanges:Int = 0) {
		this.maxRanges = maxRanges;
	}

	public var count(get, never):Int;

	private inline function get_count():Int {
		return ranges.length >> 1;
	}

	public inline function isEmpty():Bool {
		return ranges.length == 0;
	}

	public inline function startAt(i:Int):Float {
		return ranges[i * 2];
	}

	public inline function endAt(i:Int):Float {
		return ranges[i * 2 + 1];
	}

	/** The lowest number in the set; only when not empty. **/
	public inline function min():Float {
		return ranges[0];
	}

	/** One past the highest number in the set; only when not empty. **/
	public inline function max():Float {
		return ranges[ranges.length - 1];
	}

	public function clear():Void {
		ranges.resize(0);
	}

	/** Adds `[start, end)`. **/
	public function add(start:Float, end:Float):Void {
		if (end <= start) {
			return;
		}
		var n:Int = count;
		// Most additions extend or follow the last range.
		if (n > 0 && start >= ranges[(n - 1) * 2]) {
			var lastEnd:Float = ranges[(n - 1) * 2 + 1];
			if (start <= lastEnd) {
				if (end > lastEnd) {
					ranges[(n - 1) * 2 + 1] = end;
				}
				return;
			}
			ranges.push(start);
			ranges.push(end);
			__bound();
			return;
		}
		// Find the first range ending at or after `start`.
		var i:Int = 0;
		while (i < n && ranges[i * 2 + 1] < start) {
			i++;
		}
		if (i == n || ranges[i * 2] > end) {
			ranges.insert(i * 2, end);
			ranges.insert(i * 2, start);
			__bound();
			return;
		}
		// Merge every range from i that `[start, end)` meets.
		var newStart:Float = start < ranges[i * 2] ? start : ranges[i * 2];
		var newEnd:Float = end;
		var j:Int = i;
		while (j < n && ranges[j * 2] <= end) {
			if (ranges[j * 2 + 1] > newEnd) {
				newEnd = ranges[j * 2 + 1];
			}
			j++;
		}
		ranges[i * 2] = newStart;
		ranges[i * 2 + 1] = newEnd;
		if (j > i + 1) {
			ranges.splice((i + 1) * 2, (j - i - 1) * 2);
		}
	}

	/** Removes `[start, end)`. **/
	public function remove(start:Float, end:Float):Void {
		if (end <= start) {
			return;
		}
		var i:Int = 0;
		while (i < count) {
			var s:Float = ranges[i * 2];
			var e:Float = ranges[i * 2 + 1];
			if (e <= start) {
				i++;
				continue;
			}
			if (s >= end) {
				break;
			}
			if (s < start && e > end) {
				// Split in two.
				ranges[i * 2 + 1] = start;
				ranges.insert((i + 1) * 2, e);
				ranges.insert((i + 1) * 2, end);
				return;
			}
			if (s < start) {
				ranges[i * 2 + 1] = start;
				i++;
			} else if (e > end) {
				ranges[i * 2] = end;
				return;
			} else {
				ranges.splice(i * 2, 2);
			}
		}
	}

	/** Removes everything below `value`. **/
	public function removeBelow(value:Float):Void {
		while (ranges.length > 0 && ranges[1] <= value) {
			ranges.splice(0, 2);
		}
		if (ranges.length > 0 && ranges[0] < value) {
			ranges[0] = value;
		}
	}

	public function contains(value:Float):Bool {
		var i:Int = count - 1;
		// From the top: the numbers asked about are mostly recent.
		while (i >= 0) {
			if (value >= ranges[i * 2]) {
				return value < ranges[i * 2 + 1];
			}
			i--;
		}
		return false;
	}

	/** Whether every number of `[start, end)` is in the set. **/
	public function covers(start:Float, end:Float):Bool {
		for (i in 0...count) {
			if (start >= ranges[i * 2] && end <= ranges[i * 2 + 1]) {
				return true;
			}
		}
		return end <= start;
	}

	@:noCompletion private function __bound():Void {
		if (maxRanges > 0 && count > maxRanges) {
			ranges.splice(0, (count - maxRanges) * 2);
			droppedBelow = ranges[0];
		}
	}
}
