package crossbyte._internal.quic;

import haxe.io.Bytes;
import utest.Assert;

/**
	QUIC's buffers against plain models of what they should hold, over long
	runs of seeded random operations: the range set against a list of
	numbers, the send buffer against the bytes written, the receive buffer
	against the bytes sent in pieces out of order.

	Pure byte work, so it runs on every target. A failure names its seed.
**/
class QuicBufferTest extends utest.Test {
	private var __seed:Int = 1;

	private function random(below:Int):Int {
		// Small enough that no target's arithmetic differs.
		__seed = (__seed * 16807 + 11) % 65521;
		return __seed % below;
	}

	private static function byteAt(offset:Int):Int {
		return (offset * 31 + (offset >> 8)) & 0xff;
	}

	public function testARangeSetHoldsWhatASetOfNumbersWould():Void {
		for (seed in 1...21) {
			__seed = seed;
			var set:QuicRangeSet = new QuicRangeSet();
			var model:Array<Bool> = [for (_ in 0...200) false];
			var wrong:Int = 0;
			for (_ in 0...200) {
				var start:Int = random(190);
				var end:Int = start + 1 + random(9);
				switch (random(3)) {
					case 0 | 1:
						set.add(start, end);
						for (i in start...end) {
							model[i] = true;
						}
					default:
						set.remove(start, end);
						for (i in start...end) {
							model[i] = false;
						}
				}
				for (i in 0...200) {
					if (set.contains(i) != model[i]) {
						wrong++;
					}
				}
				for (i in 1...set.count) {
					// Sorted, apart, and not touching.
					if (set.startAt(i) <= set.endAt(i - 1)) {
						wrong++;
					}
				}
			}
			Assert.equals(0, wrong, 'seed $seed');
		}
	}

	public function testABoundedRangeSetDropsTheLowest():Void {
		var set:QuicRangeSet = new QuicRangeSet(3);
		for (i in 0...6) {
			set.add(i * 10.0, i * 10.0 + 1);
		}
		Assert.equals(3, set.count);
		Assert.equals(30.0, set.min());
		Assert.equals(51.0, set.max());
	}

	/**
		Writes, sends, acknowledges and loses at random, and checks that every
		byte handed out is the one written there, and that all of it arrives.
	**/
	public function testASendBufferSendsEveryByteItWasGiven():Void {
		for (seed in 1...41) {
			__seed = seed * 7;
			var buffer:QuicSendBuffer = new QuicSendBuffer(16);
			var total:Int = 2000 + random(6000);
			var written:Int = 0;
			var arrived:Array<Bool> = [for (_ in 0...total) false];
			var flying:Array<{offset:Int, length:Int, fin:Bool}> = [];
			var chunk:QuicChunk = new QuicChunk();
			var wrong:Int = 0;
			var finArrived:Bool = false;
			var steps:Int = 0;
			while (!buffer.allAcked && steps++ < 100000) {
				switch (random(4)) {
					case 0 if (written < total):
						var n:Int = 1 + random(700);
						if (n > total - written) {
							n = total - written;
						}
						var data:Bytes = Bytes.alloc(n);
						for (i in 0...n) {
							data.set(i, byteAt(written + i));
						}
						buffer.write(data, 0, n);
						written += n;
						if (written == total) {
							buffer.finish();
						}
					case 1 | 2:
						if (buffer.next(1 + random(400), total + 1, chunk)) {
							var out:Bytes = Bytes.alloc(chunk.length);
							buffer.copy(chunk.offset, chunk.length, out, 0);
							var offset:Int = Std.int(chunk.offset);
							for (i in 0...chunk.length) {
								if (out.get(i) != byteAt(offset + i)) {
									wrong++;
								}
							}
							flying.push({offset: offset, length: chunk.length, fin: chunk.fin});
						}
					default:
						if (flying.length > 0) {
							var f = flying.splice(random(flying.length), 1)[0];
							if (random(4) == 0) {
								buffer.onLost(f.offset, f.length, f.fin);
							} else {
								buffer.onAcked(f.offset, f.length, f.fin);
								for (i in f.offset...f.offset + f.length) {
									arrived[i] = true;
								}
								finArrived = finArrived || f.fin;
							}
						}
				}
			}
			Assert.equals(0, wrong, 'seed $seed: bytes that were not the ones written');
			Assert.isTrue(buffer.allAcked, 'seed $seed: never finished');
			Assert.isTrue(finArrived, 'seed $seed: the end never arrived');
			Assert.equals(-1, arrived.indexOf(false), 'seed $seed: a byte never arrived');
			Assert.equals(0, buffer.buffered, 'seed $seed: bytes left behind');
		}
	}

	public function testAReceiveBufferPutsPiecesBackInOrder():Void {
		for (seed in 1...41) {
			__seed = seed * 13;
			var total:Int = 1000 + random(4000);
			var source:Bytes = Bytes.alloc(total);
			for (i in 0...total) {
				source.set(i, byteAt(i));
			}
			var buffer:QuicRecvBuffer = new QuicRecvBuffer();
			var got:Bytes = Bytes.alloc(total);
			var read:Int = 0;
			var steps:Int = 0;
			Assert.isTrue(buffer.setFinalSize(total));
			while (!buffer.finished && steps++ < 100000) {
				// Pieces at random, so most repeat or overlap something.
				var offset:Int = random(total);
				var length:Int = 1 + random(300);
				if (offset + length > total) {
					length = total - offset;
				}
				buffer.insert(offset, source, offset, length);
				if (random(3) == 0) {
					var most:Int = 1 + random(500);
					read += buffer.read(got, read, most > total - read ? total - read : most);
				}
				if (steps > 5000) {
					// Coupon collecting can take a while: the rest in one.
					buffer.insert(0, source, 0, total);
					read += buffer.read(got, read, total - read);
				}
			}
			Assert.isTrue(buffer.finished, 'seed $seed: never finished');
			Assert.equals(total, read, 'seed $seed');
			Assert.equals(0, source.compare(got), 'seed $seed: not what was sent');
			Assert.equals(0, buffer.buffered, 'seed $seed: bytes left behind');
		}
	}

	public function testAFinalSizeCannotChange():Void {
		var buffer:QuicRecvBuffer = new QuicRecvBuffer();
		buffer.insert(0, Bytes.alloc(100), 0, 100);
		Assert.isFalse(buffer.setFinalSize(99), "short of what has come");
		Assert.isTrue(buffer.setFinalSize(150));
		Assert.isTrue(buffer.setFinalSize(150));
		Assert.isFalse(buffer.setFinalSize(151));
	}

	public function testAnAcknowledgementOfWhatIsLetGoAlreadyHoldsNothingBack():Void {
		var buffer:QuicSendBuffer = new QuicSendBuffer();
		buffer.write(Bytes.alloc(3000), 0, 3000);
		var chunk:QuicChunk = new QuicChunk();
		for (_ in 0...3) {
			Assert.isTrue(buffer.next(1000, 1e9, chunk));
		}
		buffer.onAcked(0, 1000, false);
		buffer.onAcked(1000, 1000, false);
		Assert.equals(1000, buffer.buffered);
		// The packet that first carried 500 to 1500, acknowledged after the
		// ones that carried it again.
		buffer.onAcked(500, 1000, false);
		buffer.onAcked(2000, 1000, false);
		Assert.equals(0, buffer.buffered, "everything acknowledged is let go");
	}

	public function testABoundedRangeSetSaysWhereItForgot():Void {
		var set:QuicRangeSet = new QuicRangeSet(4);
		for (i in 0...4) {
			set.add(i * 10, i * 10 + 5);
		}
		Assert.equals(-1.0, set.droppedBelow, "nothing dropped yet");
		set.add(40, 45);
		Assert.equals(4, set.count);
		Assert.equals(10.0, set.min());
		Assert.equals(10.0, set.droppedBelow, "everything below 10 forgotten");
		set.add(100, 101);
		Assert.equals(20.0, set.droppedBelow);
	}

	public function testASentLogHoldsWhatAMapOfPacketNumbersWould():Void {
		for (seed in 1...21) {
			__seed = seed;
			var log:QuicSentLog = new QuicSentLog();
			var model:Map<Int, QuicSentPacket> = new Map();
			// Not from 0, so slot and packet number differ.
			var next:Int = seed * 1000;
			var wrong:Int = 0;
			var most:Int = 0;
			for (_ in 0...600) {
				switch (random(4)) {
					case 0 | 1:
						if (random(8) == 0) {
							// A number left out: a hole from the start.
							log.skip(next);
							next++;
						}
						var p:QuicSentPacket = new QuicSentPacket();
						p.reset(next, 0.0);
						log.push(p);
						model.set(next, p);
						next++;
					case 2:
						if (log.count > 0) {
							var i:Int = random(log.count);
							var number:Int = Std.int(log.first) + i;
							if (log.take(i) != model.get(number)) {
								wrong++;
							}
							model.remove(number);
						}
					default:
						log.trim();
						if (log.count > 0 && log.at(0) == null) {
							wrong++;
						}
				}
				for (i in 0...log.count) {
					if (log.at(i) != model.get(Std.int(log.first) + i)) {
						wrong++;
					}
				}
				for (number in model.keys()) {
					if (number < log.first || number >= log.first + log.count) {
						wrong++;
					}
				}
				if (log.count > most) {
					most = log.count;
				}
			}
			Assert.equals(0, wrong, 'seed $seed');
			Assert.isTrue(most > 16, 'seed $seed: the ring never grew past ${most}');
		}
	}

	public function testASentLogTakesPacketNumbersOnlyInTurn():Void {
		var log:QuicSentLog = new QuicSentLog();
		var p:QuicSentPacket = new QuicSentPacket();
		p.reset(5, 0.0);
		log.push(p);
		var skipped:QuicSentPacket = new QuicSentPacket();
		skipped.reset(7, 0.0);
		Assert.raises(() -> log.push(skipped));
		log.clear();
		// Empty, it starts wherever the next one is.
		log.push(skipped);
		Assert.equals(7.0, log.first);
		Assert.equals(1, log.count);
	}
}
