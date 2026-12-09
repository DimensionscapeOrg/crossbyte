package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicCrypto;
import crossbyte._internal.quic.QuicHash;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;

/**
	The handshake transcript (RFC 8446 §4.4.1): every handshake message so
	far, as sent, which each secret and signature is bound to by its hash.

	Kept as the messages themselves rather than a running hash: the hash is
	not known until the ServerHello names the cipher suite, a handshake is a
	few kilobytes, and it is hashed half a dozen times.
**/
final class TlsTranscript {
	@:noCompletion private var __messages:BytesBuffer = new BytesBuffer();

	public function new() {}

	public function add(message:Bytes):Void {
		__messages.addBytes(message, 0, message.length);
	}

	/** The hash of every message so far. **/
	public function hash(hash:QuicHash):Bytes {
		var all:Bytes = __messages.getBytes();
		// getBytes ends the buffer; start a new one holding the same.
		__messages = new BytesBuffer();
		__messages.addBytes(all, 0, all.length);
		return QuicCrypto.hash(hash, all, 0, all.length);
	}

	/**
		After a HelloRetryRequest: the first ClientHello, the only message so
		far, gives way to a message_hash message carrying its hash.
	**/
	public function replaceWithMessageHash(hash:QuicHash):Void {
		var digest:Bytes = this.hash(hash);
		__messages = new BytesBuffer();
		add(TlsHandshake.frame(TlsHandshake.MESSAGE_HASH, digest));
	}
}
