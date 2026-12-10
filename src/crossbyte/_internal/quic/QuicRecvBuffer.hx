package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	A stream's (or a CRYPTO stream's) bytes as they arrive, in whatever order
	and with whatever repeats, put back in order for reading.

	Out-of-order data waits as chunks, each holding only bytes no other chunk
	or the read position already covers, so a retransmission or an overlap
	costs nothing to hold twice. How far ahead a peer may write is bounded by
	flow control, which the stream checks before it inserts anything.
**/
final class QuicRecvBuffer {
	/** Out-of-order chunks, sorted by offset, never overlapping. **/
	@:noCompletion private final __chunks:Array<RecvChunk> = [];

	/** Past the last byte read. **/
	public var readOffset(default, null):Float = 0.0;

	/** The highest offset any byte has reached. **/
	public var highestOffset(default, null):Float = 0.0;

	/** The stream's final size once the peer has said it; -1 until then. **/
	public var finalSize(default, null):Float = -1.0;

	public function new() {}

	/** Bytes held that have not been read. **/
	public var buffered(get, never):Int;

	private function get_buffered():Int {
		var total:Int = 0;
		for (c in __chunks) {
			total += c.length;
		}
		return total;
	}

	/**
		Records the stream's end at `size`. Returns false when that
		contradicts what is already known (another final size, or data past
		it): FINAL_SIZE_ERROR.
	**/
	public function setFinalSize(size:Float):Bool {
		if (finalSize >= 0 && finalSize != size) {
			return false;
		}
		if (size < highestOffset) {
			return false;
		}
		finalSize = size;
		return true;
	}

	/** Inserts `length` bytes of `source` from `at`, which belong at stream offset `offset`. **/
	public function insert(offset:Float, source:Bytes, at:Int, length:Int):Void {
		var end:Float = offset + length;
		if (end > highestOffset) {
			highestOffset = end;
		}
		if (discarding) {
			readOffset = highestOffset;
			return;
		}
		// What lies below the read position has been delivered already.
		if (offset < readOffset) {
			var skip:Int = Std.int(readOffset - offset);
			if (skip >= length) {
				return;
			}
			offset += skip;
			at += skip;
			length -= skip;
		}
		// Keep only the bytes no chunk holds yet, as the gaps between chunks.
		var i:Int = 0;
		while (length > 0) {
			while (i < __chunks.length && __chunks[i].offset + __chunks[i].length <= offset) {
				i++;
			}
			var gapEnd:Float = i < __chunks.length ? __chunks[i].offset : offset + length;
			if (gapEnd > offset) {
				var take:Int = Std.int((gapEnd < offset + length ? gapEnd : offset + length) - offset);
				__chunks.insert(i, new RecvChunk(offset, source.sub(at, take)));
				i++;
				offset += take;
				at += take;
				length -= take;
			}
			if (length <= 0 || i >= __chunks.length) {
				continue;
			}
			// Step over the chunk that holds these bytes already.
			var covered:Float = __chunks[i].offset + __chunks[i].length - offset;
			if (covered > 0) {
				var skip:Int = covered > length ? length : Std.int(covered);
				offset += skip;
				at += skip;
				length -= skip;
			}
			i++;
		}
	}

	/** Bytes readable in order now. **/
	public var readable(get, never):Int;

	private function get_readable():Int {
		var total:Int = 0;
		var at:Float = readOffset;
		for (c in __chunks) {
			if (c.offset != at) {
				break;
			}
			total += c.length;
			at += c.length;
		}
		return total;
	}

	/** Reads up to `length` bytes in order into `target`. Returns how many. **/
	public function read(target:Bytes, at:Int, length:Int):Int {
		var done:Int = 0;
		while (done < length && __chunks.length > 0 && __chunks[0].offset == readOffset) {
			var chunk:RecvChunk = __chunks[0];
			var take:Int = chunk.length < length - done ? chunk.length : length - done;
			target.blit(at + done, chunk.data, chunk.start, take);
			done += take;
			readOffset += take;
			if (take == chunk.length) {
				__chunks.shift();
			} else {
				chunk.skip(take);
			}
		}
		return done;
	}

	/** Whether every byte up to the final size has been read. **/
	public var finished(get, never):Bool;

	private inline function get_finished():Bool {
		return finalSize >= 0 && readOffset >= finalSize;
	}

	/** Whether what arrives is dropped, counted as read: see `discard`. **/
	public var discarding(default, null):Bool = false;

	/** Drops everything held, and whatever arrives from here: it will never be read. **/
	public function discard():Void {
		discarding = true;
		__chunks.resize(0);
		readOffset = highestOffset;
	}
}

/** Bytes from stream offset `offset`: those of `data` from `start`. **/
private final class RecvChunk {
	public var offset(default, null):Float;
	public var start(default, null):Int = 0;
	public var length(default, null):Int;
	public final data:Bytes;

	public function new(offset:Float, data:Bytes) {
		this.offset = offset;
		this.data = data;
		length = data.length;
	}

	/** Leaves out the first `count` bytes, which have been read. **/
	public inline function skip(count:Int):Void {
		offset += count;
		start += count;
		length -= count;
	}
}
