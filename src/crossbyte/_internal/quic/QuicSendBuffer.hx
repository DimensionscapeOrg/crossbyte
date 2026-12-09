package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	What one side has written to a stream (or to a CRYPTO stream) and not yet
	had acknowledged: the bytes, where sending has reached, which ranges the
	peer has acknowledged and which were lost and must go again.

	Bytes are held from the lowest unacknowledged offset up, in one buffer
	that is compacted as the front is acknowledged, so a stream's memory is
	what is in flight plus what is waiting, not everything ever written.
**/
final class QuicSendBuffer {
	@:noCompletion private var __data:Bytes;

	/** The stream offset of `__data[0]`. **/
	@:noCompletion private var __base:Float = 0.0;

	@:noCompletion private var __length:Int = 0;

	/** Past the highest byte ever sent; lost bytes below it go again from `lost`. **/
	public var sentOffset(default, null):Float = 0.0;

	public final acked:QuicRangeSet = new QuicRangeSet();
	public final lost:QuicRangeSet = new QuicRangeSet();

	public var finWritten(default, null):Bool = false;
	public var finSent(default, null):Bool = false;
	public var finAcked(default, null):Bool = false;
	@:noCompletion private var __finLost:Bool = false;

	public function new(capacity:Int = 1024) {
		__data = Bytes.alloc(capacity);
	}

	/** The offset past the last byte written. **/
	public var writeOffset(get, never):Float;

	private inline function get_writeOffset():Float {
		return __base + __length;
	}

	/** Bytes held: written and not yet acknowledged. **/
	public var buffered(get, never):Int;

	private inline function get_buffered():Int {
		return __length;
	}

	public function write(source:Bytes, offset:Int, length:Int):Void {
		if (finWritten) {
			throw "the stream is already finished";
		}
		if (length <= 0) {
			return;
		}
		if (__length + length > __data.length) {
			var capacity:Int = __data.length * 2;
			while (capacity < __length + length) {
				capacity *= 2;
			}
			var grown:Bytes = Bytes.alloc(capacity);
			grown.blit(0, __data, 0, __length);
			__data = grown;
		}
		__data.blit(__length, source, offset, length);
		__length += length;
	}

	public inline function finish():Void {
		finWritten = true;
	}

	/** Whether there is anything to send, new data reaching at most `limit`. **/
	public function hasData(limit:Float):Bool {
		return !lost.isEmpty() || __finLost || (sentOffset < writeOffset && sentOffset < limit) || (finWritten && !finSent && sentOffset == writeOffset);
	}

	/**
		The next range to send, at most `maxLength` bytes, new data reaching at
		most `limit` (the flow control limit): lost bytes first, then new.
		False when there is nothing. Marks it sent.
	**/
	public function next(maxLength:Int, limit:Float, out:QuicChunk):Bool {
		if (!lost.isEmpty()) {
			var start:Float = lost.min();
			var end:Float = lost.endAt(0);
			if (end - start > maxLength) {
				end = start + maxLength;
			}
			lost.remove(start, end);
			out.offset = start;
			out.length = Std.int(end - start);
			out.fin = finWritten && end == writeOffset && (__finLost || finSent);
			if (out.fin) {
				__finLost = false;
			}
			return true;
		}
		if (__finLost && sentOffset == writeOffset) {
			__finLost = false;
			out.offset = writeOffset;
			out.length = 0;
			out.fin = true;
			return true;
		}
		var end:Float = writeOffset < limit ? writeOffset : limit;
		if (sentOffset < end) {
			var take:Float = end - sentOffset;
			if (take > maxLength) {
				take = maxLength;
			}
			out.offset = sentOffset;
			out.length = Std.int(take);
			sentOffset += take;
			out.fin = finWritten && sentOffset == writeOffset;
			if (out.fin) {
				finSent = true;
			}
			return true;
		}
		if (finWritten && !finSent && sentOffset == writeOffset) {
			finSent = true;
			out.offset = sentOffset;
			out.length = 0;
			out.fin = true;
			return true;
		}
		return false;
	}

	/** Copies `length` bytes from stream offset `offset` into `target`. **/
	public function copy(offset:Float, length:Int, target:Bytes, at:Int):Void {
		target.blit(at, __data, Std.int(offset - __base), length);
	}

	public function onAcked(offset:Float, length:Int, fin:Bool):Void {
		if (length > 0) {
			acked.add(offset, offset + length);
			lost.remove(offset, offset + length);
		}
		if (fin) {
			finAcked = true;
			__finLost = false;
		}
		// Free the acknowledged front.
		if (!acked.isEmpty() && acked.min() <= __base) {
			var front:Float = acked.endAt(0);
			if (front > __base) {
				var drop:Int = Std.int(front - __base);
				__data.blit(0, __data, drop, __length - drop);
				__length -= drop;
				__base = front;
				acked.removeBelow(front);
			}
		}
	}

	public function onLost(offset:Float, length:Int, fin:Bool):Void {
		if (length > 0) {
			var start:Float = offset < __base ? __base : offset;
			var end:Float = offset + length;
			if (end > start) {
				lost.add(start, end);
				// What was acknowledged meanwhile need not go again.
				for (i in 0...acked.count) {
					lost.remove(acked.startAt(i), acked.endAt(i));
				}
			}
		}
		if (fin && !finAcked) {
			__finLost = true;
		}
	}

	/** Whether everything written, and the end, has been acknowledged. **/
	public var allAcked(get, never):Bool;

	private inline function get_allAcked():Bool {
		return finWritten && finAcked && __length == 0;
	}
}

