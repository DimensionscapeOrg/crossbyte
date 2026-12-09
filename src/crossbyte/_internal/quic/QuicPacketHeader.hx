package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	A QUIC packet's header, read where it lies (RFC 9000 §17).

	One instance is filled again for each packet, its fields offsets into the
	datagram rather than copies: a header is read for every packet that
	arrives, and most of what it names (connection IDs, a token) is only
	compared, never kept.

	Reading stops at the protected packet number. The first byte's low bits
	and the packet number are still under header protection until
	`QuicHeaderProtection.remove` takes it off.
**/
final class QuicPacketHeader {
	/** The longest connection ID QUIC version 1 and 2 allow. **/
	public static inline var MAX_CID_LENGTH:Int = 20;

	/** The datagram size a client's Initial must reach, and the smallest every path must carry (RFC 9000 §14). **/
	public static inline var MIN_INITIAL_DATAGRAM:Int = 1200;

	/** Bits of the first byte under header protection: four in a long header, five in a short one. **/
	public static inline var LONG_PROTECTED_BITS:Int = 0x0f;

	public static inline var SHORT_PROTECTED_BITS:Int = 0x1f;

	public var type:QuicPacketType = ONE_RTT;
	public var isLong:Bool = false;

	/** Where the packet starts in the datagram. **/
	public var start:Int = 0;

	/** The first byte as it arrived, its protected bits still masked. **/
	public var firstByte:Int = 0;

	/** The version of a long header; 0 in a short one, which does not carry it. **/
	public var version:Int = 0;

	public var dcidOffset:Int = 0;
	public var dcidLength:Int = 0;
	public var scidOffset:Int = 0;
	public var scidLength:Int = 0;

	/** An Initial's token, or a Retry's. **/
	public var tokenOffset:Int = 0;

	public var tokenLength:Int = 0;

	/** Where the protected packet number starts; -1 for the types that have none. **/
	public var pnOffset:Int = -1;

	/** One past the packet's last byte, where a coalesced packet after it starts. **/
	public var end:Int = 0;

	/** A Version Negotiation packet's list of versions: where it starts, and how many. **/
	public var versionsOffset:Int = 0;

	public var versionsCount:Int = 0;

	@:noCompletion private final __reader:QuicReader = new QuicReader();

	public function new() {}

	/**
		Reads the header of the packet at `start` in a datagram ending at
		`datagramEnd`. A short header does not say how long its connection ID
		is: `shortDcidLength` is the length this endpoint issues.

		False when the bytes are not a packet this endpoint can process:
		malformed, or failing a rule the version sets for its header. What
		remains of the datagram is then dropped with it, since nothing marks
		where a next packet would start.
	**/
	public function parse(bytes:Bytes, start:Int, datagramEnd:Int, shortDcidLength:Int):Bool {
		if (datagramEnd - start < 1) {
			return false;
		}
		var first:Int = bytes.get(start);
		this.start = start;
		firstByte = first;
		isLong = (first & 0x80) != 0;
		version = 0;
		scidOffset = scidLength = 0;
		tokenOffset = tokenLength = 0;
		versionsOffset = versionsCount = 0;
		pnOffset = -1;

		if (!isLong) {
			if ((first & 0x40) == 0) {
				return false;
			}
			type = ONE_RTT;
			dcidOffset = start + 1;
			dcidLength = shortDcidLength;
			pnOffset = dcidOffset + dcidLength;
			end = datagramEnd;
			return pnOffset < datagramEnd;
		}

		var r:QuicReader = __reader;
		r.reset(bytes, start + 1, datagramEnd);
		version = r.u32();
		dcidLength = r.u8();
		dcidOffset = r.take(dcidLength);
		scidLength = r.u8();
		scidOffset = r.take(scidLength);
		if (r.failed) {
			return false;
		}
		end = datagramEnd;

		if (version == QuicVersion.NEGOTIATION) {
			type = VERSION_NEGOTIATION;
			versionsOffset = r.position;
			versionsCount = (datagramEnd - r.position) >> 2;
			return true;
		}
		if (!QuicVersion.isSupported(version)) {
			// RFC 8999 lets an unknown version's connection IDs run to 255
			// bytes, and a server answering it echoes them whatever they are.
			type = UNSUPPORTED_VERSION;
			return true;
		}
		if (dcidLength > MAX_CID_LENGTH || scidLength > MAX_CID_LENGTH || (first & 0x40) == 0) {
			return false;
		}

		type = QuicVersion.packetType(version, (first >>> 4) & 3);
		if (type == RETRY) {
			// The token runs to the 16-byte integrity tag that ends the datagram.
			var tagAt:Int = datagramEnd - QuicRetry.TAG_LENGTH;
			if (tagAt < r.position) {
				return false;
			}
			tokenOffset = r.position;
			tokenLength = tagAt - r.position;
			return true;
		}
		if (type == INITIAL) {
			tokenLength = r.varintInt();
			tokenOffset = r.take(tokenLength);
		}
		var length:Int = r.varintInt();
		if (r.failed || length > datagramEnd - r.position || length < 1) {
			return false;
		}
		pnOffset = r.position;
		end = pnOffset + length;
		return true;
	}

	/** Whether the destination connection ID equals `length` bytes of `cid` from `offset`. **/
	public function dcidEquals(bytes:Bytes, cid:Bytes, offset:Int, length:Int):Bool {
		if (dcidLength != length) {
			return false;
		}
		for (i in 0...length) {
			if (bytes.get(dcidOffset + i) != cid.get(offset + i)) {
				return false;
			}
		}
		return true;
	}

	/**
		Writes a long header for an Initial, 0-RTT or Handshake packet, through
		its packet number, with a `lengthSize`-byte Length field for
		`finishLong` to fill once the payload is written. `token` is an
		Initial's, ignored for the others.

		Returns where the packet number starts.
	**/
	public static function writeLong(w:QuicWriter, version:Int, type:QuicPacketType, dcid:Bytes, dcidOffset:Int, dcidLength:Int, scid:Bytes,
			scidOffset:Int, scidLength:Int, token:Null<Bytes>, tokenOffset:Int, tokenLength:Int, packetNumber:Float, pnLength:Int,
			lengthSize:Int = 2):Int {
		w.u8(0xc0 | (QuicVersion.typeBits(version, type) << 4) | (pnLength - 1));
		w.u32(version);
		w.u8(dcidLength);
		w.bytesFrom(dcid, dcidOffset, dcidLength);
		w.u8(scidLength);
		w.bytesFrom(scid, scidOffset, scidLength);
		if (type == INITIAL) {
			w.varintInt(tokenLength);
			if (tokenLength > 0) {
				w.bytesFrom(token, tokenOffset, tokenLength);
			}
		}
		w.varintSized(0, lengthSize);
		return __packetNumber(w, packetNumber, pnLength);
	}

	/**
		Fills the Length field of the long header whose packet number starts
		at `pnOffset`: the bytes from there to `packetEnd`, the AEAD tag
		included.
	**/
	public static inline function finishLong(w:QuicWriter, pnOffset:Int, lengthSize:Int, packetEnd:Int):Void {
		w.varintSizedAt(pnOffset - lengthSize, packetEnd - pnOffset, lengthSize);
	}

	/** Writes a short header through its packet number. Returns where the packet number starts. **/
	public static function writeShort(w:QuicWriter, dcid:Bytes, dcidOffset:Int, dcidLength:Int, packetNumber:Float, pnLength:Int, keyPhase:Bool,
			spin:Bool = false):Int {
		w.u8(0x40 | (spin ? 0x20 : 0) | (keyPhase ? 0x04 : 0) | (pnLength - 1));
		w.bytesFrom(dcid, dcidOffset, dcidLength);
		return __packetNumber(w, packetNumber, pnLength);
	}

	/**
		Writes a Version Negotiation packet answering a client's long header:
		its connection IDs swapped (the client's source becomes this
		packet's destination), then the versions offered. `unused` fills the
		first byte's seven free bits, which RFC 9000 asks be random.
	**/
	public static function writeVersionNegotiation(w:QuicWriter, dcid:Bytes, dcidOffset:Int, dcidLength:Int, scid:Bytes, scidOffset:Int,
			scidLength:Int, versions:Array<Int>, unused:Int):Void {
		w.u8(0x80 | (unused & 0x7f));
		w.u32(QuicVersion.NEGOTIATION);
		w.u8(dcidLength);
		w.bytesFrom(dcid, dcidOffset, dcidLength);
		w.u8(scidLength);
		w.bytesFrom(scid, scidOffset, scidLength);
		for (version in versions) {
			w.u32(version);
		}
	}

	@:noCompletion private static function __packetNumber(w:QuicWriter, packetNumber:Float, pnLength:Int):Int {
		var at:Int = w.position;
		if (pnLength < 1 || pnLength > 4 || w.remaining < pnLength) {
			w.failed = true;
			return at;
		}
		QuicPacketNumber.write(w.bytes, at, packetNumber, pnLength);
		w.position = at + pnLength;
		return at;
	}
}
