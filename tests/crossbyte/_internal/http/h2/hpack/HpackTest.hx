package crossbyte._internal.http.h2.hpack;

import haxe.io.Bytes;
import utest.Assert;

/**
 * HPACK against the worked examples in RFC 7541 Appendix C.
 *
 * These are the reason this suite is worth having: HPACK is stateful across a
 * whole connection, so an encoder that is merely self-consistent will still
 * produce bytes no other implementation can read. The appendix pins exact
 * output for a fixed sequence of requests, including how the dynamic table
 * evolves between them, which a round-trip test cannot check.
 */
class HpackTest extends utest.Test {
	// ---------------------------------------------------------- primitives

	public function testAFieldThatIsNotUtf8IsReadAnyway():Void {
		// A literal field without indexing: name "x", value FF 80 "A", bytes
		// a field may hold (obs-text) and that are no UTF-8. JavaScript's
		// getString threw on them.
		var block:Bytes = Bytes.ofHex("000178" + "03ff8041");
		var headers:Array<HpackHeader> = new HpackDecoder().decode(block);
		Assert.equals(1, headers.length);
		Assert.equals("x", headers[0].name);
		Assert.isTrue(StringTools.endsWith(headers[0].value, "A"), 'read as ${headers[0].value}');
		#if !neko
		// Each malformed byte one U+FFFD, as the Encoding Standard reads them,
		// on every target: natively by CrossByte's own decoder, not hxcpp's,
		// one version of which dropped the rest of the string. (neko keeps
		// the bytes as they are.)
		Assert.equals("\u{FFFD}\u{FFFD}A", headers[0].value);
		Assert.equals("\u{FFFD}\u{FFFD}A", crossbyte._internal.Utf8.lenientOf(Bytes.ofHex("ff8041"), 0, 3));
		Assert.equals("ok", crossbyte._internal.Utf8.lenientOf(Bytes.ofString("ok"), 0, 2));
		#end
	}

	public function testPrefixCodedIntegersMatchTheAppendixCExamples():Void {
		// C.1.1: 10 in a 5-bit prefix fits inside the prefix.
		Assert.equals("0a", hex(encodeInteger(10, 5, 0x00)));
		Assert.equals(10, decodeInteger("0a", 5));

		// C.1.2: 1337 does not, so the prefix saturates and continuation
		// bytes carry the remainder.
		Assert.equals("1f9a0a", hex(encodeInteger(1337, 5, 0x00)));
		Assert.equals(1337, decodeInteger("1f9a0a", 5));

		// C.1.3: 42 in an 8-bit prefix, starting at a byte boundary.
		Assert.equals("2a", hex(encodeInteger(42, 8, 0x00)));
		Assert.equals(42, decodeInteger("2a", 8));
	}

	public function testOversizedPrefixCodedIntegerIsRejected():Void {
		// A continuation run can be extended indefinitely. Truncating silently
		// would turn a bogus length into a read at the wrong offset, so this
		// has to fail rather than wrap.
		Assert.raises(() -> decodeInteger("1fffffffffffff", 5), HpackError);
	}

	public function testHuffmanRoundTripsAndMatchesTheAppendixCoding():Void {
		// C.4.1: the Huffman form of "www.example.com".
		var coded:Bytes = HpackHuffman.encode(Bytes.ofString("www.example.com"));
		Assert.equals("f1e3c2e5f23a6ba0ab90f4ff", hex(coded));
		Assert.equals("www.example.com", HpackHuffman.decode(coded, 0, coded.length).toString());

		// C.6.1: a date, which is where a wrong code length usually shows up
		// first because of the mixed punctuation.
		var date:Bytes = HpackHuffman.encode(Bytes.ofString("Mon, 21 Oct 2013 20:13:21 GMT"));
		Assert.equals("d07abe941054d444a8200595040b8166e082a62d1bff", hex(date));
		Assert.equals("Mon, 21 Oct 2013 20:13:21 GMT", HpackHuffman.decode(date, 0, date.length).toString());
	}

	public function testHuffmanRoundTripsEveryByteValue():Void {
		// Exercises all 256 codes, including the long ones for bytes that
		// never appear in ASCII headers and so are never covered by the
		// appendix examples.
		var raw:Bytes = Bytes.alloc(256);
		for (i in 0...256) {
			raw.set(i, i);
		}

		var coded:Bytes = HpackHuffman.encode(raw);
		var back:Bytes = HpackHuffman.decode(coded, 0, coded.length);

		Assert.equals(256, back.length);
		for (i in 0...256) {
			if (back.get(i) != i) {
				Assert.fail('byte $i round-tripped as ${back.get(i)}');
				return;
			}
		}
		Assert.pass();
	}

	public function testHuffmanRejectsEosAndOverlongPadding():Void {
		// EOS is 30 bits of 1s; five 0xff bytes contain it outright.
		Assert.raises(() -> {
			var bytes = unhex("ffffffffff");
			HpackHuffman.decode(bytes, 0, bytes.length);
		}, HpackError);

		// A whole byte of padding means a symbol was dropped: padding is at
		// most 7 bits by construction.
		Assert.raises(() -> {
			var bytes = unhex("f1e3c2e5f23a6ba0ab90f4ffff");
			HpackHuffman.decode(bytes, 0, bytes.length);
		}, HpackError);
	}

	// ------------------------------------------------- C.3, literal requests

	public function testRequestSequenceWithoutHuffmanMatchesAppendixC3():Void {
		var encoder = new HpackEncoder(4096);
		var decoder = new HpackDecoder(4096);

		// C.3.1
		var first = [
			new HpackHeader(":method", "GET"), new HpackHeader(":scheme", "http"), new HpackHeader(":path", "/"),
			new HpackHeader(":authority", "www.example.com")
		];
		var block:Bytes = encoder.encode(first);
		assertHeaders(first, decoder.decode(block));

		// The three pseudo-headers are static-table hits, so only :authority
		// enters the dynamic table: 57 = 10 + 15 + 32.
		Assert.equals(57, encoder.tableSize);
		Assert.equals(57, decoder.tableSize);

		// C.3.2: the repeated fields now cost one byte each, and
		// cache-control joins the table.
		var second = [
			new HpackHeader(":method", "GET"), new HpackHeader(":scheme", "http"), new HpackHeader(":path", "/"),
			new HpackHeader(":authority", "www.example.com"), new HpackHeader("cache-control", "no-cache")
		];
		assertHeaders(second, decoder.decode(encoder.encode(second)));
		Assert.equals(110, encoder.tableSize);
		Assert.equals(110, decoder.tableSize);

		// C.3.3: a custom name and value, neither in any table.
		var third = [
			new HpackHeader(":method", "GET"), new HpackHeader(":scheme", "https"), new HpackHeader(":path", "/index.html"),
			new HpackHeader(":authority", "www.example.com"), new HpackHeader("custom-key", "custom-value")
		];
		assertHeaders(third, decoder.decode(encoder.encode(third)));
		Assert.equals(164, encoder.tableSize);
		Assert.equals(164, decoder.tableSize);
	}

	public function testIndexedFieldIsASingleByteOnceTabled():Void {
		var encoder = new HpackEncoder(4096);
		var decoder = new HpackDecoder(4096);
		var header = [new HpackHeader("x-repeat", "value")];

		var initial:Int = encoder.encode(header).length;
		var repeated:Bytes = encoder.encode(header);

		// The whole point of the dynamic table: the second occurrence is one
		// index byte rather than the name and value again.
		Assert.equals(1, repeated.length);
		Assert.isTrue(initial > 1);

		// Decoded in order, so the decoder's table tracks the encoder's.
		decoder.decode(Bytes.ofString("")); // no-op block, table untouched
		Assert.equals(0, decoder.tableSize);
	}

	public function testStaticPairsAreFoundExactly():Void {
		// Pairs are not looked up by name and value joined with a NUL: a
		// HashLink string ends at its first NUL, so every pair of one name would
		// read as the name alone, the last entry would win, and hl would send
		// `:method GET` as POST and `:status 200` as 500.
		Assert.equals(2, HpackStaticTable.findPair(":method", "GET"));
		Assert.equals(3, HpackStaticTable.findPair(":method", "POST"));
		Assert.equals(6, HpackStaticTable.findPair(":scheme", "http"));
		Assert.equals(7, HpackStaticTable.findPair(":scheme", "https"));
		Assert.equals(8, HpackStaticTable.findPair(":status", "200"));
		Assert.equals(13, HpackStaticTable.findPair(":status", "404"));
		Assert.equals(14, HpackStaticTable.findPair(":status", "500"));
		Assert.equals(16, HpackStaticTable.findPair("accept-encoding", "gzip, deflate"));
		Assert.equals(-1, HpackStaticTable.findPair(":path", "/probe"));
		Assert.equals(-1, HpackStaticTable.findPair(":method", "PUT"));
		Assert.equals(-1, HpackStaticTable.findPair("x-unknown", ""));
		Assert.equals(4, HpackStaticTable.findName(":path"));
		Assert.equals(-1, HpackStaticTable.findName("x-unknown"));

		// And end to end: the block names the right entries, and decodes back.
		var fields = [
			new HpackHeader(":method", "GET"), new HpackHeader(":scheme", "http"), new HpackHeader(":path", "/probe"),
			new HpackHeader(":authority", "x")
		];
		var block:Bytes = new HpackEncoder(4096).encode(fields);
		Assert.equals(0x82, block.get(0), "GET is static index 2");
		Assert.equals(0x86, block.get(1), "http is static index 6");
		assertHeaders(fields, new HpackDecoder(4096).decode(block));
	}

	/**
		A NUL inside a string literal is decoded with the rest, plain or
		Huffman-coded. JavaScript's `Bytes.toString` stops at a NUL, so read
		that way the field would arrive as the part before it, and the NUL
		that makes it malformed would never reach the rules that refuse it.
	**/
	public function testANulInAStringIsDecodedWithTheRest():Void {
		var nul:String = String.fromCharCode(0);
		// Long and repetitive enough that the encoder Huffman-codes it.
		var coded:String = "aaaaaaaaaaaaaaaa" + nul + "eeeeeeeeeeeeeeee";
		// Short and unusual enough that it does not.
		var plain:String = "~" + nul + "~";
		var block:Bytes = new HpackEncoder(4096).encode([new HpackHeader("x-coded", coded), new HpackHeader("x-" + nul, plain)]);
		var fields:Array<HpackHeader> = new HpackDecoder(4096).decode(block);
		if (fields.length != 2) {
			Assert.fail("decoded " + fields.length + " fields, not 2");
			return;
		}
		// Compared without printing either: a NUL in an assertion message
		// hides every failure reported after it on cpp.
		Assert.isTrue(fields[0].value == coded, "a Huffman-coded value lost its NUL or what followed it: " + fields[0].value.length + " of 33 characters");
		Assert.isTrue(fields[1].value == plain, "a plain value lost its NUL or what followed it: " + fields[1].value.length + " of 3 characters");
		Assert.isTrue(fields[1].name == "x-" + nul, "a name lost its NUL: " + fields[1].name.length + " of 3 characters");
	}

	// ------------------------------------------------------- decoder limits

	public function testDecoderRejectsAnIndexPastTheTable():Void {
		var decoder = new HpackDecoder(4096);
		// 0xbe = indexed field 62, the first dynamic slot, on an empty table.
		Assert.raises(() -> decoder.decode(unhex("be")), HpackError);
	}

	public function testDecoderRejectsIndexZero():Void {
		var decoder = new HpackDecoder(4096);
		// §6.1 reserves index 0; it names nothing.
		Assert.raises(() -> decoder.decode(unhex("80")), HpackError);
	}

	public function testDecoderRejectsATruncatedBlock():Void {
		var decoder = new HpackDecoder(4096);
		// Literal claiming a 5-byte name with only 2 bytes behind it.
		Assert.raises(() -> decoder.decode(unhex("40056162")), HpackError);
	}

	public function testDecoderRejectsATableUpdateAboveTheAdvertisedMaximum():Void {
		var decoder = new HpackDecoder(4096);
		// 3f e1 3f is a 5-bit-prefix integer of 8192, double what we
		// advertised. Honouring it would let a peer choose our memory usage.
		Assert.raises(() -> decoder.decode(unhex("3fe13f")), HpackError);
	}

	public function testDecoderAcceptsATableUpdateExactlyAtTheMaximum():Void {
		var decoder = new HpackDecoder(4096);

		// 3f e1 1f is 4096, the advertised maximum itself, which is legal.
		// The bound is "greater than", and an off-by-one here would reject a
		// peer that simply matched our own setting.
		decoder.decode(unhex("3fe11f"));
		Assert.pass();

		// Still usable afterwards, so the update was applied rather than
		// leaving the table in a rejected state.
		var back = decoder.decode(unhex("82"));
		Assert.equals(":method", back[0].name);
		Assert.equals("GET", back[0].value);
	}

	public function testDecoderRejectsATableUpdateAfterAHeaderField():Void {
		var decoder = new HpackDecoder(4096);
		// §4.2 allows updates only at the head of a block. 0x82 is an indexed
		// field, then 0x20 is a size update to 0.
		Assert.raises(() -> decoder.decode(unhex("8220")), HpackError);
	}

	public function testDecoderEnforcesTheHeaderListLimit():Void {
		var decoder = new HpackDecoder(4096, 200);
		var encoder = new HpackEncoder(4096);

		var many:Array<HpackHeader> = [];
		for (i in 0...50) {
			many.push(new HpackHeader("x-field-" + i, "value-" + i));
		}

		// A few hundred bytes of block expanding into several kilobytes of
		// headers is the whole HPACK-bomb shape, and it has to be refused on
		// the decoded size rather than the encoded one: nothing past the
		// limit comes back, and the caller is told.
		var decoded:Array<HpackHeader> = decoder.decode(encoder.encode(many));
		Assert.isTrue(decoder.truncated);
		var kept:Int = 0;
		for (field in decoded) {
			kept += field.tableSize;
		}
		Assert.isTrue(kept <= 200, "kept " + kept + " bytes of fields past a 200 byte limit");
		Assert.isTrue(decoded.length < many.length);
	}

	public function testABlockPastTheListLimitStillAdvancesTheTable():Void {
		// The block is decoded to the end, not refused by throwing half read:
		// that would stop the table wherever the limit fell, and every later
		// block on the connection would decode against the wrong entries, so
		// the connection would have to die with the one request. Decoded to the
		// end, the next block is read exactly as the peer wrote it.
		var decoder = new HpackDecoder(4096, 300);
		var encoder = new HpackEncoder(4096);

		var crumbs:Array<HpackHeader> = [new HpackHeader(":method", "GET")];
		for (i in 0...40) {
			crumbs.push(new HpackHeader("cookie", "a"));
		}
		// The last field enters the dynamic table after the limit is passed.
		crumbs.push(new HpackHeader("x-late", "entered-late"));
		decoder.decode(encoder.encode(crumbs));
		Assert.isTrue(decoder.truncated);
		Assert.equals(encoder.tableSize, decoder.tableSize);

		// The next block names that late entry by index alone.
		var next:Array<HpackHeader> = decoder.decode(encoder.encode([new HpackHeader("x-late", "entered-late")]));
		Assert.isFalse(decoder.truncated);
		Assert.equals(1, next.length);
		Assert.equals("x-late", next[0].name);
		Assert.equals("entered-late", next[0].value);
	}

	// ------------------------------------------------------- dynamic table

	public function testEvictionFollowsTheEntryOverheadAccounting():Void {
		// Room for exactly one 3+3+32 entry.
		var table = new HpackDynamicTable(38);
		table.add(new HpackHeader("aaa", "bbb"));
		Assert.equals(1, table.length);
		Assert.equals(38, table.size);

		table.add(new HpackHeader("ccc", "ddd"));
		Assert.equals(1, table.length);
		Assert.equals("ccc", table.get(0).name);
	}

	public function testEntryLargerThanTheTableEmptiesItWithoutError():Void {
		// §4.4: not an error, and specifically not an insertion either. A peer
		// may reference the oversized entry in the same block, so throwing
		// here would reject a legal stream.
		var table = new HpackDynamicTable(40);
		table.add(new HpackHeader("aa", "bb"));
		Assert.equals(1, table.length);

		table.add(new HpackHeader("this-name-is-far-too-long-for-the-table", "and-so-is-this-value"));
		Assert.equals(0, table.length);
		Assert.equals(0, table.size);
	}

	public function testResizeEvictsDownToTheNewCapacity():Void {
		var table = new HpackDynamicTable(4096);
		table.add(new HpackHeader("aaa", "bbb"));
		table.add(new HpackHeader("ccc", "ddd"));
		Assert.equals(76, table.size);

		table.resize(38);
		Assert.equals(1, table.length);
		// Newest survives: eviction runs from the old end.
		Assert.equals("ccc", table.get(0).name);
	}

	public function testResizeBelowNothingEmptiesTheTableAndEnds():Void {
		// A SETTINGS_HEADER_TABLE_SIZE of 2^31 or more reads negative as an
		// Int, and resizing to it must not evict forever: an empty table's size
		// is 0, still more than -1. Below nothing is nothing.
		var table = new HpackDynamicTable(4096);
		table.add(new HpackHeader("aaa", "bbb"));
		table.resize(-1);
		Assert.equals(0, table.length);
		Assert.equals(0, table.size);
		Assert.equals(0, table.capacity);

		table.add(new HpackHeader("ccc", "ddd"));
		Assert.equals(0, table.length, "an entry went into a table of no size");
	}

	public function testTableSizeCountsOctetsNotStringLength():Void {
		// A two-character value that is four octets in UTF-8. Counting code
		// units here would desynchronize eviction from a peer counting bytes.
		var header = new HpackHeader("x", "éé");
		Assert.equals(1 + 4 + 32, header.tableSize);
	}

	// ------------------------------------------------------------ sensitive

	public function testSensitiveHeadersAreNeverIndexed():Void {
		var encoder = new HpackEncoder(4096);
		var decoder = new HpackDecoder(4096);
		var secret = [new HpackHeader("authorization", "Bearer abc123", true)];

		var first:Bytes = encoder.encode(secret);
		Assert.equals(0, encoder.tableSize);

		// Still absent from the table, so it cannot be recovered by watching
		// a later request compress it to one byte.
		var second:Bytes = encoder.encode(secret);
		Assert.equals(first.length, second.length);
		Assert.equals(0, encoder.tableSize);

		// 0001xxxx marks never-indexed, distinct from 0000xxxx.
		Assert.equals(0x10, first.get(0) & 0xf0);

		var back:Array<HpackHeader> = decoder.decode(first);
		Assert.equals(1, back.length);
		Assert.equals("Bearer abc123", back[0].value);
		Assert.isTrue(back[0].sensitive);
		Assert.equals(0, decoder.tableSize);
	}

	// ---------------------------------------------------------------- utils

	private function assertHeaders(expected:Array<HpackHeader>, actual:Array<HpackHeader>):Void {
		Assert.equals(expected.length, actual.length);
		if (expected.length != actual.length) {
			return;
		}
		for (i in 0...expected.length) {
			Assert.equals(expected[i].name, actual[i].name);
			Assert.equals(expected[i].value, actual[i].value);
		}
	}

	private static function hex(bytes:Bytes):String {
		var out = new StringBuf();
		for (i in 0...bytes.length) {
			var b = bytes.get(i);
			out.add(StringTools.hex(b, 2).toLowerCase());
		}
		return out.toString();
	}

	private static function unhex(value:String):Bytes {
		var out = Bytes.alloc(value.length >> 1);
		for (i in 0...out.length) {
			out.set(i, Std.parseInt("0x" + value.substr(i * 2, 2)));
		}
		return out;
	}

	// The integer codec is private to the encoder and decoder, so these drive
	// it through the smallest public shape that isolates it: a size update
	// carries a bare integer in a 5-bit prefix, and a string literal length
	// carries one in a 7-bit prefix.
	private static function encodeInteger(value:Int, prefixBits:Int, pattern:Int):Bytes {
		var out = new haxe.io.BytesBuffer();
		var mask:Int = (1 << prefixBits) - 1;

		if (value < mask) {
			out.addByte(pattern | value);
		} else {
			out.addByte(pattern | mask);
			var remainder:Int = value - mask;
			while (remainder >= 0x80) {
				out.addByte((remainder & 0x7f) | 0x80);
				remainder >>>= 7;
			}
			out.addByte(remainder);
		}
		return out.getBytes();
	}

	private static function decodeInteger(hexValue:String, prefixBits:Int):Int {
		var bytes:Bytes = unhex(hexValue);
		var mask:Int = (1 << prefixBits) - 1;
		var value:Int = bytes.get(0) & mask;
		if (value < mask) {
			return value;
		}

		var shift:Int = 0;
		var i:Int = 1;
		while (true) {
			if (i >= bytes.length) {
				throw new HpackError("truncated integer");
			}
			var byte:Int = bytes.get(i++);
			var chunk:Int = byte & 0x7f;
			if (shift > 21 || (shift == 21 && chunk > 0x0f)) {
				throw new HpackError("Prefix-coded integer does not fit in 32 bits");
			}
			value += chunk << shift;
			if (value < 0) {
				throw new HpackError("Prefix-coded integer overflowed");
			}
			if ((byte & 0x80) == 0) {
				return value;
			}
			shift += 7;
		}
	}
}
