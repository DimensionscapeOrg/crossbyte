package crossbyte.io;

import crossbyte.core.CrossByte;
import crossbyte.errors.IOError;
import crossbyte.errors.IllegalOperationError;
import crossbyte.events.Event;
import crossbyte.events.IOErrorEvent;
import crossbyte.events.OutputProgressEvent;
import crossbyte.events.ProgressEvent;
import crossbyte.events.ThreadEvent;
import utest.Assert;

class FileStreamTest extends utest.Test {
	public function testReadBytesDefaultLengthUsesRemainingBytes():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();
		var source = ByteArray.fromBytes(haxe.io.Bytes.ofString("abcdef"));
		var target = new ByteArray();

		try {
			output.open(file, FileMode.WRITE);
			output.writeBytes(source);
			output.close();

			input.open(file, FileMode.READ);
			input.position = 2;
			input.readBytes(target);

			Assert.equals(4, target.length);
			target.position = 0;
			Assert.equals("cdef", target.readUtfBytes(target.length));
			Assert.equals(0, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testWriteBytesHonorsOffsetAndLength():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();
		var source = ByteArray.fromBytes(haxe.io.Bytes.ofString("abcdef"));

		try {
			output.open(file, FileMode.WRITE);
			output.writeBytes(source, 1, 3);
			output.close();

			input.open(file, FileMode.READ);
			Assert.equals("bcd", input.readUtfBytes(3));
			Assert.equals(0, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testReadBytesHonorsDestinationOffsetAndLength():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();
		var target = ByteArray.fromBytes(haxe.io.Bytes.ofString("__!!!!"));

		try {
			output.open(file, FileMode.WRITE);
			output.writeUtfBytes("abcdef");
			output.close();

			input.open(file, FileMode.READ);
			input.readBytes(target, 2, 3);

			Assert.equals(6, target.length);
			target.position = 0;
			Assert.equals("__abc!", target.readUtfBytes(target.length));
			Assert.equals(3, input.position);
			Assert.equals(3, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testTruncateShrinksFileAtCurrentPosition():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();

		try {
			output.open(file, FileMode.WRITE);
			output.writeUtfBytes("abcdef");
			output.position = 4;
			output.truncate();
			output.close();

			Assert.equals(4, file.size);

			input.open(file, FileMode.READ);
			Assert.equals("abcd", input.readUtfBytes(4));
			Assert.equals(0, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testUpdateModeCanReadExistingBytes():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var update = new FileStream();

		try {
			output.open(file, FileMode.WRITE);
			output.writeUtfBytes("abcdef");
			output.close();

			update.open(file, FileMode.UPDATE);
			Assert.equals("abc", update.readUtfBytes(3));
			Assert.equals(3, update.position);
			Assert.equals(3, update.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try update.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testUpdateModeCanOverwriteAndReadBack():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var update = new FileStream();
		var input = new FileStream();

		try {
			output.open(file, FileMode.WRITE);
			output.writeUtfBytes("abcdef");
			output.close();

			update.open(file, FileMode.UPDATE);
			update.position = 2;
			update.writeUtfBytes("XY");
			update.position = 0;
			Assert.equals("abXYef", update.readUtfBytes(6));
			update.close();

			input.open(file, FileMode.READ);
			Assert.equals("abXYef", input.readUtfBytes(6));
			Assert.equals(0, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try update.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testAppendModeStartsAtEndAndStillAppendsAfterSeek():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var append = new FileStream();
		var input = new FileStream();

		try {
			output.open(file, FileMode.WRITE);
			output.writeUtfBytes("abc");
			output.close();

			append.open(file, FileMode.APPEND);
			Assert.equals(3, append.position);
			append.position = 0;
			append.writeUtfBytes("XY");
			append.close();

			input.open(file, FileMode.READ);
			Assert.equals("abcXY", input.readUtfBytes(5));
			Assert.equals(0, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try append.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testOpenAsyncReadDispatchesProgressAndCompleteWithReadableBuffer():Void {
		#if !target.threaded
		Assert.pass();
		return;
		#end

		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();
		var completeSeen = false;
		var progressEvents = 0;
		var progressLoaded = 0;
		var progressTotal = 0;

		try {
			output.open(file, FileMode.WRITE);
			output.writeUtfBytes("async-read");
			output.close();

			input.addEventListener(ProgressEvent.PROGRESS, (event:ProgressEvent) -> {
				progressEvents++;
				progressLoaded = event.bytesLoaded;
				progressTotal = event.bytesTotal;
			});
			input.addEventListener(Event.COMPLETE, (_:Event) -> completeSeen = true);
			input.openAsync(file, FileMode.READ);

			pumpUntil(() -> completeSeen, 2.0);

			Assert.isTrue(completeSeen);
			Assert.isTrue(progressEvents > 0);
			Assert.equals(file.size, progressLoaded);
			Assert.equals(file.size, progressTotal);
			Assert.equals(file.size, input.bytesAvailable);
			Assert.equals("async-read", input.readUtfBytes(input.bytesAvailable));
			Assert.equals(0, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	/**
		An asynchronous write's `bytesTotal` counts on past 2^31, as a file
		written past 2 GB needs: eval and neko keep a Float set from an Int an
		Int and add Ints to it in 32 bits, so the total has to start as a
		Float and stay one. The first 2 GB are counted in, not written.
	**/
	public function testAnAsyncWritesTotalCountsPastTwoToTheThirtyOne():Void {
		#if !target.threaded
		Assert.pass();
		return;
		#end

		var file = File.createTempFile();
		var stream = new FileStream();
		var closeSeen = false;
		var lastBytesTotal = -1.0;

		try {
			stream.addEventListener(OutputProgressEvent.OUTPUT_PROGRESS, (event:OutputProgressEvent) -> lastBytesTotal = event.bytesTotal);
			stream.addEventListener(Event.CLOSE, (_:Event) -> closeSeen = true);
			stream.openAsync(file, FileMode.WRITE);
			var session = @:privateAccess stream.__async;
			var earlier:Int = 0x7FFFFFFF;
			session.mutex.acquire();
			session.written += earlier;
			session.mutex.release();
			stream.writeUtfBytes("async-write");
			stream.close();

			pumpUntil(() -> closeSeen, 2.0);

			Assert.isTrue(closeSeen);
			Assert.equals(2147483658.0, lastBytesTotal, "bytesTotal past 2^31 was " + lastBytesTotal);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try stream.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testOpenAsyncWriteFlushesOnCloseAndDispatchesClose():Void {
		#if !target.threaded
		Assert.pass();
		return;
		#end

		var file = File.createTempFile();
		var stream = new FileStream();
		var input = new FileStream();
		var closeSeen = false;
		var outputProgressSeen = false;
		var lastBytesPending = -1.0;
		var lastBytesTotal = -1.0;

		try {
			stream.addEventListener(OutputProgressEvent.OUTPUT_PROGRESS, (event:OutputProgressEvent) -> {
				outputProgressSeen = true;
				lastBytesPending = event.bytesPending;
				lastBytesTotal = event.bytesTotal;
			});
			stream.addEventListener(Event.CLOSE, (_:Event) -> closeSeen = true);
			stream.openAsync(file, FileMode.WRITE);
			stream.writeUtfBytes("async-write");
			stream.close();

			pumpUntil(() -> closeSeen, 2.0);

			Assert.isTrue(closeSeen);
			Assert.isTrue(outputProgressSeen);
			Assert.equals(0.0, lastBytesPending);
			Assert.equals(11.0, lastBytesTotal);

			input.open(file, FileMode.READ);
			Assert.equals("async-write", input.readUtfBytes(11));
			Assert.equals(0, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try stream.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	/**
		Bytes written to a stream opened for asynchronous writing are the
		caller's again once `writeBytes` returns: the file holds what they
		were at the call, though the write goes out on another thread later
		and the caller (or a socket refilling a listener's payload) writes over
		them at once.
	**/
	public function testAnAsyncWriteIsWhatTheBytesWereAtTheCall():Void {
		#if !target.threaded
		Assert.pass();
		return;
		#end
		var file = File.createTempFile();
		var stream = new FileStream();
		var input = new FileStream();
		var closeSeen = false;

		try {
			stream.addEventListener(Event.CLOSE, (_:Event) -> closeSeen = true);
			stream.openAsync(file, FileMode.WRITE);
			var buffer = new ByteArray();
			buffer.writeUtfBytes("first write;");
			stream.writeBytes(buffer);
			buffer.clear();
			buffer.writeUtfBytes("second write.");
			stream.writeBytes(buffer);
			// Reused once more, after the last write.
			buffer.position = 0;
			buffer.writeUtfBytes("CHANGED AFTERWARDS");
			stream.close();

			pumpUntil(() -> closeSeen, 2.0);
			Assert.isTrue(closeSeen);

			input.open(file, FileMode.READ);
			Assert.equals("first write;second write.", input.readUtfBytes(input.bytesAvailable), "an async write went out as the bytes became after writeBytes returned");
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try stream.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testWriteUTFUsesUtf8ByteLength():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();
		var value = "h\u00E9llo";

		try {
			output.open(file, FileMode.WRITE);
			output.writeUtf(value);
			output.close();

			input.open(file, FileMode.READ);
			Assert.equals(value, input.readUtf());
			Assert.equals(0, input.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testAShortReadThrowsEOFErrorAndConsumesNothing():Void {
		// The documented contract: a read past the end throws, rather than
		// padding the rest with zeros and returning as though it had succeeded.
		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();
		var target = new ByteArray();
		var thrown:Dynamic = null;

		try {
			output.open(file, FileMode.WRITE);
			output.writeBytes(__pattern(100));
			output.close();

			input.open(file, FileMode.READ);
			input.readBytes(target, 0, 60);

			try {
				input.readBytes(target, 0, 60);
			} catch (e:Dynamic) {
				thrown = e;
			}

			Assert.isTrue(Std.isOfType(thrown, crossbyte.errors.EOFError), "a short read did not raise EOFError: " + Std.string(thrown));
			// Nothing consumed: what is there can still be read.
			Assert.equals(60, input.position);
			Assert.equals(40, input.bytesAvailable);

			var rest = new ByteArray();
			input.readBytes(rest, 0, 40);
			Assert.equals(0, __bytes(rest).compare(__bytes(__pattern(100)).sub(60, 40)));
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	/**
		An offset and a length that reach past the largest ByteArray are a
		RangeError, with nothing read and the destination as it was. Added
		as UInts, an offset near 2^32 wrapped the end round to a few bytes:
		the destination was sized to them and the read went to a negative
		position, which ended the process on the interpreter, threw neko's
		file_read error and the jvm's IndexOutOfBoundsException.
	**/
	public function testAReadPastTheLargestByteArrayIsARangeError():Void {
		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();
		try {
			output.open(file, FileMode.WRITE);
			output.writeBytes(__pattern(16));
			output.close();

			input.open(file, FileMode.READ);
			for (range in [[0xFFFFFFF0, 0x20], [0x7FFFFFF0, 0x20], [0x80000000, 1], [4, 0x7FFFFFFF]]) {
				var target = new ByteArray();
				var offset:UInt = range[0];
				var length:UInt = range[1];
				var thrown:Dynamic = null;
				try {
					input.readBytes(target, offset, length);
				} catch (e:Dynamic) {
					thrown = e;
				}
				var name:String = StringTools.hex(range[0]) + " for " + StringTools.hex(range[1]);
				Assert.isTrue(Std.isOfType(thrown, crossbyte.errors.RangeError), name + " raised " + Std.string(thrown));
				Assert.equals(0, target.length, name + " resized the destination");
				Assert.equals(0, input.position, name + " moved the stream");
			}
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testAChunkedCopyIsExact():Void {
		// Copying a file in chunks, the way AIR code does: read a chunk until
		// EOFError, then take what is left. With short reads padded, a 1 MB
		// copy would come out 65,436 bytes longer, the extra all zeros.
		var chunk:Int = 65536;
		var total:Int = 1048576 + 100;
		var source = File.createTempFile();
		var copy = File.createTempFile();
		var input = new FileStream();
		var output = new FileStream();

		try {
			output.open(source, FileMode.WRITE);
			output.writeBytes(__pattern(total));
			output.close();

			input.open(source, FileMode.READ);
			output.open(copy, FileMode.WRITE);

			var buffer = new ByteArray();
			var fullChunks:Int = 0;

			while (true) {
				try {
					input.readBytes(buffer, 0, chunk);
				} catch (_:crossbyte.errors.EOFError) {
					break;
				}

				output.writeBytes(buffer, 0, chunk);
				fullChunks++;
			}

			var rest:Int = input.bytesAvailable;
			input.readBytes(buffer, 0, rest);
			output.writeBytes(buffer, 0, rest);
			input.close();
			output.close();

			Assert.equals(16, fullChunks);
			Assert.equals(100, rest);
			Assert.equals(total, copy.size);

			var check = new FileStream();
			var copied = new ByteArray();
			check.open(copy, FileMode.READ);
			check.readBytes(copied, 0, total);
			check.close();
			Assert.equals(0, __bytes(copied).compare(__bytes(__pattern(total))));
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		for (file in [source, copy]) {
			if (file.exists) {
				file.deleteFile();
			}
		}
	}

	public function testWriteUTFTakesEveryLengthItsPrefixCanStateAndRefusesMore():Void {
		// The prefix is an unsigned 16-bit length: not written with writeInt16,
		// which throws Overflow from 32768 up (a string ByteArray takes), and
		// checked past 65535.
		var file = File.createTempFile();
		var output = new FileStream();
		var input = new FileStream();
		var mid:String = StringTools.lpad("", "y", 40000);
		var thrown:Dynamic = null;

		try {
			output.open(file, FileMode.WRITE);
			output.writeUtf(mid);

			try {
				output.writeUtf(StringTools.lpad("", "x", 70000));
			} catch (e:Dynamic) {
				thrown = e;
			}

			output.writeInt(42);
			output.close();

			Assert.isTrue(Std.isOfType(thrown, crossbyte.errors.RangeError), "70000 bytes did not raise RangeError: " + Std.string(thrown));

			input.open(file, FileMode.READ);
			Assert.equals(mid, input.readUtf());
			// Nothing was written for the refused string, so the stream is
			// still in step.
			Assert.equals(42, input.readInt());
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		try input.close() catch (_:Dynamic) {}
		try output.close() catch (_:Dynamic) {}
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testAnAsyncReadHandsOutOnlyWhatHasBeenLoaded():Void {
		// Reading what bytesAvailable says from a progress handler, as the
		// class documentation describes. A buffer allocated at the file's full
		// size before anything was read would make bytesAvailable count the
		// whole file from the first event, and the read hand out zeros for
		// everything not loaded yet.
		//
		// Small pages rather than a big file, so it loads in several steps
		// without writing megabytes on the interpreter.
		var size:Int = 160 * 1024;
		var file = __fileOf(size);
		var input = new FileStream();
		@:privateAccess input.__pageSize = 32 * 1024;
		var consumed:Int = 0;
		var wrong:Int = 0;
		var completeSeen:Bool = false;
		var chunk = new ByteArray();

		var drain = function():Void {
			var available:Int = input.bytesAvailable;

			if (available <= 0) {
				return;
			}

			input.readBytes(chunk, 0, available);

			for (i in 0...available) {
				if (chunk[i] != __patternAt(consumed + i)) {
					wrong++;
				}
			}

			consumed += available;
		};

		try {
			input.addEventListener(ProgressEvent.PROGRESS, _ -> drain());
			input.addEventListener(Event.COMPLETE, _ -> completeSeen = true);
			input.openAsync(file, FileMode.READ);

			pumpUntil(() -> completeSeen, 20.0);
			drain();

			Assert.isTrue(completeSeen);
			Assert.equals(size, consumed);
			Assert.equals(0, wrong, '$wrong of $consumed bytes handed out were not the file\'s');
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		__closeAndWait(input);
		if (file.exists) {
			file.deleteFile();
		}
	}

	#if target.threaded
	public function testReadAheadBoundsWhatAnAsyncReadHolds():Void {
		// readAhead is how much to load beyond the reader, and no more is
		// loaded, or kept.
		//
		// A quarter the size on eval, where checking every byte below is
		// interpreted: four megabytes took the whole deadline there under load.
		// The bound shows the same at any size a few pages past readAhead.
		var size:Int = #if eval 1024 * 1024 #else 4 * 1024 * 1024 #end;
		var readAhead:Int = #if eval 64 * 1024 #else 256 * 1024 #end;
		var file = __fileOf(size);
		var input = new FileStream();
		var completeSeen:Bool = false;

		try {
			input.readAhead = readAhead;
			input.addEventListener(Event.COMPLETE, _ -> completeSeen = true);
			input.openAsync(file, FileMode.READ);

			// Give the loader time to overshoot if it is going to.
			var until:Float = haxe.Timer.stamp() + 0.3;

			while (haxe.Timer.stamp() < until) {
				__pump();
				crossbyte.sys.System.sleep(0.001);
			}

			var held:Int = input.bytesAvailable;
			Assert.isTrue(held > 0, "nothing was loaded");
			Assert.isTrue(held <= readAhead, 'held $held bytes with readAhead at $readAhead');

			// Reading makes room, and the rest arrives intact.
			var chunk = new ByteArray();
			var consumed:Int = 0;
			var wrong:Int = 0;
			var deadline:Float = haxe.Timer.stamp() + 20;

			while (consumed < size && haxe.Timer.stamp() < deadline) {
				var available:Int = input.bytesAvailable;

				if (available > 0) {
					input.readBytes(chunk, 0, available);

					for (i in 0...available) {
						if (chunk[i] != __patternAt(consumed + i)) {
							wrong++;
						}
					}

					consumed += available;
				}

				__pump();
				crossbyte.sys.System.sleep(0.001);
			}

			Assert.equals(size, consumed);
			Assert.equals(0, wrong);
			Assert.equals(size, input.position);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		__closeAndWait(input);
		if (file.exists) {
			file.deleteFile();
		}
	}

	public function testAnAsyncReadSeeksBackToWhatItDiscarded():Void {
		// With readAhead bounding it, consumed bytes are dropped, so going
		// back to them has to read them again rather than hand out whatever
		// now sits at that offset of the buffer.
		var size:Int = 2 * 1024 * 1024;
		var file = __fileOf(size);
		var input = new FileStream();

		try {
			input.readAhead = 64 * 1024;
			input.openAsync(file, FileMode.READ);

			var chunk = new ByteArray();
			var consumed:Int = 0;
			var deadline:Float = haxe.Timer.stamp() + 20;

			while (consumed < 1024 * 1024 && haxe.Timer.stamp() < deadline) {
				var available:Int = input.bytesAvailable;

				if (available > 0) {
					input.readBytes(chunk, 0, available);
					consumed += available;
				}

				__pump();
				crossbyte.sys.System.sleep(0.001);
			}

			input.position = 10;
			pumpUntil(() -> input.bytesAvailable >= 16, 10.0);

			Assert.equals(10, input.position);
			var again = new ByteArray();
			input.readBytes(again, 0, 16);

			for (i in 0...16) {
				Assert.equals(__patternAt(10 + i), again[i]);
			}
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		__closeAndWait(input);
		if (file.exists) {
			file.deleteFile();
		}
	}
	#end

	public function testTruncateRefusesAStreamOpenToRead():Void {
		// A stream opened to read must not cut the file it is reading, as a
		// check only that the stream is open would allow: "0123456789" to "0123".
		var file = __textFile("0123456789");

		for (async in [false, true]) {
			var stream = new FileStream();
			__openAndLoad(stream, file, READ, async);
			stream.position = 4;
			Assert.raises(() -> stream.truncate(), IllegalOperationError);
			__closeAndWait(stream);
			Assert.equals("0123456789", sys.io.File.getContent(file.nativePath), async ? "openAsync" : "open");
		}

		__delete(file);
	}

	public function testTruncateKeepsTheStreamOpenWhereItWas():Void {
		// In place, rather than by closing, rewriting the file from memory and
		// opening it again.
		var file = __textFile("0123456789");
		var stream = new FileStream();

		try {
			stream.open(file, FileMode.UPDATE);
			stream.position = 4;
			stream.truncate();
			Assert.equals(4, stream.position);
			Assert.equals(4, sys.FileSystem.stat(file.nativePath).size);
			stream.writeUtfBytes("XY");
			Assert.equals(6, stream.position);
			stream.position = 0;
			Assert.equals("0123XY", stream.readUtfBytes(6));
			Assert.equals(0, stream.bytesAvailable);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		__closeAndWait(stream);
		Assert.equals("0123XY", sys.io.File.getContent(file.nativePath));
		__delete(file);
	}

	#if target.threaded
	public function testAnAsynchronousTruncateComesAfterThePendingWrites():Void {
		// Without closing the stream (which an asynchronous one with writes
		// pending only defers) and reading the file before they reach it.
		var file = File.createTempFile();
		var stream = new FileStream();

		try {
			stream.openAsync(file, FileMode.WRITE);
			stream.writeUtfBytes("0123456789");
			stream.position = 4;
			stream.truncate();
			stream.writeUtfBytes("XY");
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		__closeAndWait(stream);
		Assert.equals("0123XY", sys.io.File.getContent(file.nativePath));
		__delete(file);
	}
	#end

	public function testOpeningAnOpenStreamClosesItFirst():Void {
		// openAsync must not close the open stream after making its worker,
		// which would dispose of that worker: a Null Access, whether the stream
		// had been opened with open() or openAsync().
		var file = __textFile("abc");
		var stream = new FileStream();
		var closes:Int = 0;
		stream.addEventListener(Event.CLOSE, _ -> closes++);

		try {
			stream.open(file, FileMode.READ);
			__openAndLoad(stream, file, FileMode.READ, true);
			Assert.equals("abc", stream.readUtfBytes(3));
			__openAndLoad(stream, file, FileMode.READ, true);
			Assert.equals("abc", stream.readUtfBytes(3));
			stream.open(file, FileMode.READ);
			Assert.equals("abc", stream.readUtfBytes(3));
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		// Nothing more is heard from a file the stream has moved on from.
		__pumpFor(0.1);
		Assert.equals(0, closes);

		__closeAndWait(stream);
		__delete(file);
	}

	#if target.threaded
	public function testReopeningWritesWhatWasPendingFirst():Void {
		var first = File.createTempFile();
		var second = File.createTempFile();
		var stream = new FileStream();
		var closes:Int = 0;
		stream.addEventListener(Event.CLOSE, _ -> closes++);

		try {
			stream.openAsync(first, FileMode.WRITE);
			stream.writeUtfBytes("first");
			stream.openAsync(second, FileMode.WRITE);
			stream.writeUtfBytes("second");
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		__closeAndWait(stream);
		Assert.equals("first", sys.io.File.getContent(first.nativePath));
		Assert.equals("second", sys.io.File.getContent(second.nativePath));
		Assert.equals(1, closes, "a close for the second file only");
		__delete(first);
		__delete(second);
	}
	#end

	public function testOpenAsyncReportsAMissingFileAsAnIoErrorEvent():Void {
		// As documented, not thrown synchronously.
		var directory = File.createTempDirectory();
		var missing = directory.resolvePath("missing.bin");
		var stream = new FileStream();
		var raised:Dynamic = null;
		var error:IOErrorEvent = null;

		try {
			stream.openAsync(missing, FileMode.READ);
		} catch (e:Dynamic) {
			raised = e;
		}

		// Listened for after the call returned, and still heard.
		stream.addEventListener(IOErrorEvent.IO_ERROR, (event:IOErrorEvent) -> error = event);
		__pumpUntil(() -> error != null, 5.0);

		Assert.isNull(raised);
		crossbyte.test.Require.notNull(error);
		Assert.equals(stream, error.target);
		Assert.isTrue(error.text.indexOf("missing.bin") >= 0, error.text);
		// And the stream is not open.
		Assert.raises(() -> stream.readByte(), IOError);

		try directory.deleteDirectory(true) catch (_:Dynamic) {}
	}

	#if target.threaded
	public function testOpenAsyncInUpdateModeReadsAndWrites():Void {
		// UPDATE loads as READ does, and a write lands in the file and in what
		// is read back, rather than taking the writer's branch with no progress,
		// no complete, and every read throwing.
		var file = __textFile("hello world");
		var stream = new FileStream();
		var progress:Int = 0;
		var complete:Bool = false;

		try {
			stream.addEventListener(ProgressEvent.PROGRESS, _ -> progress++);
			stream.addEventListener(Event.COMPLETE, _ -> complete = true);
			stream.openAsync(file, FileMode.UPDATE);
			__pumpUntil(() -> complete, 5.0);

			Assert.isTrue(complete);
			Assert.isTrue(progress > 0);
			Assert.equals(11, stream.bytesAvailable);
			Assert.equals("hello", stream.readUtfBytes(5));
			stream.writeUtfBytes(", big");
			Assert.equals(10, stream.position);
			Assert.equals("d", stream.readUtfBytes(1));
			stream.position = 0;
			Assert.equals("hello, bigd", stream.readUtfBytes(11));
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		__closeAndWait(stream);
		Assert.equals("hello, bigd", sys.io.File.getContent(file.nativePath));
		__delete(file);
	}

	public function testAWriteFailureIsAnIoErrorEvent():Void {
		// The worker's failures are dispatched as ioError, not as the Worker's
		// own "error" event, which no ioError listener hears.
		var file = File.createTempFile();
		var stream = new FileStream();
		var error:IOErrorEvent = null;

		try {
			stream.addEventListener(IOErrorEvent.IO_ERROR, (event:IOErrorEvent) -> error = event);
			stream.openAsync(file, FileMode.WRITE);
			// The handle taken away underneath, so the write cannot land.
			@:privateAccess stream.__async.releaseHandles();
			stream.writeUtfBytes("lost");
			__pumpUntil(() -> error != null, 5.0);
		} catch (e:Dynamic) {
			Assert.fail(Std.string(e));
		}

		crossbyte.test.Require.notNull(error);
		Assert.equals(stream, error.target);
		__closeAndWait(stream);
		__delete(file);
	}

	public function testClosingWhileReadingDispatchesCloseAndNoComplete():Void {
		// close() is not answered by the loader reporting itself complete,
		// which would make a file closed half read dispatch complete and then
		// close. readAhead keeps it from reaching the end before close() is called.
		var file = __fileOf(1024 * 1024);
		var stream = new FileStream();
		var events:Array<String> = [];

		stream.readAhead = 64 * 1024;
		stream.addEventListener(Event.COMPLETE, _ -> events.push("complete"));
		stream.addEventListener(Event.CLOSE, _ -> events.push("close"));
		stream.openAsync(file, FileMode.READ);
		stream.close();
		__pumpUntil(() -> events.indexOf("close") >= 0, 10.0);
		__pumpFor(0.1);

		Assert.same(["close"], events);
		__delete(file);
	}
	#end

	public function testAsynchronousEventsComeFromTheStream():Void {
		// The worker's events are not dispatched as they come (ThreadEvents,
		// their target the stream's private Worker).
		var file = __textFile("payload");
		var stream = new FileStream();
		var complete:Event = null;
		var progress:Event = null;

		stream.addEventListener(ProgressEvent.PROGRESS, (event:Event) -> progress = event);
		stream.addEventListener(Event.COMPLETE, (event:Event) -> complete = event);
		stream.openAsync(file, FileMode.READ);
		__pumpUntil(() -> complete != null, 5.0);

		crossbyte.test.Require.notNull(complete);
		Assert.equals(stream, complete.target);
		Assert.isFalse(Std.isOfType(complete, ThreadEvent));
		crossbyte.test.Require.notNull(progress);
		Assert.equals(stream, progress.target);
		Assert.isTrue(Std.isOfType(progress, ProgressEvent));

		__closeAndWait(stream);
		__delete(file);
	}

	private static function __openAndLoad(stream:FileStream, file:File, mode:FileMode, async:Bool):Void {
		if (!async) {
			stream.open(file, mode);
			return;
		}

		var complete:Bool = false;
		var listener = (_:Event) -> complete = true;
		stream.addEventListener(Event.COMPLETE, listener);
		stream.openAsync(file, mode);
		__pumpUntil(() -> complete, 10.0);
		stream.removeEventListener(Event.COMPLETE, listener);
	}

	private static function __textFile(text:String):File {
		var file = File.createTempFile();
		sys.io.File.saveContent(file.nativePath, text);
		return file;
	}

	private static function __delete(file:File):Void {
		try {
			if (file.exists) {
				file.deleteFile();
			}
		} catch (_:Dynamic) {}
	}

	private static function __pumpFor(seconds:Float):Void {
		var until:Float = haxe.Timer.stamp() + seconds;
		while (haxe.Timer.stamp() < until) {
			__pump();
			crossbyte.sys.System.sleep(0.001);
		}
	}

	private static function __pumpUntil(done:Void->Bool, timeoutSeconds:Float):Void {
		var deadline:Float = haxe.Timer.stamp() + timeoutSeconds;
		while (!done() && haxe.Timer.stamp() < deadline) {
			__pump();
			crossbyte.sys.System.sleep(0.001);
		}
	}

	private static function __pump():Void {
		CrossByte.current().pump(1 / 60, 0);
	}

	/**
	 * Closes an asynchronous stream and waits until it is. A loader still
	 * running defers the close to its own completion, which a tick has to
	 * deliver, and on Windows the file cannot be deleted while it is open.
	 */
	private static function __closeAndWait(stream:FileStream):Void {
		try {
			stream.close();
		} catch (_:Dynamic) {}

		// An async stream's close waits for its worker to notice, and the handle
		// is let go on the runtime's thread after that: on a loaded machine
		// eval can take longer than five seconds, and the file cannot be
		// deleted until then. This returns as soon as it is closed.
		var deadline:Float = haxe.Timer.stamp() + 30;

		while (@:privateAccess stream.__isOpen && haxe.Timer.stamp() < deadline) {
			__pump();
			crossbyte.sys.System.sleep(0.001);
		}
	}

	/** A file of `size` bytes of `__patternAt`, written synchronously. **/
	private static function __fileOf(size:Int):File {
		var file = File.createTempFile();
		var output = new FileStream();
		var written:Int = 0;

		output.open(file, FileMode.WRITE);

		while (written < size) {
			var n:Int = size - written < 65536 ? size - written : 65536;
			// Set rather than appended: on eval a ByteArray's length is its
			// storage's, so each byte appended copies all of those before it.
			var block = haxe.io.Bytes.alloc(n);

			for (i in 0...n) {
				block.set(i, __patternAt(written + i));
			}

			output.writeBytes(ByteArray.fromBytes(block), 0, n);
			written += n;
		}

		output.close();
		return file;
	}

	/** Never zero, and different at nearby offsets. **/
	private static inline function __patternAt(i:Int):Int {
		return ((i * 7) & 0xFE) | 1;
	}

	/**
	 * An exact copy. A ByteArray's storage runs past its length, and on hxcpp
	 * `Bytes.compare` compares the storage, so comparing a ByteArray directly
	 * would weigh bytes it does not hold.
	 */
	private static function __bytes(data:ByteArray):haxe.io.Bytes {
		var bytes:haxe.io.Bytes = data;
		return bytes.sub(0, data.length);
	}

	/** Bytes that are never zero, so padding cannot pass for data. **/
	private static function __pattern(length:Int):ByteArray {
		var bytes = haxe.io.Bytes.alloc(length);

		for (i in 0...length) {
			bytes.set(i, (i & 0x7F) | 1);
		}

		return ByteArray.fromBytes(bytes);
	}

	private static function pumpUntil(done:Void->Bool, timeoutSeconds:Float):Void {
		var runtime = CrossByte.current();
		var deadline = haxe.Timer.stamp() + timeoutSeconds;
		while (!done() && haxe.Timer.stamp() < deadline) {
			runtime.pump(1 / 60, 0);
			crossbyte.sys.System.sleep(0.001);
		}
	}
}
