package crossbyte._internal.http;

import crossbyte.http.MultipartFormTest;
import crossbyte.http.MultipartPart;
import crossbyte.io.ByteArray;
import utest.Assert;

/**
	`MultipartParser` fed a body in pieces: wherever the pieces fall, and
	wherever it is stopped, the parts come out the same.
**/
class MultipartParserTest extends utest.Test {
	// Data full of near misses: CRs, line ends, dashes, and the boundary
	// itself without the line end a delimiter needs before it.
	static final BODY:ByteArray = MultipartFormTest.body("xyz", [
		['Content-Disposition: form-data; name="a"', "one\r\r\n-\r\n--xy\r\n--x--xyz"],
		['Content-Disposition: form-data; name="b"; filename="b.bin"', "Content-Type: application/octet-stream", "\r\n--xyZ-"],
		['Content-Disposition: form-data; name="c"', ""],
		['Content-Disposition: form-data; name="d"', "\r"]
	]);
	static final EXPECTED:Array<String> = ["a=one\r\r\n-\r\n--xy\r\n--x--xyz", "b=\r\n--xyZ-", "c=", "d=\r"];

	/** Every split of the body into two pieces gives the same parts. **/
	public function testEverySplitGivesTheSameParts():Void {
		for (split in 0...BODY.length + 1) {
			var recorder:Recorder = new Recorder();
			recorder.feed(BODY, 0, split);
			recorder.feed(BODY, split, BODY.length - split);
			Assert.isTrue(recorder.parser.complete, "split at " + split);
			Assert.same(EXPECTED, recorder.parts, "split at " + split);
		}
	}

	/** A byte at a time gives the same parts, each part's bytes in pieces as small as they came. **/
	public function testAByteAtATimeGivesTheSameParts():Void {
		var recorder:Recorder = new Recorder();
		for (i in 0...BODY.length) {
			recorder.feed(BODY, i, 1);
		}
		Assert.isTrue(recorder.parser.complete);
		Assert.same(EXPECTED, recorder.parts);
	}

	/** Stopped from each callback, it takes only what it read, and fed the rest goes on where it stopped. **/
	public function testStoppedItTakesOnlyWhatItRead():Void {
		var recorder:Recorder = new Recorder();
		var stops:Int = 0;
		recorder.stopEveryCall = true;
		var at:Int = 0;
		while (at < BODY.length) {
			var taken:Int = recorder.parser.feed(BODY, at, BODY.length - at);
			Assert.isTrue(taken >= 0 && taken <= BODY.length - at);
			if (taken < BODY.length - at) {
				stops++;
			}
			at += taken;
		}
		Assert.isTrue(stops > 8, "it was stopped only " + stops + " times");
		Assert.isTrue(recorder.parser.complete);
		Assert.same(EXPECTED, recorder.parts);
	}

	/** A part's bytes go on where they lie in the piece fed, never copied. **/
	public function testAPartsBytesAreNotCopied():Void {
		var parser:MultipartParser = new MultipartParser("b", 0, 0, 0);
		var seen:Null<ByteArray> = null;
		parser.partBegun = _ -> {};
		parser.partData = (_, data, _, _) -> seen = data;
		parser.partEnded = _ -> {};
		var body:ByteArray = MultipartFormTest.bytes("--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nvalue\r\n--b--");
		parser.feed(body, 0, body.length);
		Assert.isTrue(seen == body);
	}

	/** Past `maxPartSize` the body is refused `413`, before the bytes past it are given. **/
	public function testAPartPastItsLimitIsRefused():Void {
		var recorder:Recorder = new Recorder(5);
		recorder.feed(BODY, 0, BODY.length);
		Assert.notNull(recorder.parser.error);
		Assert.equals(413, recorder.parser.error.status);
		Assert.same([], recorder.parts, "a part past its limit was ended");
		Assert.isTrue(recorder.given <= 5, "more than the limit was given: " + recorder.given);
	}
}

private class Recorder {
	public final parser:MultipartParser;
	public final parts:Array<String> = [];
	public var stopEveryCall:Bool = false;
	public var given:Int = 0;

	private var __current:String = "";

	public function new(maxPartSize:Int = 0) {
		parser = new MultipartParser("xyz", 0, 0, maxPartSize);
		parser.partBegun = part -> {
			__current = part.name + "=";
			__stop();
		};
		parser.partData = (part, data, offset, length) -> {
			given += length;
			__current += MultipartFormTest.text(data, offset, length);
			__stop();
		};
		parser.partEnded = (part:MultipartPart) -> {
			Assert.equals(part.size, __current.length - part.name.length - 1, "size disagrees with what was given");
			parts.push(__current);
			__stop();
		};
	}

	public function feed(data:ByteArray, offset:Int, length:Int):Void {
		var taken:Int = parser.feed(data, offset, length);
		Assert.equals(length, taken, "it stopped when nothing stopped it");
	}

	private function __stop():Void {
		if (stopEveryCall) {
			parser.stop();
		}
	}
}
