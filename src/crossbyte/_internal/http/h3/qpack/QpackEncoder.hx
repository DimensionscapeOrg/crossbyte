package crossbyte._internal.http.h3.qpack;

import crossbyte._internal.http.h2.hpack.HpackHuffman;
import crossbyte._internal.http.h2.hpack.HpackHeader;
import haxe.io.Bytes;

/**
	Encodes field sections with QPACK's static table and literals, as nginx
	and quic-go encode theirs: no entries of its own go into the peer's
	dynamic table, so no section ever waits for another stream, and nothing
	of a credential is left in a table.

	`begin`, a `field` for each field, and the section is the first
	`length` bytes of `block`, until the next `begin`.
**/
final class QpackEncoder {
	public var block(default, null):Bytes = Bytes.alloc(512);
	public var length(default, null):Int = 0;

	public function new() {}

	public function begin():Void {
		// Required Insert Count 0, Base 0: no dynamic table.
		__room(2);
		block.set(0, 0);
		block.set(1, 0);
		length = 2;
	}

	/** Adds `name: value`; `sensitive` forbids what passes it on from indexing it. **/
	public function field(name:String, value:String, sensitive:Bool = false):Void {
		var found:Int = QpackStaticTable.find(name, value);
		if (found >= 0 && !sensitive) {
			__integer(found, 6, 0xc0);
			return;
		}
		if (found != -1) {
			__integer(found >= 0 ? found : -2 - found, 4, sensitive ? 0x70 : 0x50);
		} else {
			__string(name, 3, sensitive ? 0x30 : 0x20);
		}
		__string(value, 7, 0x00);
	}

	/** Adds `:status`. **/
	public function status(status:Int):Void {
		var index:Int = QpackStaticTable.status(status);
		if (index >= 0) {
			__integer(index, 6, 0xc0);
		} else {
			field(":status", Std.string(status));
		}
	}

	/** `fields` as a section of their own. **/
	public function encode(fields:Array<HpackHeader>):Bytes {
		begin();
		for (f in fields) {
			field(f.name, f.value, f.sensitive);
		}
		return block.sub(0, length);
	}

	private function __string(value:String, prefixBits:Int, pattern:Int):Void {
		var raw:Bytes = Bytes.ofString(value);
		if (HpackHuffman.encodedLength(raw) < raw.length) {
			var coded:Bytes = HpackHuffman.encode(raw);
			__integer(coded.length, prefixBits, pattern | (1 << prefixBits));
			__bytes(coded);
		} else {
			__integer(raw.length, prefixBits, pattern);
			__bytes(raw);
		}
	}

	private function __integer(value:Int, prefixBits:Int, pattern:Int):Void {
		__room(6);
		var mask:Int = (1 << prefixBits) - 1;
		if (value < mask) {
			block.set(length++, pattern | value);
			return;
		}
		block.set(length++, pattern | mask);
		var rest:Int = value - mask;
		while (rest >= 0x80) {
			block.set(length++, (rest & 0x7f) | 0x80);
			rest >>>= 7;
		}
		block.set(length++, rest);
	}

	private function __bytes(bytes:Bytes):Void {
		__room(bytes.length);
		block.blit(length, bytes, 0, bytes.length);
		length += bytes.length;
	}

	private function __room(count:Int):Void {
		var size:Int = block.length;
		while (size < length + count) {
			size *= 2;
		}
		if (size > block.length) {
			var grown:Bytes = Bytes.alloc(size);
			grown.blit(0, block, 0, length);
			block = grown;
		}
	}
}
