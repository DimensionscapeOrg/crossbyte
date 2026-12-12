package crossbyte.crypto.password._internal;

#if jvm
import haxe.Int64;
import haxe.ds.Vector;
import haxe.io.Bytes;

/**
	Argon2id v1.3 (RFC 9106), for the jvm, where the JDK has none: the tag
	libsodium's `crypto_pwhash` gives for the same password, salt, passes,
	memory and lanes, so a hash made natively, on PHP or on Node verifies
	here and one made here verifies there.

	Written as the reference implementation is (`ref.c`, `core.c`,
	`blake2b.c`), with the jvm's 64-bit `long` for each word: no secret, no
	associated data, lanes filled one after another. It takes about twice as
	long as libsodium's, which has vector instructions for the compression.
**/
@:noCompletion
class Argon2 {
	static inline final VERSION:Int = 0x13;
	static inline final TYPE_ID:Int = 2;
	static inline final SYNC_POINTS:Int = 4;
	static inline final BLOCK_WORDS:Int = 128;
	static inline final BLOCK_BYTES:Int = 1024;
	static inline final ADDRESSES_IN_BLOCK:Int = 128;

	/**
		The `length`-byte Argon2id tag of `password` with `salt`, over
		`passes` passes and `memoryKiB` KiB in `lanes` lanes.
	**/
	public static function compute(password:Bytes, salt:Bytes, length:Int, passes:Int, memoryKiB:Int, lanes:Int):Bytes {
		// H0: every input, each with its length.
		var h0:Blake2b = new Blake2b(64);
		h0.updateInt(lanes);
		h0.updateInt(length);
		h0.updateInt(memoryKiB);
		h0.updateInt(passes);
		h0.updateInt(VERSION);
		h0.updateInt(TYPE_ID);
		h0.updateInt(password.length);
		h0.update(password, 0, password.length);
		h0.updateInt(salt.length);
		h0.update(salt, 0, salt.length);
		h0.updateInt(0); // no secret
		h0.updateInt(0); // no associated data
		var seed:Bytes = Bytes.alloc(72);
		h0.finish(seed, 0);

		// As core.c rounds it: at least two blocks a slice in each lane, and
		// a whole number of segments.
		var blocks:Int = memoryKiB;

		if (blocks < 2 * SYNC_POINTS * lanes) {
			blocks = 2 * SYNC_POINTS * lanes;
		}

		var segment:Int = Std.int(blocks / (lanes * SYNC_POINTS));
		blocks = segment * lanes * SYNC_POINTS;
		var laneLength:Int = segment * SYNC_POINTS;
		var memory:Vector<Int64> = new Vector<Int64>(blocks * BLOCK_WORDS);
		var work:Argon2Work = new Argon2Work(memory, blocks, passes, lanes, segment, laneLength);

		// The first two blocks of each lane, from H0, the block's index and the lane.
		var block:Bytes = Bytes.alloc(BLOCK_BYTES);

		for (lane in 0...lanes) {
			for (first in 0...2) {
				seed.setInt32(64, first);
				seed.setInt32(68, lane);
				long(block, BLOCK_BYTES, seed, 72);
				var at:Int = (lane * laneLength + first) * BLOCK_WORDS;

				for (w in 0...BLOCK_WORDS) {
					memory[at + w] = block.getInt64(w * 8);
				}
			}
		}

		for (pass in 0...passes) {
			for (slice in 0...SYNC_POINTS) {
				for (lane in 0...lanes) {
					work.fillSegment(pass, lane, slice);
				}
			}
		}

		// The last block of every lane, XORed together, hashed to the tag.
		var last:Int = (laneLength - 1) * BLOCK_WORDS;

		for (w in 0...BLOCK_WORDS) {
			var word:Int64 = memory[last + w];

			for (lane in 1...lanes) {
				word = word ^ memory[(lane * laneLength + laneLength - 1) * BLOCK_WORDS + w];
			}

			block.setInt64(w * 8, word);
		}

		var tag:Bytes = Bytes.alloc(length);
		long(tag, length, block, BLOCK_BYTES);
		return tag;
	}

	/** H', Argon2's variable-length hash: `length` bytes of `input`'s first `inputLength`, into `out`. **/
	static function long(out:Bytes, length:Int, input:Bytes, inputLength:Int):Void {
		if (length <= 64) {
			var h:Blake2b = new Blake2b(length);
			h.updateInt(length);
			h.update(input, 0, inputLength);
			h.finish(out, 0);
			return;
		}

		var buffer:Bytes = Bytes.alloc(64);
		var h:Blake2b = new Blake2b(64);
		h.updateInt(length);
		h.update(input, 0, inputLength);
		h.finish(buffer, 0);
		out.blit(0, buffer, 0, 32);
		var at:Int = 32;
		var left:Int = length - 32;

		while (left > 64) {
			var next:Blake2b = new Blake2b(64);
			next.update(buffer, 0, 64);
			next.finish(buffer, 0);
			out.blit(at, buffer, 0, 32);
			at += 32;
			left -= 32;
		}

		var end:Blake2b = new Blake2b(left);
		end.update(buffer, 0, 64);
		var tail:Bytes = Bytes.alloc(left);
		end.finish(tail, 0);
		out.blit(at, tail, 0, left);
	}
}

/** One computation's memory and what fills it: `fill_segment`, `index_alpha` and `fill_block`. **/
@:noCompletion
private class Argon2Work {
	static inline final BLOCK_WORDS:Int = 128;
	static inline final SYNC_POINTS:Int = 4;
	static inline final TYPE_ID:Int = 2;

	var memory:Vector<Int64>;
	var blocks:Int;
	var passes:Int;
	var lanes:Int;
	var segment:Int;
	var laneLength:Int;
	// fill_block's two blocks of its own, and the data-independent pass's.
	var r:Vector<Int64> = new Vector<Int64>(BLOCK_WORDS);
	var tmp:Vector<Int64> = new Vector<Int64>(BLOCK_WORDS);
	var zero:Vector<Int64> = new Vector<Int64>(BLOCK_WORDS);
	var input:Vector<Int64> = new Vector<Int64>(BLOCK_WORDS);
	var address:Vector<Int64> = new Vector<Int64>(BLOCK_WORDS);

	public function new(memory:Vector<Int64>, blocks:Int, passes:Int, lanes:Int, segment:Int, laneLength:Int) {
		this.memory = memory;
		this.blocks = blocks;
		this.passes = passes;
		this.lanes = lanes;
		this.segment = segment;
		this.laneLength = laneLength;

		for (i in 0...BLOCK_WORDS) {
			zero[i] = 0;
		}
	}

	public function fillSegment(pass:Int, lane:Int, slice:Int):Void {
		// Argon2id: the first half of the first pass is Argon2i's, data-independent.
		var independent:Bool = pass == 0 && slice < Std.int(SYNC_POINTS / 2);

		if (independent) {
			for (i in 0...BLOCK_WORDS) {
				input[i] = 0;
			}

			input[0] = pass;
			input[1] = lane;
			input[2] = slice;
			input[3] = blocks;
			input[4] = passes;
			input[5] = TYPE_ID;
		}

		var start:Int = 0;

		if (pass == 0 && slice == 0) {
			start = 2;

			if (independent) {
				nextAddresses();
			}
		}

		var current:Int = lane * laneLength + slice * segment + start;
		var previous:Int = current % laneLength == 0 ? current + laneLength - 1 : current - 1;
		var low:Int64 = Int64.make(0, 0xFFFFFFFF);

		for (i in start...segment) {
			if (current % laneLength == 1) {
				previous = current - 1;
			}

			var random:Int64;

			if (independent) {
				if (i % BLOCK_WORDS == 0) {
					nextAddresses();
				}

				random = address[i % BLOCK_WORDS];
			} else {
				random = memory[previous * BLOCK_WORDS];
			}

			var refLane:Int = Int64.toInt(Int64.ushr(random, 32) % Int64.ofInt(lanes));

			if (pass == 0 && slice == 0) {
				refLane = lane;
			}

			var refIndex:Int = indexAlpha(pass, slice, i, random & low, refLane == lane);
			fillBlock(previous, laneLength * refLane + refIndex, current, pass != 0);
			current++;
			previous++;
		}
	}

	function nextAddresses():Void {
		input[6] = input[6] + 1;
		fillInto(zero, input, address);
		fillInto(zero, address, address);
	}

	/** `index_alpha`: the block of the reference lane that `random`'s low half picks. **/
	function indexAlpha(pass:Int, slice:Int, index:Int, random:Int64, sameLane:Bool):Int {
		var area:Int;

		if (pass == 0) {
			if (slice == 0) {
				area = index - 1;
			} else if (sameLane) {
				area = slice * segment + index - 1;
			} else {
				area = slice * segment + (index == 0 ? -1 : 0);
			}
		} else if (sameLane) {
			area = laneLength - segment + index - 1;
		} else {
			area = laneLength - segment + (index == 0 ? -1 : 0);
		}

		var relative:Int64 = Int64.ushr(random * random, 32);
		var size:Int64 = Int64.make(0, area);
		relative = size - 1 - Int64.ushr(size * relative, 32);
		var startAt:Int = 0;

		if (pass != 0) {
			startAt = slice == SYNC_POINTS - 1 ? 0 : (slice + 1) * segment;
		}

		return Int64.toInt((Int64.ofInt(startAt) + relative) % Int64.ofInt(laneLength));
	}

	/** `fill_block` on memory: block `next` from `prev` and `ref`, XORed over what it held after the first pass. **/
	function fillBlock(prev:Int, ref:Int, next:Int, withXor:Bool):Void {
		var m:Vector<Int64> = memory;
		var p:Int = prev * BLOCK_WORDS;
		var f:Int = ref * BLOCK_WORDS;
		var n:Int = next * BLOCK_WORDS;

		for (i in 0...BLOCK_WORDS) {
			var x:Int64 = m[f + i] ^ m[p + i];
			r[i] = x;
			tmp[i] = withXor ? x ^ m[n + i] : x;
		}

		permute(r);

		for (i in 0...BLOCK_WORDS) {
			m[n + i] = tmp[i] ^ r[i];
		}
	}

	/** `fill_block` between blocks of its own, without XOR: the address blocks. **/
	function fillInto(prev:Vector<Int64>, ref:Vector<Int64>, next:Vector<Int64>):Void {
		for (i in 0...BLOCK_WORDS) {
			var x:Int64 = ref[i] ^ prev[i];
			r[i] = x;
			tmp[i] = x;
		}

		permute(r);

		for (i in 0...BLOCK_WORDS) {
			next[i] = tmp[i] ^ r[i];
		}
	}

	/** BLAKE2b's round without a message, on each row of the block's 16 words and then on each column. **/
	static function permute(v:Vector<Int64>):Void {
		for (i in 0...8) {
			var b:Int = 16 * i;
			round(v, b, b + 1, b + 2, b + 3, b + 4, b + 5, b + 6, b + 7, b + 8, b + 9, b + 10, b + 11, b + 12, b + 13, b + 14, b + 15);
		}

		for (i in 0...8) {
			var b:Int = 2 * i;
			round(v, b, b + 1, b + 16, b + 17, b + 32, b + 33, b + 48, b + 49, b + 64, b + 65, b + 80, b + 81, b + 96, b + 97, b + 112, b + 113);
		}
	}

	static inline function round(v:Vector<Int64>, v0:Int, v1:Int, v2:Int, v3:Int, v4:Int, v5:Int, v6:Int, v7:Int, v8:Int, v9:Int, v10:Int, v11:Int,
			v12:Int, v13:Int, v14:Int, v15:Int):Void {
		g(v, v0, v4, v8, v12);
		g(v, v1, v5, v9, v13);
		g(v, v2, v6, v10, v14);
		g(v, v3, v7, v11, v15);
		g(v, v0, v5, v10, v15);
		g(v, v1, v6, v11, v12);
		g(v, v2, v7, v8, v13);
		g(v, v3, v4, v9, v14);
	}

	static function g(v:Vector<Int64>, a:Int, b:Int, c:Int, d:Int):Void {
		var va:Int64 = v[a], vb:Int64 = v[b], vc:Int64 = v[c], vd:Int64 = v[d];
		va = blaMka(va, vb);
		vd = Blake2b.rotr(vd ^ va, 32);
		vc = blaMka(vc, vd);
		vb = Blake2b.rotr(vb ^ vc, 24);
		va = blaMka(va, vb);
		vd = Blake2b.rotr(vd ^ va, 16);
		vc = blaMka(vc, vd);
		vb = Blake2b.rotr(vb ^ vc, 63);
		v[a] = va;
		v[b] = vb;
		v[c] = vc;
		v[d] = vd;
	}

	/** x + y + 2 * lo(x) * lo(y): BLAKE2b's addition with Argon2's multiplication. **/
	static inline function blaMka(x:Int64, y:Int64):Int64 {
		var m:Int64 = Int64.make(0, 0xFFFFFFFF);
		return x + y + Int64.shl((x & m) * (y & m), 1);
	}
}

/** BLAKE2b (RFC 7693), unkeyed, with any output length from 1 to 64 bytes. **/
@:noCompletion
class Blake2b {
	static final IV:Array<Int64> = [
		Int64.make(0x6a09e667, 0xf3bcc908), Int64.make(0xbb67ae85, 0x84caa73b), Int64.make(0x3c6ef372, 0xfe94f82b), Int64.make(0xa54ff53a, 0x5f1d36f1),
		Int64.make(0x510e527f, 0xade682d1), Int64.make(0x9b05688c, 0x2b3e6c1f), Int64.make(0x1f83d9ab, 0xfb41bd6b), Int64.make(0x5be0cd19, 0x137e2179)
	];

	static final SIGMA:Array<Array<Int>> = [
		[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15], [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
		[11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4], [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
		[9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13], [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
		[12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11], [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
		[6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5], [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
		[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15], [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3]
	];

	var h:Vector<Int64> = new Vector<Int64>(8);
	var v:Vector<Int64> = new Vector<Int64>(16);
	var m:Vector<Int64> = new Vector<Int64>(16);
	var buffer:Bytes = Bytes.alloc(128);
	var filled:Int = 0;
	var counter:Int64 = 0;
	var length:Int;
	var word:Bytes = Bytes.alloc(4);

	public function new(length:Int) {
		this.length = length;

		for (i in 0...8) {
			h[i] = IV[i];
		}

		h[0] = h[0] ^ Int64.ofInt(0x01010000 ^ length);
	}

	public inline static function rotr(x:Int64, n:Int):Int64 {
		return Int64.ushr(x, n) | Int64.shl(x, 64 - n);
	}

	/** A 32-bit little-endian integer, as Argon2 writes every length. **/
	public function updateInt(n:Int):Void {
		word.setInt32(0, n);
		update(word, 0, 4);
	}

	public function update(input:Bytes, pos:Int, len:Int):Void {
		while (len > 0) {
			if (filled == 128) {
				// A full block is compressed only once more follows: the last
				// is compressed as the last.
				counter = counter + 128;
				compress(false);
				filled = 0;
			}

			var take:Int = 128 - filled;

			if (take > len) {
				take = len;
			}

			buffer.blit(filled, input, pos, take);
			filled += take;
			pos += take;
			len -= take;
		}
	}

	/** The hash, `length` bytes into `out` at `pos`. **/
	public function finish(out:Bytes, pos:Int):Void {
		counter = counter + filled;
		buffer.fill(filled, 128 - filled, 0);
		compress(true);
		var bytes:Bytes = Bytes.alloc(64);

		for (i in 0...8) {
			bytes.setInt64(i * 8, h[i]);
		}

		out.blit(pos, bytes, 0, length);
	}

	function compress(last:Bool):Void {
		for (i in 0...16) {
			m[i] = buffer.getInt64(i * 8);
		}

		for (i in 0...8) {
			v[i] = h[i];
			v[i + 8] = IV[i];
		}

		v[12] = v[12] ^ counter;

		if (last) {
			v[14] = ~v[14];
		}

		for (r in 0...12) {
			var s:Array<Int> = SIGMA[r];
			mix(0, 4, 8, 12, m[s[0]], m[s[1]]);
			mix(1, 5, 9, 13, m[s[2]], m[s[3]]);
			mix(2, 6, 10, 14, m[s[4]], m[s[5]]);
			mix(3, 7, 11, 15, m[s[6]], m[s[7]]);
			mix(0, 5, 10, 15, m[s[8]], m[s[9]]);
			mix(1, 6, 11, 12, m[s[10]], m[s[11]]);
			mix(2, 7, 8, 13, m[s[12]], m[s[13]]);
			mix(3, 4, 9, 14, m[s[14]], m[s[15]]);
		}

		for (i in 0...8) {
			h[i] = h[i] ^ v[i] ^ v[i + 8];
		}
	}

	inline function mix(a:Int, b:Int, c:Int, d:Int, x:Int64, y:Int64):Void {
		v[a] = v[a] + v[b] + x;
		v[d] = rotr(v[d] ^ v[a], 32);
		v[c] = v[c] + v[d];
		v[b] = rotr(v[b] ^ v[c], 24);
		v[a] = v[a] + v[b] + y;
		v[d] = rotr(v[d] ^ v[a], 16);
		v[c] = v[c] + v[d];
		v[b] = rotr(v[b] ^ v[c], 63);
	}
}
#end
