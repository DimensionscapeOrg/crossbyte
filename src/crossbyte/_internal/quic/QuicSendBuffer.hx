package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	What one side has written to a stream (or to a CRYPTO stream) and not yet
	had acknowledged: the bytes, where sending has reached, which ranges the
	peer has acknowledged and which were lost and must go again.

	Bytes are held from the lowest unacknowledged offset up, in one buffer
	whose acknowledged front is reclaimed once it is at least half of what is
	there, so a stream's memory is at most twice what is in flight and
	waiting, and each byte is moved no more than a time or two. Moving the
	rest down at every acknowledgement cost a 5 MB send gigabytes of copying.
**/
final class QuicSendBuffer {
	/** Storage an emptied buffer keeps for what is written next; more is let go. **/
	static inline var MAX_IDLE:Int = 65536;

	@:noCompletion private var __data:Bytes;

	/** The stream offset of the first byte held, and where in `__data` it is. **/
	@:noCompletion private var __base:Float = 0.0;

	@:noCompletion private var __start:Int = 0;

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

	/** Bytes written and never yet sent. **/
	public var unsent(get, never):Int;

	private inline function get_unsent():Int {
		return Std.int(writeOffset - sentOffset);
	}

	public function write(source:Bytes, offset:Int, length:Int):Void {
		if (finWritten) {
			throw "the stream is already finished";
		}
		if (length <= 0) {
			return;
		}
		if (__start + __length + length > __data.length) {
			var target:Bytes = __data;
			if (__length + length > __data.length || __start < __length) {
				var capacity:Int = __data.length * 2;
				while (capacity < __length + length) {
					capacity *= 2;
				}
				target = Bytes.alloc(capacity);
			}
			target.blit(0, __data, __start, __length);
			__data = target;
			__start = 0;
		}
		__data.blit(__start + __length, source, offset, length);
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
		target.blit(at, __data, __start + Std.int(offset - __base), length);
	}

	public function onAcked(offset:Float, length:Int, fin:Bool):Void {
		// Below the front is let go already: a second acknowledgement of it
		// (the packet that first carried it, after the one that carried it
		// again) would sit beneath the front, which reads only the lowest
		// range, and the front would never move again.
		var start:Float = offset < __base ? __base : offset;
		var end:Float = offset + length;
		if (end > start) {
			acked.add(start, end);
			lost.remove(start, end);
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
				__start += drop;
				__length -= drop;
				__base = front;
				acked.removeBelow(front);
				if (__length == 0) {
					__start = 0;
					if (__data.length > MAX_IDLE) {
						__data = Bytes.alloc(1024);
					}
				} else if (__start >= __length) {
					__data.blit(0, __data, __start, __length);
					__start = 0;
				}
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

