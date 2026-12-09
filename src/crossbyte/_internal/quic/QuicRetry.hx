package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	Retry packets (RFC 9000 §17.2.5) and their integrity tag (RFC 9001 §5.8).

	A server answers a client's first Initial with a Retry to make it prove
	it can receive at its address before the server spends anything on it:
	the client must send its Initial again carrying the Retry's token. It is
	QUIC's SYN cookie, as reliable UDP's join cookie is CrossByte's.

	The tag is AES-128-GCM under a key and nonce every implementation knows,
	so it proves nothing about who sent the Retry. What it proves is that the
	Retry answers the client's own Initial: the client's original
	destination connection ID is in what it covers, and an attacker off the
	path never saw that.
**/
final class QuicRetry {
	public static inline var TAG_LENGTH:Int = 16;

	@:noCompletion private static var __aeadV1:Null<QuicAead> = null;
	@:noCompletion private static var __aeadV2:Null<QuicAead> = null;

	@:noCompletion private static function __aead(version:Int):QuicAead {
		#if (java || jvm)
		// The key and nonce are fixed, and the JCE refuses to encrypt twice
		// under one key and nonce with the same Cipher. A Retry is rare.
		return new QuicAead(AES_128_GCM_SHA256, QuicVersion.retryKey(version));
		#end
		if (version == QuicVersion.V2) {
			if (__aeadV2 == null) {
				__aeadV2 = new QuicAead(AES_128_GCM_SHA256, QuicVersion.retryKey(version));
			}
			return __aeadV2;
		}
		if (__aeadV1 == null) {
			__aeadV1 = new QuicAead(AES_128_GCM_SHA256, QuicVersion.retryKey(version));
		}
		return __aeadV1;
	}

	/**
		The integrity tag for the Retry packet whose bytes before the tag run
		from `start` to `tagOffset`, answering an Initial sent to the
		connection ID `odcid`.
	**/
	public static function tag(version:Int, odcid:Bytes, odcidOffset:Int, odcidLength:Int, packet:Bytes, start:Int, tagOffset:Int):Bytes {
		// The pseudo-packet: the original destination connection ID, with its
		// length, in front of the Retry. Then an empty plaintext, which seals
		// to the tag alone.
		var retryLength:Int = tagOffset - start;
		var pseudoLength:Int = 1 + odcidLength + retryLength;
		var pseudo:Bytes = Bytes.alloc(pseudoLength + TAG_LENGTH);
		pseudo.set(0, odcidLength);
		pseudo.blit(1, odcid, odcidOffset, odcidLength);
		pseudo.blit(1 + odcidLength, packet, start, retryLength);
		__aead(version).seal(QuicVersion.retryNonce(version), pseudo, 0, pseudoLength, pseudoLength, 0);
		return pseudo.sub(pseudoLength, TAG_LENGTH);
	}

	/** Whether the Retry packet from `start` to `end` carries the tag it should for `odcid`. **/
	public static function verify(version:Int, odcid:Bytes, odcidOffset:Int, odcidLength:Int, packet:Bytes, start:Int, end:Int):Bool {
		var tagOffset:Int = end - TAG_LENGTH;
		if (tagOffset <= start) {
			return false;
		}
		var expected:Bytes = tag(version, odcid, odcidOffset, odcidLength, packet, start, tagOffset);
		// Every byte compared, whichever differs first.
		var difference:Int = 0;
		for (i in 0...TAG_LENGTH) {
			difference |= expected.get(i) ^ packet.get(tagOffset + i);
		}
		return difference == 0;
	}

	/**
		Writes a Retry: to the client's source connection ID `dcid`, from the
		new connection ID `scid` the client is to use, carrying `token`, and
		tagged for the client's original destination connection ID `odcid`.
		`unused` fills the four free bits of the first byte.
	**/
	public static function write(w:QuicWriter, version:Int, dcid:Bytes, dcidOffset:Int, dcidLength:Int, scid:Bytes, scidOffset:Int, scidLength:Int,
			token:Bytes, tokenOffset:Int, tokenLength:Int, odcid:Bytes, odcidOffset:Int, odcidLength:Int, unused:Int = 0):Void {
		var start:Int = w.position;
		w.u8(0xc0 | (QuicVersion.typeBits(version, RETRY) << 4) | (unused & 0x0f));
		w.u32(version);
		w.u8(dcidLength);
		w.bytesFrom(dcid, dcidOffset, dcidLength);
		w.u8(scidLength);
		w.bytesFrom(scid, scidOffset, scidLength);
		w.bytesFrom(token, tokenOffset, tokenLength);
		if (w.failed || w.remaining < TAG_LENGTH) {
			w.failed = true;
			return;
		}
		var integrity:Bytes = tag(version, odcid, odcidOffset, odcidLength, w.bytes, start, w.position);
		w.bytesFrom(integrity, 0, TAG_LENGTH);
	}
}
