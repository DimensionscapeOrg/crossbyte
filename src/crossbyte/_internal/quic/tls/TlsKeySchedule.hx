package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicCrypto;
import crossbyte._internal.quic.QuicHash;
import crossbyte._internal.quic.QuicKeyMaterial;
import haxe.io.Bytes;

/**
	TLS 1.3's key schedule (RFC 8446 §7.1), without a pre-shared key: from the
	(EC)DHE shared secret to the handshake and application traffic secrets
	QUIC protects its packets with, and the keys the Finished messages are
	made with.

	Each step is a separate function taking what it needs, so a test can
	check each against RFC 8448's trace, and the handshake calls them in the
	order the messages allow.
**/
final class TlsKeySchedule {
	public final hash:QuicHash;

	public function new(hash:QuicHash) {
		this.hash = hash;
	}

	/** Derive-Secret: HKDF-Expand-Label of `secret` with a transcript hash as the context. **/
	public inline function deriveSecret(secret:Bytes, label:String, transcriptHash:Bytes):Bytes {
		return QuicKeyMaterial.expandLabel(hash, secret, label, transcriptHash, hash.length);
	}

	/** The early secret with no pre-shared key: HKDF-Extract of zeros under zeros. **/
	public function earlySecret():Bytes {
		var zeros:Bytes = Bytes.alloc(hash.length);
		return QuicKeyMaterial.extract(hash, zeros, zeros);
	}

	/** The handshake secret, from the early secret and the (EC)DHE shared secret. **/
	public function handshakeSecret(early:Bytes, shared:Bytes):Bytes {
		return QuicKeyMaterial.extract(hash, deriveSecret(early, "derived", emptyHash()), shared);
	}

	/** The master secret, from the handshake secret. **/
	public function masterSecret(handshake:Bytes):Bytes {
		return QuicKeyMaterial.extract(hash, deriveSecret(handshake, "derived", emptyHash()), Bytes.alloc(hash.length));
	}

	/** The key a Finished message's HMAC is made with, from that side's handshake traffic secret. **/
	public inline function finishedKey(trafficSecret:Bytes):Bytes {
		return QuicKeyMaterial.expandLabel(hash, trafficSecret, "finished", null, hash.length);
	}

	/** A Finished message's verify_data: the HMAC of the transcript hash under the finished key. **/
	public inline function verifyData(finishedKey:Bytes, transcriptHash:Bytes):Bytes {
		return QuicCrypto.hmac(hash, finishedKey, transcriptHash);
	}

	/** The hash of nothing, which Derive-Secret's "derived" steps hash over. **/
	public inline function emptyHash():Bytes {
		return QuicCrypto.hash(hash, Bytes.alloc(0), 0, 0);
	}
}
