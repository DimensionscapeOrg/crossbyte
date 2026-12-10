package crossbyte._internal.http.h3.qpack;

import crossbyte._internal.http.h2.hpack.HpackHeader;
import haxe.io.Bytes;
import utest.Assert;

/**
	QPACK against RFC 9204's worked examples (Appendix B), the encoder
	against the decoder, and the decoder against what it must refuse.
**/
class QpackTest extends utest.Test {
	private static function shown(fields:Null<Array<HpackHeader>>):String {
		return fields == null ? "blocked" : [for (f in fields) f.toString()].join(", ");
	}

	private static function decode(decoder:QpackDecoder, stream:Int, hex:String):Null<Array<HpackHeader>> {
		var bytes:Bytes = Bytes.ofHex(hex);
		return decoder.decode(stream, bytes, 0, bytes.length);
	}

	private static function receive(decoder:QpackDecoder, hex:String):Bool {
		var bytes:Bytes = Bytes.ofHex(hex);
		return decoder.receive(bytes, 0, bytes.length);
	}

	private static function output(decoder:QpackDecoder):String {
		var bytes:Null<Bytes> = decoder.takeOutput();
		return bytes == null ? "" : bytes.toHex();
	}

	public function testTheRfcsExamplesDecode():Void {
		var decoder:QpackDecoder = new QpackDecoder(220, 4, 65536);

		// B.1: a literal, its name from the static table.
		Assert.equals(":path: /index.html", shown(decode(decoder, 0, "0000510b2f696e6465782e68746d6c")));
		Assert.equals("", output(decoder), "nothing to acknowledge");

		// B.2: two entries, and a section naming both.
		Assert.isTrue(receive(decoder, "3fbd01c00f7777772e6578616d706c652e636f6dc10c2f73616d706c652f70617468"));
		Assert.equals("02", output(decoder), "an increment of two");
		Assert.equals(":authority: www.example.com, :path: /sample/path", shown(decode(decoder, 4, "03811011")));
		Assert.equals("84", output(decoder));

		// B.3: an entry with a name of its own.
		Assert.isTrue(receive(decoder, "4a637573746f6d2d6b65790c637573746f6d2d76616c7565"));
		Assert.equals("01", output(decoder));

		// B.4: a section that comes ahead of the entry it names, its stream
		// then cancelled.
		Assert.isNull(decode(decoder, 8, "050080c181"));
		decoder.cancel(8);
		Assert.equals("48", output(decoder));
		Assert.isTrue(receive(decoder, "02"));
		Assert.equals("01", output(decoder));
		Assert.equals(":authority: www.example.com, :path: /, custom-key: custom-value", shown(decode(decoder, 8, "050080c181")));
		Assert.equals("88", output(decoder));

		// B.5: an entry that pushes the oldest out.
		Assert.isTrue(receive(decoder, "810d637573746f6d2d76616c756532"));
		Assert.equals(5, decoder.insertCount);
		Assert.equals("custom-key: custom-value2", shown(decode(decoder, 12, "060080")));
		Assert.raises(() -> decode(decoder, 16, "060084"), H3Error, "the first entry has gone");
	}

	public function testASectionWaitsForTheEntriesItNames():Void {
		var decoder:QpackDecoder = new QpackDecoder(220, 1, 65536);
		Assert.isNull(decode(decoder, 0, "03811011"));
		Assert.isNull(decode(decoder, 0, "03811011"), "asked again, it waits still");
		Assert.raises(() -> decode(decoder, 4, "03811011"), H3Error, "one stream may wait, and no more");
		// The instructions, a byte at a time.
		var bytes:Bytes = Bytes.ofHex("3fbd01c00f7777772e6578616d706c652e636f6dc10c2f73616d706c652f70617468");
		var added:Int = 0;
		for (i in 0...bytes.length) {
			if (decoder.receive(bytes, i, 1)) {
				added++;
			}
		}
		Assert.equals(2, added);
		Assert.equals(":authority: www.example.com, :path: /sample/path", shown(decode(decoder, 0, "03811011")));
		// It waits no longer, so another may.
		Assert.isNull(decode(decoder, 4, "0400800000"));
	}

	public function testWhatIsEncodedDecodes():Void {
		var encoder:QpackEncoder = new QpackEncoder();
		var decoder:QpackDecoder = new QpackDecoder(0, 0, 65536);
		var longest:StringBuf = new StringBuf();
		for (i in 0...5000) {
			longest.addChar("a".code + i % 26);
		}
		var fields:Array<HpackHeader> = [
			new HpackHeader(":status", "200"),
			new HpackHeader("content-type", "text/html; charset=utf-8"),
			new HpackHeader("content-type", "text/markdown"),
			new HpackHeader("x-of-its-own", "\x01\x7f high: é ü"),
			new HpackHeader("set-cookie", "sid=secret", true),
			new HpackHeader("x-secret", "one", true),
			new HpackHeader("x-empty", ""),
			new HpackHeader("x-long", longest.toString()),
			new HpackHeader("x-frame-options", "sameorigin")
		];
		var section:Bytes = encoder.encode(fields);
		var back:Array<HpackHeader> = decoder.decode(0, section, 0, section.length);
		Assert.equals(fields.length, back.length);
		for (i in 0...fields.length) {
			Assert.equals(fields[i].name, back[i].name);
			Assert.equals(fields[i].value, back[i].value);
			Assert.equals(fields[i].sensitive, back[i].sensitive, fields[i].name);
		}
		// Every status has one spelling.
		for (status in 100...600) {
			encoder.begin();
			encoder.status(status);
			Assert.equals(':status: $status', shown(decoder.decode(0, encoder.block, 0, encoder.length)));
		}
	}

	public function testEveryEntryOfTheStaticTableIsReachable():Void {
		Assert.equals(QpackStaticTable.LENGTH, QpackStaticTable.NAMES.length);
		Assert.equals(QpackStaticTable.LENGTH, QpackStaticTable.VALUES.length);
		var encoder:QpackEncoder = new QpackEncoder();
		var decoder:QpackDecoder = new QpackDecoder(0, 0, 65536);
		for (i in 0...QpackStaticTable.LENGTH) {
			encoder.begin();
			encoder.field(QpackStaticTable.NAMES[i], QpackStaticTable.VALUES[i]);
			// The prefix, and an index of one byte or two.
			Assert.equals(i < 63 ? 3 : 4, encoder.length);
			Assert.equals(QpackStaticTable.FIELDS[i].toString(), shown(decoder.decode(0, encoder.block, 0, encoder.length)));
		}
		// Those RFC 9204's Appendix A lists, at its two ends and between.
		Assert.equals(":authority: ", QpackStaticTable.FIELDS[0].toString());
		Assert.equals(":method: GET", QpackStaticTable.FIELDS[17].toString());
		Assert.equals("content-type: text/html; charset=utf-8", QpackStaticTable.FIELDS[52].toString());
		Assert.equals("content-type: text/plain;charset=utf-8", QpackStaticTable.FIELDS[54].toString());
		Assert.equals("x-frame-options: sameorigin", QpackStaticTable.FIELDS[98].toString());
	}

	public function testASectionPastTheLimitIsSaidToBe():Void {
		var encoder:QpackEncoder = new QpackEncoder();
		var section:Bytes = encoder.encode([for (i in 0...10) new HpackHeader("x-field", "value")]);
		// Each counts as 7 + 5 + 32.
		var decoder:QpackDecoder = new QpackDecoder(0, 0, 440);
		Assert.equals(10, decoder.decode(0, section, 0, section.length).length);
		Assert.isFalse(decoder.truncated);
		Assert.equals(440, decoder.sectionSize);
		decoder.maxFieldSectionSize = 439;
		Assert.equals(9, decoder.decode(0, section, 0, section.length).length);
		Assert.isTrue(decoder.truncated);
	}

	private function refuses(hex:String, why:String, code:H3ErrorCode, encoderStream:Bool = false):Void {
		var decoder:QpackDecoder = new QpackDecoder(220, 1, 65536);
		receive(decoder, "3fbd01c00f7777772e6578616d706c652e636f6d");
		try {
			if (encoderStream) {
				receive(decoder, hex);
			} else {
				decode(decoder, 0, hex);
			}
			Assert.fail(why);
		} catch (error:H3Error) {
			Assert.equals((code : Int), (error.code : Int), why);
			Assert.isTrue(error.endsConnection);
		}
	}

	public function testWhatIsMalformedIsRefused():Void {
		refuses("", "a section with no prefix", QPACK_DECOMPRESSION_FAILED);
		refuses("00", "half a prefix", QPACK_DECOMPRESSION_FAILED);
		refuses("0000ff", "an index that does not end", QPACK_DECOMPRESSION_FAILED);
		refuses("0000ff24", "a static index of 99", QPACK_DECOMPRESSION_FAILED);
		refuses("0000510b2f69", "a value cut short", QPACK_DECOMPRESSION_FAILED);
		refuses("000080", "a dynamic entry, with none required", QPACK_DECOMPRESSION_FAILED);
		refuses("020081", "an entry before the first", QPACK_DECOMPRESSION_FAILED);
		refuses("020010", "an entry past those required", QPACK_DECOMPRESSION_FAILED);
		refuses("ff0000", "a required count past the range", QPACK_DECOMPRESSION_FAILED);
		refuses("028180", "a negative base", QPACK_DECOMPRESSION_FAILED);
		refuses("0000ffffffffffff7f", "an integer past an Int", QPACK_DECOMPRESSION_FAILED);
		refuses("00002181ff", "Huffman padding too long", QPACK_DECOMPRESSION_FAILED);

		refuses("3fbe01", "more capacity than was offered", QPACK_ENCODER_STREAM_ERROR, true);
		refuses("05", "a duplicate of no entry", QPACK_ENCODER_STREAM_ERROR, true);
		refuses("ff24" + "00", "an insert named for no entry", QPACK_ENCODER_STREAM_ERROR, true);
		refuses("4161fff205", "a value longer than the table could hold", QPACK_ENCODER_STREAM_ERROR, true);
		var big:StringBuf = new StringBuf();
		for (_ in 0...200) {
			big.add("61");
		}
		refuses("4161" + "7f49" + big.toString(), "an entry larger than the table", QPACK_ENCODER_STREAM_ERROR, true);
	}

	public function testNoRunOfBytesDoesWorseThanFail():Void {
		var seed:Int = 7;
		var failed:Int = 0;
		for (_ in 0...3000) {
			var decoder:QpackDecoder = new QpackDecoder(220, 4, 4096);
			var bytes:Bytes = Bytes.alloc(1 + (seed >>> 3) % 40);
			for (i in 0...bytes.length) {
				seed = (seed * 16807 + 11) % 65521;
				bytes.set(i, seed & 0xff);
			}
			try {
				decoder.receive(bytes, 0, bytes.length);
			} catch (_:H3Error) {
				failed++;
			}
			if (bytes.length > 2) {
				bytes.set(0, 0);
			}
			try {
				decoder.decode(0, bytes, 0, bytes.length);
			} catch (_:H3Error) {
				failed++;
			}
		}
		Assert.isTrue(failed > 0);
	}
}
