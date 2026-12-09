package crossbyte._internal.quic;

import haxe.io.Bytes;

/**
	Where QUIC's keys come from: HKDF (RFC 5869), TLS 1.3's HKDF-Expand-Label
	(RFC 8446 §7.1), and the derivations RFC 9001 builds on them.

	Every packet protection key, IV and header protection key is expanded
	from a traffic secret: an Initial secret from the client's first
	destination connection ID (anyone can derive it, which is the point:
	Initial packets are protected against tampering, not against reading),
	and the rest from what the TLS handshake produces.
**/
final class QuicKeyMaterial {
	/** HKDF-Extract: a pseudorandom key from `ikm` and `salt`. **/
	public static inline function extract(hash:QuicHash, salt:Bytes, ikm:Bytes, ikmOffset:Int = 0, ikmLength:Int = -1):Bytes {
		return QuicCrypto.hmac(hash, salt, ikm, ikmOffset, ikmLength);
	}

	/** HKDF-Expand: `length` bytes from the pseudorandom key `prk` and `info`. **/
	public static function expand(hash:QuicHash, prk:Bytes, info:Bytes, length:Int):Bytes {
		var hashLength:Int = hash.length;
		if (length > 255 * hashLength) {
			throw 'HKDF cannot expand to $length bytes';
		}
		var out:Bytes = Bytes.alloc(length);
		var block:Bytes = Bytes.alloc(hashLength + info.length + 1);
		var previous:Int = 0;
		var written:Int = 0;
		var counter:Int = 1;
		while (written < length) {
			// T(i) = HMAC(PRK, T(i - 1) | info | i), T(0) empty.
			block.blit(previous, info, 0, info.length);
			block.set(previous + info.length, counter);
			var t:Bytes = QuicCrypto.hmac(hash, prk, block, 0, previous + info.length + 1);
			var take:Int = length - written < hashLength ? length - written : hashLength;
			out.blit(written, t, 0, take);
			written += take;
			block.blit(0, t, 0, hashLength);
			previous = hashLength;
			counter++;
		}
		return out;
	}

	/** The HkdfLabel structure TLS 1.3 expands with: the length, "tls13 " and the label, and the context. **/
	public static function hkdfLabel(label:String, context:Null<Bytes>, length:Int):Bytes {
		var full:Bytes = Bytes.ofString("tls13 " + label);
		var contextLength:Int = context == null ? 0 : context.length;
		var info:Bytes = Bytes.alloc(2 + 1 + full.length + 1 + contextLength);
		info.set(0, (length >>> 8) & 0xff);
		info.set(1, length & 0xff);
		info.set(2, full.length);
		info.blit(3, full, 0, full.length);
		info.set(3 + full.length, contextLength);
		if (contextLength > 0) {
			info.blit(4 + full.length, context, 0, contextLength);
		}
		return info;
	}

	/** HKDF-Expand-Label (RFC 8446 §7.1). **/
	public static inline function expandLabel(hash:QuicHash, secret:Bytes, label:String, context:Null<Bytes>, length:Int):Bytes {
		return expand(hash, secret, hkdfLabel(label, context, length), length);
	}

	/** The secret both directions' Initial secrets come from: the version's salt and the client's first destination connection ID. **/
	public static function initialSecret(version:Int, dcid:Bytes, dcidOffset:Int, dcidLength:Int):Bytes {
		return extract(SHA256, QuicVersion.initialSalt(version), dcid, dcidOffset, dcidLength);
	}

	/** The secret one direction's Initial packets are protected with: the client's, or with `server` the server's. **/
	public static inline function initialDirectionSecret(initial:Bytes, server:Bool):Bytes {
		return expandLabel(SHA256, initial, server ? "server in" : "client in", null, 32);
	}

	/** The packet protection key and IV a traffic secret gives under `suite`. **/
	public static function packetKey(suite:QuicCipherSuite, version:Int, secret:Bytes):QuicPacketKey {
		var key:Bytes = expandLabel(suite.hash, secret, QuicVersion.keyLabel(version), null, suite.keyLength);
		var iv:Bytes = expandLabel(suite.hash, secret, QuicVersion.ivLabel(version), null, QuicAead.NONCE_LENGTH);
		var packetKey:QuicPacketKey = new QuicPacketKey(new QuicAead(suite, key), iv);
		key.fill(0, key.length, 0);
		return packetKey;
	}

	/** The header protection key a traffic secret gives under `suite`. **/
	public static function headerProtection(suite:QuicCipherSuite, version:Int, secret:Bytes):QuicHeaderProtection {
		var key:Bytes = expandLabel(suite.hash, secret, QuicVersion.hpLabel(version), null, suite.keyLength);
		var hp:QuicHeaderProtection = new QuicHeaderProtection(suite, key);
		key.fill(0, key.length, 0);
		return hp;
	}

	/** The secret of the next key phase (RFC 9001 §6.1). The header protection key does not change. **/
	public static inline function nextSecret(suite:QuicCipherSuite, version:Int, secret:Bytes):Bytes {
		return expandLabel(suite.hash, secret, QuicVersion.keyUpdateLabel(version), null, suite.hash.length);
	}
}
