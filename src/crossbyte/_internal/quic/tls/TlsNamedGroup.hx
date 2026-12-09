package crossbyte._internal.quic.tls;

/**
	The key exchange groups (RFC 8446 §4.2.7) CrossByte's TLS offers, by code
	point. Finite-field groups are left out, as browsers leave them out.
**/
final class TlsNamedGroup {
	public static inline var SECP256R1:Int = 0x0017;
	public static inline var SECP384R1:Int = 0x0018;
	public static inline var X25519:Int = 0x001d;

	@:noCompletion private static var __supported:Null<Array<Int>> = null;

	/**
		The groups this target can compute, in the order a client offers them
		and a server prefers them: X25519 first, as every browser and major
		stack has it, then the NIST curves. The jvm before Java 11 has no
		X25519, and offers P-256 and P-384.
	**/
	public static function supported():Array<Int> {
		if (__supported == null) {
			var groups:Array<Int> = [];
			for (group in [X25519, SECP256R1, SECP384R1]) {
				if (TlsKeyShare.canCompute(group)) {
					groups.push(group);
				}
			}
			__supported = groups;
		}
		return __supported;
	}

	public static function name(group:Int):String {
		return switch (group) {
			case SECP256R1: "secp256r1";
			case SECP384R1: "secp384r1";
			case X25519: "x25519";
			default: '0x${StringTools.hex(group, 4)}';
		}
	}
}
