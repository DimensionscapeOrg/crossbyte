package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	The QUIC versions CrossByte speaks, and what each one changes.

	Version 2 (RFC 9369) is version 1 with different long header type bits, a
	different Initial salt, different key labels and a different Retry key, so
	that the network cannot set around version 1's bytes. Nothing else differs,
	which is why one class answers for both.
**/
final class QuicVersion {
	/** The version field of a Version Negotiation packet. **/
	public static inline var NEGOTIATION:Int = 0;

	/** RFC 9000. **/
	public static inline var V1:Int = 0x00000001;

	/** RFC 9369. **/
	public static inline var V2:Int = 0x6b3343cf;

	@:noCompletion private static var __saltV1:Bytes = Bytes.ofHex("38762cf7f55934b34d179ae6a4c80cadccbb7f0a");
	@:noCompletion private static var __saltV2:Bytes = Bytes.ofHex("0dede3def700a6db819381be6e269dcbf9bd2ed9");
	@:noCompletion private static var __retryKeyV1:Bytes = Bytes.ofHex("be0c690b9f66575a1d766b54e368c84e");
	@:noCompletion private static var __retryNonceV1:Bytes = Bytes.ofHex("461599d35d632bf2239825bb");
	@:noCompletion private static var __retryKeyV2:Bytes = Bytes.ofHex("8fb4b01b56ac48e260fbcbcead7ccc92");
	@:noCompletion private static var __retryNonceV2:Bytes = Bytes.ofHex("d86969bc2d7c6d9990efb04a");

	public static inline function isSupported(version:Int):Bool {
		return version == V1 || version == V2;
	}

	/**
		A version reserved to exercise negotiation (`0x?a?a?a?a`, RFC 9000
		§15): never spoken, so a peer offering one is checking that the other
		side ignores what it does not know.
	**/
	public static inline function isReserved(version:Int):Bool {
		return (version & 0x0f0f0f0f) == 0x0a0a0a0a;
	}

	/** The packet type a supported version's long header type bits (0 to 3) name. **/
	public static function packetType(version:Int, bits:Int):QuicPacketType {
		if (version == V2) {
			return switch (bits) {
				case 1: INITIAL;
				case 2: ZERO_RTT;
				case 3: HANDSHAKE;
				default: RETRY;
			}
		}
		return switch (bits) {
			case 0: INITIAL;
			case 1: ZERO_RTT;
			case 2: HANDSHAKE;
			default: RETRY;
		}
	}

	/** The long header type bits (0 to 3) for `type` in a supported version. **/
	public static function typeBits(version:Int, type:QuicPacketType):Int {
		var bits:Int = switch (type) {
			case INITIAL: 0;
			case ZERO_RTT: 1;
			case HANDSHAKE: 2;
			case RETRY: 3;
			default: throw 'no long header type for $type';
		}
		return version == V2 ? (bits + 1) & 3 : bits;
	}

	/** The salt Initial secrets are extracted with (RFC 9001 §5.2, RFC 9369 §3.3.1). **/
	public static inline function initialSalt(version:Int):Bytes {
		return version == V2 ? __saltV2 : __saltV1;
	}

	/** The label packet protection keys are expanded with. **/
	public static inline function keyLabel(version:Int):String {
		return version == V2 ? "quicv2 key" : "quic key";
	}

	/** The label packet protection IVs are expanded with. **/
	public static inline function ivLabel(version:Int):String {
		return version == V2 ? "quicv2 iv" : "quic iv";
	}

	/** The label header protection keys are expanded with. **/
	public static inline function hpLabel(version:Int):String {
		return version == V2 ? "quicv2 hp" : "quic hp";
	}

	/** The label the next generation's secret is expanded with at a key update. **/
	public static inline function keyUpdateLabel(version:Int):String {
		return version == V2 ? "quicv2 ku" : "quic ku";
	}

	/** The fixed AES-128-GCM key a Retry packet's integrity tag is made with (RFC 9001 §5.8). **/
	public static inline function retryKey(version:Int):Bytes {
		return version == V2 ? __retryKeyV2 : __retryKeyV1;
	}

	/** The fixed nonce a Retry packet's integrity tag is made with. **/
	public static inline function retryNonce(version:Int):Bytes {
		return version == V2 ? __retryNonceV2 : __retryNonceV1;
	}
}
