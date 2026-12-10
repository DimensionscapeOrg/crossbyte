package crossbyte._internal.quic.tls;

// A server holds a crossbyte.net.Key, which a browser build does not have:
// a page serves nothing.
#if !(js && !nodejs)
import crossbyte._internal.quic.QuicCipherSuite;
import haxe.io.Bytes;

/** What a QUIC server's TLS presents and accepts. **/
final class QuicTlsServerConfig {
	/** The certificate chain presented, DER, end entity first. **/
	public var certificateChain:Array<Bytes>;

	/** The end entity's private key. **/
	public var signer:TlsSigner;

	/** Other certificates, for the server names each accepts: the first that accepts the client's is presented instead. **/
	public var alternatives:Array<{match:String->Bool, certificateChain:Array<Bytes>, signer:TlsSigner}> = [];

	/** The application protocols served, in the server's order of preference. **/
	public var alpn:Array<String> = [];

	/** This side's quic_transport_parameters, encoded. **/
	public var transportParameters:Bytes = Bytes.alloc(0);

	/** The cipher suites accepted, in the server's order of preference. **/
	public var cipherSuites:Array<QuicCipherSuite> = [AES_128_GCM_SHA256, CHACHA20_POLY1305_SHA256, AES_256_GCM_SHA384];

	/** The groups accepted, in the server's order of preference; null for every one this target supports. **/
	public var acceptedGroups:Null<Array<Int>> = null;

	public function new(certificateChain:Array<Bytes>, signer:TlsSigner) {
		this.certificateChain = certificateChain;
		this.signer = signer;
	}

	public function groups():Array<Int> {
		var supported:Array<Int> = TlsNamedGroup.supported();
		if (acceptedGroups == null) {
			return supported.copy();
		}
		return [for (g in acceptedGroups) if (supported.indexOf(g) >= 0) g];
	}

	/** A copy carrying `transportParameters`: each connection declares its own, on one shared configuration. **/
	public function withTransportParameters(parameters:Bytes):QuicTlsServerConfig {
		var copy:QuicTlsServerConfig = new QuicTlsServerConfig(certificateChain, signer);
		copy.alpn = alpn;
		copy.cipherSuites = cipherSuites;
		copy.acceptedGroups = acceptedGroups;
		copy.alternatives = alternatives;
		copy.transportParameters = parameters;
		return copy;
	}

	/** Presents what a client asking for `serverName` is to be shown: for one connection's own copy. **/
	public function presentFor(serverName:Null<String>):Void {
		if (serverName == null) {
			return;
		}
		for (alternative in alternatives) {
			if (alternative.match(serverName)) {
				certificateChain = alternative.certificateChain;
				signer = alternative.signer;
				return;
			}
		}
	}

	/** The server's most preferred protocol the client also offered, or null when they share none. **/
	public function chooseProtocol(offered:Array<String>):Null<String> {
		for (p in alpn) {
			if (offered.indexOf(p) >= 0) {
				return p;
			}
		}
		return null;
	}
}
#end
