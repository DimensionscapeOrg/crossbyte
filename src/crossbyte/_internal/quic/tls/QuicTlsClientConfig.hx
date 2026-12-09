package crossbyte._internal.quic.tls;

import crossbyte._internal.quic.QuicCipherSuite;
import haxe.io.Bytes;

/** What a QUIC client's TLS offers and checks. **/
final class QuicTlsClientConfig {
	/**
		The server's name: sent as SNI when it is a DNS name, and checked
		against the certificate, as a name or as an address.
	**/
	public var serverName:Null<String> = null;

	/** The application protocols offered, in preference order. QUIC requires one to be agreed. **/
	public var alpn:Array<String> = [];

	/** This side's quic_transport_parameters, encoded. **/
	public var transportParameters:Bytes = Bytes.alloc(0);

	/** Whether the server's certificate is checked at all. Off only for tests and for peers pinned some other way. **/
	public var verifyPeer:Bool = true;

	/** The roots to trust, DER; null for the system's. **/
	public var trustedRoots:Null<Array<Bytes>> = null;

	/** The cipher suites offered, in preference order. **/
	public var cipherSuites:Array<QuicCipherSuite> = [AES_128_GCM_SHA256, CHACHA20_POLY1305_SHA256, AES_256_GCM_SHA384];

	/** The groups to offer, in preference order; null for every one this target supports. The first gets the key share. **/
	public var offeredGroups:Null<Array<Int>> = null;

	public function new() {}

	/** A copy carrying `transportParameters`. **/
	public function withTransportParameters(parameters:Bytes):QuicTlsClientConfig {
		var copy:QuicTlsClientConfig = new QuicTlsClientConfig();
		copy.serverName = serverName;
		copy.alpn = alpn;
		copy.verifyPeer = verifyPeer;
		copy.trustedRoots = trustedRoots;
		copy.cipherSuites = cipherSuites;
		copy.offeredGroups = offeredGroups;
		copy.transportParameters = parameters;
		return copy;
	}

	public function groups():Array<Int> {
		var supported:Array<Int> = TlsNamedGroup.supported();
		if (offeredGroups == null) {
			return supported.copy();
		}
		return [for (g in offeredGroups) if (supported.indexOf(g) >= 0) g];
	}

	public function signatureSchemes():Array<Int> {
		return TlsSignatureScheme.verifiable().copy();
	}
}
