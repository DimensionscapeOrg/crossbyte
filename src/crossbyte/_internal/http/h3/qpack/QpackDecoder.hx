package crossbyte._internal.http.h3.qpack;

import crossbyte._internal.http.h2.hpack.HpackDynamicTable;
import crossbyte._internal.http.h2.hpack.HpackError;
import crossbyte._internal.http.h2.hpack.HpackHeader;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;

/**
	Decodes the field sections a peer sends (RFC 9204): the fields of each
	HEADERS frame, against the static table and the dynamic table the peer's
	encoder stream fills.

	The encoder stream and the request streams arrive in whatever order the
	network gives, so a field section may name entries that are yet to come:
	`decode` then answers null, and is to be asked again once `receive` has
	taken more of the encoder stream. At most `maxBlockedStreams` may wait so.

	What has to be said back, on the decoder stream, gathers in
	`takeOutput`.
**/
final class QpackDecoder {
	/** The table capacity offered to the peer: its encoder uses as much of it as it likes. **/
	public final maxTableCapacity:Int;

	/** How many streams may wait for the encoder stream at once. **/
	public final maxBlockedStreams:Int;

	/** The largest field section kept, as RFC 9114 §4.2.2 counts it: names, values and 32 bytes a field. **/
	public var maxFieldSectionSize:Int;

	/** Whether the last section decoded was larger than that: the fields given are then the first of it. **/
	public var truncated(default, null):Bool = false;

	/** The size of the last section decoded, as far as it was counted. **/
	public var sectionSize(default, null):Int = 0;

	/** Entries ever added to the table. **/
	public var insertCount(default, null):Int = 0;

	private final __table:HpackDynamicTable = new HpackDynamicTable(0);
	private final __reader:QpackReader = new QpackReader();
	private final __blocked:Map<Int, Bool> = new Map();
	private var __blockedCount:Int = 0;

	// An instruction of the encoder stream's that has not all arrived.
	private var __partial:Null<Bytes> = null;

	private var __out:BytesBuffer = new BytesBuffer();

	public function new(maxTableCapacity:Int, maxBlockedStreams:Int, maxFieldSectionSize:Int) {
		this.maxTableCapacity = maxTableCapacity;
		this.maxBlockedStreams = maxBlockedStreams;
		this.maxFieldSectionSize = maxFieldSectionSize;
	}

	/**
		The fields of the section in `block`, `length` bytes from `offset`, of
		the stream `streamId`; or null while entries it names have not
		arrived.
	**/
	public function decode(streamId:Int, block:Bytes, offset:Int, length:Int):Null<Array<HpackHeader>> {
		var reader:QpackReader = __reader;
		reader.reset(block, offset, offset + length);
		truncated = false;
		sectionSize = 0;
		try {
			var required:Int = __requiredInsertCount(reader.integer(8));
			var negative:Bool = !reader.atEnd && (reader.peek() & 0x80) != 0;
			var delta:Int = reader.integer(7);
			__whole(reader);
			if (required > insertCount) {
				__block(streamId);
				return null;
			}
			__unblock(streamId);
			var base:Int = negative ? required - delta - 1 : required + delta;
			if (base < 0) {
				throw new HpackError("a negative Base");
			}

			var fields:Array<HpackHeader> = [];
			var size:Int = 0;
			while (!reader.atEnd) {
				var field:HpackHeader = __field(reader, base, required);
				__whole(reader);
				if (truncated) {
					continue;
				}
				size += field.tableSize;
				sectionSize = size;
				if (size > maxFieldSectionSize) {
					truncated = true;
					continue;
				}
				fields.push(field);
			}
			if (required > 0) {
				// Section Acknowledgment.
				__integer(streamId, 7, 0x80);
			}
			return fields;
		} catch (error:HpackError) {
			throw new H3Error(QPACK_DECOMPRESSION_FAILED, "a field section could not be decoded: " + error.message);
		}
	}

	/** A field line's representation (RFC 9204 §4.5). **/
	private function __field(reader:QpackReader, base:Int, required:Int):HpackHeader {
		var first:Int = reader.peek();
		if ((first & 0x80) != 0) {
			// 1 T: indexed.
			var index:Int = reader.integer(6);
			return (first & 0x40) != 0 ? __static(index) : __dynamic(base - index - 1, required);
		}
		if ((first & 0x40) != 0) {
			// 01 N T: a literal with its name by reference.
			var index:Int = reader.integer(4);
			var name:String = ((first & 0x10) != 0 ? __static(index) : __dynamic(base - index - 1, required)).name;
			return new HpackHeader(name, reader.string(7, 0x7fffffff), (first & 0x20) != 0);
		}
		if ((first & 0x20) != 0) {
			// 001 N: a literal, name and all.
			var name:String = reader.string(3, 0x7fffffff);
			return new HpackHeader(name, reader.string(7, 0x7fffffff), (first & 0x10) != 0);
		}
		if ((first & 0x10) != 0) {
			// 0001: indexed, past the base.
			return __dynamic(base + reader.integer(4), required);
		}
		// 0000 N: a literal, its name by reference past the base.
		var name:String = __dynamic(base + reader.integer(3), required).name;
		return new HpackHeader(name, reader.string(7, 0x7fffffff), (first & 0x08) != 0);
	}

	private static inline function __whole(reader:QpackReader):Void {
		if (reader.short) {
			throw new HpackError("it ends partway through a field");
		}
	}

	private static function __static(index:Int):HpackHeader {
		if (index >= QpackStaticTable.LENGTH) {
			throw new HpackError('no entry $index in the static table');
		}
		return QpackStaticTable.FIELDS[index];
	}

	/** The entry `absolute`, counted from the first ever added, of a section allowed those before `required`. **/
	private function __dynamic(absolute:Int, required:Int):HpackHeader {
		var entry:Null<HpackHeader> = absolute >= 0 && absolute < required ? __table.get(insertCount - 1 - absolute) : null;
		if (entry == null) {
			throw new HpackError('no entry $absolute in the dynamic table');
		}
		return entry;
	}

	/** The Required Insert Count a section's prefix carries, unwrapped (RFC 9204 §4.5.1.1). **/
	private function __requiredInsertCount(encoded:Int):Int {
		if (encoded == 0) {
			return 0;
		}
		var maxEntries:Int = Std.int(maxTableCapacity / 32);
		var fullRange:Int = 2 * maxEntries;
		if (encoded > fullRange) {
			throw new HpackError("a Required Insert Count out of range");
		}
		var maxValue:Int = insertCount + maxEntries;
		var required:Int = Std.int(maxValue / fullRange) * fullRange + encoded - 1;
		if (required > maxValue) {
			if (required <= fullRange) {
				throw new HpackError("a Required Insert Count out of range");
			}
			required -= fullRange;
		}
		if (required == 0) {
			throw new HpackError("a Required Insert Count of zero, encoded as another");
		}
		return required;
	}

	private function __block(streamId:Int):Void {
		if (__blocked.exists(streamId)) {
			return;
		}
		if (__blockedCount >= maxBlockedStreams) {
			throw new HpackError("more streams wait for the encoder stream than were allowed to");
		}
		__blocked.set(streamId, true);
		__blockedCount++;
	}

	private function __unblock(streamId:Int):Void {
		if (__blockedCount > 0 && __blocked.remove(streamId)) {
			__blockedCount--;
		}
	}

	/** The stream was given up, whatever of it was read: its encoder is told so (Stream Cancellation). **/
	public function cancel(streamId:Int):Void {
		__unblock(streamId);
		if (maxTableCapacity > 0) {
			__integer(streamId, 6, 0x40);
		}
	}

	/**
		Takes `length` bytes of the peer's encoder stream, from `offset`.

		@return Whether entries were added, so that a section waiting for
			some may decode now.
	**/
	public function receive(data:Bytes, offset:Int, length:Int):Bool {
		if (__partial != null) {
			var joined:Bytes = Bytes.alloc(__partial.length + length);
			joined.blit(0, __partial, 0, __partial.length);
			joined.blit(__partial.length, data, offset, length);
			data = joined;
			offset = 0;
			length = joined.length;
			__partial = null;
		}
		var before:Int = insertCount;
		var reader:QpackReader = __reader;
		reader.reset(data, offset, offset + length);
		try {
			while (!reader.atEnd) {
				var start:Int = reader.position;
				__instruction(reader);
				if (reader.short) {
					// No more than one instruction, whose strings are held to
					// the table's capacity.
					__partial = data.sub(start, offset + length - start);
					break;
				}
			}
		} catch (error:HpackError) {
			throw new H3Error(QPACK_ENCODER_STREAM_ERROR, "the encoder stream could not be read: " + error.message);
		}
		var added:Int = insertCount - before;
		if (added > 0) {
			// Insert Count Increment.
			__integer(added, 6, 0x00);
		}
		return added > 0;
	}

	/** One instruction of the encoder stream (RFC 9204 §4.3), if all of it is here. **/
	private function __instruction(reader:QpackReader):Void {
		var first:Int = reader.peek();
		if ((first & 0x80) != 0) {
			// 1 T: insert, with its name by reference.
			var index:Int = reader.integer(6);
			if (reader.short) {
				return;
			}
			var name:String = ((first & 0x40) != 0 ? __static(index) : __relative(index)).name;
			var value:String = reader.string(7, __stringLimit());
			if (!reader.short) {
				__insert(new HpackHeader(name, value));
			}
		} else if ((first & 0x40) != 0) {
			// 01: insert, name and all.
			var name:String = reader.string(5, __stringLimit());
			if (reader.short) {
				return;
			}
			var value:String = reader.string(7, __stringLimit());
			if (!reader.short) {
				__insert(new HpackHeader(name, value));
			}
		} else if ((first & 0x20) != 0) {
			// 001: set the capacity.
			var capacity:Int = reader.integer(5);
			if (reader.short) {
				return;
			}
			if (capacity > maxTableCapacity) {
				throw new HpackError('a table capacity of $capacity, past the $maxTableCapacity offered');
			}
			__table.resize(capacity);
		} else {
			// 000: insert an entry again.
			var index:Int = reader.integer(5);
			if (!reader.short) {
				__insert(__relative(index));
			}
		}
	}

	// A string of an entry that fits the table, whichever way it is coded:
	// Huffman's longest codes are under four times what they stand for.
	private inline function __stringLimit():Int {
		return __table.capacity * 4;
	}

	/** The entry `index` back from the newest. **/
	private function __relative(index:Int):HpackHeader {
		var entry:Null<HpackHeader> = __table.get(index);
		if (entry == null) {
			throw new HpackError('no entry $index back in the dynamic table');
		}
		return entry;
	}

	private function __insert(entry:HpackHeader):Void {
		if (entry.tableSize > __table.capacity) {
			throw new HpackError("an entry larger than the table");
		}
		__table.add(entry);
		insertCount++;
	}

	private function __integer(value:Int, prefixBits:Int, pattern:Int):Void {
		var mask:Int = (1 << prefixBits) - 1;
		if (value < mask) {
			__out.addByte(pattern | value);
			return;
		}
		__out.addByte(pattern | mask);
		var rest:Int = value - mask;
		while (rest >= 0x80) {
			__out.addByte((rest & 0x7f) | 0x80);
			rest >>>= 7;
		}
		__out.addByte(rest);
	}

	/** What to send on the decoder stream, since this was last asked; null for nothing. **/
	public function takeOutput():Null<Bytes> {
		if (__out.length == 0) {
			return null;
		}
		var bytes:Bytes = __out.getBytes();
		__out = new BytesBuffer();
		return bytes;
	}
}
