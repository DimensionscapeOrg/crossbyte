package crossbyte._internal.quic.tls;

// A server holds a crossbyte.net.Key, which a browser build does not have:
// a page serves nothing.
#if !(js && !nodejs)
import crossbyte._internal.quic.QuicCrypto;
import haxe.io.Bytes;
#if cpp
import cpp.Pointer;
import crossbyte._internal.quic.NativeQuicTls;
#end
#if (java || jvm)
import crossbyte._internal.quic.JvmQuicCrypto;
#end

/**
	A server's private key, signing its CertificateVerify (RFC 8446 §4.4.3).

	Made from the `crossbyte.net.Key` a server is configured with, as its TLS
	over TCP is: natively the mbedTLS key hxcpp already parsed, on Node the
	PEM it holds, on the jvm the JCE key. Nothing is parsed twice and nothing
	of the key leaves the platform's object.
**/
final class TlsSigner {
	/** What the key can sign with, in the order a server prefers. **/
	public final schemes:Array<Int>;

	#if cpp
	@:noCompletion private final __key:Dynamic;
	#elseif nodejs
	@:noCompletion private final __key:Dynamic;
	#elseif (java || jvm)
	@:noCompletion private final __key:QuicJvmPrivateKey;
	#end

	public function new(key:crossbyte.net.Key) {
		var type:String = "";
		var curve:Null<String> = null;
		#if cpp
		__key = @:privateAccess key.__native.__k;
		switch (NativeQuicTls.keyKind(__key)) {
			case 1:
				type = "rsa";
			case 2:
				type = "ec";
				curve = "prime256v1";
			case 3:
				type = "ec";
				curve = "secp384r1";
			default:
		}
		#elseif nodejs
		var options:Dynamic = {key: @:privateAccess key.__pem};
		var passphrase:Null<String> = @:privateAccess key.__passphrase;
		if (passphrase != null) {
			options.passphrase = passphrase;
		}
		__key = QuicCrypto.node().createPrivateKey(options);
		type = __key.asymmetricKeyType;
		curve = __key.asymmetricKeyDetails == null ? null : __key.asymmetricKeyDetails.namedCurve;
		#elseif (java || jvm)
		__key = cast @:privateAccess key.__native.native;
		var algorithm:String = __key.getAlgorithm();
		type = algorithm == "EC" ? "ec" : algorithm == "RSA" ? "rsa" : "";
		curve = type == "ec" ? TlsSignatures.curveOf(Bytes.ofData(__key.getEncoded())) : null;
		#end
		var fitting:Array<Int> = [];
		for (scheme in TlsSignatures.supportedSchemes()) {
			if (TlsSignatures.keyFits(scheme, type, curve)) {
				fitting.push(scheme);
			}
		}
		schemes = fitting;
	}

	/** The first scheme in `offered`, a client's signature_algorithms, that this key signs with; -1 for none. **/
	public function choose(offered:Array<Int>):Int {
		for (scheme in schemes) {
			if (offered.indexOf(scheme) >= 0) {
				return scheme;
			}
		}
		return -1;
	}

	/** The signature of `data` under `scheme`. **/
	public function sign(scheme:Int, data:Bytes):Bytes {
		if (schemes.indexOf(scheme) < 0) {
			throw 'this key does not sign with scheme 0x${StringTools.hex(scheme, 4)}';
		}
		#if cpp
		var out:Bytes = Bytes.alloc(1024);
		var length:Int = NativeQuicTls.keySign(__key, scheme, QuicCrypto.__pointer(data, 0, data.length), data.length,
			cast Pointer.arrayElem(out.getData(), 0), out.length);
		if (length <= 0) {
			throw 'signing failed: $length';
		}
		return out.sub(0, length);
		#elseif nodejs
		var crypto:Dynamic = QuicCrypto.node();
		var options:Dynamic = {key: __key};
		if (TlsSignatureScheme.isEcdsa(scheme)) {
			options.dsaEncoding = "der";
		} else if (TlsSignatureScheme.isPss(scheme)) {
			options.padding = crypto.constants.RSA_PKCS1_PSS_PADDING;
			options.saltLength = TlsSignatureScheme.digestLength(scheme);
		}
		var signature:Dynamic = crypto.sign(TlsSignatureScheme.digest(scheme), QuicCrypto.view(data, 0, data.length), options);
		var out:Bytes = Bytes.alloc(signature.length);
		signature.copy(QuicCrypto.view(out, 0, out.length), 0);
		return out;
		#elseif (java || jvm)
		var signer:QuicJvmSignature = TlsSignatures.jvmSignature(scheme);
		signer.initSign(__key);
		signer.update(data.getData(), 0, data.length);
		return Bytes.ofData(signer.sign());
		#else
		throw "TLS signing is not supported on this target";
		#end
	}
}
#end
